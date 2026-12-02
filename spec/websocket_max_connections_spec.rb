# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# TINA4_WS_MAX_CONNECTIONS (parity with tina4-python): once a server holds that
# many open WebSocket connections (default 10000), the next upgrade is answered
# "HTTP/1.1 503 Service Unavailable" before the handshake; a connection that
# closes frees its slot.
#
# NO DOUBLES: real servers on real TCP sockets, on both upgrade paths - the
# standalone Tina4::WebSocket#start and the built-in server's Rack-hijack
# upgrade (the path Router.websocket, the realtime mounts and dev-reload use).

require "spec_helper"
require "socket"
require "tmpdir"

module Tina4MaxConnectionsSpec
  CAP = 3

  module_function

  # Send an upgrade request and return [status line, socket]. The caller closes the socket.
  def upgrade(port, path)
    socket = TCPSocket.new("127.0.0.1", port)
    socket.write("GET #{path} HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
                 "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n")
    line = +""
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    until line.end_with?("\r\n")
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      break if remaining <= 0 || !socket.wait_readable(remaining)

      byte = socket.read(1)
      break if byte.nil?

      line << byte
    end
    [line.strip, socket]
  end
end

RSpec.shared_examples "a WebSocket upgrade path with a connection cap" do
  around do |example|
    saved = ENV["TINA4_WS_MAX_CONNECTIONS"]
    example.run
  ensure
    saved.nil? ? ENV.delete("TINA4_WS_MAX_CONNECTIONS") : ENV["TINA4_WS_MAX_CONNECTIONS"] = saved
  end

  def open_upgrade
    status, socket = Tina4MaxConnectionsSpec.upgrade(port, ws_path)
    (@sockets ||= []) << socket
    [status, socket]
  end

  # Every socket a test opened is closed, pass or fail, so the next test starts at zero.
  after do
    (@sockets || []).each { |s| s.close rescue nil }
    (@sockets || []).clear
    sleep 0.05 until open_count.zero? || (@waited = (@waited || 0) + 1) > 100
  end

  it "accepts the cap, answers the next upgrade 503, and a closed connection frees its slot (once)" do
    ENV["TINA4_WS_MAX_CONNECTIONS"] = Tina4MaxConnectionsSpec::CAP.to_s
    held = Array.new(Tina4MaxConnectionsSpec::CAP) do |i|
      status, socket = open_upgrade
      expect(status).to include(" 101 "), "connection #{i + 1} was refused: #{status}"
      socket
    end

    expect(open_upgrade.first).to eq("HTTP/1.1 503 Service Unavailable"), "an upgrade past the cap was accepted"

    held.pop.close
    freed = ""
    50.times do
      freed = open_upgrade.first
      break if freed.include?(" 101 ")

      sleep 0.1
    end
    expect(freed).to include(" 101 "), "a closed connection did not free its slot: #{freed}"
    expect(open_upgrade.first).to eq("HTTP/1.1 503 Service Unavailable"), "the freed slot was counted twice"
  end

  it "accepts upgrades under the default cap" do
    ENV.delete("TINA4_WS_MAX_CONNECTIONS")
    (Tina4MaxConnectionsSpec::CAP + 2).times do
      expect(open_upgrade.first).to include(" 101 ")
    end
  end
end

RSpec.describe "WebSocket connection cap (TINA4_WS_MAX_CONNECTIONS)" do
  describe "Tina4.ws_max_connections" do
    around do |example|
      saved = ENV["TINA4_WS_MAX_CONNECTIONS"]
      example.run
    ensure
      saved.nil? ? ENV.delete("TINA4_WS_MAX_CONNECTIONS") : ENV["TINA4_WS_MAX_CONNECTIONS"] = saved
    end

    it "defaults to 10000, as in tina4-python" do
      ENV.delete("TINA4_WS_MAX_CONNECTIONS")
      expect(Tina4.ws_max_connections).to eq(10_000)
    end

    it "reads a positive whole number from the environment" do
      ENV["TINA4_WS_MAX_CONNECTIONS"] = " 25 "
      expect(Tina4.ws_max_connections).to eq(25)
      expect(Tina4.ws_at_connection_cap?(25)).to be(true)
      expect(Tina4.ws_at_connection_cap?(24)).to be(false)
    end

    it "falls back to the default for a value that is not a positive whole number (negative)" do
      ["0", "-5", "abc", "1.5", ""].each do |value|
        ENV["TINA4_WS_MAX_CONNECTIONS"] = value
        expect(Tina4.ws_max_connections).to eq(10_000), "#{value.inspect} was accepted"
      end
    end
  end

  describe "standalone server (Tina4::WebSocket#start)" do
    before(:all) do
      @manager = Tina4::WebSocket.new
      @manager.start(host: "127.0.0.1", port: 0)
    end

    after(:all) { @manager&.stop }

    let(:port) { @manager.port }
    let(:ws_path) { "/cap" }

    def open_count
      @manager.connections.size
    end

    it_behaves_like "a WebSocket upgrade path with a connection cap"
  end

  describe "built-in server, Router.websocket route (Rack hijack)" do
    before(:all) do
      @saved_env = %w[TINA4_OVERRIDE_CLIENT TINA4_NO_AI_PORT].to_h { |k| [k, ENV[k]] }
      ENV["TINA4_OVERRIDE_CLIENT"] = "true"
      ENV["TINA4_NO_AI_PORT"] = "true"
      @dir = Dir.mktmpdir("tina4-ws-cap")
      probe = TCPServer.new("127.0.0.1", 0)
      @port = probe.addr[1]
      probe.close
      @app = Tina4::RackApp.new(root_dir: @dir)
      @server = Tina4::WebServer.new(@app, host: "127.0.0.1", port: @port)
      @thread = Thread.new { @server.start }
      deadline = Time.now + 10
      begin
        TCPSocket.new("127.0.0.1", @port).close
      rescue Errno::ECONNREFUSED, Errno::EADDRNOTAVAIL
        raise "server never came up" if Time.now > deadline

        sleep 0.05
        retry
      end
    end

    after(:all) do
      @server&.stop
      @thread&.join(5)
      FileUtils.remove_entry(@dir) if @dir && Dir.exist?(@dir)
      @saved_env.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    end

    before do
      Tina4::Router.websocket("/ws/cap") { |_connection, _event, _data| nil }
    end

    let(:port) { @port }
    let(:ws_path) { "/ws/cap" }

    def open_count
      Tina4::WebSocket.current&.connections&.size.to_i
    end

    it_behaves_like "a WebSocket upgrade path with a connection cap"
  end
end
