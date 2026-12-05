# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "socket"

module Tina4
  # "Is this port free to serve on?" without ever listening, on every platform.
  #
  # Two defects this replaces:
  #
  # * The probes were `TCPServer.new(host, port).close`: TCPServer LISTENS, so a
  #   client that connected in that window was accepted into the backlog and
  #   then dropped. A probe only BINDS.
  # * Windows bind semantics. A plain bind of 0.0.0.0:P succeeds while another
  #   process LISTENS on 127.0.0.1:P, and a bind of 127.0.0.1:P succeeds while
  #   another listens on 0.0.0.0:P (the more specific address then takes that
  #   traffic). So a server could start "successfully" on a port another
  #   process was serving. On Windows the probe binds with SO_EXCLUSIVEADDRUSE
  #   both the address itself and its family's wildcard, which fails if ANY
  #   socket of that family holds the port.
  module PortProbe
    # SO_EXCLUSIVEADDRUSE is ((int)(~SO_REUSEADDR)) in winsock2.h; Ruby does not
    # define the constant.
    SO_EXCLUSIVEADDRUSE = ~0x0004

    module_function

    def windows?
      RUBY_PLATFORM.match?(/mswin|mingw|cygwin/)
    end

    # Raise SocketError for a port outside 0..65535. Windows does not reject
    # one: it binds the port number modulo 65536 (66535 became 999), so a
    # server would listen somewhere other than where it says it is.
    def ensure_valid_port!(port)
      value = Integer(port)
      return value if value.between?(0, 65_535)

      raise SocketError, "port #{port} is out of range (0-65535)"
    end

    # True when nothing holds *port* for *host*. Port 0 (any free port) is
    # always free.
    def free?(host, port)
      ensure_valid_port!(port)
      return true if port.to_i.zero?

      hosts = windows? ? [host, wildcard_for(host)].uniq : [host]
      hosts.all? { |candidate| bind_only?(candidate, port) }
    end

    # Raise Errno::EADDRINUSE unless free?(host, port). Called before a server
    # bind so Windows refuses a port another process is listening on, exactly
    # as POSIX does.
    def ensure_free!(host, port)
      raise Errno::EADDRINUSE, "#{host}:#{port} is held by another socket" unless free?(host, port)
    end

    # Bind (never listen) a socket on host:port and close it.
    def bind_only?(host, port)
      address = Addrinfo.tcp(host, port)
      socket = Socket.new(address.afamily, :STREAM)
      if windows?
        socket.setsockopt(Socket::SOL_SOCKET, SO_EXCLUSIVEADDRUSE, 1)
      else
        # As TCPServer does on POSIX, so a port in TIME_WAIT still reads free.
        socket.setsockopt(Socket::SOL_SOCKET, Socket::SO_REUSEADDR, 1)
      end
      socket.bind(address)
      true
    rescue Errno::EADDRINUSE, Errno::EACCES
      false
    ensure
      socket&.close
    end

    # The wildcard address of *host*'s family ("0.0.0.0" or "::").
    def wildcard_for(host)
      Addrinfo.tcp(host, 0).ipv6? ? "::" : "0.0.0.0"
    rescue SocketError
      "0.0.0.0"
    end
  end
end
