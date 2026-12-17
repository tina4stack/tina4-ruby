# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


module Tina4
  module CacheBackends
    # The warning a cache backend logs when it swallows a backend error to stay
    # fail-open, throttled per operation.
    #
    # tina4: ADR-0024 (amendment 2026-12-17, per-operation warning). The first
    # failure of an operation (get, set, delete, clear or stats) logs one
    # warning naming it and the error; further failures of that operation
    # within `interval` seconds are counted instead of logged, so an outage
    # costs one line per operation per minute rather than one per request. The
    # next warning says how many were held back. One log per backend instance.
    class SwallowedErrorLog
      DEFAULT_INTERVAL = 60.0

      @logs_mutex = Mutex.new

      class << self
        # The log that belongs to one backend instance.
        #
        # @param backend [BaseBackend]
        # @return [SwallowedErrorLog]
        def for(backend)
          # Kept on the backend itself, so it lives exactly as long as the
          # backend. An ObjectSpace::WeakMap held it weakly as a VALUE too, so a
          # garbage collection between two failures reset the window and lost
          # the count.
          @logs_mutex.synchronize do
            backend.instance_variable_get(:@swallowed_error_log) ||
              backend.instance_variable_set(:@swallowed_error_log, new)
          end
        end
      end

      # @return [Float] seconds between two warnings for one operation
      attr_accessor :interval

      def initialize(interval = DEFAULT_INTERVAL)
        @interval = interval
        @state = {}
        @mutex = Mutex.new
      end

      # Record one swallowed failure and log it unless the window holds it back.
      # Logging never breaks the cache operation.
      #
      # @param op [String] get, set, delete, clear or stats
      # @param error [StandardError] the swallowed backend error
      # @return [void]
      def warn(op, error)
        line = record(op)
        Tina4::Log.warning(line, error: error.message) if line && defined?(Tina4::Log)
      rescue StandardError
        nil
      end

      # @return [String, nil] the line to log, or nil while the window is open
      def record(op, now = Process.clock_gettime(Process::CLOCK_MONOTONIC))
        @mutex.synchronize do
          logged_at, held = @state.fetch(op, [nil, 0])
          if logged_at && now - logged_at < @interval
            @state[op] = [logged_at, held + 1]
            return nil
          end
          @state[op] = [now, 0]
          message(op, held)
        end
      end

      private

      def message(op, held)
        return "Cache #{op} failed; serving fail-open (backend error swallowed)" if held.zero?

        "Cache #{op} failed; serving fail-open (backend error swallowed; " \
          "#{held} more not logged since the last warning)"
      end
    end
  end
end
