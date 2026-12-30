# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require_relative "rules"

module Tina4
  module Shapes
    # tina4: ADR-0124 - how a shape is declared: the ORM's field DSL, by the
    # same names and rule spellings, plus shape_field and list_field. A
    # Tina4::Shape subclass extends this.
    module DSL
      # The declared fields, name (String) => Tina4::Shapes::Field, in
      # declaration order. A subclass starts with its parent's.
      def fields
        @fields ||= superclass.respond_to?(:fields) ? superclass.fields.dup : {}
      end

      # Report a field the shape doesn't name ("is_admin is not allowed")
      # instead of dropping it quietly. Nested shapes keep their own setting.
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
      alias numeric_field float_field
      alias decimal_field float_field

      def boolean_field(name, required: false, default: nil)
        declare(name, :boolean, required, default)
      end

      def datetime_field(name, required: false, default: nil)
        declare(name, :datetime, required, default)
      end
      alias date_field datetime_field
      alias timestamp_field datetime_field

      def string_field(name, required: false, default: nil, min_length: nil, max_length: nil, pattern: nil,
                       choices: nil)
        declare(name, :string, required, default,
                min_length: min_length, max_length: max_length, pattern: pattern, choices: choices)
      end
      alias text_field string_field

      # A field holding one nested shape: shape_field :address, AddressIn
      def shape_field(name, shape, required: false)
        unless shape.is_a?(Class) && shape <= Tina4::Shape
          raise TypeError, "#{self.name}.#{name}: shape_field takes a Tina4::Shape class, not #{shape.inspect}"
        end

        add_field(Field.new(name: name.to_s, kind: :shape, of: shape, required: required, default: nil, rules: {}))
      end

      # A field holding a list: list_field :lines, of: LineIn, or
      # list_field :tags, of: :string, item: { max_length: 20 }. A +default+
      # ([] say) fills the field when it's left out, a fresh copy each time.
      def list_field(name, of:, required: false, default: nil, item: {})
        add_field(Field.new(name: name.to_s, kind: :list, required: required, default: default, rules: {},
                            of: Shapes.item_field("#{self.name}.#{name}[]", of, item)))
      end

      # A blob, JSON, point or foreign-key field can't be read from outside
      # data, so a shape refuses it when it's declared and no field is left
      # unchecked.
      def refuse_kind(kind, name)
        raise TypeError, "#{self.name}.#{name}: a #{kind} can't be read from outside data; use a whole " \
                         "number, number, yes/no, date or text field, a shape_field or a list_field"
      end

      def blob_field(name, **) = refuse_kind(:blob_field, name)
      def json_field(name, **) = refuse_kind(:json_field, name)
      def point_field(name, **) = refuse_kind(:point_field, name)
      def foreign_key_field(name, **) = refuse_kind(:foreign_key_field, name)

      private

      def declare(name, type, required, default, **rules)
        add_field(Field.new(name: name.to_s, kind: SCALAR_TYPES.fetch(type), of: nil, required: required,
                            default: default, rules: Shapes.scalar_rules("#{self.name}.#{name}", rules)))
      end

      # A reader per field, unless the name is a method every shape already
      # has (to_h, hash, class...); those are read with shape[:name].
      def add_field(field)
        fields[field.name] = field
        reader = field.name
        if reader.match?(/\A[a-z_][A-Za-z0-9_]*\z/) && !Tina4::Shape.method_defined?(reader)
          define_method(reader) { @values[reader] }
        end
        field
      end
    end
  end
end
