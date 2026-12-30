# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "json"
require_relative "shapes/convert"

module Tina4
  # tina4: ADR-0124 - shapes are declared, optional per route, never read from type hints.
  #
  # Shapes - outside data checked and converted (feature 143). A shape is a
  # model with no table, declared with the ORM's field DSL plus +shape_field+
  # for a nested shape and +list_field+ for a list:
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
  module Shapes
    # Data nested deeper than this is refused before any field is read.
    MAX_DEPTH = 32

    # One declared field. +kind+ is :whole, :number, :yesno, :date, :text,
    # :shape (+of+ is the Shape class) or :list (+of+ is the item's Field).
    Field = Struct.new(:name, :kind, :of, :required, :default, :rules, keyword_init: true) do
      def scalar?
        !%i[shape list].include?(kind)
      end
    end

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
    def check_rules(field, value, path, problems)
      rules = field.rules
      blank = value.is_a?(String) && value.strip.empty?
      # Required text that is blank is "is required", and nothing else is said.
      if field.required && field.default.nil? && blank
        problem(problems, path, "is required")
        return value
      end
      if value.is_a?(String)
        problem(problems, path, "must be at least #{rules[:min_length]} characters") if rules[:min_length] && value.length < rules[:min_length]
        problem(problems, path, "must be at most #{rules[:max_length]} characters") if rules[:max_length] && value.length > rules[:max_length]
        problem(problems, path, "does not match the required format") if rules[:pattern] && !value.match?(rules[:pattern])
      end
      if value.is_a?(Numeric)
        problem(problems, path, "must be at least #{rules[:min]}") if rules[:min] && value < rules[:min]
        problem(problems, path, "must be at most #{rules[:max]}") if rules[:max] && value > rules[:max]
      end
      problem(problems, path, "must be one of #{rules[:choices].to_json}") if rules[:choices] && !rules[:choices].include?(value)
      value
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

    RULE_KEYS = %i[min max min_length max_length pattern choices].freeze

    def scalar_rules(name, rules)
      unknown = rules.keys - RULE_KEYS
      raise ArgumentError, "#{name}: unknown rule #{unknown.map(&:inspect).join(', ')}" unless unknown.empty?

      rules = rules.compact
      rules[:pattern] = Regexp.new(rules[:pattern]) if rules[:pattern].is_a?(String)
      rules
    end
  end

  # Raised by Tina4::Shape.read with every problem found, in declaration order.
  class ShapeError < StandardError
    attr_reader :problems

    def initialize(problems)
      @problems = problems
      super(problems.empty? ? "the data does not fit the shape" : problems.first[:message])
    end
  end

  # Base class for a shape. Declare fields with the class methods below.
  #
  # Call +refuse_unknown+ in the body to report a field the shape doesn't name
  # ("is_admin is not allowed") instead of dropping it quietly. The setting
  # belongs to this shape; shapes nested in it keep their own.
  class Shape
    class << self
      # The declared fields, name (String) => Tina4::Shapes::Field, in
      # declaration order. A subclass starts with its parent's.
      def fields
        @fields ||= superclass.respond_to?(:fields) ? superclass.fields.dup : {}
      end

      def refuse_unknown(value = true)
        @refuse_unknown = value ? true : false
      end

      # A subclass keeps its parent's setting unless it sets its own.
      def refuse_unknown?
        return @refuse_unknown unless @refuse_unknown.nil?

        superclass.respond_to?(:refuse_unknown?) && superclass.refuse_unknown?
      end

      def integer_field(name, required: false, default: nil, min: nil, max: nil, choices: nil)
        declare(name, :integer, required, default, min: min, max: max, choices: choices)
      end

      def float_field(name, required: false, default: nil, min: nil, max: nil, choices: nil)
        declare(name, :float, required, default, min: min, max: max, choices: choices)
      end
      alias_method :numeric_field, :float_field
      alias_method :decimal_field, :float_field

      def boolean_field(name, required: false, default: nil)
        declare(name, :boolean, required, default)
      end

      def datetime_field(name, required: false, default: nil)
        declare(name, :datetime, required, default)
      end
      alias_method :date_field, :datetime_field
      alias_method :timestamp_field, :datetime_field

      def string_field(name, required: false, default: nil, min_length: nil, max_length: nil, pattern: nil,
                       choices: nil)
        declare(name, :string, required, default,
                min_length: min_length, max_length: max_length, pattern: pattern, choices: choices)
      end
      alias_method :text_field, :string_field

      # A field holding one nested shape: shape_field :address, AddressIn
      def shape_field(name, shape, required: false)
        unless shape.is_a?(Class) && shape <= Tina4::Shape
          raise TypeError, "#{self.name}.#{name}: shape_field takes a Tina4::Shape class, not #{shape.inspect}"
        end

        add_field(Tina4::Shapes::Field.new(name: name.to_s, kind: :shape, of: shape, required: required,
                                           default: nil, rules: {}))
      end

      # A field holding a list: list_field :lines, of: LineIn, or
      # list_field :tags, of: :string, item: { max_length: 20 }. A +default+
      # ([] say) fills the field when it's left out, a fresh copy each time.
      def list_field(name, of:, required: false, default: nil, item: {})
        add_field(Tina4::Shapes::Field.new(name: name.to_s, kind: :list, required: required, default: default,
                                           of: Tina4::Shapes.item_field("#{self.name}.#{name}[]", of, item), rules: {}))
      end

      # A blob, JSON or point field can't be read from outside data, so a
      # shape refuses it when it's declared and no field is left unchecked.
      %i[blob_field json_field point_field foreign_key_field].each do |refused|
        define_method(refused) do |name, *_args, **_options|
          raise TypeError, "#{self.name}.#{name}: a #{refused} can't be read from outside data; use a whole " \
                           "number, number, yes/no, date or text field, a shape_field or a list_field"
        end
      end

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

      # Read one object at +prefix+, adding to +problems+. Used by #read and by
      # the shapes nested in another.
      def read_object(data, prefix, problems)
        values = {}
        fields.each do |name, field|
          path = Tina4::Shapes.join(prefix, name)
          key = data.key?(name) ? name : name.to_sym
          if !data.key?(key) || Tina4::Shapes.left_blank?(field, data[key])
            if field.default.nil?
              Tina4::Shapes.problem(problems, path, "is required") if field.required
              values[name] = nil
            else
              values[name] = Tina4::Shapes.fresh(field.default)
            end
          else
            values[name] = Tina4::Shapes.read_value(field, data[key], path, problems)
          end
        end
        refuse_unknown_keys(data, prefix, problems) if refuse_unknown?
        new(values)
      end

      private

      def refuse_unknown_keys(data, prefix, problems)
        data.each_key do |key|
          next if fields.key?(key.to_s)

          path = Tina4::Shapes.join(prefix, key.to_s)
          Tina4::Shapes.problem(problems, path, "is not allowed")
        end
      end

      def declare(name, type, required, default, **rules)
        field = Tina4::Shapes::Field.new(name: name.to_s, kind: Tina4::Shapes::SCALAR_TYPES.fetch(type), of: nil,
                                         required: required, default: default,
                                         rules: Tina4::Shapes.scalar_rules("#{self.name}.#{name}", rules))
        add_field(field)
      end

      def add_field(field)
        fields[field.name] = field
        # A reader per field, unless the name is a method every shape already
        # has (to_h, hash, class...); those are read with shape[:name].
        attr_name = field.name
        if attr_name.match?(/\A[a-z_][A-Za-z0-9_]*\z/) && !Tina4::Shape.method_defined?(attr_name)
          define_method(attr_name) { @values[attr_name] }
        end
        field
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
