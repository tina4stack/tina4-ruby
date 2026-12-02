# frozen_string_literal: true

# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# ADR-0112 (tina4-python#336): a file that fails to load at boot stops a
# production start instead of the app serving without it.
#
# Before: Tina4.run! rescued only StandardError, wrote no marker, and served
# without the file (a SyntaxError aborted the boot even in debug), while
# `tina4ruby serve` loaded the route folders a SECOND time with no rescue, so a
# broken file killed it in every mode. Now one rule: outside debug the boot
# exits 1 naming the file; debug logs, marks and serves the rest;
# TINA4_STRICT_DISCOVER overrides; a re-discovery never raises.
#
# NO MOCKS: a real project on disk, a real child process, real HTTP.

require "spec_helper"
require "net/http"
require_relative "support/shutdown_probe"

RSpec.describe "Boot discovery fails closed in production (ADR-0112)" do
  guard = <<~RUBY
    # An import-time boot guard: the app must not serve without REQUIRED_SECRET.
    raise "Refusing to boot: REQUIRED_SECRET is not set" unless ENV["REQUIRED_SECRET"]
  RUBY

  ping = <<~RUBY
    Tina4.get("/ping") { |_request, response| response.json({ ok: true }) }
  RUBY

  def project(files)
    dir = SpecTmpdir.create("tina4-discover-336")
    files.each do |rel, source|
      path = File.join(dir, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, source)
    end
    dir
  end

  def spawn_child(dir, argv, env)
    port = ShutdownProbe.free_port
    log_path = File.join(dir, "server.log")
    child_env = ShutdownProbe.base_env(
      { "TINA4_OVERRIDE_CLIENT" => "true", "TINA4_SUPPRESS" => "true",
        "TINA4_PORT" => port.to_s, "TINA4_HOST" => "127.0.0.1",
        "TINA4_DEFAULT_WEBSERVER" => "true",
        "REQUIRED_SECRET" => nil, "TINA4_STRICT_DISCOVER" => nil }.merge(env)
    )
    group = Gem.win_platform? ? { new_pgroup: true } : { pgroup: true }
    pid = spawn(child_env, RbConfig.ruby, *argv, chdir: dir, out: log_path, err: log_path, **group)
    @servers << ShutdownProbe::Server.new(pid, port, dir, log_path)
    @servers.last
  end

  def run_app(dir, env)
    File.write(File.join(dir, "app.rb"), <<~RUBY)
      #{ShutdownProbe.load_guard}
      Tina4.run!(#{dir.inspect}, no_browser: true)
    RUBY
    spawn_child(dir, ["app.rb"], env)
  end

  def run_cli_serve(dir, env)
    exe = File.expand_path("../exe/tina4ruby", __dir__)
    spawn_child(dir, ["-I", ShutdownProbe.worktree_lib, exe, "serve", "--no-browser"], env)
  end

  def port_open?(port)
    Socket.tcp("127.0.0.1", port, connect_timeout: 0.2) { true }
  rescue StandardError
    false
  end

  # Whether OUR app answers on the port (its /ping), not merely whether the
  # port accepts: on Windows a free 127.0.0.1 port can still be held by an
  # orphaned server listening on 0.0.0.0, and a bare connect would count it.
  def serves_our_app?(server)
    return false unless port_open?(server.port)
  
    code, body = server.get("/ping", timeout: 2)
    code == 200 && body.to_s.include?('"ok":true')
  end
  
  # [exit status or nil, served?]
  def run_to_exit(server, timeout: 40)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      return [server.wait_for_exit(0)&.exitstatus, false] if server.exited?
      return [nil, true] if serves_our_app?(server)

      sleep 0.1
    end
    [nil, false]
  end

  before { @servers = [] }
  # Kill each child and its process group (the POSIX helper signals -pid,
  # which Windows has no notion of), then reap it.
  after do
    @servers.each do |server|
      begin
        Process.kill("KILL", Gem.win_platform? ? server.pid : -server.pid)
      rescue Errno::ESRCH, Errno::EPERM, Errno::EINVAL
        nil
      end
      server.wait_for_exit(10)
    end
  end

  it "refuses to start in production when a route file raises, naming the file and the switch" do
    dir = project("src/routes/ping.rb" => ping, "src/routes/guard.rb" => guard)
    server = run_app(dir, "TINA4_DEBUG" => "false")

    status, served = run_to_exit(server)
    expect(served).to be(false), "the server opened its port with a broken file:\n#{server.log}"
    expect(status).to eq(1), server.log
    expect(server.log).to include("guard.rb")
    expect(server.log).to include("REQUIRED_SECRET is not set")
    expect(server.log).to include("TINA4_STRICT_DISCOVER")
  end

  it "refuses to start in production on a SyntaxError (a ScriptError, not a StandardError)" do
    dir = project("src/routes/ping.rb" => ping, "src/orm/broken.rb" => "class Broken\n  def oops(\nend\n")
    server = run_app(dir, "TINA4_DEBUG" => "false")

    status, served = run_to_exit(server)
    expect(served).to be(false), server.log
    expect(status).to eq(1), server.log
    expect(server.log).to include("broken.rb")
  end

  it "keeps serving in debug, SyntaxError included, and writes the marker" do
    dir = project("src/routes/ping.rb" => ping, "src/routes/guard.rb" => guard,
                  "src/orm/broken.rb" => "class Broken\n  def oops(\nend\n")
    server = run_app(dir, "TINA4_DEBUG" => "true")
    server.wait_until_serving!("/ping")

    expect(server.get("/ping")&.first).to eq(200)
    markers = Dir.glob(File.join(dir, "data", ".broken", "discover_*"))
    expect(markers.map { |m| File.basename(m) }).to include(a_string_ending_with("guard.rb.broken"),
                                                             a_string_ending_with("broken.rb.broken"))
  end

  it "serves without the broken file in production when TINA4_STRICT_DISCOVER=false" do
    dir = project("src/routes/ping.rb" => ping, "src/routes/guard.rb" => guard)
    server = run_app(dir, "TINA4_DEBUG" => "false", "TINA4_STRICT_DISCOVER" => "false")
    server.wait_until_serving!("/ping")
    expect(server.get("/ping")&.first).to eq(200)
  end

  it "makes a debug boot strict with TINA4_STRICT_DISCOVER=true" do
    dir = project("src/routes/ping.rb" => ping, "src/routes/guard.rb" => guard)
    server = run_app(dir, "TINA4_DEBUG" => "true", "TINA4_STRICT_DISCOVER" => "true")

    status, served = run_to_exit(server)
    expect(served).to be(false), server.log
    expect(status).to eq(1), server.log
  end

  it "serves a healthy project in production" do
    dir = project("src/routes/ping.rb" => ping)
    server = run_app(dir, "TINA4_DEBUG" => "false")
    server.wait_until_serving!("/ping")
    expect(server.get("/ping")&.first).to eq(200)
  end

  it "tina4ruby serve refuses in production and serves in debug (route folders load once)" do
    prod_dir = project("src/routes/ping.rb" => ping, "src/routes/guard.rb" => guard)
    prod = run_cli_serve(prod_dir, "TINA4_DEBUG" => "false")
    status, served = run_to_exit(prod)
    expect(served).to be(false), prod.log
    expect(status).to eq(1), prod.log

    dev_dir = project("src/routes/ping.rb" => ping, "src/routes/guard.rb" => guard)
    dev = run_cli_serve(dev_dir, "TINA4_DEBUG" => "true")
    dev.wait_until_serving!("/ping")
    expect(dev.get("/ping")&.first).to eq(200)
  end

  it "a re-discovery pass never raises; only a strict pass does" do
    dir = project("src/routes/typo.rb" => "raise 'typo'\n")
    Dir.chdir(dir) do
      # auto_discover is private: initialize! (strict at boot) is its only caller.
      expect { Tina4.send(:auto_discover, dir) }.not_to raise_error
      expect(Dir.glob(File.join(dir, "data", ".broken", "discover_*typo.rb.broken"))).not_to be_empty

      expect { Tina4.send(:auto_discover, dir, strict: true) }.to raise_error(Tina4::DiscoveryError) { |error|
        expect(error.message).to include("typo.rb")
        expect(error.cause).to be_a(RuntimeError)
        expect(error.cause.message).to eq("typo")
      }
    end
  end
end
