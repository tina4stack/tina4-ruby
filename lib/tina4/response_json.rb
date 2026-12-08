# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "json"
require_relative "response_json_values"

module Tina4
  # A value JSON cannot represent (ADR-0050). Raised before any response state
  # changes, so dispatch turns it into the production 500 and nothing commits.
  # The message names the type and a bounded path such as $.users[2].balance,
  # never the value: a log must not carry data the response refused to send.
  class ResponseSerializationError < StandardError
    attr_reader :path

    def initialize(reason, path)
      @path = path
      super("#{reason} at #{path}")
    end
  end

  # Strict recursive JSON for a response and for ORM#to_json (ADR-0050 as
  # amended 2026-12-08). One normaliser, so a model gives one answer whether it
  # is returned whole or serialised by hand.
  #
  # Terminal values: nil, true, false, a finite Float, an Integer inside
  # +/-(2^53-1), a valid UTF-8 String. Then, in order:
  #   * Hash            string (or Symbol) keys, insertion order kept
  #   * Array           every item, in order
  #   * Tina4::ORM      its to_h, recursed
  #   * DatabaseResult  its records, recursed
  #   * to_response_data / to_dict / a to_h of the value's own   recursed
  #   * Time, DateTime  ISO 8601 with a T; Z for UTC, the offset when one was
  #                     given, none for a local-clock Time (Ruby has no naive
  #                     type; the local clock is its wall-clock analogue); a
  #                     fraction only when non-zero, trailing zeros trimmed
  #   * Date            YYYY-MM-DD
  #   * binary String   (ASCII-8BIT) base64
  #   * BigDecimal      its exact decimal string
  #   * Symbol          its name
  # Everything else - a Set, NaN, Infinity, an unsafe Integer, a non-string
  # key, a cycle, an arbitrary object - raises ResponseSerializationError.
  module ResponseJson
    SAFE_INTEGER = 9_007_199_254_740_991
    MAX_DEPTH = 512
    MAX_PATH = 200
    IDENTIFIER = /\A[A-Za-z_][A-Za-z0-9_]*\z/

    module_function

    # Compact UTF-8 JSON text for `value`.
    def generate(value)
      JSON.generate(normalise(value))
    end

    def normalise(value, path = "$", ancestors = {})
      case value
      when nil, true, false then value
      when Integer then integer(value, path)
      when Float then float(value, path)
      when String then string(value, path)
      when Symbol then value.to_s
      when Hash then container(value, path, ancestors) { map_object(value, path, ancestors) }
      when Array then container(value, path, ancestors) { value.each_with_index.map { |item, i| normalise(item, "#{path}[#{i}]", ancestors) } }
      else other(value, path, ancestors)
      end
    end

    def integer(value, path)
      return value if value.abs <= SAFE_INTEGER

      fail!("integer outside the JSON safe range (+/-(2^53-1))", path)
    end

    def float(value, path)
      return value if value.finite?

      fail!("non-finite Float", path)
    end

    def string(value, path)
      return [value].pack("m0") if value.encoding == Encoding::BINARY

      text = value.encoding == Encoding::UTF_8 || value.encoding == Encoding::US_ASCII ? value : value.encode(Encoding::UTF_8)
      return text if text.valid_encoding?

      fail!("String is not valid #{value.encoding}", path)
    rescue EncodingError
      fail!("String in #{value.encoding} has no UTF-8 form", path)
    end

    # Enter a Hash/Array/protocol value: a container already on the path from
    # the root is a cycle. The same object twice on different paths is not.
    def container(value, path, ancestors)
      fail!("value nests deeper than #{MAX_DEPTH} levels", path) if ancestors.size >= MAX_DEPTH
      fail!("cycle: #{value.class} contains itself", path) if ancestors.key?(value.object_id)

      ancestors[value.object_id] = true
      yield
    ensure
      ancestors.delete(value.object_id)
    end

    def map_object(value, path, ancestors)
      value.each_with_object({}) do |(key, item), out|
        name = key_name(key, path)
        fail!("duplicate key after Symbol keys became strings", path) if out.key?(name)

        out[name] = normalise(item, child_path(path, name), ancestors)
      end
    end

    def key_name(key, path)
      return key.to_s if key.is_a?(Symbol)
      return string(key, path) if key.is_a?(String) && key.encoding != Encoding::BINARY
      return key.dup.force_encoding(Encoding::UTF_8) if key.is_a?(String) && key.dup.force_encoding(Encoding::UTF_8).valid_encoding?

      fail!("map key of type #{key.class} is not a string", path)
    end

    def child_path(path, name)
      return path if path.length > MAX_PATH

      segment = name.match?(IDENTIFIER) ? ".#{name}" : "[#{JSON.generate(name[0, 40])}]"
      "#{path}#{segment}"
    end

    # Dates, decimals and the to_response_data protocol, then refusal.
    def other(value, path, ancestors)
      return ResponseJsonValues.datetime(value) if value.is_a?(DateTime)
      return ResponseJsonValues.time(value) if value.is_a?(Time)
      return value.strftime("%Y-%m-%d") if defined?(::Date) && value.is_a?(::Date)
      return decimal(value, path) if defined?(::BigDecimal) && value.is_a?(::BigDecimal)
      fail!("a Set has no order; turn it into an Array", path) if defined?(::Set) && value.is_a?(::Set)

      method = ResponseJsonValues.protocol_method(value)
      fail!("unsupported value of type #{value.class}", path) unless method

      data = protocol_data(value, method, path)
      container(value, path, ancestors) { normalise(data, path, ancestors) }
    end

    def protocol_data(value, method, path)
      value.public_send(method)
    rescue ResponseSerializationError
      raise
    rescue StandardError => e
      fail!("#{value.class} raised #{e.class} converting to response data", path)
    end

    def decimal(value, path)
      ResponseJsonValues.decimal(value) || fail!("non-finite BigDecimal", path)
    end

    def fail!(reason, path)
      raise ResponseSerializationError.new(reason, path)
    end
  end
end
