# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "socket"

module Tina4
  # The sockets a database client opened, for drivers whose client library
  # does not hand its socket out (ADR-0074).
  #
  # A forked child must never speak on its parent's database session. pg and
  # mysql2 expose their socket, so their drivers point it at /dev/null in the
  # child. The `fb` gem and tiny_tds expose nothing, yet freeing their objects
  # can talk to the server: fb frees the statements a failed
  # Connection#execute leaked (isc_dsql_free_statement) and detaches the
  # attachment at exit. In a child, that ran over the PARENT's socket while the
  # parent was using it. Measured on Firebird 5.0.2 with the 4.0.6 client, 200
  # rounds of a child that collects garbage and exits: the parent's attachment
  # was dropped and silently reopened 600 times, or the parent aborted.
  #
  # So the driver records, at connect, the sockets the connect opened: the
  # process's connected sockets before and after, and of the new ones only
  # those whose peer is this connection's server. In the child, #leave! points
  # each at /dev/null, so whatever the child sends goes nowhere.
  #
  # Windows has no fork: nothing is recorded there. A connection that opened no
  # socket (embedded Firebird) records none.
  module InheritedSockets
    # Where this process lists its open descriptors (Linux, then macOS / BSD).
    FD_DIRS = %w[/proc/self/fd /dev/fd].freeze

    module_function

    # Run the connect in the block and return the records of the sockets it
    # opened to host:port, as [fd, local address, peer address] triples.
    def opened_by(host, port)
      before = snapshot
      yield
      return [] if before.nil?

      peers = peer_ips(host, port)
      (snapshot || {}).filter_map do |fd, (local, peer)|
        ends = [local.inspect_sockaddr, peer.inspect_sockaddr]
        next if before[fd]&.map(&:inspect_sockaddr) == ends
        next unless peer.ip_port == port.to_i && (peers.nil? || peers.include?(peer.ip_address))

        [fd, *ends]
      end
    end

    # In a forked child: point each recorded socket at /dev/null. A descriptor
    # whose number now belongs to some other socket is left alone.
    def leave!(records)
      Array(records).each do |fd, local, peer|
        ends = socket_ends(fd)
        next unless ends && ends.map(&:inspect_sockaddr) == [local, peer]

        IO.for_fd(fd, autoclose: false).reopen(IO::NULL)
      rescue StandardError
        next
      end
    end

    # { fd => [local Addrinfo, peer Addrinfo] } for every connected inet
    # socket this process holds, or nil where fork does not exist.
    def snapshot
      return nil unless Process.respond_to?(:fork)

      dir = FD_DIRS.find { |path| File.directory?(path) }
      return nil if dir.nil?

      Dir.children(dir).each_with_object({}) do |name, found|
        fd = Integer(name, exception: false)
        ends = fd && socket_ends(fd)
        found[fd] = ends if ends
      end
    rescue SystemCallError
      nil
    end

    # The two ends of an inet socket, or nil for anything else (a file, a
    # pipe, a unix socket, a listener, a closed descriptor). Socket.for_fd
    # refuses a non-socket and leaves the descriptor's flags alone.
    def socket_ends(fd)
      sock = Socket.for_fd(fd)
      sock.autoclose = false
      peer = sock.remote_address
      peer.ip? ? [sock.local_address, peer] : nil
    rescue StandardError
      nil
    end

    # The addresses host resolves to, or nil (match on the port alone) when
    # it does not resolve here. No host means a local server.
    def peer_ips(host, port)
      name = host.to_s.empty? ? "localhost" : host.to_s.delete_prefix("[").delete_suffix("]")
      Addrinfo.getaddrinfo(name, port, nil, :STREAM).map(&:ip_address).uniq
    rescue SocketError, SystemCallError
      nil
    end
  end
end
