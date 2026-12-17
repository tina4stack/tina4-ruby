# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require_relative "rate_limit_bucket"
require_relative "rate_limit_redis_store"
require_relative "rate_limit_coordinator"

module Tina4
  # Rate limiting: one token bucket per canonical client address (ADR-0049).
  #
  # Off by default. Tina4.initialize! reads the policy once
  # (Tina4::RateLimitPolicy.load!); when TINA4_RATE_LIMIT turns it on the
  # dispatcher counts every request before route matching and the auth gate,
  # except the health and readiness probes and a valid CORS preflight.
  #
  # The bucket: capacity = limit, refill = limit/window tokens a second on a
  # monotonic clock, one token per request; a refused request takes no token.
  # One coordinator per process owns the global policy's buckets: the
  # dispatcher, RateLimiterMiddleware and RateLimiter.new (no numbers) all use
  # it, and one request is counted at most once. RateLimiter.new(limit:,
  # window:) is a route's own limit, with its own buckets and the same
  # algorithm.
  #
  # TINA4_RATE_LIMIT_URL=redis://... (or valkey://) shares one quota between
  # workers through one Lua script, the same bytes in all four frameworks. A
  # provider outage lets requests through, logs one error a minute and sets
  # Tina4::RateLimiter.degraded? until the provider answers again; it never
  # falls back to process memory.
  class RateLimiter
    UNKNOWN_KEY = "ip:unknown"

    # The bucket key: ip:<canonical client address>, or ip:unknown.
    def self.client_key(ip)
      ip.to_s.empty? ? UNKNOWN_KEY : "ip:#{ip}"
    end

    # A shared provider is an ACTIVATED dependency, so it gates readiness
    # (ADR-0046 decision D): the framework "rate_limit" check is an error
    # while the limiter is degraded. It reads the flag only - no network
    # call - so it can never be the slow part of a probe. Process memory is
    # never unreachable, so memory:// registers nothing.
    def self.register_readiness(policy)
      return unless policy.enabled && Tina4::RateLimitPolicy.parse_url(policy.url).scheme != "memory"

      Tina4::Readiness.register_framework("rate_limit") { !degraded? }
    end

    # ── the instance API ──────────────────────────────────────────────────────

    # RateLimiter.new (no numbers) is the global policy: it delegates to the
    # process's one coordinator, so using it never adds a second quota.
    # RateLimiter.new(limit:, window:) is a route's own limit: the same bucket
    # algorithm with its own buckets. Raises RateLimitConfigError for a number
    # that cannot work, or for an invalid environment.
    def initialize(limit: nil, window: nil)
      @global = limit.nil? && window.nil?
      policy = Tina4::RateLimitPolicy.current
      return if @global

      limit = policy.limit if limit.nil?
      window = policy.window if window.nil?
      unless limit.is_a?(Integer) && limit.between?(1, Tina4::RateLimitPolicy::SAFE_INTEGER_MAX)
        raise Tina4::RateLimitConfigError, "RateLimiter limit=#{limit.inspect} is not a positive whole number."
      end
      unless window.is_a?(Numeric) && window.to_f.finite? && window.positive?
        raise Tina4::RateLimitConfigError, "RateLimiter window=#{window.inspect} is not a number of seconds above zero."
      end

      @fixed = [limit, window]
      @store = MemoryStore.new
    end

    def limit
      @global ? Tina4::RateLimitPolicy.current.limit : @fixed[0]
    end

    def window
      @global ? Tina4::RateLimitPolicy.current.window : @fixed[1]
    end

    # Take one token for ip. Returns { allowed:, limit:, remaining:, reset:,
    # retry_after:, window: } (reset is absolute Unix seconds); while the
    # shared provider is down it allows with no numbers.
    def check(ip)
      decision = consume(self.class.client_key(ip))
      return { allowed: true, limit: limit, remaining: nil, reset: nil, retry_after: 0, window: window } if decision.nil?

      decision.to_h.merge(window: window)
    end

    def rate_limited?(ip)
      !check(ip)[:allowed]
    end

    # Count one request for ip on a Tina4::Response: the rate fields when
    # allowed (true), the canonical 429 when not (false).
    def apply(ip, response)
      decision = consume(self.class.client_key(ip))
      return true if decision.nil?
      return self.class.apply_headers(response, decision) && true if decision.allowed

      self.class.write_denied(response, decision)
      false
    end

    # Middleware hook. Health and readiness probes pass untouched, and the
    # global policy counts a request at most once.
    def before_rate_limit(request, response)
      return [request, response] if Tina4::RateLimitPolicy.current.off || Tina4::RateLimitPolicy.probe?(request)

      decision = if @global && request.respond_to?(:env)
                   self.class.decide(request.env, request.ip)
                 else
                   consume(self.class.client_key(request.respond_to?(:ip) ? request.ip : nil))
                 end
      return [request, response] if decision.nil?

      if decision.allowed
        self.class.apply_headers(response, decision)
      else
        self.class.write_denied(response, decision, head: request.respond_to?(:method) && request.method.to_s.casecmp?("HEAD"))
      end
      [request, response]
    end

    # Clear one address's bucket, or every bucket this limiter holds.
    def reset(ip = nil)
      store = @global ? self.class.coordinator.store : @store
      ip.nil? ? store.reset : store.reset(self.class.client_key(ip))
    end

    # How many buckets this limiter holds (for monitoring).
    def entry_count
      store = @global ? self.class.coordinator.store : @store
      store.respond_to?(:size) ? store.size : 0
    end

    private

    def consume(key)
      return self.class.coordinator.consume(key, limit, window) if @global

      @store.consume(key, @fixed[0], @fixed[1])
    end
  end
end
