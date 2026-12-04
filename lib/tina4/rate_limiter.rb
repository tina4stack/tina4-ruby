# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


module Tina4
  # Sliding-window rate limiter, per client address.
  #
  # Tina4.initialize! reads the policy once and attaches Tina4::DefaultRateLimiter
  # globally (before route matching and the auth gate) when TINA4_RATE_LIMIT is set.
  #   TINA4_RATE_LIMIT  -- requests per window (default 100). false, 0, no or off
  #                        switches every limiter that reads it off (logged once).
  #   TINA4_RATE_WINDOW -- window in seconds (default 60).
  # Any other value that is not a positive whole number stops the boot with a
  # RateLimitConfigError naming the setting.
  #
  # Health and readiness probes (TINA4_HEALTH_PATH or /__health, /health,
  # TINA4_READINESS_PATH or /__ready, /ready) are never counted. The client
  # address is request.ip, which honours forwarding headers only from
  # TINA4_TRUSTED_PROXIES. Addresses whose window has passed are swept once a
  # window. Known limitation until Feature 35 (ADR-0049): counts are per process.
  class RateLimiter
    DEFAULT_LIMIT = 100
    DEFAULT_WINDOW = 60 # seconds

    class << self
      # One sliding-window step (caller holds the lock).
      # Returns { allowed:, count:, oldest: }; count includes this request when allowed.
      def hit(store, ip, limit, window, now)
        entries = (store[ip] || []).select { |t| t > now - window }
        store[ip] = entries
        if entries.length >= limit
          { allowed: false, count: entries.length, oldest: entries.first }
        else
          entries << now
          { allowed: true, count: entries.length, oldest: entries.first }
        end
      end

      def sweep(store, cutoff)
        store.delete_if { |_ip, entries| entries.empty? || entries.last <= cutoff }
      end
    end

    attr_reader :limit, :window

    # Numbers given here are used as they are; the rest are read from the
    # environment now. Raises RateLimitConfigError.
    def initialize(limit: nil, window: nil)
      policy = limit && window ? nil : RateLimitPolicy.parse
      @limit = limit ? limit.to_i : policy[:limit]
      @window = window ? window.to_i : policy[:window]
      @store = {}    # ip => [timestamps]
      @mutex = Mutex.new
      @last_cleanup = Time.now
    end

    # Check if the given IP is rate limited.
    # Returns a hash with rate limit info:
    #   { allowed: true/false, limit:, remaining:, reset:, retry_after: }
    def check(ip)
      now = Time.now
      cleanup_if_needed(now)

      @mutex.synchronize do
        result = self.class.hit(@store, ip, @limit, @window, now)
        oldest = result[:oldest]
        if result[:allowed]
          {
            allowed: true,
            limit: @limit,
            remaining: @limit - result[:count],
            reset: (now + @window).to_i,
            retry_after: nil
          }
        else
          {
            allowed: false,
            limit: @limit,
            remaining: 0,
            reset: (oldest + @window).to_i,
            retry_after: [(oldest + @window - now).ceil, 1].max
          }
        end
      end
    end

    # Convenience predicate
    def rate_limited?(ip)
      !check(ip)[:allowed]
    end

    # Apply rate limit headers to a response object and return 429 if exceeded.
    # Returns [status, headers_hash] or nil if allowed.
    def apply(ip, response)
      result = check(ip)

      # Always set rate limit headers
      response.headers["X-RateLimit-Limit"] = result[:limit].to_s
      response.headers["X-RateLimit-Remaining"] = result[:remaining].to_s
      response.headers["X-RateLimit-Reset"] = result[:reset].to_s

      unless result[:allowed]
        response.headers["Retry-After"] = result[:retry_after].to_s
        response.status_code = 429
        response.headers["content-type"] = "application/json; charset=utf-8"
        response.body = JSON.generate({
          error: "Too Many Requests",
          retry_after: result[:retry_after]
        })
        return false
      end

      true
    end

    # Standardized middleware hook — enforces rate limiting before the route handler.
    # Health and readiness probes pass untouched.
    def before_rate_limit(request, response)
      return [request, response] if RateLimitPolicy.probe?(request)

      ip = request.respond_to?(:ip) ? request.ip : "unknown"
      apply(ip, response)
      [request, response]
    end

    # Reset tracking for a specific IP (useful for testing)
    def reset(ip = nil)
      @mutex.synchronize do
        if ip
          @store.delete(ip)
        else
          @store.clear
        end
      end
    end

    # Returns current entry count (for monitoring)
    def entry_count
      @mutex.synchronize { @store.length }
    end

    private

    # Sweep addresses whose window has passed, once a window.
    def cleanup_if_needed(now)
      return if now - @last_cleanup < @window

      @mutex.synchronize do
        return if now - @last_cleanup < @window

        self.class.sweep(@store, now - @window)
        @last_cleanup = now
      end
    end
  end
end
