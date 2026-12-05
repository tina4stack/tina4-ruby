# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "socket"

# How far memcached's idea of "now" is from this host's clock.
#
# An exptime above 30 days is an ABSOLUTE unix timestamp, judged against the
# server's own "now" (its start time plus a monotonic clock). When that clock
# runs slow - measured 2026-12-05 in a Docker Desktop VM whose monotonic clock
# ran ~5% slow: memcached fell behind the host by ~1s per 20s - the remaining
# lifetime the server reports for an absolute exptime is off by the skew, and
# a spec asserting it to the second is measuring the VM clock, not Tina4.
# Such examples measure the skew first and skip, machine-readably, when it is
# beyond MAX_SKEW. Relative TTLs are unaffected and are never skipped.
module MemcachedClock
  MAX_SKEW = 2

  module_function

  # Server time minus host time, in seconds (from memcached's `stats time`).
  def skew_seconds(host, port)
    Socket.tcp(host, port, connect_timeout: 2) do |sock|
      sock.write("stats\r\n")
      server_now = nil
      while (line = sock.gets)
        break if line.start_with?("END")

        server_now = line.split[2].to_i if line.start_with?("STAT time ")
      end
      server_now - Time.now.to_i
    end
  end

  # nil when the clocks agree within MAX_SKEW, else the tagged skip reason.
  def skip_reason(host, port)
    skew = skew_seconds(host, port)
    return nil if skew.abs <= MAX_SKEW

    "[needs:memcached-clock-in-sync] memcached's clock is #{skew}s off this host's (more than " \
      "#{MAX_SKEW}s), so an absolute exptime cannot be checked to the second here"
  end
end
