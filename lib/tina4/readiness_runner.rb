# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


module Tina4
  module Readiness
    # Running the registered checks: concurrently, against ONE deadline, a
    # hung check joined rather than started again. Extended into
    # Tina4::Readiness, so these are Tina4::Readiness.<name>.
    module Runner
      # Seconds left before the readiness request answers, inside a check's
      # thread; nil anywhere else. Framework probes bound their driver calls to
      # it (ADR-0046 decision B).
      def remaining
        deadline = Thread.current[:tina4_readiness_deadline]
        deadline && (deadline - monotonic)
      end

      # The monotonic instant the readiness request answers at, inside a
      # check's thread; nil anywhere else.
      def deadline
        Thread.current[:tina4_readiness_deadline]
      end

      # Run every check together against ONE deadline of +timeout+ seconds.
      #
      # Returns [ready, checks] where checks maps each name, in sorted order,
      # to {status: "ok"|"error", latency_ms: Integer}. Nothing about WHY a
      # check failed is returned: exception text can carry a host or a
      # credential, and the probe is unauthenticated.
      def run(timeout = Tina4::Health.current_timeout)
        entries = @mutex.synchronize { @checks.sort.to_a }
        started = monotonic
        deadline = started + timeout
        # Every check starts before the first join, so they run together.
        threads = entries.map { |name, entry| [name, start(name, entry.callable, deadline)] }
        checks = {}
        threads.each do |name, thread|
          finished = thread.join([deadline - monotonic, 0].max)
          ok = !finished.nil? && passed?(thread.value)
          checks[name] = { status: ok ? "ok" : "error", latency_ms: [((monotonic - started) * 1000).round, 0].max }
        end
        [checks.values.all? { |check| check[:status] == "ok" }, checks]
      end

      private

      # The thread running +name+'s check. A check still running from an
      # earlier request is JOINED, not started again: a dependency that hangs
      # would otherwise pin one more thread per probe until the process runs
      # out. A finished one is never reused, so requests share no result.
      def start(name, callable, deadline)
        @mutex.synchronize do
          running = @inflight[name]
          return running if running&.alive?

          thread = Thread.new do
            # The deadline travels with the thread, so a framework probe can
            # bound its own driver calls to what is left of it (ADR-0046 B).
            Thread.current[:tina4_readiness_deadline] = deadline
            [:returned, callable.call]
          rescue Exception # rubocop:disable Lint/RescueException -- every failure is "error" on the wire
            [:raised]
          end
          thread.report_on_exception = false
          thread.name = "tina4-readiness-#{name}"
          @inflight[name] = thread
        end
      end

      # Exactly +true+: identity, so an object whose == claims true is still malformed.
      def passed?(outcome)
        outcome[0] == :returned && outcome[1].equal?(true)
      end

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end

    extend Runner
  end
end
