# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "json"
require_relative "regex_match"

module Tina4
  # Request body validator with chainable rules.
  #
  # Usage:
  #   validator = Tina4::Validator.new(request.body)
  #   validator.required("name", "email")
  #            .email("email")
  #            .min_length("name", 2)
  #            .max_length("name", 100)
  #            .integer("age")
  #            .min("age", 0)
  #            .max("age", 150)
  #            .in_list("role", ["admin", "user", "guest"])
  #            .regex("phone", /^\+?[\d\s\-]+$/)
  #
  #   unless validator.is_valid?
  #     return response.error("VALIDATION_FAILED", validator.errors.first[:message], 400)
  #   end
  #
  class Validator
    attr_reader :validation_errors

    EMAIL_REGEX = /\A[a-zA-Z0-9._%+\-]+@[a-zA-Z0-9.\-]+\.[a-zA-Z]{2,}\z/

    def initialize(data = {})
      @data = data.is_a?(Hash) ? data : {}
      # Normalise keys to strings for consistent lookup
      @data = @data.transform_keys(&:to_s) unless @data.empty?
      @validation_errors = []
    end

    # Check that one or more fields are present and non-empty.
    def required(*fields)
      fields.each do |field|
        key = field.to_s
        value = @data[key]
        if value.nil? || (value.is_a?(String) && value.strip.empty?)
          @validation_errors << { field: key, message: "#{key} is required" }
        end
      end
      self
    end

    # Check that a field contains a valid email address.
    def email(field)
      key = field.to_s
      value = @data[key]
      return self if value.nil?

      unless value.is_a?(String) && value.match?(EMAIL_REGEX)
        @validation_errors << { field: key, message: "#{key} must be a valid email address" }
      end
      self
    end

    # Check that a string field has at least +length+ characters.
    def min_length(field, length)
      key = field.to_s
      value = @data[key]
      return self if value.nil?

      unless value.is_a?(String) && value.length >= length
        @validation_errors << { field: key, message: "#{key} must be at least #{length} characters" }
      end
      self
    end

    # Check that a string field has at most +length+ characters.
    def max_length(field, length)
      key = field.to_s
      value = @data[key]
      return self if value.nil?

      unless value.is_a?(String) && value.length <= length
        @validation_errors << { field: key, message: "#{key} must be at most #{length} characters" }
      end
      self
    end

    # Check that a field is a whole number, by the shapes conversion table.
    #
    # A whole JSON number, or plain decimal digits with an optional sign, held
    # to +/-9007199254740991. 1.5, true, "0x1A", "1_000" and "1e3" are refused
    # (ADR-0124; the four frameworks disagreed on these before 3.13.175).
    # Integer() is never handed the text: it reads "0x1A", "0b11" and "1_000".
    def integer(field)
      key = field.to_s
      value = @data[key]
      return self if value.nil?

      ok, problem = Tina4::Shapes::Convert.to_whole(value)
      @validation_errors << { field: key, message: "#{key} #{problem}" } unless ok
      self
    end

    # Check that a numeric field is >= +minimum+.
    def min(field, minimum)
      key = field.to_s
      value = @data[key]
      return self if value.nil?

      begin
        num = Float(value)
      rescue ArgumentError, TypeError
        return self
      end

      if num < minimum
        @validation_errors << { field: key, message: "#{key} must be at least #{minimum}" }
      end
      self
    end

    # Check that a numeric field is <= +maximum+.
    def max(field, maximum)
      key = field.to_s
      value = @data[key]
      return self if value.nil?

      begin
        num = Float(value)
      rescue ArgumentError, TypeError
        return self
      end

      if num > maximum
        @validation_errors << { field: key, message: "#{key} must be at most #{maximum}" }
      end
      self
    end

    # Check that a field's value is one of the allowed values.
    def in_list(field, allowed)
      key = field.to_s
      value = @data[key]
      return self if value.nil?

      unless allowed.include?(value)
        # Canonical wording (VALID-TWO-MESSAGES): render the allowed set as
        # compact JSON so every framework prints the SAME list -- Node
        # JSON.stringify, PHP json_encode, Python json.dumps and this to_json all
        # emit ["admin","user","guest"] (no spaces), never a language repr.
        @validation_errors << { field: key, message: "#{key} must be one of #{allowed.to_json}" }
      end
      self
    end

    # Check that the whole of a field matches a regular expression.
    #
    # The pattern must match from the first character to the last, so
    # regex("code", "abc") refuses "xabc" and "abcx", and "a|b" takes only
    # "a" or "b". To allow a match anywhere in the value, write ".*abc.*".
    def regex(field, pattern)
      key = field.to_s
      value = @data[key]
      return self if value.nil?

      unless value.is_a?(String) && Tina4::RegexMatch.whole?(pattern, value)
        @validation_errors << { field: key, message: "#{key} does not match the required format" }
      end
      self
    end

    # Return the list of validation errors (empty if valid).
    def errors
      @validation_errors.dup
    end

    # Return true if no validation errors have been recorded.
    def is_valid?
      @validation_errors.empty?
    end

    # Alias for is_valid? (Ruby convention)
    alias_method :valid?, :is_valid?
  end
end
