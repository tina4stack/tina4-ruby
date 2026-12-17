# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "json"
require_relative "health_settings"

module Tina4
  # Health and readiness: the system-route tier (ADR-0046).
  #
  # Liveness (/__health + /health) and readiness (/__ready + /ready) are SYSTEM
  # routes. The dispatcher answers them FIRST (DispatchPipeline#system_route),
  # before the session, CORS, rate limiting, every application middleware, the
  # auth gate and route matching, so no application code can turn a probe into
  # a 503 or shadow it with a catch-all. Only framework transport touches them:
  # the request id, the security headers and the request log.
  #
  # Liveness answers "can this process serve at all": 200 whenever it runs.
  # Readiness answers "can this instance serve its workload now": it runs every
  # Tina4::Readiness check against one deadline and answers 503 if any failed.
  # Liveness restarts a pod; readiness only withdraws traffic.
  #
  # The contract is health_contract.json version 3 in tina4-documentation.
  module Health
    @paths = nil
    @timeout = nil
    @started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    class << self
      # ── Uptime ──────────────────────────────────────────────────────────

      # Capture this server instance's monotonic start point.
      def mark_started!
        @started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      # Seconds since the instance started, on the monotonic clock, to 2 dp.
      # The wall clock jumps when NTP corrects it or an operator sets it; a
      # monotonic clock cannot, so uptime never decreases.
      def uptime
        [Process.clock_gettime(Process::CLOCK_MONOTONIC) - @started, 0.0].max.round(2)
      end

      # Health and readiness are no longer application routes, so there is
      # nothing to register: the dispatcher answers them before the route
      # table, and a Router.clear! cannot remove them. Kept so an app (or a
      # spec) that still calls it boots unchanged.
      def register!
        nil
      end

      # The liveness body on a route handler's response. Kept for an app that
      # mounted it on a route of its own; the system tier does not use it.
      def handle(_request, response)
        response.json(status)
      end

      # ── Bodies ──────────────────────────────────────────────────────────

      # {status, uptime, framework}, plus version in debug only (ADR-0078):
      # in production the exact release version only helps match the instance
      # to known vulnerabilities.
      def status
        body = { status: "ok", uptime: uptime, framework: "tina4-ruby" }
        body[:version] = Tina4::VERSION if Tina4::ErrorOverlay.is_debug_mode
        body
      end

      # [http_status, body]: 200 when every check passed (or none exist), else 503.
      #
      # A draining instance is not ready, whatever its checks would say: from
      # the moment graceful shutdown begins (ADR-0047) the orchestrator must
      # stop sending it traffic while in-flight requests finish. Its checks are
      # not run, so the answer is 503 with checks {}. Liveness is untouched.
      def readiness
        ready, checks = Tina4::Shutdown.shutting_down? ? [false, {}] : Tina4::Readiness.run(current_timeout)
        body = { status: ready ? "ok" : "error", uptime: uptime, framework: "tina4-ruby", checks: checks }
        body[:version] = Tina4::VERSION if Tina4::ErrorOverlay.is_debug_mode
        [ready ? 200 : 503, body]
      end

      # ── The system tier ─────────────────────────────────────────────────

      # Answer a system-route request as a Rack triple, or nil when +env+ is
      # not addressed to one.
      #
      # GET and HEAD carry Cache-Control: no-store and no validator: a cached or
      # revalidated probe answer is a healthy answer for the wrong moment.
      # OPTIONS answers 204 with Allow; anything else answers 405 and never
      # falls through to an application route. HEAD keeps the GET status and
      # headers; the dispatcher's head_strip drops the body.
      def answer(env)
        path = system_path_of(env["PATH_INFO"] || "/")
        return nil if path.nil?

        method = env["REQUEST_METHOD"].to_s.upcase
        return [204, { "allow" => ALLOW }, [""]] if method == "OPTIONS"
        return method_not_allowed(path, env["REQUEST_METHOD"]) unless %w[GET HEAD].include?(method)

        code, body = current_paths.health_paths.include?(path) ? [200, status] : readiness
        json = JSON.generate(body)
        [code, { "content-type" => Tina4::Response::JSON_CONTENT_TYPE, "cache-control" => "no-store",
                 "allow" => ALLOW, "content-length" => json.bytesize.to_s }, [json]]
      end

      private

      # The canonical 405 (the router's shape), never an application route.
      def method_not_allowed(path, method)
        body = JSON.generate({ error: "Method Not Allowed", path: path, method: method,
                               allow: ALLOW.split(", "), status: 405 })
        [405, { "allow" => ALLOW, "content-type" => Tina4::Response::JSON_CONTENT_TYPE,
                "content-length" => body.bytesize.to_s }, [body]]
      end
    end
  end
end
