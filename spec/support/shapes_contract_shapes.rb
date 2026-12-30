# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# The shapes shapes_contract.json names, declared with the real Ruby API
# (feature 143). spec/shapes_contract_spec.rb reads them in process, and the
# child server it boots requires this same file, so the route cases and the
# read cases check one set of declarations. The spec also checks every one
# against the fixture's neutral form, field for field and in order.

module ShapesContractShapes
  class LineIn < Tina4::Shape
    string_field :product, required: true
    integer_field :quantity, required: true, min: 1
    float_field :price, min: 0
    boolean_field :gift, default: false
  end

  class AddressIn < Tina4::Shape
    string_field :street, required: true
    string_field :city, required: true
  end

  class OrderIn < Tina4::Shape
    string_field :customer, required: true, max_length: 80
    datetime_field :placed
    list_field :lines, of: LineIn, required: true
    list_field :tags, of: :string, default: []
    shape_field :address, AddressIn
    string_field :note
    integer_field :priority, default: 3, choices: [1, 2, 3, 4, 5]
  end

  class StrictIn < Tina4::Shape
    refuse_unknown
    string_field :name, required: true
    shape_field :address, AddressIn
  end

  class RulesIn < Tina4::Shape
    string_field :code, min_length: 3, max_length: 5, pattern: "^[A-Z]+$"
    integer_field :size, min: 1, max: 10
    string_field :colour, choices: %w[red green]
  end

  class CharsIn < Tina4::Shape
    string_field :word, max_length: 4
  end

  class PatternIn < Tina4::Shape
    string_field :code, pattern: "AB|CD"
  end

  class DeepIn < Tina4::Shape
    string_field :name
  end

  class FormIn < Tina4::Shape
    integer_field :count
    float_field :price
    datetime_field :due
    integer_field :size, default: 3
    string_field :label
  end

  class FormRequiredIn < Tina4::Shape
    integer_field :count, required: true
    float_field :price, required: true
    datetime_field :due, required: true
  end

  class ValueWhole < Tina4::Shape
    integer_field :value
  end

  class ValueNumber < Tina4::Shape
    float_field :value
  end

  class ValueYesNo < Tina4::Shape
    boolean_field :value
  end

  class ValueDate < Tina4::Shape
    datetime_field :value
  end

  class ValueText < Tina4::Shape
    string_field :value
  end

  ALL = [LineIn, AddressIn, OrderIn, StrictIn, RulesIn, CharsIn, PatternIn, DeepIn, FormIn, FormRequiredIn,
         ValueWhole, ValueNumber, ValueYesNo, ValueDate, ValueText].to_h { |shape| [shape.name.split("::").last, shape] }.freeze

  module_function

  # The fixture's comparison form of clean data: every declared field, dates
  # as UTC to the millisecond (truncated). The native type of every value is
  # checked, so a whole number that came back as 2.0 fails here.
  def canonical(value, field = nil)
    return value.class.fields.to_h { |name, f| [name, canonical(value[name], f)] } if value.is_a?(Tina4::Shape)
    return nil if value.nil?

    case field.kind
    when :list
      raise "a list came back as #{value.class}" unless value.is_a?(Array)

      value.map { |item| canonical(item, field.of) }
    when :shape then canonical(value)
    when :whole then typed(value, Integer)
    when :number then typed(value, Float)
    when :yesno then [true, false].include?(value) ? value : raise("yes/no came back as #{value.inspect}")
    when :text then typed(value, String)
    when :date
      raise "a date came back as #{value.inspect}" unless value.is_a?(Time) && value.utc?

      value.strftime("%Y-%m-%dT%H:%M:%S.%LZ")
    end
  end

  def typed(value, klass)
    raise "#{klass} expected, came back as #{value.class}: #{value.inspect}" unless value.instance_of?(klass)

    value
  end
end
