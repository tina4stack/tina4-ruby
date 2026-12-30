# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# Shared harness for the graceful-shutdown specs (feature 9).
#
# Both the built-in server (spec/graceful_shutdown_spec.rb) and the opt-in
# Puma path (spec/puma_shutdown_spec.rb) need the same thing: a REAL
# server in its own process group, a REAL signal, and the REAL exit status -
# with the child's stdout/stderr on a FILE, because an inherited fd wedges a
# piped rspec run forever, and with the whole process GROUP killed afterwards.

require "socket"
require "net/http"
require "timeout"
require "tmpdir"
require "fileutils"

module ShutdownProbe
  # Raised when a spawned child dies, or never serves, DURING boot - before it
  # ever answers on its socket. Distinct from a later assertion failure so a
  # caller can retry a transient boot hiccup (e.g. a macOS getaddrinfo flake on
  # a fresh port) without masking a genuine "never boots" or a real assertion.
  class BootError < StandardError; end

  module_function

  def worktree_lib
    File.expand_path("../../lib", __dir__)
  end

  def free_port
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    server.close
    port
  end

  # A free port whose dev AI port (port + 1000) is still a legal port. Windows
  # hands out ephemeral ports up to 65535, so a plain free_port there often
  # puts port + 1000 past the top of the range.
  def free_port_with_ai_port
    200.times do
      candidate = free_port
      return candidate if candidate + 1000 <= 65_535
    end
    raise "no free port with a legal port + 1000 after 200 tries"
  end

  # Base child environment. The throwaway project has no Gemfile, so a child
  # still honouring the parent's Bundler env fails to boot; nil deletes a key.
  def base_env(overrides = {})
    {
      "TINA4_DEBUG" => "false",
      # A valid HMAC secret so a production-mode (DEBUG=false) boot passes
      # Auth.require_boot_secret! (ADR-0079). Specs that need their own secret
      # override it; specs testing a missing/short secret set it themselves.
      "TINA4_SECRET" => "tina4-shutdown-probe-suite-secret-0123456789",
      "TINA4_NO_AI_PORT" => "true",
      "TINA4_LOG_LEVEL" => "INFO",
      "TINA4_DEBUG_LEVEL" => nil,
      "TINA4_NO_BROWSER" => "true",
      "TINA4_SHUTDOWN_TIMEOUT" => nil,
      "TINA4_DEFAULT_WEBSERVER" => nil,
      "BUNDLE_GEMFILE" => nil, "RUBYOPT" => nil, "BUNDLER_SETUP" => nil,
      "LANG" => "en_US.UTF-8", "LC_ALL" => "en_US.UTF-8"
    }.merge(overrides)
  end

  # Ruby that fails LOUD if the child resolved an INSTALLED tina4ruby gem
  # instead of this working tree. Several stale versions are on the box, they
  # boot and serve happily, and a path slip therefore turns a whole spec into a
  # green test of RELEASED code - which has already happened here once.
  def load_guard(lib = worktree_lib)
    <<~RUBY
      $LOAD_PATH.unshift(#{lib.inspect})
      require "tina4"
      loaded_from = $LOADED_FEATURES.find { |feature| feature.end_with?("/tina4.rb") }
      unless loaded_from.to_s.start_with?(#{lib.inspect})
        abort("loaded the WRONG tina4: \#{loaded_from} (expected #{lib})")
      end
    RUBY
  end

  # A real spawned server. Owns its process group and its temp project.
  class Server
    attr_reader :pid, :port, :dir, :log_path

    def initialize(pid, port, dir, log_path)
      @pid = pid
      @port = port
      @dir = dir
      @log_path = log_path
      @status = nil
    end

    # Read as binary and force UTF-8: the child's log lands with the default
    # external encoding (US-ASCII once the Bundler env is stripped), and
    # interpolating that into a UTF-8 failure message raises
    # Encoding::CompatibilityError instead of showing the diagnostic.
    def log
      return "(no log)" unless File.exist?(@log_path)

      File.read(@log_path, mode: "rb").force_encoding(Encoding::UTF_8).scrub
    end

    def signal(name)
      Process.kill(name, @pid)
    end

    # Non-blocking exit check. Reaps and caches the Process::Status so the exit
    # code is still readable after the child is gone.
    def exited?
      return true unless @status.nil?

      _pid, status = Process.waitpid2(@pid, Process::WNOHANG)
      @status = status
      !@status.nil?
    rescue Errno::ECHILD
      true
    end

    def wait_for_exit(timeout)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      until exited? || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        sleep 0.02
      end
      @status
    end

    # Wait until the child is serving `path` with 200.
    #
    # `require_log` (optional Regexp) is an IDENTITY guard: a 200 from the port
    # proves only that SOMETHING listens there, not that it is the child WE
    # spawned. Under ephemeral-port reuse a DIFFERENT server (another test's, or
    # a differently-configured one) can hold the port our child was told to bind;
    # accepting its 200 makes the probe read the wrong server. When `require_log`
    # is given, a 200 is trusted only once the child's OWN log matches it - e.g.
    # its `Server: http://host:<thisport>` banner, which prints only after the
    # child actually bound THIS port. Callers that do not need the guard omit it
    # and behaviour is unchanged. (Confirmed root cause of the serve-debug flake:
    # a reused port held by another, debug-off server answered /health 200 while
    # our debug-on child never owned it, so the /__dev probe hit the wrong server
    # and saw a settled 404.)
    def wait_until_serving!(path = "/ping", timeout: 40, require_log: nil)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        # Check exit BEFORE accepting a 200: if our child already died, a 200 can
        # only be a foreign server on a reused port, never ours.
        raise BootError, "server exited during boot\n--- server log ---\n#{log}" if exited?

        if (require_log.nil? || log.match?(require_log)) && get(path)&.first == 200
          return self
        end

        sleep 0.1
      end
      raise BootError, "server never served #{path} on port #{@port}\n--- server log ---\n#{log}"
    end

    def wait_for_file!(name, timeout: 15)
      path = File.join(@dir, name)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      until File.exist?(path) || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        sleep 0.02
      end
      return if File.exist?(path)

      raise "#{name} never appeared\n--- server log ---\n#{log}"
    end

    # Block until the slow handler has actually ENTERED its wall-clock loop.
    # Removes the sleep-and-hope timing that makes signal tests flaky.
    def wait_until_handling!(timeout: 15)
      wait_for_file!("slow_started", timeout: timeout)
    end

    def read_file(name)
      path = File.join(@dir, name)
      File.exist?(path) ? File.read(path) : nil
    end

    def get(path, timeout: 5)
      Net::HTTP.start("127.0.0.1", @port, open_timeout: timeout, read_timeout: timeout) do |http|
        response = http.get(path)
        [response.code.to_i, response.body]
      end
    rescue StandardError
      nil
    end

    # Ask a `/__dev`-style debug-gated path for its real answer, once the child
    # is already serving (/health 200).
    #
    # Readiness is NOT a race in Tina4 Ruby: /__dev is not a late-mounted route,
    # it is a per-request dispatch stage gated on ENV["TINA4_DEBUG"], and the env
    # is loaded before the socket ever accepts (tina4.rb initialize! -> env load,
    # then webserver #start binds). So a dispatching server (which /health 200
    # proves) answers /__dev correctly on the FIRST successful connection: a
    # non-404 when debug is on, a 404 when it is off. There is no transient
    # "not mounted yet" 404 to poll through.
    #
    # The ONLY thing worth tolerating is a transient CONNECTION failure (a reset
    # or timeout under CI load, which `get` returns as nil). The previous version
    # bounded that tolerance by a FIXED 5 s window, decoupled from the generous
    # /health wait, so a burst of starvation-induced nils could expire the window
    # and the example would raise. Bound it instead by the SAME generous
    # `deadline` the /health wait uses, so CI starvation can never expire it:
    #
    #   - debug ON  -> the first successful probe returns a non-404; returned the
    #                  instant it appears.
    #   - debug OFF -> the first successful probe returns `not_ready` (404);
    #                  confirmed by a short stable `settle_within` so a lone
    #                  transient is never mistaken for the answer, then returned.
    #   - connection failures (nil) are retried until `deadline`, never counted.
    #
    # Returns the settled status, or nil if the child never answered at all
    # within the deadline (a genuine "never served /__dev").
    def poll_status(path, deadline: 30, settle_within: 1.0, interval: 0.05, not_ready: 404)
      hard_stop = Process.clock_gettime(Process::CLOCK_MONOTONIC) + deadline
      not_ready_since = nil
      loop do
        status, = get(path, timeout: 3)
        if status && status != not_ready
          return status
        elsif status == not_ready
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          not_ready_since ||= now
          return not_ready if now - not_ready_since >= settle_within
        else
          not_ready_since = nil # connection failure: do not count toward settle
        end

        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= hard_stop

        sleep interval
      end
      # Deadline spent. A stable-but-unsettled 404 still answers "absent"; only a
      # child we never once reached returns nil.
      not_ready_since ? not_ready : nil
    end

    # Issue a request on its own thread; the thread's value is the outcome.
    def start_request(path, read_timeout: 30)
      Thread.new do
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        begin
          Net::HTTP.start("127.0.0.1", @port, open_timeout: 5, read_timeout: read_timeout) do |http|
            response = http.get(path)
            { status: response.code.to_i, body: response.body.to_s,
              seconds: Process.clock_gettime(Process::CLOCK_MONOTONIC) - started }
          end
        rescue StandardError => e
          { status: nil, error: "#{e.class}: #{e.message}",
            seconds: Process.clock_gettime(Process::CLOCK_MONOTONIC) - started }
        end
      end
    end

    # Connect until a connect is refused or budget seconds run out (the Python
    # master's _connect_refused). The listener closes on a thread the trap
    # starts, so WHEN refusals begin is up to the scheduler: one probe after a
    # fixed sleep guessed that moment and could lose on a loaded machine. A
    # connection accepted while the listener is still open is closed unused and
    # the port is tried again; a reset during the handshake (the close landing
    # mid-handshake) is tried again up to three times.
    def await_refusal(budget:, timeout: 3)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      resets = 0
      loop do
        waited = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) - started }
        begin
          Socket.tcp("127.0.0.1", @port, connect_timeout: timeout).close
        rescue Errno::ECONNREFUSED
          return { outcome: :refused, raw: "", seconds: waited.call }
        rescue Errno::ECONNRESET => e
          resets += 1
          next if resets <= 3
          return { outcome: :reset, raw: "#{e.class}: #{e.message}", seconds: waited.call }
        rescue StandardError => e
          return { outcome: :error, raw: "#{e.class}: #{e.message}", seconds: waited.call }
        end
        return { outcome: :still_accepting, raw: "", seconds: waited.call } if waited.call >= budget

        sleep 0.02
      end
    end

    def port_free?
      server = TCPServer.new("127.0.0.1", @port)
      server.close
      true
    rescue Errno::EADDRINUSE
      false
    end

    # Kill the whole process GROUP, reap, and remove the temp project.
    # Unconditional: never gated on the handle looking alive, so a child that
    # spawned its own children cannot outlive the example.
    def destroy!
      ProcessGroup.kill(@pid)
    rescue Errno::ESRCH, Errno::EPERM
      # already gone
    ensure
      wait_for_exit(5)
      begin
        Process.waitpid(@pid)
      rescue Errno::ECHILD, Errno::ESRCH
        # already reaped
      end
      FileUtils.remove_entry(@dir, true)
    end
  end
end
