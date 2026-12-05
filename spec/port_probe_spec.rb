# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "spec_helper"
require "socket"
require "tina4/port_probe"
require "tina4/http_server"

# A port another socket is LISTENING on is not free, whichever address it holds.
#
# On Windows a plain bind of 0.0.0.0:P succeeds beside a listener on
# 127.0.0.1:P, and 127.0.0.1:P beside 0.0.0.0:P, so the built-in server started
# "successfully" on a port another process was serving (and the free-port
# probes, which listened then closed, said the port was free). Real sockets on
# real ports; the holder is a plain listener that never accepts.
RSpec.describe Tina4::PortProbe do
  def free_port
    server = TCPServer.new("127.0.0.1", 0)
    server.addr[1]
  ensure
    server&.close
  end

  around do |example|
    @held = []
    example.run
  ensure
    @held.each(&:close)
  end

  def hold(host)
    port = free_port
    @held << TCPServer.new(host, port)
    port
  end

  it "reports a free port as free, and the probe leaves it unbound" do
    port = free_port
    expect(described_class.free?("127.0.0.1", port)).to be(true)
    expect(described_class.free?("0.0.0.0", port)).to be(true)
    expect { TCPServer.new("127.0.0.1", port).close }.not_to raise_error
  end

  it "reports a port held on the loopback address as taken for the wildcard and the loopback" do
    port = hold("127.0.0.1")
    expect(described_class.free?("0.0.0.0", port)).to be(false)
    expect(described_class.free?("127.0.0.1", port)).to be(false)
  end

  it "reports a port held on the wildcard as taken for the loopback" do
    port = hold("0.0.0.0")
    expect(described_class.free?("127.0.0.1", port)).to be(false)
  end

  describe "the built-in server's bind" do
    it "refuses the wildcard when another socket listens on the loopback address" do
      port = hold("127.0.0.1")
      expect { Tina4::HttpServer.new(server_name: "probe-spec").listen("0.0.0.0", port, nil) }.to raise_error(Errno::EADDRINUSE)
    end

    it "refuses the loopback address when another socket listens on the wildcard" do
      port = hold("0.0.0.0")
      expect { Tina4::HttpServer.new(server_name: "probe-spec").listen("127.0.0.1", port, nil) }.to raise_error(Errno::EADDRINUSE)
    end

    # Windows binds an out-of-range port modulo 65536 (66535 -> 999), so the
    # aux test port (main + 1000) above 65535 "bound" somewhere else entirely.
    it "refuses a port above 65535 instead of binding it modulo 65536" do
      expect { Tina4::HttpServer.new(server_name: "probe-spec").listen("127.0.0.1", 66_535, nil) }
        .to raise_error(SocketError, /out of range/)
    end

    it "still binds a free port" do
      port = free_port
      socket = Tina4::HttpServer.new(server_name: "probe-spec").listen("127.0.0.1", port, nil)
      expect(socket.addr[1]).to eq(port)
    ensure
      socket&.close
    end
  end
end
