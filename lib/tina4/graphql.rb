# frozen_string_literal: false
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "json"
require_relative "parse_json"

module Tina4
  # Lightweight, zero-dependency GraphQL implementation for Tina4 Ruby.
  # Mirrors the tina4php-graphql approach: custom recursive-descent parser,
  # depth-first executor, programmatic schema, and ORM auto-schema generation.

  # ─── Type System ──────────────────────────────────────────────────────

  class GraphQLType
    SCALARS = %w[String Int Float Boolean ID].freeze

    attr_reader :name, :kind, :fields, :description

    # kind: :scalar, :object, :list, :non_null, :input_object, :enum
    def initialize(name, kind = :object, fields: {}, of_type: nil, description: nil)
      @name = name
      @kind = kind.to_sym
      @fields = fields        # { field_name => { type:, args:, resolve:, description: } }
      @of_type = of_type      # wrapped type for list / non_null
      @description = description
    end

    def scalar?
      @kind == :scalar || SCALARS.include?(@name)
    end

    def list?
      @kind == :list
    end

    def non_null?
      @kind == :non_null
    end

    def of_type
      @of_type
    end

    # Parse a type string like "String", "String!", "[String]", "[Int!]!"
    def self.parse(type_str)
      type_str = type_str.to_s.strip
      if type_str.end_with?("!")
        inner = parse(type_str[0..-2])
        new(type_str, :non_null, of_type: inner)
      elsif type_str.start_with?("[") && type_str.end_with?("]")
        inner = parse(type_str[1..-2])
        new(type_str, :list, of_type: inner)
      elsif SCALARS.include?(type_str)
        new(type_str, :scalar)
      else
        new(type_str, :object)
      end
    end
  end

  # ─── Schema ───────────────────────────────────────────────────────────

  class GraphQLSchema
    attr_reader :types, :queries, :mutations

    def initialize
      @types = {}
      @queries = {}      # name => { type:, args:, resolve:, description: }
      @mutations = {}
      register_scalars
    end

    # add_type(name, fields) — parity with PHP/Python/Node
    # add_type(type_object)  — legacy Ruby form (type_object responds to .name)
    def add_type(name_or_type, fields = nil)
      if fields
        # New form: add_type("User", { "id" => "ID", "name" => "String" })
        @types[name_or_type] = fields
      else
        # Legacy form: add_type(GraphQLType.new(...))
        @types[name_or_type.name] = name_or_type
      end
    end

    def get_type(name)
      @types[name]
    end

    # Register a query field.
    # Cross-framework form: add_query(name, args, return_type, resolver)
    # Block form also accepted: add_query(name, args, return_type) { |root, args, ctx| ... }
    def add_query(name, args = {}, return_type = nil, resolver = nil, &block)
      resolve = resolver || block
      @queries[name] = { type: return_type, args: args, resolve: resolve }
    end

    # Register a mutation field.
    # Cross-framework form: add_mutation(name, args, return_type, resolver)
    # Block form also accepted: add_mutation(name, args, return_type) { |root, args, ctx| ... }
    def add_mutation(name, args = {}, return_type = nil, resolver = nil, &block)
      resolve = resolver || block
      @mutations[name] = { type: return_type, args: args, resolve: resolve }
    end

    # ── ORM Auto-Schema ──────────────────────────────────────────────────
    # Generates GraphQL types + CRUD queries/mutations from a Tina4::ORM subclass.
    #
    #   schema.from_orm(User)
    #
    # Creates:
    #   Query:    user(id), users(limit, offset)
    #   Mutation: createUser(input), updateUser(id, input), deleteUser(id)
    def from_orm(klass)
      model_name  = klass.name.split("::").last
      type_name   = model_name
      table_lower = model_name.gsub(/([A-Z])/, '_\1').sub(/\A_/, "").downcase
      plural      = "#{table_lower}s"

      # Build GraphQL object type from ORM field definitions
      gql_fields = {}
      pk_field = nil

      if klass.respond_to?(:field_definitions)
        klass.field_definitions.each do |fname, fdef|
          # The primary key is an ID whatever its column type, as in the
          # Python master (and PHP/Node): an integer key used to come out as
          # Int, so a client query naming the type differed per framework.
          gql_type = fdef[:primary_key] ? "ID" : ruby_field_to_gql(fdef[:type] || :string)
          gql_fields[fname.to_s] = { type: gql_type }
          pk_field = fname.to_s if fdef[:primary_key]
        end
      end

      pk_field ||= "id"
      gql_fields[pk_field] ||= { type: "ID" }

      obj_type = GraphQLType.new(type_name, :object, fields: gql_fields)
      add_type(obj_type)

      # Input type for create/update
      input_fields = gql_fields.reject { |k, _| k == pk_field }
      input_type = GraphQLType.new("#{type_name}Input", :input_object, fields: input_fields)
      add_type(input_type)

      # ── Queries ──

      # Single record: user(id: ID!): User
      # The row an ID argument addresses, or nil. The ID is bound, never
      # interpolated, and a non-integer ID on an integer key addresses nothing.
      find_addressed = lambda do |raw_id|
        pk_value = klass.respond_to?(:coerce_primary_key) ? klass.coerce_primary_key(raw_id) : raw_id
        pk_value.nil? ? nil : klass.find_by_id(pk_value)
      end

      add_query(table_lower, { pk_field => { type: "ID!" } }, type_name) do |_root, args, _ctx|
        find_addressed.call(args[pk_field])&.to_hash
      end

      # List: users(limit: Int, offset: Int): [User]
      add_query(plural, { "limit" => { type: "Int" }, "offset" => { type: "Int" } }, "[#{type_name}]") do |_root, args, _ctx|
        limit  = args["limit"] || 100
        offset = args["offset"] || 0
        result = klass.all(limit: limit, offset: offset)
        result.respond_to?(:to_array) ? result.to_array : Array(result).map { |r| r.respond_to?(:to_hash) ? r.to_hash : r }
      end

      # ── Mutations ──

      # Create
      add_mutation("create#{model_name}", { "input" => { type: "#{type_name}Input!" } }, type_name) do |_root, args, _ctx|
        record = klass.create(args["input"] || {})
        record.respond_to?(:to_hash) ? record.to_hash : record
      end

      # Update
      add_mutation("update#{model_name}", { pk_field => { type: "ID!" }, "input" => { type: "#{type_name}Input!" } }, type_name) do |_root, args, _ctx|
        record = find_addressed.call(args[pk_field])
        # `next`, not `return`: this block outlives from_orm, so a `return` here
        # raised LocalJumpError (an internal error) for a non-matching id.
        next nil unless record
        (args["input"] || {}).each { |k, v| record.send(:"#{k}=", v) if record.respond_to?(:"#{k}=") }
        record.save
        record.to_hash
      end

      # Delete
      add_mutation("delete#{model_name}", { pk_field => { type: "ID!" } }, "Boolean") do |_root, args, _ctx|
        record = find_addressed.call(args[pk_field])
        next false unless record
        record.delete
        true
      end
    end

    private

    def register_scalars
      GraphQLType::SCALARS.each do |s|
        @types[s] = GraphQLType.new(s, :scalar)
      end
    end

    def ruby_field_to_gql(field_type)
      case field_type.to_s.downcase
      when "integer", "int"           then "Int"
      when "float", "double", "decimal", "numeric" then "Float"
      when "boolean", "bool"          then "Boolean"
      when "string", "text", "varchar" then "String"
      when "datetime", "date", "timestamp" then "String"
      when "blob", "binary"           then "String"
      when "json", "jsonb"            then "String"
      else "String"
      end
    end
  end

  # ─── Parser (recursive descent) ──────────────────────────────────────

  class GraphQLParser
    Token = Struct.new(:type, :value, :pos)

    # Only the literal values are lexed apart from names. GraphQL has no
    # reserved words: query, mutation, fragment and on are ordinary Names that
    # mean something only where the grammar asks for them (a definition's
    # first word, the type condition after `...` or a fragment's name), so a
    # field, argument or variable may be called `on` (parity with the Python
    # master, which lexes them as NAME).
    KEYWORDS = %w[true false null].freeze

    def initialize(source)
      @source = source
      @tokens = tokenize(source)
      @pos = 0
      # F2: bound the parser's own recursion. A deeply nested query
      # ("{a{a{a...}}}") otherwise recurses in parse_selection_set until Ruby
      # raises SystemStackError — which is NOT a StandardError, so the public
      # execute's `rescue => e` misses it and it escapes as a 500. Raising a
      # GraphQLError (a StandardError) at the depth bound keeps it caught and
      # returned as a clean GraphQL error. Reuses TINA4_GRAPHQL_MAX_DEPTH.
      @depth = 0
      @max_depth = Integer(ENV.fetch("TINA4_GRAPHQL_MAX_DEPTH", "50"), exception: false) || 50
    end

    def parse
      document = { kind: :document, definitions: [] }
      while current
        document[:definitions] << parse_definition
      end
      document
    end

    private

    # ── Tokenizer ──

    def tokenize(src)
      tokens = []
      i = 0
      while i < src.length
        ch = src[i]

        # Skip whitespace. Commas are insignificant in GraphQL (spec 2.1.7) and
        # are skipped with it; emitting them as punctuation made every
        # comma-separated argument or field list a parse error.
        if ch =~ /\s/ || ch == ","
          i += 1
          next
        end

        # Skip comments
        if ch == "#"
          i += 1 while i < src.length && src[i] != "\n"
          next
        end

        # Punctuation
        if "{}()[]!:=@$".include?(ch)
          tokens << Token.new(:punct, ch, i)
          i += 1
          next
        end

        # Spread operator
        if ch == "." && src[i + 1] == "." && src[i + 2] == "."
          tokens << Token.new(:spread, "...", i)
          i += 3
          next
        end

        # String
        if ch == '"'
          str, i = read_string(src, i)
          tokens << Token.new(:string, str, i)
          next
        end

        # Number
        if ch =~ /[\d\-]/
          num, i = read_number(src, i)
          tokens << Token.new(:number, num, i)
          next
        end

        # Name / keyword
        if ch =~ /[a-zA-Z_]/
          name = ""
          while i < src.length && src[i] =~ /[a-zA-Z0-9_]/
            name << src[i]
            i += 1
          end
          type = KEYWORDS.include?(name) ? :keyword : :name
          tokens << Token.new(type, name, i - name.length)
          next
        end

        i += 1 # skip unknown
      end
      tokens
    end

    def read_string(src, i)
      i += 1 # skip opening quote
      str = ""
      while i < src.length && src[i] != '"'
        if src[i] == "\\"
          i += 1
          case src[i]
          when "n" then str << "\n"
          when "t" then str << "\t"
          when '"' then str << '"'
          when "\\" then str << "\\"
          else str << src[i].to_s
          end
        else
          str << src[i]
        end
        i += 1
      end
      i += 1 # skip closing quote
      [str, i]
    end

    def read_number(src, i)
      start = i
      i += 1 if src[i] == "-"
      i += 1 while i < src.length && src[i] =~ /[\d.eE+\-]/
      [src[start...i], i]
    end

    # ── Token helpers ──

    def current
      @tokens[@pos]
    end

    def peek(offset = 0)
      @tokens[@pos + offset]
    end

    def advance
      tok = @tokens[@pos]
      @pos += 1
      tok
    end

    def expect(type, value = nil)
      tok = current
      if tok.nil?
        raise GraphQLError, "Unexpected end of query, expected #{type} #{value}"
      end
      if tok.type != type || (value && tok.value != value)
        raise GraphQLError, "Expected #{type} '#{value}' at position #{tok.pos}, got #{tok.type} '#{tok.value}'"
      end
      advance
    end

    def match(type, value = nil)
      tok = current
      return nil unless tok
      return nil unless tok.type == type
      return nil if value && tok.value != value
      advance
    end

    # ── Parse rules ──

    def parse_definition
      tok = current
      if tok.nil?
        raise GraphQLError, "Unexpected end of input"
      end

      if tok.type == :name && tok.value == "fragment"
        return parse_fragment
      end

      if tok.type == :name && (tok.value == "query" || tok.value == "mutation")
        return parse_operation
      end

      # Shorthand query (just a selection set)
      if tok.type == :punct && tok.value == "{"
        return { kind: :operation, operation: :query, name: nil, variables: [], selection_set: parse_selection_set }
      end

      raise GraphQLError, "Unexpected token '#{tok.value}' at position #{tok.pos}"
    end

    def parse_operation
      op = advance.value.to_sym  # :query or :mutation
      name = match(:name)&.value

      variables = []
      if current&.value == "("
        variables = parse_variable_definitions
      end

      selection_set = parse_selection_set

      { kind: :operation, operation: op, name: name, variables: variables, selection_set: selection_set }
    end

    def parse_variable_definitions
      expect(:punct, "(")
      vars = []
      until current&.value == ")"
        expect(:punct, "$")
        vname = expect(:name).value
        expect(:punct, ":")
        vtype = parse_type_ref
        default = nil
        if match(:punct, "=")
          default = parse_value
        end
        vars << { name: vname, type: vtype, default: default }
      end
      expect(:punct, ")")
      vars
    end

    def parse_type_ref
      if match(:punct, "[")
        inner = parse_type_ref
        expect(:punct, "]")
        type_str = "[#{inner}]"
      else
        type_str = expect(:name).value
      end
      type_str += "!" if match(:punct, "!")
      type_str
    end

    def parse_selection_set
      @depth += 1
      if @max_depth.positive? && @depth > @max_depth
        @depth -= 1
        raise GraphQLError, "Query exceeds maximum depth of #{@max_depth}"
      end
      begin
        parse_selection_set_inner
      ensure
        @depth -= 1
      end
    end

    def parse_selection_set_inner
      expect(:punct, "{")
      selections = []
      until current&.value == "}"

        if current&.type == :spread
          selections << parse_fragment_spread
        else
          selections << parse_field
        end
      end
      expect(:punct, "}")
      selections
    end

    def parse_field
      name_tok = expect(:name)
      field_name = name_tok.value
      alias_name = nil

      # Check for alias: alias: fieldName
      if current&.value == ":"
        advance
        alias_name = field_name
        field_name = expect(:name).value
      end

      arguments = {}
      if current&.value == "("
        arguments = parse_arguments
      end

      # Directives (@skip, @include, @auth, @role, @guest, ...) appear after the
      # field's arguments and before its selection set. Without parsing them the
      # executor's check_directives never fires — @skip/@include are silently
      # ignored. Each directive is { name:, arguments: } to match check_directives.
      directives = parse_directives

      selection_set = nil
      if current&.value == "{"
        selection_set = parse_selection_set
      end

      { kind: :field, name: field_name, alias: alias_name, arguments: arguments, directives: directives, selection_set: selection_set }
    end

    # Parse a run of leading @directive(args) tokens into an array of
    # { name:, arguments: } hashes (the shape GraphQLExecutor#check_directives
    # consumes). Returns [] when no directive is present.
    def parse_directives
      directives = []
      while current && current.type == :punct && current.value == "@"
        advance # consume '@'
        name = expect(:name).value
        args = {}
        args = parse_arguments if current&.value == "("
        directives << { name: name, arguments: args }
      end
      directives
    end

    def parse_arguments
      expect(:punct, "(")
      args = {}
      until current&.value == ")"
        arg_name = expect(:name).value
        expect(:punct, ":")
        args[arg_name] = parse_value
      end
      expect(:punct, ")")
      args
    end

    def parse_value
      tok = current
      case tok.type
      when :string
        advance
        tok.value
      when :number
        advance
        tok.value.include?(".") ? tok.value.to_f : tok.value.to_i
      when :keyword
        advance
        case tok.value
        when "true"  then true
        when "false" then false
        when "null"  then nil
        else tok.value
        end
      when :name
        # Enum value
        advance
        tok.value
      when :punct
        if tok.value == "["
          parse_list_value
        elsif tok.value == "{"
          parse_object_value
        elsif tok.value == "$"
          advance
          { kind: :variable, name: expect(:name).value }
        else
          raise GraphQLError, "Unexpected '#{tok.value}' in value at position #{tok.pos}"
        end
      else
        raise GraphQLError, "Unexpected token type #{tok.type} at position #{tok.pos}"
      end
    end

    def parse_list_value
      expect(:punct, "[")
      items = []
      until current&.value == "]"
        items << parse_value
      end
      expect(:punct, "]")
      items
    end

    def parse_object_value
      expect(:punct, "{")
      obj = {}
      until current&.value == "}"
        key = expect(:name).value
        expect(:punct, ":")
        obj[key] = parse_value
      end
      expect(:punct, "}")
      obj
    end

    def parse_fragment_spread
      expect(:spread)
      if current&.type == :name && current&.value == "on"
        # Inline fragment
        advance
        type_name = expect(:name).value
        selection_set = parse_selection_set
        { kind: :inline_fragment, on: type_name, selection_set: selection_set }
      else
        name = expect(:name).value
        { kind: :fragment_spread, name: name }
      end
    end

    def parse_fragment
      expect(:name, "fragment")
      name = expect(:name).value
      expect(:name, "on")
      type_name = expect(:name).value
      selection_set = parse_selection_set
      { kind: :fragment, name: name, on: type_name, selection_set: selection_set }
    end
  end

  # ─── Executor ─────────────────────────────────────────────────────────

  class GraphQLExecutor
    # max_depth bounds selection-set nesting (DoS / stack-overflow guard).
    # Threaded down from the owning GraphQL instance; <= 0 disables the guard.
    attr_accessor :max_depth, :max_nodes

    def initialize(schema, max_depth: 50, max_nodes: 1000, field_resolvers: {})
      @schema = schema
      @max_depth = max_depth
      # The owning GraphQL instance's type-field resolvers (type => field =>
      # resolver), shared, not copied, so a later registration is seen. A field
      # with one registered counts as declared on its type.
      @field_resolvers = field_resolvers
      # F2: maximum expanded selection nodes per query. The depth guard bounds
      # NESTING but not WIDTH — a fragment bomb stays shallow while expanding to
      # millions of fields, and an alias explosion is not deep at all. This
      # budget bounds the expanded selection tree (fragments expanded, each
      # alias counted) so both are rejected before any resolver runs.
      @max_nodes = max_nodes
    end

    # F2: count the expanded selection nodes, aborting past max_nodes. Fragment
    # spreads are expanded (so a fragment bomb is counted, not the small
    # unexpanded document) and every field — including each alias — counts once.
    # Capped by max_nodes and by the depth cap, so a circular fragment trips the
    # budget instead of looping and the check can never cost more than the budget.
    def query_complexity(selections, fragments, depth, count)
      depth_cap = (@max_depth && @max_depth.positive?) ? @max_depth : 1000
      return count if depth > depth_cap

      selections.each do |sel|
        count += 1
        return count if count > @max_nodes

        case sel[:kind]
        when :fragment_spread
          frag = fragments[sel[:name]]
          count = query_complexity(frag[:selection_set], fragments, depth + 1, count) if frag
        when :inline_fragment
          count = query_complexity(sel[:selection_set] || [], fragments, depth + 1, count)
        else
          count = query_complexity(sel[:selection_set], fragments, depth + 1, count) if sel[:selection_set]
        end
        return count if count > @max_nodes
      end
      count
    end

    def execute(document, variables: {}, context: {}, operation_name: nil, allow_mutations: true)
      # Collect fragments
      fragments = {}
      operations = []

      document[:definitions].each do |defn|
        case defn[:kind]
        when :fragment
          fragments[defn[:name]] = defn
        when :operation
          operations << defn
        end
      end

      # Pick the operation
      operation = if operation_name
                    operations.find { |op| op[:name] == operation_name }
                  elsif operations.length == 1
                    operations.first
                  else
                    raise GraphQLError, "Must provide operation name when multiple operations exist"
                  end

      raise GraphQLError, "Unknown operation: #{operation_name}" unless operation

      # F2: reject an over-complex query (fragment bomb / alias explosion) before
      # any resolver runs.
      over_complex = complexity_rejection(operation, fragments)
      return over_complex if over_complex

      # Resolve variables
      resolved_vars = resolve_variables(operation[:variables], variables)

      # F4 (CSRF): a mutation must never run over a GET. A cross-site GET (an
      # <img>/<script> src, a pre-rendered link) carries the victim's cookies
      # and would otherwise trigger a state change. The GET handler passes
      # allow_mutations: false; POST (which a browser cannot cross-site forge
      # with a JSON content-type without a CORS preflight) still allows them.
      if operation[:operation] == :mutation && !allow_mutations
        raise GraphQLError, "Mutations are not allowed over GET"
      end

      # Choose root fields
      root_fields = case operation[:operation]
                    when :query    then @schema.queries
                    when :mutation then @schema.mutations
                    else raise GraphQLError, "Unsupported operation: #{operation[:operation]}"
                    end

      invalid = validate_operation(operation[:selection_set], root_fields, fragments)
      return { "data" => nil, "errors" => invalid } unless invalid.empty?

      # Execute selection set
      data = {}
      errors = []

      # Top-level selections start at depth 1. Depth is incremented on every
      # recursive entry (sub-selections, fragment spreads, inline fragments) so
      # an over-deep query OR a circular fragment is caught before the
      # interpreter stack overflows.
      operation[:selection_set].each do |selection|
        resolve_selection(selection, root_fields, nil, resolved_vars, context, fragments, data, errors, 1)
      end

      result = { "data" => data }
      result["errors"] = errors unless errors.empty?
      result
    end

    private

    # The response for a query past the F2 node budget, or nil.
    def complexity_rejection(operation, fragments)
      return nil unless @max_nodes && @max_nodes.positive?
      return nil if query_complexity(operation[:selection_set], fragments, 1, 0) <= @max_nodes

      { "data" => nil, "errors" => [{ "message" => "Query exceeds maximum complexity of #{@max_nodes} nodes" }] }
    end

    # ── Validation (GraphQL spec 5.3.1 and 5.3.3) ──────────────────────
    #
    # Every selection is checked against the type it is made on before any
    # resolver runs. Together the two rules keep a response to the fields the
    # schema declares, whatever the resolver returns:
    #   * a field must be declared on its type. A resolver may return whole
    #     rows (`db.fetch("SELECT * ...")`), and a client could otherwise name
    #     any column a row holds, a password hash the type leaves out included;
    #   * a field whose type is an object type needs a selection set. Without
    #     one the resolver's value was sent whole, every column included.
    # The root fields are the operation's queries or mutations, and an unknown
    # root field is not an error here (it resolves to null, as before). A type
    # the schema does not declare is not checked, and a field with a type
    # resolver registered for it counts as declared. Same rules and wording as
    # graphql-js, tina4-python, tina4-php and tina4-nodejs.
    def validate_operation(selections, root_fields, fragments)
      roots = root_fields.to_h { |name, config| [name.to_s, config[:type]] }
      validate_selections(selections, roots, nil, fragments, 1)
    end

    # `fields` maps the names declared on `type_name` to their declarations;
    # `type_name` is nil at the root.
    def validate_selections(selections, fields, type_name, fragments, depth)
      depth_cap = (@max_depth && @max_depth.positive?) ? @max_depth : 1000
      return [] if depth > depth_cap

      selections.flat_map do |sel|
        if sel[:kind] == :field
          validate_field(sel, fields, type_name, fragments, depth)
        else
          validate_fragment(sel, fields, type_name, fragments, depth)
        end
      end
    end

    # A fragment's selections are checked against its type condition, or the
    # enclosing type when that condition names no declared object type.
    def validate_fragment(sel, fields, type_name, fragments, depth)
      frag = sel[:kind] == :fragment_spread ? fragments[sel[:name]] : sel
      return [] unless frag # the executor skips a missing fragment

      on_fields = type_name && object_type_fields(frag[:on])
      if on_fields
        validate_selections(frag[:selection_set] || [], on_fields, frag[:on], fragments, depth + 1)
      else
        validate_selections(frag[:selection_set] || [], fields, type_name, fragments, depth + 1)
      end
    end

    def validate_field(sel, fields, type_name, fragments, depth)
      name = sel[:name]
      return [] if name == "__typename"

      key = declared_key(fields, name)
      return undeclared_field_errors(name, type_name) if key.nil?

      declared = declared_type(fields[key]).to_s
      child = declared.delete("[]!").strip
      child_fields = object_type_fields(child)
      return [] unless child_fields

      if sel[:selection_set].nil? || sel[:selection_set].empty?
        return [{ "message" => "Field \"#{name}\" of type \"#{declared}\" must have a selection of subfields." }]
      end
      validate_selections(sel[:selection_set], child_fields, child, fragments, depth + 1)
    end

    def undeclared_field_errors(name, type_name)
      return [] if type_name.nil? || @field_resolvers.dig(type_name, name)

      [{ "message" => "Cannot query field \"#{name}\" on type \"#{type_name}\"." }]
    end

    # The key a field is declared under (String or Symbol), or nil.
    def declared_key(fields, name)
      return name if fields.key?(name)

      name.to_sym if fields.key?(name.to_sym)
    end

    # The type of a field declaration: a bare type string or { type: ... }.
    def declared_type(declaration)
      declaration.is_a?(Hash) ? (declaration[:type] || declaration["type"]) : declaration
    end

    # The declared fields of an object type in the schema, or nil when the
    # schema declares no object type by that name (a scalar, an enum, or a
    # type it does not know).
    def object_type_fields(type_name)
      type = @schema.types[type_name]
      case type
      when Hash then type
      when GraphQLType then type.kind == :object && !type.scalar? ? type.fields : nil
      end
    end

    def resolve_selection(selection, fields, parent, variables, context, fragments, data, errors, depth = 1)
      # Depth guard — append a structured error and stop recursing this branch.
      if @max_depth && @max_depth > 0 && depth > @max_depth
        errors << { "message" => "Query exceeds maximum depth of #{@max_depth}" }
        return
      end

      case selection[:kind]
      when :field
        resolve_field(selection, fields, parent, variables, context, fragments, data, errors, depth)
      when :fragment_spread
        frag = fragments[selection[:name]]
        if frag
          frag[:selection_set].each do |sel|
            resolve_selection(sel, fields, parent, variables, context, fragments, data, errors, depth + 1)
          end
        end
      when :inline_fragment
        selection[:selection_set].each do |sel|
          resolve_selection(sel, fields, parent, variables, context, fragments, data, errors, depth + 1)
        end
      end
    end

    def resolve_field(selection, fields, parent, variables, context, fragments, data, errors, depth = 1)
      field_name = selection[:name]
      output_name = selection[:alias] || field_name

      # Check directives (@skip, @include, @auth, @role, @guest)
      return unless check_directives(selection[:directives] || [], variables, context)

      # Resolve arguments (substitute variables)
      args = resolve_args(selection[:arguments], variables)

      field_def = fields[field_name]

      # Input validation
      if field_def && field_def[:args]
        validation_errors = validate_args(args, field_def[:args], field_name)
        if validation_errors.any?
          errors.concat(validation_errors)
          data[output_name] = nil
          return
        end
      end

      begin
        if field_def && field_def[:resolve]
          # Inject sub-selections into context for DataLoader/eager-loading
          ctx = context.merge("__selections" => (selection[:selection_set] || []))
          value = field_def[:resolve].call(parent, args, ctx)
        elsif parent.is_a?(Hash)
          value = parent[field_name] || parent[field_name.to_sym]
        else
          value = nil
        end

        # Recurse into nested selections
        value = selectable(value)
        if selection[:selection_set] && value
          if value.is_a?(Array)
            data[output_name] = value.map do |item|
              item = selectable(item)
              nested = {}
              sub_fields = item.is_a?(Hash) ? item_fields(item) : {}
              selection[:selection_set].each do |sel|
                resolve_selection(sel, sub_fields, item, variables, context, fragments, nested, errors, depth + 1)
              end
              nested
            end
          elsif value.is_a?(Hash)
            nested = {}
            sub_fields = item_fields(value)
            selection[:selection_set].each do |sel|
              resolve_selection(sel, sub_fields, value, variables, context, fragments, nested, errors, depth + 1)
            end
            data[output_name] = nested
          else
            data[output_name] = value
          end
        else
          data[output_name] = coerce_value(value)
        end
      rescue => e
        # Log the real cause; only surface the detail to the client in debug
        # mode — a resolver exception can carry internal state (DB errors,
        # credentials) that must not leak. Mirrors the Python master.
        Tina4::Log.error("GraphQL resolver '#{field_name}' failed: #{e.message}")
        detail = Tina4::Env.is_truthy(ENV["TINA4_DEBUG"]) ? e.message : "Internal server error"
        errors << { "message" => detail, "path" => [output_name] }
        data[output_name] = nil
      end
    end

    # Build field resolvers from a hash (for nested object access)
    def item_fields(hash)
      result = {}
      # The value itself, not `hash[k] || hash[k.to_sym]`: that turned a
      # stored false into null.
      hash.each do |k, v|
        result[k.to_s] = { resolve: ->(_p, _a, _c) { v } }
      end
      result
    end

    # The value a selection set is applied to. A resolver may hand back what
    # the framework's own calls return: a Tina4::DatabaseResult (`db.fetch`),
    # a Tina4::ModelCollection (`Model.all`, `Model.where`, an Array of
    # records) or an ORM record (`Model.find_by_id`, `Model.create`). A result
    # becomes its rows and a record its fields, so only the selected fields
    # are returned. Before, a DatabaseResult or a record was passed through
    # whole, every column included, and a collection's records resolved every
    # field to null.
    def selectable(value)
      case value
      when Tina4::DatabaseResult then value.to_array
      when Tina4::ORM then value.to_hash
      else value
      end
    end

    # Check directives: @skip, @include, @auth, @role, @guest.
    # Returns true if the field should be included.
    def check_directives(directives, variables, context = {})
      directives.each do |d|
        val = d[:arguments]&.dig("if")
        val = variables[val[:name]] if val.is_a?(Hash) && val[:kind] == :variable

        return false if d[:name] == "skip" && val
        return false if d[:name] == "include" && !val

        # Auth: @auth — requires authenticated user
        return false if d[:name] == "auth" && !context["user"]

        # Auth: @role(role: "admin") — requires specific role
        if d[:name] == "role"
          required = d[:arguments]&.dig("role")
          user = context["user"]
          actual = user.is_a?(Hash) ? (user["role"] || user[:role]) : nil
          actual ||= context["role"]
          return false if required.nil? || actual != required
        end

        # Auth: @guest — only for unauthenticated
        return false if d[:name] == "guest" && context["user"]
      end
      true
    end

    # The items of a list argument that do not fit its item type.
    def list_item_errors(arg_name, items, declared_type, base_type, field_name)
      items.each_with_index.filter_map do |item, i|
        next if item.nil? ? declared_type !~ /!\s*\]/ : coerce_check(item, base_type)

        argument_error("Argument '#{arg_name}[#{i}]' on field '#{field_name}' expected #{base_type}, got #{item.class}", field_name)
      end
    end

    # Validate resolved args against declared types.
    def validate_args(args, arg_configs, field_name)
      arg_configs.flat_map do |arg_name, declared|
        # Parsed arguments carry String keys; a schema may name them by Symbol.
        value = args.key?(arg_name) ? args[arg_name] : args[arg_name.to_s]
        argument_errors(arg_name, value, argument_type(declared), field_name)
      end
    end

    # An argument is declared either as a bare type ("Int!") or as a hash
    # ({ type: "Int!" }, the form from_orm and the docs use). Read the type out of
    # the hash: its to_s never matched a type name, so every hash-declared argument
    # skipped both the required and the type check.
    def argument_type(declared)
      declared = declared[:type] || declared["type"] if declared.is_a?(Hash)
      declared.to_s
    end

    def argument_errors(arg_name, value, declared_type, field_name)
      base_type = declared_type.gsub(/[!\[\]]/, "").strip
      if value.nil? || value == ""
        return [argument_error("Argument '#{arg_name}' on field '#{field_name}' is required (type: #{declared_type})", field_name)] if declared_type.end_with?("!")
        return [] if value.nil?
      end
      # A list argument checks each item against the item type, as the Python
      # master does; the list itself is not a scalar.
      return list_item_errors(arg_name, value, declared_type, base_type, field_name) if declared_type.start_with?("[") && value.is_a?(Array)
      return [] if coerce_check(value, base_type)

      [argument_error("Argument '#{arg_name}' on field '#{field_name}' expected type #{base_type}, got #{value.class}", field_name)]
    end

    def argument_error(message, field_name)
      { "message" => message, "path" => [field_name] }
    end

    def coerce_check(value, type_name)
      case type_name
      when "String", "ID"
        value.is_a?(String) || value.is_a?(Numeric) || value.is_a?(Symbol)
      when "Int"
        return false if value.is_a?(TrueClass) || value.is_a?(FalseClass)
        value.is_a?(Integer) || (value.is_a?(String) && value.match?(/\A-?\d+\z/))
      when "Float"
        return false if value.is_a?(TrueClass) || value.is_a?(FalseClass)
        value.is_a?(Numeric) || (value.is_a?(String) && value.match?(/\A-?\d+(\.\d+)?\z/))
      when "Boolean"
        value.is_a?(TrueClass) || value.is_a?(FalseClass) || [0, 1, "true", "false"].include?(value)
      else
        true
      end
    end

    def resolve_args(args, variables)
      return {} unless args
      resolved = {}
      args.each do |key, val|
        resolved[key] = resolve_value(val, variables)
      end
      resolved
    end

    def resolve_value(val, variables)
      if val.is_a?(Hash) && val[:kind] == :variable
        variables[val[:name]]
      elsif val.is_a?(Hash)
        val.transform_values { |v| resolve_value(v, variables) }
      elsif val.is_a?(Array)
        val.map { |v| resolve_value(v, variables) }
      else
        val
      end
    end

    def resolve_variables(var_defs, provided)
      result = {}
      (var_defs || []).each do |vd|
        name = vd[:name]
        result[name] = provided.key?(name) ? provided[name] : vd[:default]
      end
      # Also include any extra provided variables
      provided.each { |k, v| result[k.to_s] = v unless result.key?(k.to_s) }
      result
    end

    def coerce_value(val)
      case val
      when Time, Date then val.iso8601
      when Symbol then val.to_s
      else val
      end
    end
  end

  # ─── Error class ──────────────────────────────────────────────────────

  class GraphQLError < StandardError; end

  # ─── Main GraphQL class ──────────────────────────────────────────────

  class GraphQL
    attr_reader :schema

    # Maximum selection-set nesting depth (DoS / stack-overflow guard).
    # Read from TINA4_GRAPHQL_MAX_DEPTH (default 50; <= 0 disables). Exposed so
    # tests/app code can override it; the writer keeps the executor in sync.
    attr_reader :max_depth

    def max_depth=(value)
      @max_depth = value
      @executor&.max_depth = value
    end

    # F2 complexity budget — see GraphQLExecutor#max_nodes. Writer keeps the
    # executor in sync so tests/app code can override it.
    attr_reader :max_nodes

    def max_nodes=(value)
      @max_nodes = value
      @executor&.max_nodes = value
    end

    # Class-level toggle for ORM auto-schema generation. Defaults to true,
    # can be disabled via TINA4_GRAPHQL_AUTO_SCHEMA=false. Initializers and
    # user app code can branch on this before calling `schema.from_orm(...)`.
    def self.auto_schema_enabled?
      val = ENV.fetch("TINA4_GRAPHQL_AUTO_SCHEMA", "true").to_s.strip.downcase
      !%w[false 0 no off].include?(val)
    end

    # ── Class-level resolver registry — 3.13.1 ────────────────────────
    #
    # Resolvers registered via Tina4::GraphQL.resolve("Type", "field")
    # accumulate here BEFORE any GraphQL instance exists. When `new` runs,
    # the instance drains the registry into its schema. This is what makes
    # the documented decorator-style pattern work at app-startup time:
    # modules `Tina4::GraphQL.resolve(...)` at load time and register
    # before the singleton is even constructed. Cross-framework parity
    # with Python @GraphQL.resolve and PHP GraphQL::resolve.
    @class_resolvers = {}
    @default_instance = nil

    class << self
      attr_accessor :default_instance

      def class_resolvers
        @class_resolvers ||= {}
      end

      # Decorator-style resolver registration.
      #
      #     Tina4::GraphQL.resolve("Query", "products") do |root, args, ctx|
      #       Product.all
      #     end
      #
      #     Tina4::GraphQL.resolve("Mutation", "createProduct") do |root, args, ctx|
      #       Product.create(args["input"])
      #     end
      #
      #     Tina4::GraphQL.resolve("Product", "reviews") do |product, args, ctx|
      #       Review.where("product_id = ?", [product["id"]])
      #     end
      #
      # Resolvers registered before any GraphQL instance accumulate in a
      # class-level registry. new GraphQL drains them into its schema.
      # Resolvers registered after .default_instance is set wire into
      # the live schema immediately.
      def resolve(type_name, field_name, &block)
        class_resolvers[type_name] ||= {}
        class_resolvers[type_name][field_name] = block

        # If a default instance is active, attach immediately so post-startup
        # registrations take effect without re-instantiation.
        if @default_instance
          @default_instance.send(:attach_resolver, type_name, field_name, block)
        end
        block
      end

      # Test-only — clear the class-level registry. Used by parity tests
      # to avoid bleed-over between cases.
      def _clear_class_resolvers!
        @class_resolvers = {}
        @default_instance = nil
      end
    end

    def initialize(schema = nil)
      @schema = schema || GraphQLSchema.new
      # Maximum selection-set nesting depth. A deeply nested query (or a
      # circular fragment) would otherwise recurse without bound — a classic
      # GraphQL DoS / stack-overflow vector. Default 50 is far beyond any
      # legitimate query; TINA4_GRAPHQL_MAX_DEPTH <= 0 disables the guard.
      @max_depth = Integer(ENV.fetch("TINA4_GRAPHQL_MAX_DEPTH", "50"), exception: false) || 50
      # F2: expanded-node (complexity) budget — bounds query WIDTH (fragment
      # bombs, alias explosions), which the depth guard does not.
      @max_nodes = Integer(ENV.fetch("TINA4_GRAPHQL_MAX_NODES", "1000"), exception: false) || 1000
      @field_resolvers = {}
      @executor = GraphQLExecutor.new(@schema, max_depth: @max_depth, max_nodes: @max_nodes,
                                               field_resolvers: @field_resolvers)

      # Drain any resolvers registered via the class-level GraphQL.resolve()
      # BEFORE this instance was constructed.
      self.class.class_resolvers.each do |type_name, fields|
        fields.each do |field_name, resolver|
          attach_resolver(type_name, field_name, resolver)
        end
      end
    end

    # Wire a single resolver into the live schema.
    def attach_resolver(type_name, field_name, resolver)
      if type_name == "Query"
        existing = @schema.queries[field_name] || {}
        existing[:resolve] = resolver
        existing[:args] ||= {}
        existing[:type] ||= "String"
        @schema.queries[field_name] = existing
      elsif type_name == "Mutation"
        existing = @schema.mutations[field_name] || {}
        existing[:resolve] = resolver
        existing[:args] ||= {}
        existing[:type] ||= "String"
        @schema.mutations[field_name] = existing
      else
        # Object-type field resolver — stash for the executor.
        @field_resolvers[type_name] ||= {}
        @field_resolvers[type_name][field_name] = resolver
      end
    end
    private :attach_resolver

    # Get the field resolver registered for an object type, if any.
    # Used by the executor during nested field resolution.
    def field_resolver(type_name, field_name)
      @field_resolvers.dig(type_name, field_name)
    end

    # Execute a query string directly
    def execute(query, variables: {}, context: {}, operation_name: nil, allow_mutations: true)
      parser = GraphQLParser.new(query)
      document = parser.parse
      @executor.execute(document, variables: variables, context: context,
                        operation_name: operation_name, allow_mutations: allow_mutations)
    rescue GraphQLError => e
      { "data" => nil, "errors" => [{ "message" => e.message }] }
    rescue => e
      { "data" => nil, "errors" => [{ "message" => "Internal error: #{e.message}" }] }
    end

    # Return schema as GraphQL SDL string.
    # Fields are a Hash of name => { type: ... }, and an argument is declared
    # either as a bare type string or as { type: ... }. Iterating the fields
    # as if each were a hash raised a TypeError for any type with a field.
    # A type added with add_type(name, fields) is stored as that plain Hash of
    # field => type, not as a GraphQLType, so it is printed as an object type.
    def schema_sdl
      sdl = ""
      @schema.types.each do |name, type_obj|
        type_obj = GraphQLType.new(name, :object, fields: type_obj) if type_obj.is_a?(Hash)
        next if type_obj.scalar?

        sdl += "#{type_obj.kind == :input_object ? 'input' : 'type'} #{name} {\n"
        type_obj.fields.each { |field, config| sdl += "  #{field}: #{sdl_type(config)}\n" }
        sdl += "}\n\n"
      end
      { "Query" => @schema.queries, "Mutation" => @schema.mutations }.each do |root, fields|
        next if fields.empty?

        sdl += "type #{root} {\n"
        fields.each do |name, config|
          args = (config[:args] || {}).map { |k, v| "#{k}: #{sdl_type(v)}" }.join(", ")
          arg_str = args.empty? ? "" : "(#{args})"
          sdl += "  #{name}#{arg_str}: #{config[:type]}\n"
        end
        sdl += "}\n\n"
      end
      sdl
    end

    # The type name of a field or argument declaration.
    def sdl_type(declared)
      declared.is_a?(Hash) ? (declared[:type] || declared["type"]) : declared
    end
    private :sdl_type

    # Return schema metadata for debugging.
    def introspect
      queries = @schema.queries.transform_values { |v| { type: v[:type], args: v[:args] || {} } }
      mutations = @schema.mutations.transform_values { |v| { type: v[:type], args: v[:args] || {} } }
      { types: @schema.types.keys, queries: queries, mutations: mutations }
    end

    # Handle an HTTP request body (JSON string)
    def handle_request(body, context: {})
      payload = Tina4.parse_json(body)
      query = payload["query"] || ""
      variables = payload["variables"] || {}
      op_name = payload["operationName"]

      execute(query, variables: variables, context: context, operation_name: op_name)
    rescue JSON::ParserError
      { "data" => nil, "errors" => [{ "message" => "Invalid JSON in request body" }] }
    end

    # The only request media type POST /graphql takes.
    JSON_MEDIA_TYPE = "application/json"

    # Whether a Content-Type header names exactly application/json: the media
    # type before any ';', trimmed, compared case-insensitively. Only the media
    # type counts - a parameter never makes a request JSON, and neither does a
    # longer type that starts the same.
    def self.json_media_type?(content_type)
      content_type.to_s.split(";", 2).first.to_s.strip.downcase == JSON_MEDIA_TYPE
    end

    # ── Route Registration ─────────────────────────────────────────────
    # Register a POST /graphql route in the Tina4 router.
    #
    #   gql = Tina4::GraphQL.new(schema)
    #   gql.register_route           # POST /graphql
    #   gql.register_route("/api/graphql")  # custom path
    #
    # The POST route is public (auth: false drops the bearer handler, .no_auth
    # clears auth_required), as in Python, PHP and Node.js: a
    # resolver that needs a user checks the request in its context. A browser
    # cannot forge it cross-site, because it takes only application/json (any
    # other media type is 415), and a cross-origin JSON POST needs a CORS
    # preflight. It does NOT opt out of CSRF: with TINA4_CSRF on, a browser POST
    # still needs a form token or a bearer token.
    def register_route(path = nil)
      # TINA4_GRAPHQL_ENDPOINT — defaults to /graphql when caller doesn't override.
      path ||= ENV.fetch("TINA4_GRAPHQL_ENDPOINT", "/graphql")
      path = path.to_s
      path = "/#{path}" unless path.start_with?("/")

      graphql = self
      Tina4.post path, auth: false do |request, response|
        # F4 (CSRF): require an application/json media type. A browser can
        # only send a cross-site POST with text/plain, form-urlencoded or
        # multipart bodies without a CORS preflight; demanding JSON forces the
        # preflight (and its same-origin/allow-list check) for any cross-site
        # caller, so a forged form cannot drive a mutation. Same-origin XHR/
        # fetch and server clients set application/json and are unaffected.
        unless GraphQL.json_media_type?(request.content_type)
          next response.json({ "data" => nil, "errors" => [{ "message" =>
            "GraphQL requires a Content-Type of application/json" }] }, 415)
        end
        # handle_request expects the raw JSON text (it JSON.parses internally),
        # so read body_raw — request.body now returns the PARSED payload.
        body = request.body_raw
        result = graphql.handle_request(body, context: { request: request })
        response.json(result)
      end.no_auth

      # Optional: GET for GraphiQL/introspection. Queries only — a mutation over
      # GET is refused (F4), since a cross-site GET carries the victim's cookies.
      Tina4.get path, auth: false do |request, response|
        query = request.query["query"]
        if query
          variables = request.query["variables"]
          variables = Tina4.parse_json(variables) if variables.is_a?(String) && !variables.empty?
          result = graphql.execute(query, variables: variables || {},
                                   context: { request: request }, allow_mutations: false)
          response.json(result)
        else
          response.html(graphiql_html(path))
        end
      end
    end

    private

    def graphiql_html(endpoint)
      # ADR-0088: no inline style= attribute, and the inline bootstrap <script>
      # carries this response's CSP nonce. The cross-origin GraphiQL CDN assets
      # still need TINA4_CSP to list unpkg.com (the default 'self' blocks them),
      # same as the swagger UI — this is a dev-only playground.
      nonce = Tina4::Csp.current_nonce
      <<~HTML
        <!DOCTYPE html>
        <html>
        <head>
          <title>GraphiQL — Tina4 Ruby</title>
          <link rel="stylesheet" href="https://unpkg.com/graphiql@3/graphiql.min.css" />
          <style nonce="#{nonce}">body{margin:0;height:100vh}#graphiql{height:100vh}</style>
        </head>
        <body>
          <div id="graphiql"></div>
          <script crossorigin src="https://unpkg.com/react@18/umd/react.production.min.js"></script>
          <script crossorigin src="https://unpkg.com/react-dom@18/umd/react-dom.production.min.js"></script>
          <script crossorigin src="https://unpkg.com/graphiql@3/graphiql.min.js"></script>
          <script nonce="#{nonce}">
            const fetcher = GraphiQL.createFetcher({ url: '#{endpoint}' });
            ReactDOM.createRoot(document.getElementById('graphiql'))
              .render(React.createElement(GraphiQL, { fetcher }));
          </script>
        </body>
        </html>
      HTML
    end
  end
end
