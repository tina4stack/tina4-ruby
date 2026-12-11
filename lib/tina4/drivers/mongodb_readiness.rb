# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


module Tina4
  module Drivers
    # The ADR-0046 readiness probe for MongoDB, which has no SQL to send:
    # MongoDB's own liveness command. The driver bounds server selection AND
    # the command by timeout_ms (CSOT), set to what is left of the readiness
    # deadline (decision B).
    module MongodbReadiness
      def readiness_probe(deadline = nil)
        options = {}
        if deadline
          left = ((deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)) * 1000).floor
          options[:timeout_ms] = [left, 1].max
        end
        @db.command({ ping: 1 }, options)
        true
      end
    end
  end
end
