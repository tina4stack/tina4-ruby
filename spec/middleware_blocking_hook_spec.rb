# frozen_string_literal: true

# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# ADR-0111 (tina4-python#338): a middleware hook runs where a route handler
# runs, so a blocking hook stalls no more than a blocking handler.
#
# Python ran class middleware hooks on its event loop, so one hook doing a
# blocking lookup stalled every in-flight request. Ruby's built-in server gives
# each connection its own thread, and a hook runs on that thread exactly like
# the handler, so a hook that blocks delays only its own request. This pins it.
#
# NO MOCKS: a real Tina4::WebServer in a child process, two real concurrent
# HTTP connections.

require "spec_helper"
require "net/http"
require_relative "support/shutdown_probe"

RSpec.describe "A blocking middleware hook stalls only its own request (ADR-0111)" do
  def boot
    dir = SpecTmpdir.create("tina4-mw-338")
    port = ShutdownProbe.free_port
    File.write(File.join(dir, "app.rb"), <<~RUBY)
      #{ShutdownProbe.load_guard}
      Tina4.initialize!(#{dir.inspect})

      class BlockingLookup
        # Stands in for a middleware doing a blocking database lookup.
        def self.before_lookup(_request, _response)
          sleep 1.5
          nil
        end
      end

      class BlockingAudit
        def self.after_audit(_request, _response)
          sleep 1.5
          nil
        end
      end

      Tina4::Router.get("/slow-before") { |_req, res| res.json({ ok: true }) }.middleware(BlockingLookup)
      Tina4::Router.get("/slow-after") { |_req, res| res.json({ ok: true }) }.middleware(BlockingAudit)
      Tina4::Router.get("/fast") { |_req, res| res.json({ ok: true }) }

      Tina4::WebServer.new(Tina4::RackApp.new(root_dir: #{dir.inspect}), host: "127.0.0.1", port: #{port}).start
    RUBY
    log_path = File.join(dir, "server.log")
    env = ShutdownProbe.base_env("TINA4_OVERRIDE_CLIENT" => "true", "TINA4_SUPPRESS" => "true")
    group = Gem.win_platform? ? { new_pgroup: true } : { pgroup: true }
    pid = spawn(env, RbConfig.ruby, "app.rb", chdir: dir, out: log_path, err: log_path, **group)
    @server = ShutdownProbe::Server.new(pid, port, dir, log_path)
    @server.wait_until_serving!("/fast")
    @server
  end

  after do
    next unless @server

    begin
      Process.kill("KILL", Gem.win_platform? ? @server.pid : -@server.pid)
    rescue Errno::ESRCH, Errno::EPERM, Errno::EINVAL
      nil
    end
    @server.wait_for_exit(10)
  end

  # Time GET /fast while `slow_path` sits inside its 1.5 s hook on another
  # connection. Returns [fast seconds, slow seconds].
  def fast_while(server, slow_path)
    slow_seconds = nil
    slow = Thread.new do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      code, = server.get(slow_path, timeout: 15)
      slow_seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started if code == 200
    end
    sleep 0.3
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    code, = server.get("/fast", timeout: 15)
    fast_seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    slow.join(15)
    expect(code).to eq(200)
    [fast_seconds, slow_seconds]
  end

  it "does not delay a concurrent request behind a blocking before_ hook" do
    server = boot
    fast, slow = fast_while(server, "/slow-before")
    expect(slow).to be >= 1.4, "the before_ hook did not run (slow=#{slow.inspect})"
    expect(fast).to be < 0.6, "GET /fast waited #{fast.round(3)}s behind another request's before_ hook"
  end

  it "does not delay a concurrent request behind a blocking after_ hook" do
    server = boot
    fast, slow = fast_while(server, "/slow-after")
    expect(slow).to be >= 1.4, "the after_ hook did not run (slow=#{slow.inspect})"
    expect(fast).to be < 0.6, "GET /fast waited #{fast.round(3)}s behind another request's after_ hook"
  end
end
