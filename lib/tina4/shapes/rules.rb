# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "json"
require_relative "convert"
require_relative "../regex_match"

module Tina4
  # tina4: ADR-0124 - how a shape reads one value: the declared field, the
  # conversion, the constraints, and the problem each one reports.
  module Shapes
    # Data nested deeper than this is refused before any field is read.
    MAX_DEPTH = 32

    # One declared field. +kind+ is :whole, :number, :yesno, :date, :text,
    # :shape (+of+ is the Shape class) or :list (+of+ is the item's Field).
    Field = Struct.new(:name, :kind, :of, :required, :default, :rules, keyword_init: true)

    CONVERTERS = {
      whole: Convert.method(:to_whole), number: Convert.method(:to_number),
      yesno: Convert.method(:to_yesno), date: Convert.method(:to_date), text: Convert.method(:to_text)
    }.freeze

    # The ORM DSL's field types, by the kind a shape reads them as.
    SCALAR_TYPES = {
      integer: :whole, float: :number, numeric: :number, decimal: :number, boolean: :yesno,
      datetime: :date, date: :date, timestamp: :date, string: :text, text: :text
    }.freeze

    # A form sends "" for an input left blank. On these kinds that is the field
    # left out - its default, or "is required" (owner, 2026-12-30). Text keeps
    # "", and the converters themselves (and Validator#integer) still refuse it.
    BLANK_IS_LEFT_OUT = %i[whole number date].freeze

    RULE_KEYS = %i[min max min_length max_length pattern choices].freeze

    module_function

    def problem(problems, path, tail)
      problems << { field: path, message: "#{path} #{tail}" }
    end

    def join(prefix, name)
      prefix.empty? ? name : "#{prefix}.#{name}"
    end

    # True when a container sits more than +limit+ levels down. Iterative, so a
    # hostile body can't exhaust the stack measuring itself.
    def too_deep?(data, limit)
      stack = [[data, 1]]
      until stack.empty?
        value, depth = stack.pop
        return true if depth > limit

        children = value.is_a?(Hash) ? value.values : value
        children.each { |child| stack << [child, depth + 1] if child.is_a?(Hash) || child.is_a?(Array) }
      end
      false
    end

    # A default is never shared between reads: a fresh copy each time, or the
    # value a Proc default returns.
    def fresh(default)
      return default.call if default.is_a?(Proc)

      Marshal.load(Marshal.dump(default))
    end

    def left_blank?(field, value)
      value == "" && BLANK_IS_LEFT_OUT.include?(field.kind)
    end

    # One field's value as sent: nil, or converted and checked.
    def read_value(field, value, path, problems)
      if value.nil?
        problem(problems, path, "is required") if field.required
        return nil
      end
      read_item(field, value, path, problems)
    end

    def read_item(field, value, path, problems)
      case field.kind
      when :shape
        return field.of.read_object(value, path, problems) if value.is_a?(Hash)

        problem(problems, path, "must be an object")
      when :list
        return value.each_with_index.map { |item, i| read_item(field.of, item, "#{path}[#{i}]", problems) } if value.is_a?(Array)

        problem(problems, path, "must be a list")
      else
        ok, converted = CONVERTERS.fetch(field.kind).call(value)
        return check_rules(field, converted, path, problems) if ok

        problem(problems, path, converted)
      end
      nil
    end

    # The constraints speak the ORM's and the Validator's words (feature 19).
    # Required text that is blank is "is required", and nothing else is said.
    def check_rules(field, value, path, problems)
      if field.required && field.default.nil? && value.is_a?(String) && value.strip.empty?
        problem(problems, path, "is required")
        return value
      end
      text_rules(field.rules, value, path, problems) if value.is_a?(String)
      range_rules(field.rules, value, path, problems) if value.is_a?(Numeric)
      choices = field.rules[:choices]
      problem(problems, path, "must be one of #{choices.to_json}") if choices && !choices.include?(value)
      value
    end

    # Lengths count characters (code points); the value is UTF-8 by now.
    def text_rules(rules, value, path, problems)
      shortest, longest, pattern = rules.values_at(:min_length, :max_length, :pattern)
      problem(problems, path, "must be at least #{shortest} characters") if shortest && value.length < shortest
      problem(problems, path, "must be at most #{longest} characters") if longest && value.length > longest
      # the whole text must match the pattern, not a part of it (SHP-28)
      problem(problems, path, "does not match the required format") if pattern && !Tina4::RegexMatch.whole?(pattern, value)
    end

    # A limit prints as it was declared: min: 0 says "at least 0", never 0.0.
    def range_rules(rules, value, path, problems)
      low, high = rules.values_at(:min, :max)
      problem(problems, path, "must be at least #{low}") if low && value < low
      problem(problems, path, "must be at most #{high}") if high && value > high
    end

    # The item of a list_field: a Shape class or one of the scalar types.
    def item_field(name, of, rules)
      if of.is_a?(Class) && of <= Tina4::Shape
        raise TypeError, "#{name}: item: takes no rules when the items are shapes" unless rules.empty?

        return Field.new(name: name, kind: :shape, of: of, required: false, default: nil, rules: {})
      end
      kind = SCALAR_TYPES[of]
      raise TypeError, "#{name}: list_field takes of: a Shape class or one of #{SCALAR_TYPES.keys.join(', ')}, not #{of.inspect}" if kind.nil?

      Field.new(name: name, kind: kind, of: nil, required: false, default: nil, rules: scalar_rules(name, rules))
    end

    def scalar_rules(name, rules)
      unknown = rules.keys - RULE_KEYS
      raise ArgumentError, "#{name}: unknown rule #{unknown.map(&:inspect).join(', ')}" unless unknown.empty?

      rules = rules.compact
      rules[:pattern] = Regexp.new(rules[:pattern]) if rules[:pattern].is_a?(String)
      rules
    end
  end
end
