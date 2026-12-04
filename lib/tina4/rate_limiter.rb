# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


module Tina4
  # Sliding-window rate limiter, per client address.
  #
  # Tina4.initialize! attaches Tina4::DefaultRateLimiter globally once
  # TINA4_RATE_LIMIT is set.
  #   TINA4_RATE_LIMIT  -- requests per window (default 100). off, false or 0
  #                        switches every limiter that reads it off (logged once).
  #   TINA4_RATE_WINDOW -- window in seconds (default 60).
  # Any other value that is not a positive whole number is logged once and the
  # default is used: a typing mistake never refuses every request and never
  # switches limiting off.
  #
  # The client address is request.ip, which honours forwarding headers only
  # from TINA4_TRUSTED_PROXIES - list your proxy there, or every client behind
  # it shares one limit. Counts are per process: under Puma cluster mode each
  # worker counts on its own, so the effective limit is the limit times the
  # number of workers.
  #
  # Every table is bounded: at most MAX_TRACKED addresses, addresses whose
  # window has passed are dropped, and when full the address seen longest ago goes.
  class RateLimiter
    DEFAULT_LIMIT = 100
    DEFAULT_WINDOW = 60 # seconds
    MAX_TRACKED = 10_000
    OFF_VALUES = %w[off false 0].freeze
    # Whether Tina4.initialize! attaches the global limiter when TINA4_RATE_LIMIT is not set at all.
    ON_BY_DEFAULT = false

    @warned = {}
    @warn_mutex = Mutex.new

    class << self
      # { enabled:, off:, limit:, window: } from TINA4_RATE_LIMIT / TINA4_RATE_WINDOW.
      # enabled: Tina4.initialize! attaches the global limiter. off: the
      # operator switched limiting off, so a registered limiter stands down too.
      def settings
        raw_limit = ENV["TINA4_RATE_LIMIT"].to_s
        raw_window = ENV["TINA4_RATE_WINDOW"].to_s
        value = raw_limit.strip.downcase
        off = OFF_VALUES.include?(value)
        limit = if off
                  log_once("off", "TINA4_RATE_LIMIT=#{raw_limit}: rate limiting disabled.")
                  DEFAULT_LIMIT
                else
                  positive_int("TINA4_RATE_LIMIT", raw_limit, DEFAULT_LIMIT)
                end
        {
          enabled: !off && (!value.empty? || ON_BY_DEFAULT),
          off: off,
          limit: limit,
          window: positive_int("TINA4_RATE_WINDOW", raw_window, DEFAULT_WINDOW)
        }
      end

      # A positive whole number, or the default (logged once). Empty means the default.
      def positive_int(name, raw, default)
        value = raw.to_s.strip
        return default if value.empty?
        return value.to_i if value.match?(/\A\d+\z/) && value.to_i.positive?

        log_once("#{name}=#{raw}", "#{name}=#{raw.inspect} is not a positive whole number; using the default of #{default}.")
        default
      end

      def reset_warnings!
        @warn_mutex.synchronize { @warned = {} }
      end

      # One sliding-window step on a bounded table (caller holds the lock).
      # Returns { allowed:, count:, oldest: }; count includes this request when allowed.
      def hit(store, ip, limit, window, now)
        cutoff = now - window
        # Taken out and put back on every request, so the Hash stays in
        # last-seen order and the address seen longest ago is first.
        entries = (store.delete(ip) || []).select { |t| t > cutoff }
        if store.length >= MAX_TRACKED
          sweep(store, cutoff)
          store.shift while store.length >= MAX_TRACKED
        end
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

      private

      def log_once(key, message)
        first = @warn_mutex.synchronize do
          next false if @warned[key]

          @warned[key] = true
        end
        Tina4::Log.warning(message) if first
      rescue StandardError
        nil # logging must never break a request
      end
    end

    attr_reader :limit, :window

    def initialize(limit: nil, window: nil)
      settings = self.class.settings
      @limit = limit ? limit.to_i : settings[:limit]
      @window = window ? window.to_i : settings[:window]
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
    def before_rate_limit(request, response)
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

    # Sweep addresses whose window has passed - at least once a window, and
    # never less often than once a minute.
    def cleanup_if_needed(now)
      interval = [@window, 60].min
      return if now - @last_cleanup < interval

      @mutex.synchronize do
        return if now - @last_cleanup < interval

        self.class.sweep(@store, now - @window)
        @last_cleanup = now
      end
    end
  end
end
