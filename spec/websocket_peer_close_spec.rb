# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# A WebSocket connection is released when the peer closes its side (parity with
# tina4-nodejs): a client that ends its TCP side without a close frame has the
# server close its side too and drop the connection from its count, on both
# upgrade paths - the standalone Tina4::WebSocket#start and the built-in
# server's Rack-hijack upgrade. A connection whose peer stays is kept.
# Real servers on real TCP sockets - no doubles.

require "spec_helper"
require "socket"
require "tmpdir"
require_relative "support/real_websocket_client"

RSpec.shared_examples "a WebSocket path that releases a connection the peer closed" do
  def server_closed_its_side?(socket, seconds)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    loop do
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return false if remaining <= 0
      next unless socket.wait_readable(remaining)

      socket.read_nonblock(65_536)
    rescue EOFError, IOError, SystemCallError
      return true
    rescue IO::WaitReadable
      next
    end
  end

  def wait_for(seconds = 5)
    deadline = Time.now + seconds
    sleep 0.02 until yield || Time.now > deadline
    yield
  end

  it "closes its side and drops the connection when the peer ends its side without a close frame" do
    stays = Tina4SpecWebSocketClient.connect(port, ws_path, read: false)
    leaves = Tina4SpecWebSocketClient.connect(port, ws_path, read: false)
    begin
      expect(wait_for { open_count == 2 }).to be(true), "count #{open_count}"

      leaves.socket.close_write # FIN, no close frame
      expect(server_closed_its_side?(leaves.socket, 3)).to be(true), "the server kept its side open"
      expect(wait_for { open_count == 1 }).to be(true), "count #{open_count}"
      expect(stays.socket.closed?).to be(false)
    ensure
      stays.close
      leaves.close
      wait_for { open_count.zero? }
    end
  end
end

RSpec.describe "WebSocket connection released when the peer closes its side" do
  describe "standalone server (Tina4::WebSocket#start)" do
    before(:all) do
      @manager = Tina4::WebSocket.new
      @manager.start(host: "127.0.0.1", port: 0)
    end

    after(:all) { @manager&.stop }

    let(:port) { @manager.port }
    let(:ws_path) { "/peer" }

    def open_count
      @manager.connections.size
    end

    it_behaves_like "a WebSocket path that releases a connection the peer closed"
  end

  describe "built-in server, Router.websocket route (Rack hijack)" do
    before(:all) do
      @saved_env = %w[TINA4_OVERRIDE_CLIENT TINA4_NO_AI_PORT].to_h { |k| [k, ENV[k]] }
      ENV["TINA4_OVERRIDE_CLIENT"] = "true"
      ENV["TINA4_NO_AI_PORT"] = "true"
      @dir = Dir.mktmpdir("tina4-ws-peer")
      probe = TCPServer.new("127.0.0.1", 0)
      @port = probe.addr[1]
      probe.close
      @server = Tina4::WebServer.new(Tina4::RackApp.new(root_dir: @dir), host: "127.0.0.1", port: @port)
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
      Tina4::Router.websocket("/ws/peer") { |_connection, _event, _data| nil }
    end

    let(:port) { @port }
    let(:ws_path) { "/ws/peer" }

    def open_count
      Tina4::WebSocket.current&.connections&.size.to_i
    end

    it_behaves_like "a WebSocket path that releases a connection the peer closed"
  end
end
