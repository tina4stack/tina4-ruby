# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# Graceful shutdown contract (Feature 39, ADR-0047 as accepted 2026-12-08).
#
# The Ruby runner for tina4-documentation/plan/v3/fixtures/
# shutdown_contract.json (a byte-identical copy lives in spec/fixtures/).
#
# Nothing is mocked, stubbed or patched:
#
# * budget and coordinator cases drive the real resolver and a real
#   Tina4::Shutdown::Coordinator; hooks and closeables are real blocks that
#   record their own calls, and the log lines land in a real sink object the
#   coordinator writes to;
# * process cases boot the real framework in a child process (the built-in
#   server, and Puma through `tina4ruby serve --production`), hold a real
#   request open over a real TCP socket and send a real SIGTERM to the exact
#   server pid. The process group is killed only in cleanup. Windows cannot
#   deliver TERM to one process, so those cases carry the ADR-0069
#   [needs:posix-signals] tag there; Linux CI runs them.
#
# Cases that do not apply to Ruby (no fixture "ruby" in applies_to), carried
# here by name and id so the audit can see why:
#
# * SD-H08 an_async_hook_is_awaited_before_resources_close - Ruby hooks are
#   plain blocks run to completion (each on its own bounded thread); there is
#   no event loop to await on, so there is no async hook to wait for.
# * SD-W01 cluster_sigterm_to_primary_lets_in_flight_request_finish,
#   SD-W02 cluster_sigterm_to_primary_exits_0,
#   SD-W03 cluster_does_not_respawn_workers_during_shutdown,
#   SD-W04 cluster_leaves_no_worker_running,
#   SD-W05 cluster_kills_only_stragglers_at_the_deadline - Tina4 Ruby forks no
#   worker processes: the built-in server is one process with threads, and the
#   Puma adapter runs `workers 0`. There is no worker supervisor to test.

require "spec_helper"
require "json"
require "socket"
require "fileutils"
require "rbconfig"
require "open3"
require_relative "support/shutdown_probe"

module ShutdownContract
  FIXTURE = JSON.parse(File.read(File.expand_path("fixtures/shutdown_contract.json", __dir__)))
  CASES = FIXTURE["invariants"].flat_map { |invariant| invariant["cases"] }.to_h { |c| [c["id"], c] }
  TOL = FIXTURE["constants"]["budget_float_tolerance"]

  # A real log target: keeps every line the coordinator writes.
  class LineSink
    attr_reader :lines

    def initialize
      @lines = []
    end

    def info(message) = @lines << [:info, message]
    def warning(message) = @lines << [:warning, message]
    def error(message) = @lines << [:error, message]

    def text
      @lines.map(&:last).join("\n")
    end
  end

  # A log target whose every write fails, the way a strict sink on a full or
  # vanished disk does.
  class BrokenSink
    def info(_message) = raise(IOError, "sink is gone")
    def warning(_message) = raise(IOError, "sink is gone")
    def error(_message) = raise(IOError, "sink is gone")
  end

  module_function

  def applies_to_ruby?(test_case)
    test_case.fetch("applies_to", ["ruby"]).include?("ruby")
  end

  def coordinator
    sink = LineSink.new
    [Tina4::Shutdown::Coordinator.new(Tina4::Shutdown.resolve_budget("4"), log: sink), sink]
  end

  def now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  # ── child servers ────────────────────────────────────────────────────────

  # The hooks every child registers. Each records whether the bound database
  # still has an open connection BEFORE it queries: a closed connection would
  # make the query raise, but only the count of open connections shows that
  # Tina4 has not closed it yet.
  def hook_source(db_expression)
    <<~RUBY
      PROBE_MARKER = File.join(PROBE_DIR, "hooks.txt")
      probe_hook = lambda do |name|
        lambda do
          db = #{db_expression}
          state = db.active_count.positive? ? "open" : "closed"
          row = db.fetch_one("SELECT id FROM probe")
          File.open(PROBE_MARKER, "a") { |file| file.puts("\#{name}:\#{state}:\#{row[:id]}") }
        end
      end
      Tina4.on_shutdown(probe_hook.call("first"))
      Tina4.on_shutdown(probe_hook.call("second"))
    RUBY
  end

  def routes_source
    <<~RUBY
      Tina4.get "/ping" do |request, response|
        response.json({ pong: true })
      end

      # WALL-CLOCK bounded, deliberately NOT one sleep: a signal makes a
      # blocking sleep return early (EINTR), which would make an interrupted
      # request look like a drained one.
      [["/slow", 3.0, "SLOW-DONE"], ["/very-slow", 10.0, "VERY-SLOW-DONE"]].each do |(path, seconds, body)|
        Tina4.get path do |request, response|
          File.write(File.join(PROBE_DIR, "slow_started"), Process.pid.to_s)
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
          sleep(0.02) while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
          response.json({ done: body })
        end
      end
    RUBY
  end

  def database_source
    <<~RUBY
      probe_db = Tina4::Database.new("sqlite:///probe.db")
      Tina4.bind_database(probe_db)
      probe_db.execute("CREATE TABLE IF NOT EXISTS probe (id INTEGER)")
      probe_db.execute("INSERT INTO probe (id) VALUES (7)")
    RUBY
  end

  # The built-in server: the framework's own Tina4::WebServer.
  def write_builtin_app(dir)
    File.write(File.join(dir, "app.rb"), <<~RUBY)
      # Clear an inherited SIG_IGN (a launcher run under nohup ignores HUP/INT/
      # QUIT, and exec preserves it) before the framework installs its traps.
      %w[HUP INT QUIT].each do |sig|
        begin
          Signal.trap(sig, "DEFAULT")
        rescue ArgumentError
          nil
        end
      end
      #{ShutdownProbe.load_guard}
      PROBE_DIR = #{dir.inspect}
      Tina4.initialize!(PROBE_DIR)
      #{database_source}
      #{hook_source('Tina4.database')}
      #{routes_source}
      application = Tina4::RackApp.new(root_dir: PROBE_DIR)
      Tina4::WebServer.new(application, host: "127.0.0.1", port: Integer(ENV.fetch("PROBE_PORT"))).start
    RUBY
  end

  # Puma: a real project, discovered from src/routes, served by
  # `tina4ruby serve --production` exactly as an app that bundles Puma is.
  def write_puma_project(dir)
    routes = File.join(dir, "src", "routes")
    FileUtils.mkdir_p(routes)
    File.write(File.join(routes, "probe.rb"), <<~RUBY)
      PROBE_DIR = #{dir.inspect}
      loaded_from = Tina4::Shutdown.method(:on_shutdown).source_location.first
      unless loaded_from.to_s.start_with?(#{ShutdownProbe.worktree_lib.inspect})
        abort("loaded the WRONG tina4: \#{loaded_from}")
      end
      #{database_source}
      #{hook_source('Tina4.database')}
      #{routes_source}
    RUBY
  end

  def child_env(dir, port, env)
    ShutdownProbe.base_env(
      "TINA4_OVERRIDE_CLIENT" => "true",
      "TINA4_LOG_DIR" => File.join(dir, "logs"),
      "PROBE_PORT" => port.to_s
    ).merge(env)
  end

  def spawn_child(production:, env:)
    dir = SpecTmpdir.create("tina4-shutdown-contract")
    port = ShutdownProbe.free_port
    log_path = File.join(dir, "server.log")
    command = if production
                write_puma_project(dir)
                [RbConfig.ruby, File.expand_path("../exe/tina4ruby", __dir__), "serve", "--production",
                 "--host", "127.0.0.1", "--port", port.to_s, "--no-browser"]
              else
                write_builtin_app(dir)
                [RbConfig.ruby, File.join(dir, "app.rb")]
              end
    pid = spawn(child_env(dir, port, env), *command,
                chdir: dir, out: log_path, err: log_path, **ProcessGroup.spawn_options)
    ShutdownProbe::Server.new(pid, port, dir, log_path)
  end

  def boot(env: {}, production: false)
    spawn_child(production: production, env: env).wait_until_serving!
  end

  def marker_lines(server)
    (server.read_file("hooks.txt") || "").lines.map(&:chomp)
  end

  def port_open?(port)
    Socket.tcp("127.0.0.1", port, connect_timeout: 0.2).close
    true
  rescue StandardError
    false
  end

  # Boot a real server with a bad budget: it must stop before it listens.
  def boot_refused(value, production: false)
    server = spawn_child(production: production, env: { "TINA4_SHUTDOWN_TIMEOUT" => value })
    accepted = false
    begin
      deadline = now + 40
      until server.exited? || now >= deadline
        accepted ||= port_open?(server.port)
        sleep 0.05
      end
      [server.wait_for_exit(0), accepted, server.log]
    ensure
      server.destroy!
    end
  end
end

RSpec.describe "Graceful shutdown contract (shutdown_contract.json)" do
  cases = ShutdownContract::CASES

  def budget_case(id)
    test_case = ShutdownContract::CASES.fetch(id)
    budget = Tina4::Shutdown.resolve_budget(test_case["given"]["raw"])
    expected = test_case["then"]
    if expected.key?("drain_whole_seconds")
      expect(Tina4::Shutdown.drain_whole_seconds(budget)).to eq(expected["drain_whole_seconds"])
      return
    end
    expect(budget.timeout_seconds).to be_within(ShutdownContract::TOL).of(expected["timeout_seconds"])
    expect(budget.reserve_seconds).to be_within(ShutdownContract::TOL).of(expected["reserve_seconds"])
    expect(budget.drain_seconds).to be_within(ShutdownContract::TOL).of(expected["drain_seconds"])
  end

  def rejects(id)
    test_case = ShutdownContract::CASES.fetch(id)
    expect { Tina4::Shutdown.resolve_budget(test_case["given"]["raw"]) }
      .to raise_error(Tina4::ShutdownConfigError, /#{test_case['then']['message_contains']}/)
  end

  it "carries every fixture case that applies to Ruby" do
    source = File.read(__FILE__)
    applicable = cases.values.select { |c| ShutdownContract.applies_to_ruby?(c) }
    missing_text = applicable.reject { |c| source.include?(c["id"]) && source.include?(c["name"]) }
    expect(missing_text.map { |c| c["id"] }).to eq([])

    # Text is not enough: every applicable case must be a real example here.
    descriptions = self.class.parent_groups.last.descendants.flat_map(&:examples).map(&:description)
    no_example = applicable.reject { |c| descriptions.any? { |d| d.start_with?(c["name"]) && d.include?(c["id"]) } }
    expect(no_example.map { |c| c["id"] }).to eq([])

    # The cases that do not apply are carried (by name and id) in the header.
    cases.values.reject { |c| ShutdownContract.applies_to_ruby?(c) }.each do |c|
      expect(source).to include("#{c['id']} #{c['name']}")
    end
    expect([ShutdownContract::FIXTURE["version"], cases.size]).to eq([1, 42])
  end

  # ── budget-split ──────────────────────────────────────────────────────────

  it("budget_unset_selects_30_seconds [SD-T01]") { budget_case("SD-T01") }
  it("budget_blank_selects_30_seconds [SD-T02]") { budget_case("SD-T02") }
  it("budget_reserve_is_a_quarter_below_20_seconds [SD-T03]") { budget_case("SD-T03") }
  it("budget_reserve_caps_at_5_seconds [SD-T04]") { budget_case("SD-T04") }
  it("budget_reserve_meets_the_cap_at_20_seconds [SD-T05]") { budget_case("SD-T05") }
  it("budget_accepts_fractional_seconds [SD-T06]") { budget_case("SD-T06") }
  it("budget_trims_surrounding_whitespace [SD-T07]") { budget_case("SD-T07") }
  it("drain_whole_seconds_rounds_up [SD-T08]") { budget_case("SD-T08") }
  it("drain_whole_seconds_never_rounds_to_zero [SD-T09]") { budget_case("SD-T09") }
  it("drain_whole_seconds_of_the_default_is_25 [SD-T10]") { budget_case("SD-T10") }

  it "reads TINA4_SHUTDOWN_TIMEOUT from the environment when given nothing" do
    # A real child interpreter, so the parent environment is never touched.
    out, status = Open3.capture2e(
      { "TINA4_SHUTDOWN_TIMEOUT" => "8", "BUNDLE_GEMFILE" => nil, "RUBYOPT" => nil },
      RbConfig.ruby, "-I", ShutdownProbe.worktree_lib, "-e",
      'require "tina4"; b = Tina4::Shutdown.resolve_budget; puts [b.timeout_seconds, b.reserve_seconds, b.drain_seconds].inspect'
    )
    expect(status.success?).to be(true), out
    expect(out).to include("[8.0, 2.0, 6.0]")
  end

  it "Float() does not decide: underscores, hex and Unicode digits are refused too" do
    ["1_000", "0x10", "\u0663", "1.", ".5", "5 5"].each do |raw|
      expect { Tina4::Shutdown.resolve_budget(raw) }
        .to raise_error(Tina4::ShutdownConfigError, /TINA4_SHUTDOWN_TIMEOUT/), "accepted #{raw.inspect}"
    end
  end

  # ── invalid-timeout-fails ─────────────────────────────────────────────────

  it("budget_rejects_zero [SD-V01]") { rejects("SD-V01") }
  it("budget_rejects_zero_point_zero [SD-V02]") { rejects("SD-V02") }
  it("budget_rejects_a_negative_number [SD-V03]") { rejects("SD-V03") }
  it("budget_rejects_words [SD-V04]") { rejects("SD-V04") }
  it("budget_rejects_a_unit_suffix [SD-V05]") { rejects("SD-V05") }
  it("budget_rejects_exponent_notation [SD-V06]") { rejects("SD-V06") }
  it("budget_rejects_infinity [SD-V07]") { rejects("SD-V07") }
  it("budget_rejects_nan [SD-V08]") { rejects("SD-V08") }
  it("budget_rejects_a_leading_plus [SD-V09]") { rejects("SD-V09") }

  describe "boot refusal (a real server that must never listen)", :slow do
    def assert_boot_refused(id, production: false)
      test_case = ShutdownContract::CASES.fetch(id)
      status, accepted, output = ShutdownContract.boot_refused(
        test_case["given"]["env"]["TINA4_SHUTDOWN_TIMEOUT"], production: production
      )
      expect(status).not_to be_nil, "the server was still running 40s later\n#{output}"
      expect(status.success?).to be(false), output
      expect(accepted).to be(false), "the port accepted a connection before the boot was refused\n#{output}"
      expect(output).to include(test_case["then"]["output_contains"])
    end

    it("boot_stops_on_a_zero_timeout [SD-V10]") { assert_boot_refused("SD-V10") }
    it("boot_stops_on_a_negative_timeout [SD-V11]") { assert_boot_refused("SD-V11") }
    it("boot_stops_on_a_malformed_timeout [SD-V12]") { assert_boot_refused("SD-V12") }

    it "boot_stops_on_a_malformed_timeout under Puma too (SD-V12 on the production path)" do
      assert_boot_refused("SD-V12", production: true)
    end
  end

  # ── one-state-machine + lifo-hooks (a real coordinator, real callbacks) ──

  it "coordinator_starts_in_starting [SD-S01]" do
    c, = ShutdownContract.coordinator
    expect([c.state, c.shutting_down?]).to eq(["STARTING", false])
  end

  it "coordinator_walks_the_six_states_in_order [SD-S02]" do
    c, = ShutdownContract.coordinator
    c.mark_running
    expect(c.shutdown("test")).to be(true)
    expect(c.history).to eq(cases["SD-S02"]["then"]["history"])
  end

  it "shutting_down_is_true_from_quiescing [SD-S03]" do
    c, = ShutdownContract.coordinator
    c.mark_running
    seen = []
    before = c.shutting_down?
    c.on_shutdown { seen << c.shutting_down? }
    c.shutdown("test")
    expect([before, seen, c.shutting_down?]).to eq([false, [true], true])
  end

  it "a_second_shutdown_request_is_a_no_op [SD-S04]" do
    c, sink = ShutdownContract.coordinator
    c.mark_running
    calls = []
    c.on_shutdown { calls << "a" }
    expect(c.shutdown("first")).to be(true)
    history = c.history.dup
    expect(c.shutdown("second")).to be(false)
    expect(calls).to eq(["a"])
    expect(c.history).to eq(history)
    expect(c.history.last).to eq("STOPPED")
    expect(sink.text.scan("shutdown_started").size).to eq(1)
  end

  it "hooks_run_in_reverse_registration_order [SD-H01]" do
    c, = ShutdownContract.coordinator
    calls = []
    %w[a b c].each { |name| c.on_shutdown { calls << name } }
    c.shutdown
    expect(calls).to eq(cases["SD-H01"]["then"]["calls"])
  end

  it "a_removed_hook_does_not_run [SD-H02]" do
    c, = ShutdownContract.coordinator
    calls = []
    ha = c.on_shutdown { calls << "a" }
    c.on_shutdown { calls << "b" }
    ha.remove
    expect { ha.remove }.not_to raise_error # a second remove is harmless
    c.shutdown
    expect(calls).to eq(["b"])
  end

  it "the_same_callback_registered_twice_runs_twice [SD-H03]" do
    c, = ShutdownContract.coordinator
    calls = []
    a = -> { calls << "a" }
    first = c.on_shutdown(a)
    c.on_shutdown(a)
    c.shutdown
    expect(calls).to eq(["a", "a"])

    # Removal is by registration, not by callback: removing one leaves the other.
    c2, = ShutdownContract.coordinator
    calls.clear
    handle = c2.on_shutdown(a)
    c2.on_shutdown(a)
    handle.remove
    c2.shutdown
    expect(calls).to eq(["a"])
    expect(first).not_to be(handle)
  end

  it "a_failing_hook_does_not_stop_the_next [SD-H04]" do
    c, sink = ShutdownContract.coordinator
    calls = []
    c.on_shutdown { calls << "a" }
    c.on_shutdown do
      calls << "raises"
      raise "hook exploded"
    end
    c.shutdown
    expect(calls).to eq(["raises", "a"])
    expect(sink.text).to include("shutdown_resource_error hook=").and include("hook exploded")
  end

  it "registering_after_shutdown_began_fails [SD-H05]" do
    c, = ShutdownContract.coordinator
    calls = []
    errors = []
    c.on_shutdown do
      c.on_shutdown { calls << "b" }
    rescue RuntimeError => e
      errors << e.message
    end
    c.shutdown
    expect(calls).to eq([])
    expect(errors.size).to eq(1)
    expect(errors.first).to include("shutdown has begun")
  end

  it "hooks_run_before_framework_resources_close [SD-H06]" do
    c, = ShutdownContract.coordinator
    calls = []
    c.register_closeable("log", logging: true) { calls << "close:log" }
    c.register_closeable("db") { calls << "close:db" }
    c.register_closeable("queue") { calls << "close:queue" }
    c.on_shutdown { calls << "a" }
    c.on_shutdown { calls << "b" }
    c.shutdown
    expect(calls).to eq(cases["SD-H06"]["then"]["calls"])
  end

  it "a_failing_closeable_does_not_skip_the_rest [SD-H07]" do
    c, sink = ShutdownContract.coordinator
    calls = []
    c.register_closeable("db") { calls << "close:db" }
    c.register_closeable("broken") do
      calls << "close:broken"
      raise IOError, "close failed"
    end
    c.shutdown
    expect(calls).to eq(["close:broken", "close:db"])
    expect(sink.text).to include("shutdown_resource_error resource=broken")
  end

  it "logs shutdown_completed before the logging closeable, counting resources closed" do
    c, sink = ShutdownContract.coordinator
    c.register_closeable("log", logging: true) { sink.info("close:log") }
    c.register_closeable("db") { nil }
    c.shutdown("test")
    messages = sink.lines.map(&:last)
    completed = messages.index { |m| m.start_with?("shutdown_completed") }
    expect(completed).not_to be_nil
    expect(messages[completed]).to include("outcome=drained").and include("resources_closed=1")
    expect(messages.index("close:log")).to be > completed
    expect(messages.first).to start_with("shutdown_started reason=test pid=#{Process.pid} timeout_seconds=4 " \
                                         "drain_seconds=3 reserve_seconds=1")
  end

  it "abandons a hook still running past the budget and still runs the next" do
    sink = ShutdownContract::LineSink.new
    c = Tina4::Shutdown::Coordinator.new(Tina4::Shutdown.resolve_budget("0.4"), log: sink)
    calls = []
    c.on_shutdown { calls << "after" }
    c.on_shutdown do
      sleep 5
      calls << "never"
    end
    started = ShutdownContract.now
    c.shutdown("test")
    elapsed = ShutdownContract.now - started
    expect(calls).to eq(["after"])
    expect(elapsed).to be < 2.0
    expect(sink.text).to include("shutdown_timeout hook=")
    expect(c.history.last).to eq("STOPPED")
  end

  it "a failing log sink never raises out of shutdown" do
    c = Tina4::Shutdown::Coordinator.new(Tina4::Shutdown.resolve_budget("4"), log: ShutdownContract::BrokenSink.new)
    calls = []
    c.on_shutdown { raise "hook failed too" }
    c.on_shutdown { calls << "ran" }
    expect { expect(c.shutdown("test")).to be(true) }.to output(/log sink failed/).to_stderr
    expect(calls).to eq(["ran"])
    expect(c.history.last).to eq("STOPPED")
  end

  it "Tina4.on_shutdown returns a removable handle on the process coordinator" do
    handle = Tina4.on_shutdown { nil }
    expect(handle).to be_a(Tina4::Shutdown::Handle)
    expect { 2.times { handle.remove } }.not_to raise_error
    expect(Tina4.shutting_down?).to be(false)
    expect { Tina4.on_shutdown }.to raise_error(ArgumentError)
  end

  # ── Process cases: a real server, a real socket, a real signal ────────────

  describe "the built-in server under a real SIGTERM", :slow do
    before { skip(ProcessGroup::POSIX_SIGNALS) unless ProcessGroup.signals_deliverable? }

    it "sigterm_drains_the_in_flight_request_and_exits_0 [SD-P01]" do
      server = ShutdownContract.boot
      begin
        requested = ShutdownContract.now
        request = server.start_request("/slow")
        server.wait_until_handling!
        sleep([0.8 - (ShutdownContract.now - requested), 0].max)
        server.signal("TERM")
        response = request.value
        status = server.wait_for_exit(30)
        log = server.log
        expect(response[:status]).to eq(200), "#{response.inspect}\n#{log}"
        expect(response[:body]).to include("SLOW-DONE")
        expect(status&.exitstatus).to eq(0), log
        cases["SD-P01"]["then"]["logged"].each { |event| expect(log).to include(event) }
      ensure
        server.destroy!
      end
    end

    it "sigterm_runs_hooks_lifo_before_the_database_closes [SD-P02]" do
      server = ShutdownContract.boot
      begin
        server.signal("TERM")
        status = server.wait_for_exit(30)
        expect(status&.exitstatus).to eq(0), server.log
        # Both hooks ran, newest first, and each found the database still open.
        expect(ShutdownContract.marker_lines(server)).to eq(["second:open:7", "first:open:7"]), server.log
      ensure
        server.destroy!
      end
    end

    it "a_slow_drain_cannot_starve_the_hooks [SD-R01]" do
      test_case = cases["SD-R01"]
      server = ShutdownContract.boot(env: test_case["given"]["env"])
      begin
        requested = ShutdownContract.now
        request = server.start_request("/very-slow")
        server.wait_until_handling!
        sleep([0.5 - (ShutdownContract.now - requested), 0].max)
        signalled = ShutdownContract.now
        server.signal("TERM")
        status = server.wait_for_exit(30)
        elapsed = ShutdownContract.now - signalled
        request.value
        log = server.log
        window = test_case["then"]["exit_after_signal_seconds"]
        expect(status&.exitstatus).to eq(0), log
        expect(elapsed).to be_between(window["min"], window["max"]), "exited #{elapsed.round(2)}s after the signal\n#{log}"
        expect(ShutdownContract.marker_lines(server)).to eq(["second:open:7", "first:open:7"]), log
        test_case["then"]["logged"].each { |event| expect(log).to include(event) }
      ensure
        server.destroy!
      end
    end
  end

  # The production path: Puma owns the signal and the drain, Tina4 owns the
  # hooks and the resources, inside the reserve (as Python under uvicorn).
  describe "Puma under a real SIGTERM", :slow do
    before do
      require "puma"
      skip(ProcessGroup::POSIX_SIGNALS) unless ProcessGroup.signals_deliverable?
    end

    it "runs the hooks LIFO before the database closes under Puma (SD-P02 on the production path)" do
      server = ShutdownContract.boot(production: true)
      begin
        expect(server.log).to include("Production server: puma")
        server.signal("TERM")
        status = server.wait_for_exit(30)
        log = server.log
        expect(status&.exitstatus).to eq(0), log
        expect(ShutdownContract.marker_lines(server)).to eq(["second:open:7", "first:open:7"]), log
        expect(log).to include("shutdown_started reason=puma").and include("shutdown_completed")
      ensure
        server.destroy!
      end
    end

    it "gives Puma the drain, not the total, so the hooks keep the reserve (SD-R01 on the production path)" do
      test_case = cases["SD-R01"]
      server = ShutdownContract.boot(env: test_case["given"]["env"], production: true)
      begin
        expect(server.log).to include("TINA4_SHUTDOWN_TIMEOUT=8s drain_seconds=6 reserve_seconds=2")
        requested = ShutdownContract.now
        request = server.start_request("/very-slow")
        server.wait_until_handling!
        sleep([0.5 - (ShutdownContract.now - requested), 0].max)
        signalled = ShutdownContract.now
        server.signal("TERM")
        status = server.wait_for_exit(30)
        elapsed = ShutdownContract.now - signalled
        request.value
        log = server.log
        window = test_case["then"]["exit_after_signal_seconds"]
        expect(status&.exitstatus).to eq(0), log
        expect(elapsed).to be_between(window["min"], window["max"]), "exited #{elapsed.round(2)}s after the signal\n#{log}"
        expect(ShutdownContract.marker_lines(server)).to eq(["second:open:7", "first:open:7"]), log
      ensure
        server.destroy!
      end
    end
  end
end
