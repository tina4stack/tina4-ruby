# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "spec_helper"
require "socket"
require "net/http"
require "tina4/port_takeover"
require_relative "support/shutdown_probe"

# Regression: the boot-time free-port probe must test the server's OWN host.
#
# The probe bound a fixed address ("0.0.0.0"), not the host the server was
# about to bind. On Windows a plain wildcard bind succeeds beside a listener on
# 127.0.0.2:P, so a stale Tina4 dev server on the configured host went unseen,
# no takeover ran, and the real bind then crashed with EADDRINUSE. (tina4-python
# had the same mismatch on Linux, probing 127.0.0.1 whatever the host.)
#
# Real processes: a stale Tina4 holder (it records its identity through the
# real PortTakeover.write_pidfile, as a dev server does) on 127.0.0.2:P, then a
# real built-in server booted in dev mode on 127.0.0.2:P. It must reclaim the
# port and serve; the stale holder must be gone.
RSpec.describe "boot-time port probe uses the server's own host" do
  host = "127.0.0.2"

  def alias_bindable?(host)
    TCPServer.new(host, 0).close
    true
  rescue SystemCallError
    false
  end

  def free_port_on(host)
    server = TCPServer.new(host, 0)
    server.addr[1]
  ensure
    server&.close
  end

  def alive?(pid)
    Process.waitpid(pid, Process::WNOHANG).nil?
  rescue Errno::ECHILD
    false
  end

  before do
    skip "[needs:os-loopback-alias] #{host} is not bindable here (macOS configures 127.0.0.1 only)" \
      unless alias_bindable?(host)
    @dir = SpecTmpdir.create("tina4-stale-own-host")
    @pids = []
  end

  after do
    @pids.each { |pid| ProcessGroup.kill(pid) }
    @pids.each do |pid|
      Process.waitpid(pid)
    rescue Errno::ECHILD
      nil
    end
  end

  it "reclaims a stale Tina4 dev server on the configured host and serves there" do
    port = free_port_on(host)
    holder_script = File.join(@dir, "stale_holder.rb")
    File.write(holder_script, <<~RUBY)
      require "socket"
      require "tina4/port_takeover"
      server = TCPServer.new(#{host.inspect}, #{port})
      Tina4::PortTakeover.write_pidfile(#{port}, File.join(#{@dir.inspect}, "data"))
      File.write(File.join(#{@dir.inspect}, "holder.pid"), Process.pid.to_s)
      sleep 120
    RUBY
    holder = spawn(RbConfig.ruby, "-I", REPO_LIB, holder_script, out: File::NULL, err: File::NULL)
    @pids << holder
    pid_file = File.join(@dir, "holder.pid")
    deadline = Time.now + 15
    sleep 0.05 until File.exist?(pid_file) || Time.now > deadline
    expect(File.exist?(pid_file)).to be(true), "the stale holder never bound #{host}:#{port}"

    app = File.join(@dir, "app.rb")
    File.write(app, <<~RUBY)
      #{ShutdownProbe.load_guard}
      Tina4.initialize!(#{@dir.inspect})
      Tina4.get("/ping") { |_request, response| response.json({ pong: true }) }
      Tina4::WebServer.new(Tina4::RackApp.new(root_dir: #{@dir.inspect}),
                           host: #{host.inspect}, port: #{port}).start
    RUBY
    log = File.join(@dir, "server.log")
    env = ShutdownProbe.base_env("TINA4_DEBUG" => "true", "TINA4_OVERRIDE_CLIENT" => "true",
                                 "TINA4_NO_TAKEOVER" => nil)
    server = spawn(env, RbConfig.ruby, app, chdir: @dir, out: log, err: log, **ProcessGroup.spawn_options)
    @pids << server

    served = nil
    deadline = Time.now + 40
    while Time.now < deadline && alive?(server)
      served = begin
        Net::HTTP.start(host, port, open_timeout: 2, read_timeout: 2) { |http| http.get("/ping").code }
      rescue StandardError
        nil
      end
      break if served == "200" && !alive?(holder)

      sleep 0.2
    end
    output = File.exist?(log) ? File.read(log, mode: "rb").force_encoding(Encoding::UTF_8).scrub : ""
    expect(alive?(server)).to be(true), "the server died instead of reclaiming #{host}:#{port}:\n#{output}"
    expect(served).to eq("200"), "the server never served on #{host}:#{port}:\n#{output}"
    expect(alive?(holder)).to be(false), "the stale holder on #{host}:#{port} was not reclaimed:\n#{output}"
  end
end
