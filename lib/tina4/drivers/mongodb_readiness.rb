# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


module Tina4
  module Drivers
    # The ADR-0046 readiness probe for MongoDB, which has no SQL to send:
    # MongoDB's own liveness command, bounded by what is left of the readiness
    # deadline (decision B).
    #
    # timeout_ms (CSOT) alone does not bound it: Database#command selects its
    # server with the cluster's server_selection_timeout (30 s by default) and
    # never passes timeout_ms to the selection. Measured with mongo 2.26: a ping
    # to a closed port held the probe's thread for 30 s while the endpoint had
    # long since answered. So the server is selected first, bounded by the
    # deadline, and the ping itself is then bounded by timeout_ms.
    module MongodbReadiness
      def readiness_probe(deadline = nil)
        options = {}
        if deadline
          Mongo::ServerSelector.primary.select_server(@client.cluster, nil, nil, timeout: seconds_left(deadline))
          options[:timeout_ms] = (seconds_left(deadline) * 1000).floor
        end
        @db.command({ ping: 1 }, options)
        true
      end

      private

      # Seconds left before +deadline+, never below one millisecond.
      def seconds_left(deadline)
        [deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0.001].max
      end
    end
  end
end
