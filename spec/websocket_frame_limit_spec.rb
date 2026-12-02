# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# TINA4_WS_MAX_FRAME_SIZE (parity with tina4-python and tina4-php): a WebSocket
# frame whose declared payload length is past the limit (default 1 MiB), or a
# 64-bit length with the most significant bit set (RFC 6455 section 5.2), is
# refused on the frame HEADER, before the payload is waited for. A warning is
# logged, that connection is closed and the server keeps serving.
#
# NO DOUBLES: real servers on real TCP sockets, on both server paths - the
# standalone Tina4::WebSocket#start and the built-in server's Rack-hijack
# upgrade (the path Router.websocket, the realtime chat and dev-reload use).

require "spec_helper"
require "socket"
require "securerandom"
require "tmpdir"
require_relative "support/real_websocket_client"
require_relative "support/real_log_capture"

module Tina4FrameLimitSpec
  MIB = 1_048_576

  module_function

  # A masked client text frame, in the shortest length form.
  def client_frame(payload)
    payload = payload.b
    mask = SecureRandom.random_bytes(4)
    len = payload.bytesize
    head = [0x81].pack("C")
    head << if len < 126 then [0x80 | len].pack("C")
            elsif len < 65_536 then [0x80 | 126, len].pack("Cn")
            else [0x80 | 127, len].pack("CQ>")
            end
    key = mask.bytes
    body = payload.bytes.each_with_index.map { |b, i| b ^ key[i % 4] }.pack("C*")
    head + mask + body
  end

  # A client text frame HEADER declaring +length+ in the 64-bit form, with its mask - no payload follows.
  def header64(length)
    [0x81, 0x80 | 127].pack("CC") + [length >> 32, length & 0xFFFF_FFFF].pack("NN") + "MASK"
  end

  # True once the server has closed the connection (EOF or reset) within +seconds+.
  def closed_within?(socket, seconds)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    loop do
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return false if remaining <= 0
      next unless socket.wait_readable(remaining)

      socket.read_nonblock(65_536) # drain anything the server sent before closing
    rescue EOFError, IOError, SystemCallError
      return true
    rescue IO::WaitReadable
      next
    end
  end

  def wait_until(seconds = 5)
    deadline = Time.now + seconds
    sleep 0.02 until yield || Time.now > deadline
    yield
  end
end

RSpec.shared_examples "a WebSocket server path with a frame size limit" do
  include RealLogCapture

  around do |example|
    saved = ENV["TINA4_WS_MAX_FRAME_SIZE"]
    ENV.delete("TINA4_WS_MAX_FRAME_SIZE")
    example.run
  ensure
    saved.nil? ? ENV.delete("TINA4_WS_MAX_FRAME_SIZE") : ENV["TINA4_WS_MAX_FRAME_SIZE"] = saved
  end

  def open_client
    client = Tina4SpecWebSocketClient.connect(port, ws_path)
    (@clients ||= []) << client
    client
  end

  # A raw upgraded socket (no reader thread) for sending a bare header.
  def open_raw
    client = Tina4SpecWebSocketClient.connect(port, ws_path, read: false)
    (@clients ||= []) << client
    client.socket
  end

  after { (@clients || []).each(&:close) }

  def assert_still_serving
    client = open_client
    client.send_text("still here")
    expect(Tina4FrameLimitSpec.wait_until { client.messages.include?("echo:10") }).to be(true)
  end

  it "closes the connection on a header declaring 1 MiB + 1 bytes, before any payload, and logs a warning" do
    socket = open_raw
    log = capture_real_log(level: "WARNING") do
      socket.write(Tina4FrameLimitSpec.header64(Tina4FrameLimitSpec::MIB + 1))
      expect(Tina4FrameLimitSpec.closed_within?(socket, 3)).to be(true), "the server waited for an oversized frame"
    end
    expect(log).to include("WebSocket connection closed: WebSocket frame payload of 1048577 bytes is past the 1048576-byte limit")
    assert_still_serving
  end

  it "closes the connection on a 64-bit length with the most significant bit set" do
    socket = open_raw
    log = capture_real_log(level: "WARNING") do
      socket.write(Tina4FrameLimitSpec.header64((1 << 63) + 3) + "abc")
      expect(Tina4FrameLimitSpec.closed_within?(socket, 3)).to be(true), "the connection was left open"
    end
    expect(log).to include("WebSocket frame length has its most significant bit set")
    assert_still_serving
  end

  it "still delivers a frame of exactly 1 MiB (the default limit), then the next message" do
    client = open_client
    client.socket.write(Tina4FrameLimitSpec.client_frame("a" * Tina4FrameLimitSpec::MIB))
    expect(Tina4FrameLimitSpec.wait_until(10) { client.messages.include?("echo:#{Tina4FrameLimitSpec::MIB}") }).to be(true)
    client.send_text("hello")
    expect(Tina4FrameLimitSpec.wait_until { client.messages.include?("echo:5") }).to be(true)
    expect(client.gone?).to be(false)
  end

  it "honours a lowered TINA4_WS_MAX_FRAME_SIZE: the limit is accepted, one byte more closes the connection" do
    ENV["TINA4_WS_MAX_FRAME_SIZE"] = "200"
    client = open_client
    client.socket.write(Tina4FrameLimitSpec.client_frame("b" * 200))
    expect(Tina4FrameLimitSpec.wait_until { client.messages.include?("echo:200") }).to be(true)

    socket = open_raw
    socket.write(Tina4FrameLimitSpec.client_frame("c" * 201))
    expect(Tina4FrameLimitSpec.closed_within?(socket, 3)).to be(true), "a 201-byte frame passed a 200-byte limit"
  end
end

RSpec.describe "WebSocket frame size limit (TINA4_WS_MAX_FRAME_SIZE)" do
  describe "Tina4.ws_max_frame_size" do
    around do |example|
      saved = ENV["TINA4_WS_MAX_FRAME_SIZE"]
      example.run
    ensure
      saved.nil? ? ENV.delete("TINA4_WS_MAX_FRAME_SIZE") : ENV["TINA4_WS_MAX_FRAME_SIZE"] = saved
    end

    it "defaults to 1 MiB, as in tina4-python and tina4-php" do
      ENV.delete("TINA4_WS_MAX_FRAME_SIZE")
      expect(Tina4.ws_max_frame_size).to eq(1_048_576)
    end

    it "reads a positive whole number from the environment" do
      ENV["TINA4_WS_MAX_FRAME_SIZE"] = " 4096 "
      expect(Tina4.ws_max_frame_size).to eq(4096)
    end

    it "falls back to the default for a value that is not a positive whole number (negative)" do
      ["0", "-5", "abc", "1.5", ""].each do |value|
        ENV["TINA4_WS_MAX_FRAME_SIZE"] = value
        expect(Tina4.ws_max_frame_size).to eq(1_048_576), "#{value.inspect} was accepted"
      end
    end
  end

  describe "standalone server (Tina4::WebSocket#start)" do
    before(:all) do
      @manager = Tina4::WebSocket.new
      @manager.on(:message) { |connection, data| connection.send("echo:#{data.bytesize}") }
      @manager.start(host: "127.0.0.1", port: 0)
    end

    after(:all) { @manager&.stop }

    let(:port) { @manager.port }
    let(:ws_path) { "/" }

    it_behaves_like "a WebSocket server path with a frame size limit"
  end

  describe "built-in server, Router.websocket route (Rack hijack)" do
    before(:all) do
      @saved_env = %w[TINA4_OVERRIDE_CLIENT TINA4_NO_AI_PORT].to_h { |k| [k, ENV[k]] }
      ENV["TINA4_OVERRIDE_CLIENT"] = "true"
      ENV["TINA4_NO_AI_PORT"] = "true"
      @dir = Dir.mktmpdir("tina4-ws-frame-limit")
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
      Tina4::Router.websocket("/ws/frame-limit") do |connection, event, data|
        connection.send("echo:#{data.bytesize}") if event == :message
      end
    end

    let(:port) { @port }
    let(:ws_path) { "/ws/frame-limit" }

    it_behaves_like "a WebSocket server path with a frame size limit"
  end
end
