# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.
require "json"

module Tina4
  # The process's one coordinator and the wire (ADR-0049). See rate_limiter.rb.
  class RateLimiter
    def self.build_store(url)
      parsed = Tina4::RateLimitPolicy.parse_url(url)
      parsed.scheme == "memory" ? MemoryStore.new : RedisStore.new(parsed)
    end

    # The one owner of the global policy's buckets in this process.
    class Coordinator
      # Seconds between two outage diagnostics, so an outage cannot flood the log.
      OUTAGE_LOG_INTERVAL = 60.0

      attr_reader :policy, :store

      def initialize(policy, store = nil)
        @policy = policy
        @store = store || RateLimiter.build_store(policy.url)
        @degraded = false
        @next_outage_log = nil
        @lock = Mutex.new
      end

      def degraded?
        @degraded
      end

      # Take one token for key. nil means the provider is down: let it through.
      def consume(key, limit = nil, window = nil)
        decision = @store.consume(key, limit || @policy.limit, window || @policy.window)
        recovered if @degraded
        decision
      rescue ProviderUnavailable => e
        outage(e)
        nil
      end

      def close
        @store.close
      end

      private

      def recovered
        @lock.synchronize { @degraded = false }
        Tina4::Log.info("Rate-limit provider answered again; limiting resumed.")
      rescue StandardError
        nil
      end

      def outage(error)
        now = RateLimiter.monotonic
        log = @lock.synchronize do
          @degraded = true
          next false if @next_outage_log && now < @next_outage_log

          @next_outage_log = now + OUTAGE_LOG_INTERVAL
          true
        end
        return unless log

        url = Tina4::RateLimitPolicy.redact_url(@policy.url)
        Tina4::Log.error("Rate-limit provider #{url} is unavailable (#{error.message}); requests are allowed until it answers.")
      rescue StandardError
        nil # logging must never break a request
      end
    end

    @coordinator = nil
    @coordinator_lock = Mutex.new

    class << self
      # The process's one coordinator, built from the current policy on first use.
      def coordinator
        @coordinator_lock.synchronize do
          @coordinator ||= Coordinator.new(Tina4::RateLimitPolicy.current)
        end
      end

      # Install a coordinator (RateLimitPolicy.load! / reset!); returns the old one.
      def swap_coordinator(replacement)
        @coordinator_lock.synchronize do
          old = @coordinator
          @coordinator = replacement
          old
        end
      end

      # True while the shared provider is unreachable (a readiness signal).
      def degraded?
        current = @coordinator
        !current.nil? && current.degraded?
      end

      # The global policy's decision for this request, consumed at most once.
      #
      # The dispatcher's stage and any registered RateLimiterMiddleware share
      # the one coordinator, and a second call for the same request returns the
      # first answer instead of taking a second token. nil: not limited (off, a
      # probe, or the provider is down). The decision is kept in the Rack env,
      # which every Request built for this request shares.
      def decide(env, ip)
        return env[DECISION_KEY] if env.key?(DECISION_KEY)

        policy = Tina4::RateLimitPolicy.current
        decision = nil
        unless policy.off || Tina4::RateLimitPolicy.probe_path?(Tina4::RoutePath.matchable(env["PATH_INFO"] || "/"))
          decision = coordinator.consume(client_key(ip), policy.limit, policy.window)
        end
        env[DECISION_KEY] = decision
      end

      # The canonical 429 body (rate_limit_contract.json wire.denied).
      def denied_body(decision)
        JSON.generate({ "error" => "Too Many Requests", "status" => 429, "retry_after" => decision.retry_after })
      end

      # The framework-owned rate fields for an allowed response.
      def allowed_headers(decision)
        { "x-ratelimit-limit" => decision.limit.to_s,
          "x-ratelimit-remaining" => decision.remaining.to_s,
          "x-ratelimit-reset" => decision.reset.to_s }
      end

      # The canonical 429 as a Rack triple. HEAD loses the body in the
      # dispatcher's head_strip stage; CORS and the security headers are added
      # there too, as for every refusal.
      def denied_triple(decision)
        body = denied_body(decision)
        headers = allowed_headers(decision).merge(
          "content-type" => "application/json",
          "cache-control" => "no-store",
          "retry-after" => decision.retry_after.to_s,
          "content-length" => body.bytesize.to_s
        )
        [429, headers, [body]]
      end

      # Turn a Tina4::Response into the canonical 429.
      def write_denied(response, decision, head: false)
        response.status_code = 429
        response.header("Content-Type", "application/json")
        response.header("Cache-Control", "no-store")
        response.header("Retry-After", decision.retry_after.to_s)
        apply_headers(response, decision)
        response.body = head ? "" : denied_body(decision)
        response
      end

      # Write the allowed rate fields on a Tina4::Response, replacing any casing.
      def apply_headers(response, decision)
        response.header("X-RateLimit-Limit", decision.limit.to_s)
        response.header("X-RateLimit-Remaining", decision.remaining.to_s)
        response.header("X-RateLimit-Reset", decision.reset.to_s)
        response
      end
    end
  end
end
