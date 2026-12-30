# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "json"
require_relative "shapes/convert"
require_relative "shapes/rules"
require_relative "shapes/dsl"

module Tina4
  # Raised by Tina4::Shape.read with every problem found, in declaration order.
  class ShapeError < StandardError
    attr_reader :problems

    def initialize(problems)
      @problems = problems
      super(problems.empty? ? "the data does not fit the shape" : problems.first[:message])
    end
  end

  # tina4: ADR-0124 - shapes are declared, optional per route, never read from type hints.
  #
  # Shapes - outside data checked and converted (feature 143). A shape is a
  # model with no table, declared with the ORM's field DSL plus +shape_field+
  # for a nested shape and +list_field+ for a list (Tina4::Shapes::DSL):
  #
  #   class LineIn < Tina4::Shape
  #     string_field :product, required: true
  #     integer_field :quantity, required: true, min: 1
  #   end
  #
  #   class OrderIn < Tina4::Shape
  #     string_field :customer, required: true, max_length: 80
  #     list_field :lines, of: LineIn, required: true
  #   end
  #
  #   order = OrderIn.read({ "customer" => "Ada", "lines" => [{ "product" => "tea", "quantity" => "2" }] })
  #   order.lines[0].quantity   # 2, an Integer
  #   order.to_h                # plain hashes and arrays
  #
  # +read+ returns an instance of the shape, every declared field converted, or
  # raises Tina4::ShapeError whose +problems+ lists every problem found as
  # { field: "lines[0].quantity", message: "lines[0].quantity must be an integer" }.
  #
  # On a route, +.accepts(OrderIn)+ runs the same read after auth and the
  # before-middleware, right before the handler. Bad data gets the
  # VALIDATION_FAILED 400 envelope with the problems under +errors+ and the
  # handler never runs; good data is +request.data+, beside +request.body+,
  # which still holds what was sent.
  #
  # The conversion rules are the fixture's table (shapes_contract.json) and
  # live in Tina4::Shapes::Convert.
  class Shape
    extend Tina4::Shapes::DSL

    class << self
      # Return the clean data as an instance of this shape, or raise
      # Tina4::ShapeError with every problem.
      def read(data)
        if (data.is_a?(Hash) || data.is_a?(Array)) && Tina4::Shapes.too_deep?(data, Tina4::Shapes::MAX_DEPTH)
          raise Tina4::ShapeError, [{ field: "data",
                                      message: "data must be at most #{Tina4::Shapes::MAX_DEPTH} levels deep" }]
        end
        raise Tina4::ShapeError, [{ field: "data", message: "data must be an object" }] unless data.is_a?(Hash)

        problems = []
        clean = read_object(data, "", problems)
        raise Tina4::ShapeError, problems unless problems.empty?

        clean
      end

      # Read one object at +prefix+, adding to +problems+. Used by #read and
      # by the shapes nested in another.
      def read_object(data, prefix, problems)
        values = fields.to_h do |name, field|
          [name, read_field(data, name, field, Tina4::Shapes.join(prefix, name), problems)]
        end
        refuse_unknown_keys(data, prefix, problems) if refuse_unknown?
        new(values)
      end

      private

      # A field left out, or sent as "" on a whole-number, number or date
      # field, takes its default, or nil, or is "is required".
      def read_field(data, name, field, path, problems)
        key = data.key?(name) ? name : name.to_sym
        unless data.key?(key) && !Tina4::Shapes.left_blank?(field, data[key])
          return Tina4::Shapes.fresh(field.default) unless field.default.nil?

          Tina4::Shapes.problem(problems, path, "is required") if field.required
          return nil
        end
        Tina4::Shapes.read_value(field, data[key], path, problems)
      end

      def refuse_unknown_keys(data, prefix, problems)
        data.each_key do |key|
          next if fields.key?(key.to_s)

          path = Tina4::Shapes.join(prefix, key.to_s)
          Tina4::Shapes.problem(problems, path, "is not allowed")
        end
      end
    end

    def initialize(values = {})
      @values = values
    end

    # A field's clean value by name, a String or a Symbol.
    def [](name)
      @values[name.to_s]
    end

    # The clean data as plain hashes and arrays (dates stay Time), keyed by
    # field name as Symbols, the way an ORM model's to_h is.
    def to_h
      @values.to_h { |name, value| [name.to_sym, plain(value)] }
    end

    def to_json(*args)
      to_h.to_json(*args)
    end

    def ==(other)
      other.instance_of?(self.class) && other.to_h == to_h
    end
    alias eql? ==

    def hash
      [self.class, to_h].hash
    end

    def inspect
      "#<#{self.class.name || 'Tina4::Shape'} #{to_h.inspect}>"
    end

    private

    def plain(value)
      case value
      when Tina4::Shape then value.to_h
      when Array then value.map { |item| plain(item) }
      else value
      end
    end
  end
end
