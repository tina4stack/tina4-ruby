# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

module Tina4
  # The token bucket and the process-local store (ADR-0049). See rate_limiter.rb.
  class RateLimiter
    # One answer for one request. reset is absolute Unix seconds (the bucket is
    # full again); retry_after is 0 when allowed and at least 1 when not.
    Decision = Struct.new(:allowed, :limit, :remaining, :reset, :retry_after)

    # The shared provider did not answer.
    class ProviderUnavailable < StandardError; end

    # Where the decision for a request is kept, so it is counted once.
    DECISION_KEY = "tina4.rate_limit_decision"

    # One consume on one bucket: [new_state, Decision].
    #
    # state is [tokens, updated] or nil for a full bucket. The clocks are
    # arguments: the coordinator passes the real ones, the contract replays its
    # recorded ones. The operation order is the contract's, so the four
    # frameworks round identically (IEEE-754 doubles).
    def self.bucket_step(state, limit, window, mono_now, epoch_now)
      tokens, updated = state || [limit.to_f, mono_now]
      elapsed = mono_now - updated
      elapsed = 0.0 if elapsed.negative?
      tokens = [limit.to_f, tokens + elapsed * limit / window].min
      allowed = tokens >= 1
      tokens -= 1 if allowed
      full_in = (limit - tokens) * window / limit
      retry_after = allowed ? 0 : [1, ((1 - tokens) * window / limit).ceil].max
      [[tokens, mono_now], Decision.new(allowed, limit.to_i, tokens.floor, (epoch_now + full_in).ceil, retry_after)]
    end

    def self.monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # One process's buckets. Thread-safe, O(1) per key; a bucket that has
    # refilled carries no state and is swept, at most once a window.
    class MemoryStore
      def initialize
        @buckets = {} # key => [tokens, updated, full_at]
        @lock = Mutex.new
        @next_sweep = nil
      end

      def scheme
        "memory"
      end

      def consume(key, limit, window, mono_now = nil, epoch_now = nil)
        mono_now ||= RateLimiter.monotonic
        epoch_now ||= Time.now.to_f
        @lock.synchronize do
          if @next_sweep.nil? || mono_now >= @next_sweep
            sweep(mono_now)
            @next_sweep = mono_now + window.to_f
          end
          held = @buckets[key]
          state, decision = RateLimiter.bucket_step(held && held[0, 2], limit, window, mono_now, epoch_now)
          @buckets[key] = [state[0], state[1], state[1] + (limit - state[0]) * window / limit]
          decision
        end
      end

      # Delete one bucket (true when it existed), or every bucket.
      def reset(key = nil)
        @lock.synchronize do
          if key.nil?
            had = !@buckets.empty?
            @buckets.clear
            had
          else
            !@buckets.delete(key).nil?
          end
        end
      end

      def size
        @lock.synchronize { @buckets.size }
      end

      def ping
        nil
      end

      def close
        reset
        nil
      end

      private

      def sweep(mono_now)
        @buckets.delete_if { |_key, (_tokens, _updated, full_at)| full_at <= mono_now }
      end
    end
  end
end
