# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


module Tina4
  # A system-route setting that cannot work: an invalid or colliding
  # TINA4_HEALTH_PATH / TINA4_READINESS_PATH, an invalid
  # TINA4_READINESS_TIMEOUT, or an application route on a reserved path.
  # Raised at server boot, which stops the boot.
  class SystemRouteError < StandardError; end

  module Health
    DEFAULT_PATH = "/__health"
    # Always served as well, whatever the configured path: setting
    # TINA4_HEALTH_PATH adds a path, it never takes one away.
    LEGACY_PATH = "/health"
    READY_DEFAULT_PATH = "/__ready"
    READY_LEGACY_PATH = "/ready"
    TIMEOUT_DEFAULT = 5.0

    # The methods a system route answers itself, in Allow-header order.
    ALLOW = "GET, HEAD, OPTIONS"

    SEGMENT = /\A[A-Za-z0-9._~-]+\z/
    # A plain decimal number of seconds. Float() alone would also take hex
    # ("0x1A") and underscores, which no sibling framework reads as seconds.
    DECIMAL = /\A\s*[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?\s*\z/

    # The resolved system paths of one server instance.
    Paths = Struct.new(:health, :ready) do
      def health_paths = [health, LEGACY_PATH].uniq
      def ready_paths = [ready, READY_LEGACY_PATH].uniq
      def all = health_paths + ready_paths
    end

    # Resolving, validating and fixing the system paths and the readiness
    # deadline, and the one predicate the rest of the framework asks. Extended
    # into Tina4::Health, so these are Tina4::Health.<name>.
    module Settings
      # ── Paths ───────────────────────────────────────────────────────────

      # Return +value+ if it is a valid literal system path, else raise.
      #
      # Absolute, exactly one leading "/", one or more segments of
      # [A-Za-z0-9._~-] and none of them "." or "..". Nothing is trimmed or
      # repaired: a value that needs repair is a typo, and a probe pointed at a
      # path nobody serves fails quietly in production.
      def validate_path(variable, value)
        segments = value.start_with?("/") ? value[1..].split("/", -1) : []
        valid = !segments.empty? && segments.all? { |s| s.match?(SEGMENT) && s != "." && s != ".." }
        return value if valid

        raise SystemRouteError,
              "#{variable}=#{value.inspect} is not a valid system path: use an absolute path " \
              "such as /__health, made of letters, digits and . _ ~ - between single " \
              "slashes, with no trailing slash, spaces, parameters or query"
      end

      # Read and validate both paths. An unset or empty variable selects the default.
      def resolve_paths(env = ENV)
        raw_health = env["TINA4_HEALTH_PATH"].to_s
        raw_ready = env["TINA4_READINESS_PATH"].to_s
        health = raw_health.empty? ? DEFAULT_PATH : validate_path("TINA4_HEALTH_PATH", raw_health)
        ready = raw_ready.empty? ? READY_DEFAULT_PATH : validate_path("TINA4_READINESS_PATH", raw_ready)
        paths = Paths.new(health, ready)
        clash = (paths.health_paths & paths.ready_paths).min
        if clash
          raise SystemRouteError,
                "TINA4_HEALTH_PATH and TINA4_READINESS_PATH both claim #{clash}: liveness " \
                "(/health, #{health}) and readiness (/ready, #{ready}) must not share a path"
        end
        paths
      end

      # TINA4_READINESS_TIMEOUT in seconds: a finite number above zero, default 5.
      def resolve_timeout(env = ENV)
        raw = env["TINA4_READINESS_TIMEOUT"].to_s
        return TIMEOUT_DEFAULT if raw.empty?

        value = raw.match?(DECIMAL) ? Float(raw.strip) : Float::NAN
        return value if value.finite? && value.positive?

        raise SystemRouteError,
              "TINA4_READINESS_TIMEOUT=#{raw.inspect} is not valid: set it to a number of " \
              "seconds greater than zero, such as 5"
      end

      # Resolve the system paths and the readiness deadline once, at server
      # boot, after dotenv (so a .env value is honoured and the OS still wins).
      # The result is fixed for the server instance: changing the environment
      # later does not move a probe. Raises SystemRouteError.
      def configure!(env = ENV)
        paths = resolve_paths(env)
        timeout = resolve_timeout(env)
        @paths = paths
        @timeout = timeout
        paths
      end

      # Everything a server does before it accepts traffic: fix the settings,
      # refuse an application route on a reserved path, and capture this
      # instance's monotonic start point. Both entry points (Tina4.run! and
      # `tina4ruby start`) call it after every route is registered.
      def boot!(routes = Tina4::Router.routes)
        configure!
        conflicts = reserved_conflicts(routes)
        unless conflicts.empty?
          raise SystemRouteError,
                "These routes claim a reserved health/readiness path and can never run: " \
                "#{conflicts.join(', ')}. Move them to another path."
        end
        mark_started!
        current_paths
      end

      # The paths fixed at boot; before a boot (an in-process test dispatching
      # through RackApp directly) they are read from the environment each
      # time, without being kept.
      def current_paths
        @paths || resolve_paths
      end

      def current_timeout
        @timeout || resolve_timeout
      end

      # Forget the boot snapshot (for specs that boot more than once in-process).
      def reset!
        @paths = nil
        @timeout = nil
      end

      # The primary liveness path (TINA4_HEALTH_PATH, default /__health).
      def path
        current_paths.health
      end

      # The primary readiness path (TINA4_READINESS_PATH, default /__ready).
      def readiness_path
        current_paths.ready
      end

      # Whether +path+ is a health or readiness route.
      #
      # The one predicate the rest of the framework asks: the rate limiter never
      # counts a system path and CORS never decorates one (ADR-0046 system
      # tier). The configured paths are strict literals; +path+ is a REQUEST
      # path, read the way the router reads one, so "/health/" is "/health".
      def system_path?(path)
        !system_path_of(path).nil?
      end

      # The system path +path+ addresses, or nil.
      def system_path_of(path)
        candidate = Tina4::RoutePath.routing_path(path.to_s)
        current_paths.all.include?(candidate) ? candidate : nil
      rescue SystemRouteError
        nil
      end

      # The application routes that claim an exact reserved path, as
      # "METHOD /path". Any method: the system tier answers every method on its
      # paths (405 for the ones it refuses), so an application route there could
      # never run. A parameterised route is not a conflict; the exact system
      # route wins.
      def reserved_conflicts(routes)
        reserved = current_paths.all
        routes.select { |route| reserved.include?(route.path) }.map { |route| "#{route.method} #{route.path}" }
      end
    end

    extend Settings
  end
end
