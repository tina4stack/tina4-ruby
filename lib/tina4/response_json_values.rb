# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

module Tina4
  # The JSON spellings of values JSON has no type for (ADR-0050 as amended
  # 2026-12-08), and the protocol a value uses to become response data. Kept
  # apart from Tina4::ResponseJson, which walks the structure.
  module ResponseJsonValues
    module_function

    # ISO 8601 with a T. Z for UTC, the offset when one was given, none for a
    # local-clock Time (Ruby has no naive type; the local clock is its
    # wall-clock analogue).
    def time(value)
      zone = if value.utc? then "Z"
             elsif value.zone.is_a?(String) then "" # the local clock: wall time, no offset
             else value.strftime("%:z")
             end
      "#{value.strftime('%Y-%m-%dT%H:%M:%S')}#{fraction(value.nsec)}#{zone}"
    end

    def datetime(value)
      nsec = (value.sec_fraction * 1_000_000_000).to_i
      zone = value.offset.zero? ? "Z" : value.strftime("%:z")
      "#{value.strftime('%Y-%m-%dT%H:%M:%S')}#{fraction(nsec)}#{zone}"
    end

    # A fraction only when it is not zero, trailing zeros trimmed.
    def fraction(nsec)
      return "" if nsec.zero?

      ".#{format('%09d', nsec).sub(/0+\z/, '')}"
    end

    # The exact decimal string; nil for NaN/Infinity, which JSON cannot carry.
    def decimal(value)
      return nil unless value.finite?

      value.to_s("F").sub(/\.0\z/, "")
    end

    # The method that turns `value` into response data, or nil. A model gives
    # its to_h, a DatabaseResult its records; then to_response_data, to_dict,
    # and a to_h the value's own class defines (Enumerable#to_h turns pairs into
    # a Hash or raises, so it is not the protocol; Struct#to_h is).
    def protocol_method(value)
      return :to_h if value.is_a?(Tina4::ORM)
      return :to_array if value.is_a?(Tina4::DatabaseResult)

      %i[to_response_data to_dict].find { |name| value.respond_to?(name) } ||
        (:to_h if value.respond_to?(:to_h) && value.method(:to_h).owner != Enumerable)
    end
  end
end
