# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


module Tina4
  # TINA4_RATE_LIMIT or TINA4_RATE_WINDOW holds a value that cannot work.
  class RateLimitConfigError < ArgumentError; end

  # The rate-limit policy: TINA4_RATE_LIMIT / TINA4_RATE_WINDOW read and checked
  # once at boot, the off switch, and the health/readiness paths that are never
  # counted. The limiter itself is Tina4::RateLimiter.
  module RateLimitPolicy
    DEFAULT_LIMIT = 100
    DEFAULT_WINDOW = 60 # seconds
    # The values that switch limiting off, as for every Tina4 opt-out (ADR-0101).
    OFF_VALUES = %w[false 0 no off].freeze

    @warned = {}
    @policy = nil

    class << self
      # The policy from the environment. Raises RateLimitConfigError.
      # { enabled:, off:, limit:, window:, probe_paths: }
      def parse(env = ENV)
        raw_limit = env["TINA4_RATE_LIMIT"].to_s
        raw_window = env["TINA4_RATE_WINDOW"].to_s
        value = raw_limit.strip
        off = OFF_VALUES.include?(value.downcase)
        limit = off || value.empty? ? DEFAULT_LIMIT : positive_int("TINA4_RATE_LIMIT", raw_limit, "requests per window")
        window = raw_window.strip.empty? ? DEFAULT_WINDOW : positive_int("TINA4_RATE_WINDOW", raw_window, "seconds")
        {
          enabled: !off && !value.empty?, off: off, limit: limit, window: window,
          probe_paths: probe_paths(env)
        }
      end

      # Read the policy once, at boot. Raises RateLimitConfigError.
      def load!
        @policy = parse
        log_once("off", "TINA4_RATE_LIMIT=#{ENV['TINA4_RATE_LIMIT']}: rate limiting disabled.") if @policy[:off]
        @policy
      end

      # The policy read at boot. Before a boot it is read from the environment
      # each time, without being kept.
      def current
        @policy || parse
      end

      # Forget the loaded policy and the logged-once ledger (for tests).
      def reset!
        @policy = nil
        @warned = {}
      end

      # A health or readiness probe, which is never counted.
      def probe?(request)
        path = request.respond_to?(:path) ? request.path.to_s : ""
        current[:probe_paths].include?(normalise(path))
      end

      private

      def positive_int(name, raw, what)
        value = raw.to_s.strip
        return value.to_i if value.match?(/\A\d+\z/) && value.to_i.positive?

        extra = name == "TINA4_RATE_LIMIT" ? ", or to off to switch rate limiting off." : "."
        raise RateLimitConfigError, "#{name}=#{raw.inspect} is not valid: set it to a positive whole number of #{what}#{extra}"
      end

      def probe_paths(env)
        health = env["TINA4_HEALTH_PATH"].to_s.strip
        ready = env["TINA4_READINESS_PATH"].to_s.strip
        [health.empty? ? "/__health" : health, "/__health", "/health",
         ready.empty? ? "/__ready" : ready, "/__ready", "/ready"].map { |p| normalise(p) }
      end

      # A loop, not a regex: the path is client input.
      def normalise(path)
        trimmed = path.split("?").first.to_s
        trimmed = trimmed.chomp("/") while trimmed.end_with?("/")
        trimmed.empty? ? "/" : trimmed
      end

      # A rare duplicate line under a race is harmless; no lock needed.
      def log_once(key, message)
        return if @warned[key]

        @warned[key] = true
        Tina4::Log.warning(message)
      rescue StandardError
        nil # logging must never break a request
      end
    end
  end
end
