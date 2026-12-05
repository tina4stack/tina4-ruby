# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "spec_helper"
require "socket"
require_relative "support/real_socket_pair"

# Every socket in this file is one end of a REAL loopback TCP connection
# (spec/support/real_socket_pair.rb): Tina4 holds one end, the test holds the
# other and reads or writes the bytes that cross the kernel. No StringIO, no
# stubbed pipe and no double stands in for a socket or a connection.
RSpec.describe Tina4::WebSocket do
  include RealSocketPair::Tracked

  subject(:ws) { described_class.new }

  describe "#initialize" do
    it "starts with no connections" do
      expect(ws.connections).to be_empty
    end

    it "exposes connections as a usable registry keyed by id" do
      framework, _peer = open_socket_pair
      conn = Tina4::WebSocketConnection.new("a", framework)
      ws.connections["a"] = conn

      expect(ws.connections["a"]).to equal(conn)
      expect(ws.connections.size).to eq(1)
    end
  end

  describe "GUID constant" do
    it "drives the Sec-WebSocket-Accept handshake computation" do
      # The GUID is only meaningful because it is concatenated with the
      # client's Sec-WebSocket-Key, SHA-1 hashed, and base64-encoded to form
      # the handshake Accept value. Prove the constant is wired into the
      # handshake AND that it is the RFC 6455 §1.3 magic string
      # (258EAFA5-E914-47DA-95CA-C5AB0DC85B11): for the well-known key
      # "dGhlIHNhbXBsZSBub25jZQ==" the accept MUST be the canonical
      # "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=". A wrong GUID still self-agrees with a
      # by-hand derivation (so that check alone can't catch a corrupt GUID) but
      # every real browser validates the accept per spec and refuses the
      # upgrade — which is why this pins the literal RFC vector.
      key = "dGhlIHNhbXBsZSBub25jZQ=="
      expected = Tina4::Base64.strict_encode64(
        Digest::SHA1.digest(key + Tina4::WEBSOCKET_GUID)
      )

      expect(Tina4.compute_accept_key(key)).to eq(expected)
      expect(Tina4.compute_accept_key(key)).to eq("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
    end
  end

  describe "#on" do
    it "registers event handlers for valid events" do
      handler_called = false
      ws.on(:open) { handler_called = true }
      ws.send(:emit, :open)
      expect(handler_called).to be true
    end

    it "never invokes a handler registered for an unknown event" do
      unknown_called = false
      known_called = false
      ws.on(:unknown) { unknown_called = true }
      ws.on(:open)    { known_called = true }

      # An unknown event is dropped on registration, so emitting it fires nothing.
      ws.send(:emit, :unknown)
      expect(unknown_called).to be false

      # A real event still fires — proving emit itself works, the unknown one
      # was simply never wired up.
      ws.send(:emit, :open)
      expect(known_called).to be true
    end

    it "supports multiple handlers per event" do
      results = []
      ws.on(:message) { |_conn, _data| results << :first }
      ws.on(:message) { |_conn, _data| results << :second }
      ws.send(:emit, :message, nil, "hello")
      expect(results).to eq(%i[first second])
    end

    it "registers open handler" do
      called = false
      ws.on(:open) { called = true }
      ws.send(:emit, :open)
      expect(called).to be true
    end

    it "registers close handler" do
      called = false
      ws.on(:close) { called = true }
      ws.send(:emit, :close)
      expect(called).to be true
    end

    it "registers error handler" do
      called = false
      ws.on(:error) { called = true }
      ws.send(:emit, :error)
      expect(called).to be true
    end

    it "registers message handler" do
      called = false
      ws.on(:message) { called = true }
      ws.send(:emit, :message)
      expect(called).to be true
    end

    it "accepts string event names" do
      called = false
      ws.on("open") { called = true }
      ws.send(:emit, :open)
      expect(called).to be true
    end

    it "passes connection to open handler" do
      received_conn = nil
      ws.on(:open) { |conn| received_conn = conn }
      ws.send(:emit, :open, "my-conn")
      expect(received_conn).to eq("my-conn")
    end

    it "passes connection and data to message handler" do
      received_data = nil
      ws.on(:message) { |_conn, data| received_data = data }
      ws.send(:emit, :message, nil, "payload")
      expect(received_data).to eq("payload")
    end

    it "passes connection and error to error handler" do
      received_err = nil
      ws.on(:error) { |_conn, err| received_err = err }
      error = StandardError.new("test")
      ws.send(:emit, :error, nil, error)
      expect(received_err).to eq(error)
    end
  end

  describe "#upgrade?" do
    it "returns true when HTTP_UPGRADE is websocket" do
      env = { "HTTP_UPGRADE" => "websocket" }
      expect(ws.upgrade?(env)).to be true
    end

    it "returns true case-insensitively" do
      env = { "HTTP_UPGRADE" => "WebSocket" }
      expect(ws.upgrade?(env)).to be true
    end

    it "returns true for WEBSOCKET (all caps)" do
      env = { "HTTP_UPGRADE" => "WEBSOCKET" }
      expect(ws.upgrade?(env)).to be true
    end

    it "returns false when HTTP_UPGRADE is missing" do
      expect(ws.upgrade?({})).to be false
    end

    it "returns false for non-websocket upgrades" do
      env = { "HTTP_UPGRADE" => "h2c" }
      expect(ws.upgrade?(env)).to be false
    end

    it "returns false for empty string upgrade" do
      env = { "HTTP_UPGRADE" => "" }
      expect(ws.upgrade?(env)).to be false
    end
  end

  describe "#handle_upgrade" do
    let(:key) { "dGhlIHNhbXBsZSBub25jZQ==" }
    let(:upgrade_env) { { "HTTP_UPGRADE" => "websocket", "HTTP_SEC_WEBSOCKET_KEY" => key } }

    # The handshake response exactly as the client end received it.
    def read_handshake(peer)
      response = +""
      until response.end_with?("\r\n\r\n")
        raise "no handshake" unless peer.wait_readable(5)

        chunk = peer.read_nonblock(1, exception: false)
        raise EOFError, "closed during handshake: #{response.inspect}" if chunk.nil?

        response << chunk unless chunk == :wait_readable
      end
      response
    end

    # Upgrade the framework end; return the handshake the client end read.
    def upgrade(framework, peer)
      ws.handle_upgrade(upgrade_env, framework)
      read_handshake(peer)
    end

    # The client ends the connection the RFC 6455 way: a masked close frame.
    def send_close(peer)
      peer.write(RealSocketPair.client_frame(0x8, [1000].pack("n")))
    end

    it "returns nil without a Sec-WebSocket-Key" do
      framework, peer = open_socket_pair
      env = { "HTTP_UPGRADE" => "websocket" }
      expect(ws.handle_upgrade(env, framework)).to be_nil
      # Nothing was answered and no connection was registered.
      expect(RealSocketPair.drain(peer, quiet: 0.2)).to eq("")
      expect(ws.connections).to be_empty
    end

    it "writes a 101 handshake response" do
      framework, peer = open_socket_pair
      output = upgrade(framework, peer)

      expect(output).to include("HTTP/1.1 101 Switching Protocols")
      expect(output).to include("Upgrade: websocket")
      expect(output).to include("Sec-WebSocket-Accept:")
      send_close(peer)
    end

    it "computes the correct Sec-WebSocket-Accept value" do
      expected_accept = Tina4::Base64.strict_encode64(
        Digest::SHA1.digest("#{key}#{Tina4::WebSocket::GUID}")
      )

      framework, peer = open_socket_pair
      output = upgrade(framework, peer)
      expect(output).to include("Sec-WebSocket-Accept: #{expected_accept}")
      send_close(peer)
    end

    it "produces different accept keys for different inputs" do
      key1 = "dGhlIHNhbXBsZSBub25jZQ=="
      key2 = "x3JJHMbDL1EzLkh9GBhXDw=="
      accept1 = Tina4::Base64.strict_encode64(
        Digest::SHA1.digest("#{key1}#{Tina4::WebSocket::GUID}")
      )
      accept2 = Tina4::Base64.strict_encode64(
        Digest::SHA1.digest("#{key2}#{Tina4::WebSocket::GUID}")
      )
      expect(accept1).not_to eq(accept2)
      expect(accept1.length).to be > 0
      expect(accept2.length).to be > 0
    end

    it "includes Connection: Upgrade header" do
      framework, peer = open_socket_pair
      output = upgrade(framework, peer)
      expect(output).to include("Connection: Upgrade")
      send_close(peer)
    end

    it "fires the open handler" do
      opened = false
      ws.on(:open) { |_conn| opened = true }

      framework, peer = open_socket_pair
      upgrade(framework, peer)

      expect(opened).to be true
      send_close(peer)
    end

    it "fires the close handler when connection ends" do
      closed = false
      ws.on(:close) { |_conn| closed = true }

      framework, peer = open_socket_pair
      upgrade(framework, peer)
      expect(closed).to be false

      send_close(peer)
      expect(RealSocketPair.wait_for { closed }).to be(true), "the close handler never fired"
    end

    it "removes connection from connections hash after close" do
      framework, peer = open_socket_pair
      upgrade(framework, peer)
      expect(ws.connections.size).to eq(1)

      send_close(peer)
      expect(RealSocketPair.wait_for { ws.connections.empty? }).to be(true),
        "the connection was still registered after the client closed"
    end

    it "fires error handler on read exception" do
      error_received = nil
      ws.on(:error) { |_conn, err| error_received = err }

      framework, peer = open_socket_pair
      upgrade(framework, peer)
      # The client vanishes with a TCP reset: the server's next read fails.
      RealSocketPair.reset!(peer)

      expect(RealSocketPair.wait_for { error_received }).to be_truthy, "the error handler never fired"
      expect(error_received).to be_a(SystemCallError)
    end

    it "passes connection object to open handler with an id" do
      received_conn = nil
      ws.on(:open) { |conn| received_conn = conn }

      framework, peer = open_socket_pair
      upgrade(framework, peer)

      expect(received_conn).to be_a(Tina4::WebSocketConnection)
      expect(received_conn.id).to be_a(String)
      expect(received_conn.id.length).to eq(32) # hex(16) = 32 chars
      send_close(peer)
    end
  end

  describe "#broadcast" do
    # A real connection registered under +id+, and the client end that reads it.
    def connect(id)
      framework, peer = open_socket_pair
      ws.connections[id] = Tina4::WebSocketConnection.new(id, framework, ws_server: ws)
      peer
    end

    def text_received(peer)
      frame = RealSocketPair.read_frame(peer)
      expect(frame.getbyte(0)).to eq(0x81)
      frame.byteslice(2..)
    end

    it "sends a message to all connections" do
      peer_a = connect("a")
      peer_b = connect("b")

      ws.broadcast("hello all")

      expect(text_received(peer_a)).to eq("hello all")
      expect(text_received(peer_b)).to eq("hello all")
    end

    it "excludes a connection when specified" do
      peer_a = connect("a")
      peer_b = connect("b")

      ws.broadcast("hello", exclude: "a")

      expect(text_received(peer_b)).to eq("hello")
      expect(RealSocketPair.drain(peer_a, quiet: 0.3)).to eq("")
    end

    it "does nothing with no connections" do
      expect { ws.broadcast("test") }.not_to raise_error
    end

    it "sends to a single connection" do
      peer = connect("only")
      ws.broadcast("solo")
      expect(text_received(peer)).to eq("solo")
    end
  end
end

RSpec.describe Tina4::WebSocketConnection do
  include RealSocketPair::Tracked

  # socket: the end Tina4 writes to and reads from; peer: the client's end.
  let(:pair) { open_socket_pair }
  let(:socket) { pair[0] }
  let(:peer) { pair[1] }
  let(:conn) { described_class.new("test-id", socket) }

  # The bytes of the next frame the connection put on the wire.
  def sent_bytes
    RealSocketPair.read_frame(peer).bytes
  end

  # A connection whose socket is already closed.
  def closed_connection
    closed, _other = open_socket_pair
    closed.close
    described_class.new("err", closed)
  end

  describe "#id" do
    it "returns the connection id" do
      expect(conn.id).to eq("test-id")
    end
  end

  describe "#send_text" do
    it "writes a text frame to the socket" do
      conn.send_text("hello")
      bytes = sent_bytes

      expect(bytes[0]).to eq(0x81)
      expect(bytes[1]).to eq(5)
      expect(bytes[2..].pack("C*")).to eq("hello")
    end

    it "handles medium-length messages (126-65535 bytes)" do
      message = "x" * 200
      conn.send_text(message)
      bytes = sent_bytes

      expect(bytes[0]).to eq(0x81)
      expect(bytes[1]).to eq(126)
      length = (bytes[2] << 8) | bytes[3]
      expect(length).to eq(200)
    end

    it "handles empty messages" do
      conn.send_text("")
      bytes = sent_bytes

      expect(bytes[0]).to eq(0x81)
      expect(bytes[1]).to eq(0)
    end

    it "handles single character messages" do
      conn.send_text("a")
      bytes = sent_bytes

      expect(bytes[0]).to eq(0x81)
      expect(bytes[1]).to eq(1)
      expect(bytes[2]).to eq("a".ord)
    end

    it "handles exactly 125-byte messages (max small)" do
      message = "a" * 125
      conn.send_text(message)
      bytes = sent_bytes

      expect(bytes[0]).to eq(0x81)
      expect(bytes[1]).to eq(125)
    end

    it "handles exactly 126-byte messages (uses extended length)" do
      message = "b" * 126
      conn.send_text(message)
      bytes = sent_bytes

      expect(bytes[0]).to eq(0x81)
      expect(bytes[1]).to eq(126)
      length = (bytes[2] << 8) | bytes[3]
      expect(length).to eq(126)
    end

    it "handles unicode messages" do
      # Non-ASCII text goes out as its UTF-8 bytes (more cases in
      # "WebSocket frames carrying non-ASCII text" below).
      conn.send_text("H\u00e9llo W\u00f6rld")
      frame = RealSocketPair.read_frame(peer)
      expect(frame.getbyte(0)).to eq(0x81)
      expect(frame.byteslice(2..).force_encoding(Encoding::UTF_8)).to eq("H\u00e9llo W\u00f6rld")
    end

    it "silently handles IOError on closed socket" do
      expect { closed_connection.send_text("test") }.not_to raise_error
    end
  end

  describe "#send_pong" do
    it "writes a pong frame" do
      conn.send_pong("ping-data")
      expect(sent_bytes[0]).to eq(0x8A)
    end

    it "includes pong payload" do
      conn.send_pong("pong-payload")
      bytes = sent_bytes

      expect(bytes[0]).to eq(0x8A)
      payload_len = bytes[1]
      expect(payload_len).to eq("pong-payload".bytesize)
      expect(bytes[2..].pack("C*")).to eq("pong-payload")
    end

    it "handles empty pong data" do
      conn.send_pong("")
      bytes = sent_bytes

      expect(bytes[0]).to eq(0x8A)
      expect(bytes[1]).to eq(0)
    end

    it "silently handles IOError on closed socket" do
      expect { closed_connection.send_pong("test") }.not_to raise_error
    end
  end

  describe "#close" do
    it "writes a close frame with status code" do
      conn.close(code: 1000, reason: "bye")
      bytes = sent_bytes

      expect(bytes[0]).to eq(0x88)
      code = (bytes[2] << 8) | bytes[3]
      expect(code).to eq(1000)
    end

    it "writes close frame with code 1001 (going away)" do
      conn.close(code: 1001, reason: "going away")
      bytes = sent_bytes

      expect(bytes[0]).to eq(0x88)
      code = (bytes[2] << 8) | bytes[3]
      expect(code).to eq(1001)
    end

    it "includes reason text in close frame" do
      conn.close(code: 1000, reason: "shutting down")
      data = RealSocketPair.read_frame(peer)

      # Payload is 2-byte code + reason string
      payload = data.byteslice(2..).force_encoding("UTF-8")
      # First 2 bytes are status code, rest is reason
      reason_text = payload.byteslice(2..)
      expect(reason_text).to eq("shutting down")
    end

    it "handles close with empty reason" do
      conn.close(code: 1000, reason: "")
      bytes = sent_bytes

      expect(bytes[0]).to eq(0x88)
      # Payload is just the 2-byte code
      expect(bytes[1]).to eq(2)
    end

    it "closes the socket after the close frame" do
      conn.close(code: 1000, reason: "")
      sent_bytes
      # The peer then sees end-of-stream: nothing more will come.
      expect(peer.wait_readable(5)).to be_truthy
      expect(peer.read_nonblock(1, exception: false)).to be_nil
    end
  end

  describe "#read_frame" do
    it "reads a text frame" do
      peer.write([0x81, 0x02].pack("CC") + "hi")

      result = conn.read_frame
      expect(result[:opcode]).to eq(0x1)
      expect(result[:data]).to eq("hi")
    end

    it "reads a masked frame" do
      payload = "hi"
      mask_key = [0x12, 0x34, 0x56, 0x78]
      masked = payload.bytes.each_with_index.map { |b, i| b ^ mask_key[i % 4] }.pack("C*")

      peer.write([0x81, 0x80 | payload.bytesize].pack("CC") + mask_key.pack("C4") + masked)

      result = conn.read_frame
      expect(result[:opcode]).to eq(0x1)
      expect(result[:data]).to eq("hi")
    end

    it "returns nil on empty socket" do
      # The client closes without sending anything: end-of-stream.
      peer.close
      expect(conn.read_frame).to be_nil
    end

    it "reads a close frame (opcode 0x8)" do
      # Close frame with code 1000
      payload = [1000].pack("n")
      peer.write([0x88, payload.bytesize].pack("CC") + payload)

      result = conn.read_frame
      expect(result[:opcode]).to eq(0x8)
    end

    it "reads a ping frame (opcode 0x9)" do
      peer.write([0x89, 0x04].pack("CC") + "ping")

      result = conn.read_frame
      expect(result[:opcode]).to eq(0x9)
      expect(result[:data]).to eq("ping")
    end

    it "reads an unmasked frame with empty payload" do
      peer.write([0x81, 0x00].pack("CC"))

      result = conn.read_frame
      expect(result[:opcode]).to eq(0x1)
      expect(result[:data]).to eq("")
    end

    it "reads a medium payload (126-byte extended length)" do
      payload = "A" * 200
      peer.write([0x81].pack("C") + [126, 200].pack("Cn") + payload)

      result = conn.read_frame
      expect(result[:opcode]).to eq(0x1)
      expect(result[:data].length).to eq(200)
      expect(result[:data]).to eq(payload)
    end

    it "reads a masked frame with longer payload" do
      payload = "Hello, World!"
      mask_key = [0xAA, 0xBB, 0xCC, 0xDD]
      masked = payload.bytes.each_with_index.map { |b, i| b ^ mask_key[i % 4] }.pack("C*")

      peer.write([0x81, 0x80 | payload.bytesize].pack("CC") + mask_key.pack("C4") + masked)

      result = conn.read_frame
      expect(result[:opcode]).to eq(0x1)
      expect(result[:data]).to eq("Hello, World!")
    end

    it "returns nil when only first byte is available" do
      # The client sends one header byte and closes: the second byte never comes.
      peer.write([0x81].pack("C"))
      peer.close
      expect(conn.read_frame).to be_nil
    end
  end

  describe "build_frame" do
    it "builds small frame correctly" do
      frame = conn.build_frame(0x1, "Hello")
      expect(frame.bytes[0]).to eq(0x81)
      expect(frame.bytes[1]).to eq(5)
      expect(frame[2..]).to eq("Hello")
    end

    it "builds medium frame with 16-bit length" do
      data = "X" * 200
      frame = conn.build_frame(0x1, data)
      expect(frame.bytes[1]).to eq(126)
      length = (frame.bytes[2] << 8) | frame.bytes[3]
      expect(length).to eq(200)
    end

    it "builds frame with different opcodes" do
      # Text
      frame = conn.build_frame(0x1, "test")
      expect(frame.bytes[0] & 0x0F).to eq(0x1)

      # Binary
      frame = conn.build_frame(0x2, "test")
      expect(frame.bytes[0] & 0x0F).to eq(0x2)

      # Close
      frame = conn.build_frame(0x8, "test")
      expect(frame.bytes[0] & 0x0F).to eq(0x8)

      # Ping
      frame = conn.build_frame(0x9, "test")
      expect(frame.bytes[0] & 0x0F).to eq(0x9)

      # Pong
      frame = conn.build_frame(0xA, "test")
      expect(frame.bytes[0] & 0x0F).to eq(0xA)
    end

    it "always sets FIN bit" do
      frame = conn.build_frame(0x1, "test")
      expect(frame.bytes[0] & 0x80).to eq(0x80)
    end

    it "builds frame with empty payload" do
      frame = conn.build_frame(0x1, "")
      expect(frame.bytes[0]).to eq(0x81)
      expect(frame.bytes[1]).to eq(0)
      expect(frame.length).to eq(2)
    end
  end
end

# ── Rooms / Namespaces ──────────────────────────────────────────

RSpec.describe "WebSocket Rooms" do
  include RealSocketPair::Tracked

  let(:ws_server) { Tina4::WebSocket.new }
  let(:peers) { {} }

  # A real connection on a real socket; its client end is kept in +peers+.
  def make_connection(id, path: "/")
    framework, peer = open_socket_pair
    peers[id] = peer
    Tina4::WebSocketConnection.new(id, framework, ws_server: ws_server, path: path)
  end

  def text_received(id)
    frame = RealSocketPair.read_frame(peers[id])
    expect(frame.getbyte(0)).to eq(0x81)
    frame.byteslice(2..)
  end

  def nothing_received(id)
    expect(RealSocketPair.drain(peers[id], quiet: 0.3)).to eq("")
  end

  # ── Connection-level rooms ────────────────────────────────────

  describe "WebSocketConnection#rooms" do
    it "starts empty and gains the room after join_room" do
      conn = make_connection("a")
      ws_server.connections["a"] = conn

      # A fresh connection belongs to no rooms...
      expect(conn.rooms).to be_empty

      # ...and join_room transitions it into the named room.
      conn.join_room("chat")
      expect(conn.rooms).to include("chat")
    end

    it "join_room adds connection to a named room" do
      conn = make_connection("a")
      ws_server.connections["a"] = conn
      conn.join_room("chat")
      expect(conn.rooms).to include("chat")
    end

    it "leave_room removes connection from a named room" do
      conn = make_connection("a")
      ws_server.connections["a"] = conn
      conn.join_room("chat")
      conn.leave_room("chat")
      expect(conn.rooms).not_to include("chat")
    end

    it "join_room is idempotent" do
      conn = make_connection("a")
      ws_server.connections["a"] = conn
      conn.join_room("chat")
      conn.join_room("chat")
      expect(ws_server.room_count("chat")).to eq(1)
    end

    it "leave_room on non-member does not raise" do
      conn = make_connection("a")
      ws_server.connections["a"] = conn
      expect { conn.leave_room("nonexistent") }.not_to raise_error
    end

    it "connection can be in multiple rooms" do
      conn = make_connection("a")
      ws_server.connections["a"] = conn
      conn.join_room("chat")
      conn.join_room("lobby")
      expect(conn.rooms).to include("chat")
      expect(conn.rooms).to include("lobby")
    end

    it "leaving one room keeps other rooms intact" do
      conn = make_connection("a")
      ws_server.connections["a"] = conn
      conn.join_room("chat")
      conn.join_room("lobby")
      conn.leave_room("chat")
      expect(conn.rooms).not_to include("chat")
      expect(conn.rooms).to include("lobby")
    end
  end

  # ── Server-level rooms ─────────────────────────────────────────

  describe "Tina4::WebSocket room management" do
    it "room_count returns 0 for unknown room" do
      expect(ws_server.room_count("ghost")).to eq(0)
    end

    it "room_count reflects joined members" do
      conn1 = make_connection("a")
      conn2 = make_connection("b")
      ws_server.connections["a"] = conn1
      ws_server.connections["b"] = conn2
      conn1.join_room("chat")
      conn2.join_room("chat")
      expect(ws_server.room_count("chat")).to eq(2)
    end

    it "room_count decreases when a member leaves" do
      conn = make_connection("a")
      ws_server.connections["a"] = conn
      conn.join_room("chat")
      conn.leave_room("chat")
      expect(ws_server.room_count("chat")).to eq(0)
    end

    it "get_room_connections returns members only" do
      conn1 = make_connection("a")
      conn2 = make_connection("b")
      conn3 = make_connection("c")
      ws_server.connections["a"] = conn1
      ws_server.connections["b"] = conn2
      ws_server.connections["c"] = conn3
      conn1.join_room("chat")
      conn2.join_room("chat")
      members = ws_server.get_room_connections("chat")
      expect(members).to include(conn1)
      expect(members).to include(conn2)
      expect(members).not_to include(conn3)
    end

    it "get_room_connections returns empty array for unknown room" do
      expect(ws_server.get_room_connections("ghost")).to eq([])
    end

    it "broadcast_to_room sends to all room members" do
      conn1 = make_connection("a")
      conn2 = make_connection("b")
      conn3 = make_connection("c")
      ws_server.connections["a"] = conn1
      ws_server.connections["b"] = conn2
      ws_server.connections["c"] = conn3
      conn1.join_room("chat")
      conn2.join_room("chat")

      ws_server.broadcast_to_room("chat", "hello room")

      expect(text_received("a")).to eq("hello room")
      expect(text_received("b")).to eq("hello room")
      nothing_received("c")
    end

    it "broadcast_to_room excludes specified connection" do
      conn1 = make_connection("a")
      conn2 = make_connection("b")
      ws_server.connections["a"] = conn1
      ws_server.connections["b"] = conn2
      conn1.join_room("chat")
      conn2.join_room("chat")

      ws_server.broadcast_to_room("chat", "msg", exclude: "a")

      expect(text_received("b")).to eq("msg")
      nothing_received("a")
    end

    it "broadcast_to_room on empty room does not raise" do
      expect { ws_server.broadcast_to_room("ghost", "msg") }.not_to raise_error
    end
  end

  # ── get_client_rooms ──────────────────────────────────────────

  describe "Tina4::WebSocket#get_client_rooms" do
    it "returns empty array when client has joined no rooms" do
      conn = make_connection("a")
      ws_server.connections["a"] = conn
      expect(ws_server.get_client_rooms("a")).to eq([])
    end

    it "returns all rooms a client has joined" do
      conn = make_connection("a")
      ws_server.connections["a"] = conn
      conn.join_room("chat")
      conn.join_room("lobby")
      rooms = ws_server.get_client_rooms("a")
      expect(rooms).to contain_exactly("chat", "lobby")
    end

    it "does not include rooms the client has left" do
      conn = make_connection("a")
      ws_server.connections["a"] = conn
      conn.join_room("chat")
      conn.join_room("lobby")
      conn.leave_room("chat")
      expect(ws_server.get_client_rooms("a")).to eq(["lobby"])
    end

    it "returns empty array for unknown client id" do
      expect(ws_server.get_client_rooms("nobody")).to eq([])
    end

    it "returns only rooms belonging to the given client" do
      conn_a = make_connection("a")
      conn_b = make_connection("b")
      ws_server.connections["a"] = conn_a
      ws_server.connections["b"] = conn_b
      conn_a.join_room("chat")
      conn_b.join_room("lobby")
      expect(ws_server.get_client_rooms("a")).to eq(["chat"])
      expect(ws_server.get_client_rooms("b")).to eq(["lobby"])
    end
  end
end

# ── send_json ───────────────────────────────────────────────────

RSpec.describe "Tina4::WebSocketConnection#send_json" do
  include RealSocketPair::Tracked

  let(:pair) { open_socket_pair }
  let(:peer) { pair[1] }
  let(:conn) { Tina4::WebSocketConnection.new("test-id", pair[0]) }

  # The text frame the connection put on the wire: [first byte, payload].
  def sent_text
    frame = RealSocketPair.read_frame(peer)
    length = frame.getbyte(1) & 0x7F
    [frame.getbyte(0), frame.byteslice(frame.bytesize - length, length)]
  end

  it "serializes a hash to JSON and sends as a text frame" do
    conn.send_json({ type: "greet", msg: "hello" })
    first, payload = sent_text
    expect(first).to eq(0x81)
    expect(JSON.parse(payload)).to eq({ "type" => "greet", "msg" => "hello" })
  end

  it "serializes an array to JSON and sends as a text frame" do
    conn.send_json([1, 2, 3])
    first, payload = sent_text
    expect(first).to eq(0x81)
    expect(JSON.parse(payload)).to eq([1, 2, 3])
  end

  it "serializes nested structures" do
    conn.send_json({ items: [{ id: 1 }, { id: 2 }] })
    _first, payload = sent_text
    decoded = JSON.parse(payload)
    expect(decoded["items"].length).to eq(2)
    expect(decoded["items"][0]["id"]).to eq(1)
  end
end

# Text that is not ASCII ("café", an emoji) goes out as one valid UTF-8 text
# frame on every send path. The frame header is binary; joining it to a UTF-8
# payload with a non-ASCII character used to raise
# Encoding::CompatibilityError, so nothing was sent.
RSpec.describe "WebSocket frames carrying non-ASCII text" do
  include RealSocketPair::Tracked

  let(:cafe) { "caf\u00e9" }
  let(:party) { "\u{1F389}" }

  let(:ws_server) { Tina4::WebSocket.new }

  def connection(id = "utf8", path: "/")
    framework, peer = open_socket_pair
    conn = Tina4::WebSocketConnection.new(id, framework, ws_server: ws_server, path: path)
    ws_server.connections[id] = conn
    [conn, peer]
  end

  # [first byte, declared payload length, payload as UTF-8] of the next frame.
  def received(peer)
    frame = RealSocketPair.read_frame(peer)
    length = frame.getbyte(1) & 0x7F
    offset = 2
    if length == 126
      length = frame.byteslice(2, 2).unpack1("n")
      offset = 4
    end
    payload = frame.byteslice(offset, frame.bytesize - offset)
    expect(payload.bytesize).to eq(length)
    [frame.getbyte(0), length, payload.force_encoding(Encoding::UTF_8)]
  end

  it "sends an accented word as its exact UTF-8 bytes in a text frame" do
    conn, peer = connection
    conn.send_text(cafe)
    first, length, payload = received(peer)
    expect(first).to eq(0x81)
    expect(length).to eq(5)
    expect(payload.bytes).to eq([0x63, 0x61, 0x66, 0xC3, 0xA9])
    expect(payload).to eq(cafe)
  end

  it "sends an emoji as its four UTF-8 bytes" do
    conn, peer = connection
    conn.send_text(party)
    first, length, payload = received(peer)
    expect(first).to eq(0x81)
    expect(length).to eq(4)
    expect(payload.bytes).to eq([0xF0, 0x9F, 0x8E, 0x89])
    expect(payload).to be_valid_encoding
  end

  it "counts bytes, not characters, for the 16-bit extended length" do
    message = (cafe + party) * 20 # 100 characters, 180 bytes
    conn, peer = connection
    conn.send_text(message)
    first, length, payload = received(peer)
    expect(first).to eq(0x81)
    expect(length).to eq(180)
    expect(payload).to eq(message)
  end

  it "sends text in another encoding as UTF-8" do
    conn, peer = connection
    conn.send_text(cafe.encode(Encoding::ISO_8859_1))
    _first, length, payload = received(peer)
    expect(length).to eq(5)
    expect(payload).to eq(cafe)
  end

  it "send_json carries non-ASCII values" do
    conn, peer = connection
    conn.send_json({ "msg" => "#{cafe} #{party}" })
    _first, _length, payload = received(peer)
    expect(JSON.parse(payload)).to eq({ "msg" => "#{cafe} #{party}" })
  end

  it "a server broadcast reaches every client with the text intact" do
    _a, peer_a = connection("a")
    _b, peer_b = connection("b")
    ws_server.broadcast("#{cafe} #{party}")
    expect(received(peer_a)[2]).to eq("#{cafe} #{party}")
    expect(received(peer_b)[2]).to eq("#{cafe} #{party}")
  end

  it "a connection broadcast and a room broadcast carry the text intact" do
    sender, _peer_sender = connection("sender")
    _other, peer_other = connection("other")
    sender.broadcast(cafe)
    expect(received(peer_other)[2]).to eq(cafe)

    ws_server.connections["other"].join_room("lobby")
    ws_server.broadcast_to_room("lobby", party)
    expect(received(peer_other)[2]).to eq(party)
  end

  it "a close reason that is not ASCII goes out as UTF-8 after the code" do
    conn, peer = connection
    conn.close(code: 1000, reason: cafe)
    first, length, payload = received(peer)
    expect(first).to eq(0x88)
    expect(length).to eq(7)
    expect(payload.b.byteslice(0, 2).unpack1("n")).to eq(1000)
    expect(payload.byteslice(2..)).to eq(cafe)
  end

  it "Tina4.build_frame accepts a UTF-8 payload and returns binary bytes" do
    frame = Tina4.build_frame(0x1, cafe)
    expect(frame.encoding).to eq(Encoding::ASCII_8BIT)
    expect(frame.bytes).to eq([0x81, 5, 0x63, 0x61, 0x66, 0xC3, 0xA9])
  end
end
