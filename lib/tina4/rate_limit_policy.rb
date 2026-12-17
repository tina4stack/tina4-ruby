# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require_relative "rate_limit_url"

module Tina4
  # A rate-limit or trusted-proxy setting holds a value that cannot work.
  class RateLimitConfigError < ArgumentError; end

  # The rate-limit policy, as ADR-0049 settles it (amended 2026-12-08: OFF by
  # default). Read and checked once, at boot:
  #
  #   TINA4_RATE_LIMIT      off when unset, empty, 0, false, off or no; true, on
  #                         or yes turn it on at 240 per window; a positive whole
  #                         number turns it on at that limit.
  #   TINA4_RATE_WINDOW     seconds, a decimal greater than zero (default 60).
  #                         Checked even while limiting is off.
  #   TINA4_RATE_LIMIT_URL  memory:// (default, one process) or
  #                         redis://[[user]:password@]host[:port][/db][?prefix=name]
  #                         (valkey:// too) to share one quota between workers.
  #   TINA4_TRUSTED_PROXIES validated here too, since it decides the client key.
  #
  # A value that cannot work raises RateLimitConfigError naming the setting, and
  # the boot stops. Limiting on with memory:// and more than one worker stops
  # the boot too: the quota would silently be multiplied by the worker count.
  # The limiter itself is Tina4::RateLimiter.
  module RateLimitPolicy
    DEFAULT_LIMIT = 240
    DEFAULT_WINDOW = 60 # seconds
    DEFAULT_URL = Tina4::RateLimitUrl::DEFAULT
    SAFE_INTEGER_MAX = 9_007_199_254_740_991
    # The values that switch limiting off, as for every Tina4 opt-out (ADR-0101).
    OFF_VALUES = %w[false 0 no off].freeze
    # The values that switch it on at the default limit.
    ON_VALUES = %w[true on yes].freeze

    # enabled: the dispatcher's limiter runs for every request.
    # off:     the operator switched limiting off, so a registered limiter
    #          stands down too (unset is not "off": RateLimiterMiddleware on a
    #          route still limits at the default).
    Policy = Struct.new(:enabled, :off, :limit, :window, :url, :probe_paths, keyword_init: true)

    # TINA4_RATE_LIMIT_URL, parsed.
    ProviderUrl = Tina4::RateLimitUrl::Parsed

    @warned = {}
    @policy = nil
    @lock = Mutex.new

    class << self
      # The policy from the environment. Raises RateLimitConfigError.
      #
      # Every setting is checked whether or not limiting is on, so a typo is
      # found the day it is written, not the day someone switches it on.
      def parse(env = ENV)
        enabled, off, limit = parse_limit(env["TINA4_RATE_LIMIT"].to_s)
        window = parse_window(env["TINA4_RATE_WINDOW"].to_s)
        url = parse_url(env["TINA4_RATE_LIMIT_URL"].to_s)
        begin
          Tina4.parse_trusted_proxies(env["TINA4_TRUSTED_PROXIES"].to_s)
        rescue Tina4::TrustedProxyConfigError => e
          raise RateLimitConfigError, e.message
        end
        Policy.new(enabled: enabled, off: off, limit: limit, window: window, url: url.raw,
                   probe_paths: probe_paths(env).freeze).freeze
      end

      # Read and check the policy once, at boot. Raises RateLimitConfigError.
      #
      # With limiting on this also checks the topology and that a shared
      # provider answers, so a deployment that cannot hold its quota never
      # starts. The process's one coordinator is built here.
      def load!(env = ENV)
        policy = parse(env)
        workers = effective_workers(env)
        validate_topology!(policy.enabled, policy.url, workers)
        coordinator = Tina4::RateLimiter::Coordinator.new(policy)
        if policy.enabled
          begin
            coordinator.store.ping
          rescue Tina4::RateLimiter::ProviderUnavailable => e
            coordinator.close
            raise RateLimitConfigError,
                  "TINA4_RATE_LIMIT_URL=#{redact_url(policy.url).inspect} is unreachable (#{e.message}). " \
                  "Start the provider, fix the URL, or use memory:// with one worker."
          end
        end
        old = @lock.synchronize do
          previous = Tina4::RateLimiter.swap_coordinator(coordinator)
          @policy = policy
          previous
        end
        old&.close
        register_readiness(policy)
        log_loaded(policy, env, workers)
        policy
      end

      # A shared provider is an ACTIVATED dependency, so it gates readiness
      # (ADR-0046 decision D): the framework "rate_limit" check is an error
      # while the limiter is degraded. It reads the flag only - no network
      # call - so it can never be the slow part of a probe.
      def register_readiness(policy)
        return unless policy.enabled && parse_url(policy.url).scheme != "memory"

        Tina4::Readiness.register_framework("rate_limit") { !Tina4::RateLimiter.degraded? }
      end

      # The policy read at boot. Before a boot (a script, or a spec that drives
      # the Rack app directly) it is read from the environment each time,
      # without being kept.
      def current
        @policy || parse
      end

      # Forget the loaded policy, its coordinator and the logged-once ledger
      # (for tests).
      def reset!
        old = @lock.synchronize do
          @policy = nil
          @warned = {}
          Tina4::RateLimiter.swap_coordinator(nil)
        end
        old&.close
      end

      # How many serving processes share this policy. Tina4's own server and the
      # Puma it starts run one process (Puma with workers 0); an external server
      # that forks several declares it in WEB_CONCURRENCY, the convention Puma,
      # Unicorn and Heroku read.
      def effective_workers(env = ENV)
        raw = env["WEB_CONCURRENCY"].to_s.strip
        raw.match?(/\A[0-9]+\z/) && raw.to_i.positive? ? raw.to_i : 1
      end

      # Limiting on with memory:// and several workers stops the boot (ADR-0049).
      def validate_topology!(enabled, url, workers)
        return unless enabled && parse_url(url).scheme == "memory" && workers > 1

        raise RateLimitConfigError,
              "TINA4_RATE_LIMIT_URL=memory:// cannot hold one quota across #{workers} workers: each would " \
              "count on its own and multiply the limit. Set TINA4_RATE_LIMIT_URL to a shared redis:// " \
              "(or valkey://) URL, run one worker, or switch TINA4_RATE_LIMIT off."
      end

      # Parse TINA4_RATE_LIMIT_URL (Tina4::RateLimitUrl). Raises RateLimitConfigError.
      def parse_url(raw)
        Tina4::RateLimitUrl.parse(raw)
      end

      # The URL with any password replaced by ***, safe for a log line.
      def redact_url(raw)
        Tina4::RateLimitUrl.redact(raw)
      end

      # A health or readiness probe, which is never counted. Exact paths only.
      def probe?(request)
        path = request.respond_to?(:path) ? request.path.to_s : ""
        probe_path?(path)
      end

      def probe_path?(path)
        current.probe_paths.include?(normalise(path))
      end

      # A valid CORS preflight: OPTIONS with an Origin AND an
      # Access-Control-Request-Method. A bare OPTIONS, or one with only an
      # Origin, is an ordinary request and counts.
      def preflight?(env)
        env["REQUEST_METHOD"].to_s.casecmp?("OPTIONS") &&
          !env["HTTP_ORIGIN"].to_s.empty? && !env["HTTP_ACCESS_CONTROL_REQUEST_METHOD"].to_s.empty?
      end

      private

      # [enabled, off, limit] from TINA4_RATE_LIMIT.
      def parse_limit(raw)
        value = raw.strip
        lowered = value.downcase
        return [false, !lowered.empty?, DEFAULT_LIMIT] if lowered.empty? || OFF_VALUES.include?(lowered)
        return [true, false, DEFAULT_LIMIT] if ON_VALUES.include?(lowered)
        return [true, false, value.to_i] if value.match?(/\A[0-9]+\z/) && value.to_i.between?(1, SAFE_INTEGER_MAX)

        raise RateLimitConfigError,
              "TINA4_RATE_LIMIT=#{raw.inspect} is not valid: set it to a positive whole number of requests " \
              "per window, to true to limit at #{DEFAULT_LIMIT}, or to off."
      end

      def parse_window(raw)
        value = raw.strip
        return DEFAULT_WINDOW if value.empty?

        if value.match?(/\A[0-9]+(\.[0-9]+)?\z/)
          number = value.to_f
          return number == number.floor ? number.to_i : number if number.finite? && number.positive?
        end
        raise RateLimitConfigError,
              "TINA4_RATE_WINDOW=#{raw.inspect} is not valid: set it to a number of seconds greater than " \
              "zero, e.g. 60 or 0.5."
      end

      def probe_paths(env)
        health = env["TINA4_HEALTH_PATH"].to_s.strip
        ready = env["TINA4_READINESS_PATH"].to_s.strip
        [health.empty? ? "/__health" : health, "/__health", "/health",
         ready.empty? ? "/__ready" : ready, "/__ready", "/ready"].map { |p| normalise(p.start_with?("/") ? p : "/#{p}") }.uniq
      end

      # A loop, not a regex: the path is client input.
      def normalise(path)
        trimmed = path.split("?").first.to_s
        trimmed = trimmed.chomp("/") while trimmed.end_with?("/")
        trimmed.empty? ? "/" : trimmed
      end

      def log_loaded(policy, env, workers)
        if policy.off
          log_once("off", "TINA4_RATE_LIMIT=#{env['TINA4_RATE_LIMIT']}: rate limiting disabled.", :warning)
        elsif policy.enabled
          log_once("on", "Rate limiting on: #{policy.limit} per #{policy.window}s, store " \
                         "#{parse_url(policy.url).scheme}, #{Tina4.trusted_proxy_networks.length} trusted proxy " \
                         "entries, #{workers} worker(s).", :info)
        end
      end

      # A rare duplicate line under a race is harmless; no lock needed.
      def log_once(key, message, level)
        return if @warned[key]

        @warned[key] = true
        Tina4::Log.public_send(level, message)
      rescue StandardError
        nil # logging must never break a boot
      end
    end
  end
end
