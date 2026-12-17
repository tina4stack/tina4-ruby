# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


module Tina4
  # TINA4_SHUTDOWN_TIMEOUT holds a value that cannot be a shutdown budget.
  class ShutdownConfigError < ArgumentError; end

  # Graceful shutdown: one budget, one state machine, LIFO hooks (ADR-0047).
  #
  # TINA4_SHUTDOWN_TIMEOUT is the TOTAL budget, counted on a monotonic clock
  # from the moment shutdown starts. It is split into a bounded drain and a
  # guaranteed cleanup reserve of min(5s, timeout / 4), so a slow request can
  # never eat the time the hooks, the database close and the final log flush
  # need. A bad, zero or negative value is a configuration error that stops the
  # boot naming the variable (ADR-0017's warn-and-fall-back, and Ruby's old
  # "0 means close immediately", are gone).
  #
  # One coordinator per process walks
  #
  #   STARTING -> RUNNING -> QUIESCING -> DRAINING -> CLEANUP -> STOPPED
  #
  # exactly once. The server owns the listeners and the drain; the coordinator
  # owns what happens around them:
  #
  #   1. Stop accepting FIRST. A connection arriving after the signal gets a
  #      clean CONNECTION REFUSED - not a 503, not a TCP reset.
  #   2. Tell live WebSocket peers we are going away (RFC 6455 code 1001), stop
  #      background tasks and drain raw TCP services.
  #   3. Drain in-flight requests until the DRAIN deadline (timeout - reserve).
  #      Past it: log shutdown_timeout and force the remaining connections shut.
  #   4. Inside the reserve: application hooks (Tina4.on_shutdown) newest first,
  #      while the database is still open; then framework resources in reverse
  #      registration order, logging last. A step that raises is logged as
  #      shutdown_resource_error and the next step still runs.
  #   5. Exit 0.
  #
  # SIGHUP is deliberately NOT trapped: the Rust CLI owns file watching and
  # production logs go to stdout, so neither Puma's log-reopen nor gunicorn's
  # config-reload use for SIGHUP is a Tina4 need.
  #
  # The shared contract is tina4-documentation
  # plan/v3/fixtures/shutdown_contract.json; spec/shutdown_contract_spec.rb is
  # the Ruby runner.
  module Shutdown
    ENV_NAME = "TINA4_SHUTDOWN_TIMEOUT"
    # Matches Kubernetes' default terminationGracePeriodSeconds, and is the same
    # default in Python, PHP and Node.
    DEFAULT_TIMEOUT = 30.0 # seconds
    MAX_RESERVE_SECONDS = 5.0
    STATES = %w[STARTING RUNNING QUIESCING DRAINING CLEANUP STOPPED].freeze

    # Plain decimal seconds, nothing else: the same grammar in all four
    # frameworks. Float() accepts a superset (1e3, 1_000, 0x10, a leading +),
    # so it never decides.
    DECIMAL = /\A[0-9]+(?:\.[0-9]+)?\z/n
    # Bytes trimmed from TINA4_SHUTDOWN_TIMEOUT: ASCII space, tab, CR and LF only.
    ASCII_SPACE_BYTES = [32, 9, 13, 10].freeze

    # A cleanup step is never given less than this, even when the budget is
    # already spent: a forced drain still owes the hooks a chance to run.
    MIN_STEP_SECONDS = 0.05

    Budget = Struct.new(:timeout_seconds, :reserve_seconds, :drain_seconds)

    # One registration (a hook or a closeable). Compared by identity.
    Entry = Struct.new(:name, :callable, :logging)

    # One registration's handle. #remove takes back exactly that registration:
    # the same callback registered twice is two registrations, and removing
    # one leaves the other. A second #remove is harmless.
    class Handle
      def initialize(list, entry, lock)
        @list = list
        @entry = entry
        @lock = lock
      end

      def remove
        @lock.synchronize do
          index = @list.index { |entry| entry.equal?(@entry) }
          @list.delete_at(index) if index
        end
        nil
      end
    end

    # The single lifecycle owner of one process (ADR-0047).
    class Coordinator
      attr_reader :state, :history, :reason, :outcome, :started_at
      attr_writer :budget

      # log: anything answering info/warning/error (default Tina4::Log).
      def initialize(budget = nil, log: nil)
        @budget = budget
        @log = log
        @state = "STARTING"
        @history = ["STARTING"]
        @reason = nil
        @started_at = nil
        @outcome = "drained"
        @hooks = []
        @closeables = []
        @lock = Mutex.new
      end

      def budget
        @budget ||= Shutdown.resolve_budget
      end

      def mark_running
        @lock.synchronize { enter("RUNNING") if @state == "STARTING" }
      end

      # True from QUIESCING onward.
      def shutting_down?
        !%w[STARTING RUNNING].include?(@state)
      end

      # Monotonic time the drain must end by.
      def drain_deadline
        (@started_at || Shutdown.now) + budget.drain_seconds
      end

      # Monotonic time the whole shutdown must end by.
      def deadline
        (@started_at || Shutdown.now) + budget.timeout_seconds
      end

      # Register an application hook; hooks run newest first, before any
      # framework resource closes. Raises once shutdown has begun.
      def on_shutdown(callable = nil, &block)
        callback = callable || block
        raise ArgumentError, "on_shutdown needs a block or a callable" unless callback.respond_to?(:call)

        @lock.synchronize do
          raise "on_shutdown cannot register a hook once shutdown has begun" if shutting_down?

          entry = Entry.new(Shutdown.callable_name(callback), callback, false)
          @hooks << entry
          Handle.new(@hooks, entry, @lock)
        end
      end

      # Register a framework-owned resource; logging: true pins it last.
      def register_closeable(name, close = nil, logging: false, &block)
        callback = close || block
        raise ArgumentError, "register_closeable needs a block or a callable" unless callback.respond_to?(:call)

        @lock.synchronize do
          entry = Entry.new(name.to_s, callback, logging ? true : false)
          @closeables << entry
          Handle.new(@closeables, entry, @lock)
        end
      end

      # Enter QUIESCING. True only for the request that started shutdown.
      #
      # elapsed: budget already spent before Tina4 heard about the shutdown. A
      # production server that owns the signal (Puma) drains first and only
      # then hands over, so its drain counts against the same budget.
      def begin(reason = "application", elapsed: 0)
        current = budget
        started = @lock.synchronize do
          next false if shutting_down?

          @reason = reason.to_s
          @started_at = Shutdown.now - elapsed.to_f
          enter("QUIESCING")
          true
        end
        return false unless started

        info("shutdown_started reason=#{@reason} pid=#{Process.pid} " \
             "timeout_seconds=#{Shutdown.format_seconds(current.timeout_seconds)} " \
             "drain_seconds=#{Shutdown.format_seconds(current.drain_seconds)} " \
             "reserve_seconds=#{Shutdown.format_seconds(current.reserve_seconds)}")
        true
      end

      def enter_draining
        @lock.synchronize { enter("DRAINING") if @state == "QUIESCING" }
      end

      # Record that the drain deadline passed with work still in flight.
      def drain_timed_out(remaining = "")
        @outcome = "forced"
        warning("shutdown_timeout elapsed_ms=#{elapsed_ms} #{remaining}".rstrip)
      end

      # CLEANUP -> STOPPED. Hooks LIFO, then non-logging closeables in reverse
      # registration order, then the shutdown_completed line, then logging.
      # Every step is bounded by what is left of the whole budget (at least
      # MIN_STEP_SECONDS); a step still running then is abandoned with a
      # shutdown_timeout line and the rest still run.
      def run_cleanup
        steps = @lock.synchronize do
          enter("CLEANUP") if %w[QUIESCING DRAINING].include?(@state)
          ordered_cleanup
        end
        closed = 0
        completed = false
        steps.each do |kind, entry|
          if kind == :logging && !completed
            complete(closed)
            completed = true
          end
          closed += 1 if run_step(kind, entry) && kind != :hook
        end
        complete(closed) unless completed
        @lock.synchronize { enter("STOPPED") unless @state == "STOPPED" }
        nil
      end

      # The whole lifecycle for a process with nothing to drain. Returns false
      # (and does nothing) when shutdown has already started.
      def shutdown(reason = "application")
        return false unless self.begin(reason)

        enter_draining
        run_cleanup
        true
      end

      private

      def enter(state)
        @state = state
        @history << state
      end

      def ordered_cleanup
        closeables = @closeables.reverse
        @hooks.reverse.map { |entry| [:hook, entry] } +
          closeables.reject(&:logging).map { |entry| [:resource, entry] } +
          closeables.select(&:logging).map { |entry| [:logging, entry] }
      end

      # One cleanup step on its own thread, so a hook that hangs cannot hold
      # the process past the budget. true when it finished without raising.
      def run_step(kind, entry)
        remaining = [deadline - Shutdown.now, MIN_STEP_SECONDS].max
        worker = Thread.new do
          Thread.current.report_on_exception = false
          entry.callable.call
        end
        begin
          finished = worker.join(remaining)
        rescue Exception => e # rubocop:disable Lint/RescueException - the STEP's own failure, whatever it is
          raise unless worker.status.nil? # not the step's exception: an async one aimed at this thread

          error("shutdown_resource_error #{kind}=#{entry.name} error=#{e.class}: #{e.message}")
          return false
        end
        return true if finished

        worker.kill
        warning("shutdown_timeout #{kind}=#{entry.name} did not finish inside the cleanup reserve")
        false
      end

      def complete(closed)
        info("shutdown_completed elapsed_ms=#{elapsed_ms} outcome=#{@outcome} resources_closed=#{closed}")
      end

      def elapsed_ms
        ((Shutdown.now - (@started_at || Shutdown.now)) * 1000).to_i
      end

      # Logging is never fatal: a broken sink must not stop the shutdown. A
      # failing sink degrades to one line on stderr so it is never silent.
      def info(message) = emit(:info, message)
      def warning(message) = emit(:warning, message)
      def error(message) = emit(:error, message)

      def emit(level, message)
        (@log || Tina4::Log).public_send(level, message)
      rescue StandardError => e
        begin
          warn("tina4: #{message} (log sink failed: #{e.class})")
        rescue StandardError
          nil
        end
      end
    end

    class << self
      # Split TINA4_SHUTDOWN_TIMEOUT into the drain and the cleanup reserve.
      #
      # raw defaults to the environment; nil or blank selects 30 seconds.
      # Raises ShutdownConfigError naming the variable for anything that is not
      # a plain positive decimal number of seconds.
      def resolve_budget(raw = ENV[ENV_NAME])
        text = trim_ascii_space(raw)
        if text.empty?
          timeout = DEFAULT_TIMEOUT
        else
          unless text.match?(DECIMAL) && Float(text).positive?
            raise ShutdownConfigError,
                  "#{ENV_NAME}=#{raw.to_s.inspect} is not valid: set it to a positive number of " \
                  "seconds (for example 30 or 7.5), or leave it unset for #{format_seconds(DEFAULT_TIMEOUT)}."
          end
          timeout = Float(text)
        end
        reserve = [MAX_RESERVE_SECONDS, timeout / 4].min
        Budget.new(timeout, reserve, timeout - reserve)
      end

      # Trim ASCII space, tab, CR and LF from both ends. A byte loop, not an
      # anchored regex: CodeQL flags that as polynomial backtracking.
      def trim_ascii_space(raw)
        bytes = raw.to_s.b
        start = 0
        stop = bytes.bytesize
        start += 1 while start < stop && ASCII_SPACE_BYTES.include?(bytes.getbyte(start))
        stop -= 1 while stop > start && ASCII_SPACE_BYTES.include?(bytes.getbyte(stop - 1))
        bytes.byteslice(start, stop - start)
      end

      # The drain for a server whose graceful-timeout knob takes whole seconds.
      # Rounded UP: rounding down hands the server less grace than the
      # operator asked for, and a sub-second drain rounded down is no grace.
      def drain_whole_seconds(budget)
        [1, budget.drain_seconds.ceil].max
      end

      def format_seconds(value)
        value == value.floor ? value.to_i.to_s : value.to_s
      end

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def callable_name(callback)
        return callback.name.to_s if callback.is_a?(Method) || callback.is_a?(UnboundMethod)

        file, line = callback.respond_to?(:source_location) ? callback.source_location : nil
        file ? "hook@#{File.basename(file)}:#{line}" : callback.class.name.to_s
      end

      # The process's own coordinator: what the server drives and
      # Tina4.on_shutdown feeds.
      def coordinator
        @coordinator
      end

      def budget
        coordinator.budget
      end

      # The resolved total, in seconds.
      def timeout
        budget.timeout_seconds
      end

      # Run the block (or callable) when this process shuts down gracefully.
      # Hooks run once, newest first, before Tina4 closes its own resources (the
      # database is still open). Returns a handle whose #remove takes the
      # registration back. Raises once shutdown has begun.
      def on_shutdown(callable = nil, &block)
        coordinator.on_shutdown(callable, &block)
      end

      def shutting_down?
        coordinator.shutting_down?
      end

      attr_reader :in_flight_count

      # Read the budget once at boot, before anything listens. A value that
      # cannot be one stops the boot naming TINA4_SHUTDOWN_TIMEOUT (exit 1).
      def boot_budget!
        coordinator.budget = resolve_budget
      rescue ShutdownConfigError => e
        $stderr.puts("\n  #{e.message}\n")
        $stderr.flush
        exit(1)
      end

      # Wire the process coordinator to a server. trap_signals: false when
      # another server owns INT/TERM (Puma does): a Tina4 trap there would be
      # installed but never usefully serviced - there is no listener to close
      # and nothing calls track_request.
      def setup(server: nil, trap_signals: true)
        @server = server
        @shutdown_complete = false
        coordinator.budget # resolve now: a bad value fails here, not mid-shutdown
        register_framework_closeables
        coordinator.mark_running
        install_signal_handlers if trap_signals
      end

      def track_request
        @mutex.synchronize { @in_flight_count += 1 }
        begin
          yield
        ensure
          @mutex.synchronize do
            @in_flight_count -= 1
            @in_flight_cv.broadcast if @in_flight_count <= 0
          end
        end
      end

      # The built-in server's whole shutdown. Runs once; a second request
      # (a second signal) returns false and changes nothing.
      #
      # Every step degrades independently (guard_teardown): this runs on the
      # signal handler's thread, and an exception escaping it - a failing log
      # sink under TINA4_LOG_STRICT, a half-closed WebSocket, a dead driver -
      # would leave the listener open and HANG a process that MUST exit 0.
      def initiate_shutdown(reason = "application")
        return false unless coordinator.begin(reason)

        # QUIESCING: stop accepting first.
        guard_teardown { stop_accepting }

        # DRAINING, bounded by the drain deadline.
        coordinator.enter_draining
        guard_teardown { close_websockets }
        guard_teardown { stop_background_tasks(drain_remaining) }
        guard_teardown { stop_tcp_services(drain_remaining) }
        drained = true
        guard_teardown { drained = wait_for_in_flight }
        unless drained
          guard_teardown do
            coordinator.drain_timed_out(
              "#{ENV_NAME}=#{format_seconds(budget.timeout_seconds)}s " \
              "drain_seconds=#{format_seconds(budget.drain_seconds)} in_flight=#{@in_flight_count} " \
              "- forcing the remaining connections closed"
            )
          end
          guard_teardown { @server.shutdown(abort: true) if @server.is_a?(Tina4::HttpServer) }
        end

        # CLEANUP inside the reserve, then STOPPED.
        guard_teardown { coordinator.run_cleanup }
        @shutdown_complete = true
        return true if drained

        # A handler still running past the deadline would otherwise keep the
        # process alive for as long as it runs. The hooks have already run.
        # exit! skips at_exit and does not flush stdio, so flush first.
        $stdout.flush
        $stderr.flush
        exit!(0)
      end

      # The production path: Puma owns the signal and has already drained HTTP
      # inside the drain (force_shutdown_after), so the coordinator starts with
      # the drain spent and the hooks and resources get the reserve. Puma
      # cannot know about WebSocket peers it handed over by hijack, Tina4
      # background threads or ORM-bound databases; this does.
      def complete_after_external_drain(reason)
        return false unless coordinator.begin(reason, elapsed: budget.drain_seconds)

        coordinator.enter_draining
        guard_teardown { close_websockets }
        guard_teardown { stop_background_tasks(total_remaining) }
        guard_teardown { stop_tcp_services(total_remaining) }
        guard_teardown { coordinator.run_cleanup }
        @shutdown_complete = true
        true
      end

      # Block until initiate_shutdown has finished every step.
      #
      # stop_accepting unblocks the built-in server's accept loop immediately,
      # so its #start returns while the signal handler's thread is still
      # draining and cleaning up. The server's main thread calls this so the
      # process does not exit out from under that teardown.
      def wait_for_completion(timeout = nil)
        return unless shutting_down?

        deadline = now + (timeout || budget.timeout_seconds + 5)
        sleep 0.02 until @shutdown_complete || now >= deadline
      end

      private

      def drain_remaining
        [coordinator.drain_deadline - now, 0.0].max
      end

      def total_remaining
        [coordinator.deadline - now, MIN_STEP_SECONDS].max
      end

      # The framework's own resources, closed after the hooks in reverse
      # registration order: databases, then logging (pinned last so every step
      # before it can still log).
      def register_framework_closeables
        return if @closeables_registered

        @closeables_registered = true
        coordinator.register_closeable("logging", logging: true) { close_logging }
        coordinator.register_closeable("databases") { close_database }
      end

      # Graceful shutdown owns the final call to reset() (Decision 24 /
      # LOG-I02): flush and close owned sinks AFTER the shutdown records,
      # exactly once.
      def close_logging
        Tina4::Log.info("Shutdown complete")
        Tina4::Log.reset
      end

      # Run one teardown step so that NO exception escapes the signal handler's
      # thread. A failure degrades to a best-effort Tina4::Log.error; if the
      # logger itself is what failed, fall back to $stderr so the degrade is
      # never silent - then carry on.
      def guard_teardown
        yield
      rescue StandardError => e
        begin
          Tina4::Log.error("Error during graceful shutdown: #{e.class}: #{e.message}")
        rescue StandardError
          warn("tina4: graceful shutdown step failed: #{e.class}: #{e.message}")
        end
      end

      # Close the listening socket BEFORE draining. Tina4::HttpServer#shutdown
      # closes every listener and every keep-alive connection that is waiting
      # for its next request; it does not touch a request being served.
      def stop_accepting
        return unless @server.respond_to?(:shutdown)

        @server.shutdown
        # Raw TCP listeners stop accepting at the same moment as HTTP.
        Tina4::Tcp.stop_accepting_all if defined?(Tina4::Tcp)
        Tina4::Log.info("Stopped accepting new connections")
      end

      # Drain live raw TCP service connections (feature 142), firing their
      # on_close handlers, inside the given bound.
      def stop_tcp_services(limit)
        return unless defined?(Tina4::Tcp)

        Tina4::Tcp.drain_all(timeout: limit.to_f)
      end

      # RFC 6455 close code 1001 "going away" is what a server sends when it is
      # shutting down, so clients reconnect elsewhere. Both live managers: the
      # process-wide route engine and the dev-reload channel's own manager.
      def close_websockets
        closed = 0
        live_websocket_managers.each do |manager|
          manager.connections.values.each do |connection|
            connection.close(code: 1001, reason: "going away")
            closed += 1
          rescue StandardError => e
            Tina4::Log.warning("Error closing WebSocket #{connection.id}: #{e.message}")
          end
        end
        Tina4::Log.info("Closed #{closed} WebSocket connection(s) with 1001 going away") if closed.positive?
      end

      def live_websocket_managers
        managers = []
        return managers unless defined?(Tina4::WebSocket)

        managers << Tina4::WebSocket.current if Tina4::WebSocket.current
        managers << Tina4::DevReload.manager if defined?(Tina4::DevReload)
        managers
      end

      # true when everything drained, false when the drain deadline passed.
      def wait_for_in_flight
        deadline = coordinator.drain_deadline
        @mutex.synchronize do
          while @in_flight_count.positive?
            remaining = deadline - now
            return false if remaining <= 0

            @in_flight_cv.wait(@mutex, remaining)
          end
        end
        true
      end

      def stop_background_tasks(limit)
        return unless defined?(Tina4::Background)

        Tina4::Background.stop_all(timeout: [limit.to_f, 2.0].min)
        Tina4::Log.info("Background tasks stopped")
      end

      # Close the DEFAULT connection and every NAMED one.
      def close_database
        connections = [Tina4.database, *Tina4.databases.values].compact.uniq(&:object_id)
        return if connections.empty?

        connections.each do |connection|
          connection.close
        rescue StandardError => e
          Tina4::Log.error("Error closing database: #{e.message}")
        end
        Tina4::Log.info("Database connections closed (#{connections.size})")
      end

      def install_signal_handlers
        %w[INT TERM].each do |signal|
          Signal.trap(signal) do
            # A trap context must stay async-signal-safe (no mutexes, no IO), so
            # the real work happens on a thread.
            Thread.new { initiate_shutdown("SIG#{signal}") }
          end
        end
      end
    end

    @coordinator = Coordinator.new
    @mutex = Mutex.new
    @in_flight_count = 0
    @in_flight_cv = ConditionVariable.new
    @shutdown_complete = false
    @closeables_registered = false
  end
end
