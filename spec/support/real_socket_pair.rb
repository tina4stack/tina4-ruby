# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "socket"

# Two ends of a REAL TCP connection on the loopback interface.
#
# The framework end is handed to Tina4 (a WebSocketConnection, handle_upgrade)
# as its socket; the peer end is what a client would hold. Every byte either
# side sees crossed the kernel, so this replaces a StringIO or a stubbed pipe
# standing in for a socket. Works on every platform (no UNIX sockets).
module RealSocketPair
  module_function

  # [framework_end, peer_end]
  def open
    server = TCPServer.new("127.0.0.1", 0)
    peer = TCPSocket.new("127.0.0.1", server.addr[1])
    framework = server.accept
    [framework, peer]
  ensure
    server&.close
  end

  # Exactly +count+ bytes from +io+, or raise if they do not arrive in time.
  def read_exactly(io, count, timeout: 5)
    data = +"".b
    while data.bytesize < count
      raise "timed out after #{data.bytesize}/#{count} bytes" unless io.wait_readable(timeout)

      chunk = io.read_nonblock(count - data.bytesize, exception: false)
      raise EOFError, "peer closed after #{data.bytesize}/#{count} bytes" if chunk.nil?
      next if chunk == :wait_readable

      data << chunk
    end
    data
  end

  # One whole unmasked WebSocket frame (as a server sends it) read off +io+,
  # returned as its raw bytes: header, extended length and payload.
  def read_frame(io, timeout: 5)
    header = read_exactly(io, 2, timeout: timeout)
    length = header.getbyte(1) & 0x7F
    extended = { 126 => 2, 127 => 8 }[length]
    if extended
      raw_length = read_exactly(io, extended, timeout: timeout)
      header << raw_length
      length = raw_length.unpack1(extended == 2 ? "n" : "Q>")
    end
    header + read_exactly(io, length, timeout: timeout)
  end

  # Whatever arrives on +io+ until it has been quiet for +quiet+ seconds.
  def drain(io, quiet: 0.3, timeout: 5)
    data = +"".b
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      break unless io.wait_readable(quiet)

      chunk = io.read_nonblock(65_536, exception: false)
      break if chunk.nil?
      next if chunk == :wait_readable

      data << chunk
    end
    data
  end

  # A client frame: masked, as RFC 6455 s5.3 requires of a client.
  def client_frame(opcode, payload = "", fin: true)
    payload = payload.b
    mask = Random.bytes(4)
    masked = payload.bytes.each_with_index.map { |byte, i| byte ^ mask.getbyte(i % 4) }.pack("C*")
    head = [(fin ? 0x80 : 0) | opcode].pack("C")
    head << if payload.bytesize < 126
              [0x80 | payload.bytesize].pack("C")
            elsif payload.bytesize < 65_536
              [0x80 | 126, payload.bytesize].pack("Cn")
            else
              [0x80 | 127, payload.bytesize].pack("CQ>")
            end
    head + mask + masked
  end

  # Close +io+ with a TCP reset (no FIN): the other end's next read fails.
  def reset!(io)
    io.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack("ii"))
    io.close
  end

  # Wait (bounded) for +condition+ to hold; a background reader thread on the
  # framework side gets there on its own schedule.
  def wait_for(timeout: 5)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    until yield
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.01
    end
    true
  end

  # Include in an example group: open_socket_pair hands out real pairs and
  # every one is closed after the example (the peer end first, so a framework
  # reader thread sees EOF and ends).
  module Tracked
    def self.included(group)
      group.after { RealSocketPair.close_all(Array(@__socket_pairs).map(&:reverse)) }
    end

    def open_socket_pair
      pair = RealSocketPair.open
      (@__socket_pairs ||= []) << pair
      pair
    end
  end

  def close_all(*ios)
    ios.flatten.compact.each do |io|
      io.close unless io.closed?
    rescue IOError, SystemCallError
      nil
    end
  end
end
