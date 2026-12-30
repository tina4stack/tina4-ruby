# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "socket"

# memcached's own idea of "now", read on a socket the spec opens itself.
#
# An exptime above 30 days is an ABSOLUTE unix timestamp, judged against the
# server's own "now" (its start time plus a monotonic clock), which drifts from
# the wall clock - measured 2026-12-05 in a Docker Desktop VM whose monotonic
# clock ran ~5% slow (memcached fell behind the host by ~1s per 20s), and 3s
# behind on a CI runner. The framework stamps an absolute exptime on THIS clock,
# so the lifetime the server reports is the ttl whatever the skew and no example
# depends on the two clocks agreeing. The skew is read only to NAME the cause
# when a lifetime assertion fails.
module MemcachedClock
  # Right after a write the server reports the ttl, less at most the ticks
  # between the write and the read-back - never more.
  LIFETIME_TOLERANCE = 2

  module_function

  # memcached's unix time, from `stats` -> `STAT time`.
  def server_time(host, port)
    Socket.tcp(host, port, connect_timeout: 2) do |sock|
      sock.write("stats\r\n")
      server_now = nil
      while (line = sock.gets)
        break if line.start_with?("END")

        server_now = line.split[2].to_i if line.start_with?("STAT time ")
      end
      raise "memcached `stats` reported no time" if server_now.nil?

      server_now
    end
  end

  # Server time minus host time, in seconds.
  def skew_seconds(host, port)
    server_time(host, port) - Time.now.to_i
  end
end
