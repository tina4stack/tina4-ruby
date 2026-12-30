# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "spec_helper"

RSpec.describe Tina4::GraphQLType do
  describe "::SCALARS" do
    it "contains the five built-in scalars" do
      expect(Tina4::GraphQLType::SCALARS).to contain_exactly("String", "Int", "Float", "Boolean", "ID")
    end
  end

  describe "#scalar?" do
    it "returns true for scalar types" do
      type = Tina4::GraphQLType.new("String", :scalar)
      expect(type.scalar?).to be true
    end

    it "returns true for named scalars even if kind is :object" do
      type = Tina4::GraphQLType.new("Int", :object)
      expect(type.scalar?).to be true
    end

    it "returns false for object types" do
      type = Tina4::GraphQLType.new("User", :object)
      expect(type.scalar?).to be false
    end
  end

  describe "#list? and #non_null?" do
    it "detects list types" do
      type = Tina4::GraphQLType.new("[String]", :list)
      expect(type.list?).to be true
      expect(type.non_null?).to be false
    end

    it "detects non-null types" do
      type = Tina4::GraphQLType.new("String!", :non_null)
      expect(type.non_null?).to be true
      expect(type.list?).to be false
    end
  end

  describe ".parse" do
    it "parses a simple scalar" do
      type = Tina4::GraphQLType.parse("String")
      expect(type.scalar?).to be true
      expect(type.name).to eq("String")
    end

    it "parses a non-null scalar" do
      type = Tina4::GraphQLType.parse("String!")
      expect(type.non_null?).to be true
      expect(type.of_type.name).to eq("String")
    end

    it "parses a list type" do
      type = Tina4::GraphQLType.parse("[Int]")
      expect(type.list?).to be true
      expect(type.of_type.name).to eq("Int")
    end

    it "parses a non-null list type" do
      type = Tina4::GraphQLType.parse("[Int!]!")
      expect(type.non_null?).to be true
      expect(type.of_type.list?).to be true
    end

    it "parses an object type name" do
      type = Tina4::GraphQLType.parse("User")
      expect(type.kind).to eq(:object)
      expect(type.name).to eq("User")
    end
  end
end

RSpec.describe Tina4::GraphQLSchema do
  subject(:schema) { Tina4::GraphQLSchema.new }

  describe "#initialize" do
    it "registers all five built-in scalar types as usable scalar GraphQLType objects" do
      %w[String Int Float Boolean ID].each do |s|
        type = schema.get_type(s)
        expect(type).to be_a(Tina4::GraphQLType)
        expect(type.name).to eq(s)
        expect(type.kind).to eq(:scalar)
        expect(type.scalar?).to be true
        expect(type.list?).to be false
        expect(type.non_null?).to be false
      end
    end
  end

  describe "#add_type and #get_type" do
    it "registers and retrieves a custom type" do
      user_type = Tina4::GraphQLType.new("User", :object, fields: { "name" => { type: "String" } })
      schema.add_type(user_type)
      expect(schema.get_type("User")).to equal(user_type)
    end
  end

  describe "#add_query" do
    it "registers a query field" do
      schema.add_query("hello", {}, "String") { |_r, _a, _c| "world" }
      expect(schema.queries).to have_key("hello")
      expect(schema.queries["hello"][:type]).to eq("String")
    end

    it "stores the resolver block" do
      schema.add_query("greet", {}, "String") { |_r, _a, _c| "hi" }
      result = schema.queries["greet"][:resolve].call(nil, {}, {})
      expect(result).to eq("hi")
    end
  end

  describe "#add_mutation" do
    it "registers a mutation field" do
      schema.add_mutation("createUser", { "name" => { type: "String!" } }, "User") { |_r, a, _c| a }
      expect(schema.mutations).to have_key("createUser")
    end
  end
end

RSpec.describe Tina4::GraphQLParser do
  def parse(query)
    Tina4::GraphQLParser.new(query).parse
  end

  it "parses a shorthand query" do
    doc = parse('{ hello }')
    expect(doc[:kind]).to eq(:document)
    expect(doc[:definitions].first[:operation]).to eq(:query)
    expect(doc[:definitions].first[:selection_set].first[:name]).to eq("hello")
  end

  it "parses a named query" do
    doc = parse('query GetUser { user { name } }')
    op = doc[:definitions].first
    expect(op[:name]).to eq("GetUser")
    expect(op[:operation]).to eq(:query)
  end

  it "parses a mutation" do
    doc = parse('mutation CreateUser { createUser(name: "Alice") { id } }')
    op = doc[:definitions].first
    expect(op[:operation]).to eq(:mutation)
  end

  it "parses arguments with string values" do
    doc = parse('{ user(id: "1") { name } }')
    field = doc[:definitions].first[:selection_set].first
    expect(field[:arguments]["id"]).to eq("1")
  end

  it "parses integer arguments" do
    doc = parse('{ users(limit: 10) { name } }')
    field = doc[:definitions].first[:selection_set].first
    expect(field[:arguments]["limit"]).to eq(10)
  end

  it "parses float arguments" do
    doc = parse('{ price(amount: 9.99) }')
    field = doc[:definitions].first[:selection_set].first
    expect(field[:arguments]["amount"]).to eq(9.99)
  end

  it "parses boolean arguments" do
    doc = parse('{ items(active: true) { name } }')
    field = doc[:definitions].first[:selection_set].first
    expect(field[:arguments]["active"]).to be true
  end

  it "parses null arguments" do
    doc = parse('{ item(ref: null) { id } }')
    field = doc[:definitions].first[:selection_set].first
    expect(field[:arguments]["ref"]).to be_nil
  end

  it "parses aliases" do
    doc = parse('{ first: user(id: "1") { name } }')
    field = doc[:definitions].first[:selection_set].first
    expect(field[:alias]).to eq("first")
    expect(field[:name]).to eq("user")
  end

  it "parses variable definitions" do
    doc = parse('query GetUser($id: ID!) { user(id: $id) { name } }')
    op = doc[:definitions].first
    expect(op[:variables].first[:name]).to eq("id")
    expect(op[:variables].first[:type]).to eq("ID!")
  end

  it "parses variable defaults" do
    doc = parse('query Greet($name: String = "World") { greeting(name: $name) }')
    op = doc[:definitions].first
    expect(op[:variables].first[:default]).to eq("World")
  end

  it "parses nested selection sets" do
    doc = parse('{ author { name posts { title } } }')
    author = doc[:definitions].first[:selection_set].first
    expect(author[:selection_set]).not_to be_nil
    posts = author[:selection_set].find { |s| s[:name] == "posts" }
    expect(posts[:selection_set].first[:name]).to eq("title")
  end

  it "raises on unexpected end of input" do
    expect { parse('{ user(') }.to raise_error(Tina4::GraphQLError)
  end

  it "raises on invalid token" do
    expect { parse('!!!') }.to raise_error(Tina4::GraphQLError)
  end

  it "skips comments" do
    doc = parse("# this is a comment\n{ hello }")
    expect(doc[:definitions].first[:selection_set].first[:name]).to eq("hello")
  end

  it "parses fragments" do
    query = 'fragment UserFields on User { name email } query { user { ...UserFields } }'
    doc = parse(query)
    frag = doc[:definitions].find { |d| d[:kind] == :fragment }
    expect(frag[:name]).to eq("UserFields")
    expect(frag[:on]).to eq("User")
  end

  # GraphQL has no reserved words. `on` means something only after `...` or a
  # fragment's name; anywhere else it is a plain Name, like query, mutation and
  # fragment. The lexer used to make all four keywords, so a schema with an
  # `on` field could not be queried at all.
  describe "keywords used as names" do
    it "parses a field named on" do
      doc = parse("{ switch { on } }")
      field = doc[:definitions].first[:selection_set].first
      expect(field[:selection_set].map { |s| s[:name] }).to eq(["on"])
    end

    it "parses fields named query, mutation and fragment" do
      doc = parse("{ log { query mutation fragment } }")
      names = doc[:definitions].first[:selection_set].first[:selection_set].map { |s| s[:name] }
      expect(names).to eq(%w[query mutation fragment])
    end

    it "parses on as an argument, variable and alias" do
      doc = parse("query Q($on: Boolean) { on: lights(on: $on) { id } }")
      op = doc[:definitions].first
      field = op[:selection_set].first
      expect(op[:variables].first[:name]).to eq("on")
      expect(field[:alias]).to eq("on")
      expect(field[:name]).to eq("lights")
      expect(field[:arguments]["on"]).to eq({ kind: :variable, name: "on" })
    end

    it "still reads on as the type condition of an inline fragment" do
      doc = parse("{ node { ... on User { on } } }")
      frag = doc[:definitions].first[:selection_set].first[:selection_set].first
      expect(frag[:kind]).to eq(:inline_fragment)
      expect(frag[:on]).to eq("User")
      expect(frag[:selection_set].first[:name]).to eq("on")
    end

    it "still requires on after a fragment's name" do
      expect { parse("fragment F User { id }") }.to raise_error(Tina4::GraphQLError)
    end

    it "still requires a type after an inline fragment's on" do
      expect { parse("{ node { ... on { id } } }") }.to raise_error(Tina4::GraphQLError)
    end

    it "still lexes true, false and null as values, not names" do
      doc = parse("{ f(a: true, b: false, c: null) }")
      expect(doc[:definitions].first[:selection_set].first[:arguments]).to eq("a" => true, "b" => false, "c" => nil)
    end
  end
end

RSpec.describe "GraphQL field named on, end to end" do
  it "resolves a field, argument and variable called on" do
    schema = Tina4::GraphQLSchema.new
    schema.add_type("Switch", { "on" => "Boolean", "query" => "String" })
    schema.add_query("switch", { "on" => "Boolean" }, "Switch",
                     ->(_root, args, _ctx) { { "on" => args["on"], "query" => "q" } })

    result = Tina4::GraphQL.new(schema).execute(
      "query Q($on: Boolean) { switch(on: $on) { on query } }", variables: { "on" => true }
    )

    expect(result["errors"]).to be_nil
    expect(result["data"]).to eq("switch" => { "on" => true, "query" => "q" })
  end
end

RSpec.describe Tina4::GraphQL do
  subject(:gql) { Tina4::GraphQL.new }

  before do
    users = [
      { "id" => "1", "name" => "Alice", "email" => "alice@test.com" },
      { "id" => "2", "name" => "Bob", "email" => "bob@test.com" },
    ]

    gql.schema.add_query("user", { "id" => { type: "ID!" } }, "User") do |_root, args, _ctx|
      users.find { |u| u["id"] == args["id"] }
    end

    gql.schema.add_query("users", {}, "[User]") do |_root, _args, _ctx|
      users
    end
  end

  describe "#execute" do
    # GraphQL commas are insignificant (spec section 2.1.7): they may separate
    # arguments, fields, list items and object fields, or be left out entirely.
    it "commas_are_insignificant_between_arguments_and_fields" do
      gql.schema.add_query("pair", { "a" => { type: "Int" }, "b" => { type: "Int" } }, "Int") do |_root, args, _ctx|
        args["a"].to_i + args["b"].to_i
      end

      with_commas = gql.execute('{ x: pair(a: 1, b: 2), y: pair(a: 3, b: 4), user(id: "1") { name, email } }')
      expect(with_commas["errors"]).to be_nil
      expect(with_commas["data"]).to eq(
        "x" => 3, "y" => 7, "user" => { "name" => "Alice", "email" => "alice@test.com" }
      )
      without_commas = gql.execute('{ x: pair(a: 1 b: 2) y: pair(a: 3 b: 4) user(id: "1") { name email } }')
      expect(without_commas).to eq(with_commas)
    end

    it "executes a simple query" do
      result = gql.execute('{ user(id: "1") { name email } }')
      expect(result["data"]["user"]["name"]).to eq("Alice")
      expect(result["data"]["user"]["email"]).to eq("alice@test.com")
    end

    it "returns no errors on success" do
      result = gql.execute('{ user(id: "1") { name } }')
      expect(result["errors"]).to be_nil
    end

    it "executes a list query" do
      result = gql.execute('{ users { id name } }')
      expect(result["data"]["users"]).to be_an(Array)
      expect(result["data"]["users"].size).to eq(2)
    end

    it "selects only requested fields" do
      result = gql.execute('{ users { name } }')
      first = result["data"]["users"].first
      expect(first).to have_key("name")
      expect(first).not_to have_key("email")
    end

    it "resolves aliases" do
      result = gql.execute('{ first: user(id: "1") { name } second: user(id: "2") { name } }')
      expect(result["data"]["first"]["name"]).to eq("Alice")
      expect(result["data"]["second"]["name"]).to eq("Bob")
    end

    it "substitutes variables" do
      result = gql.execute(
        'query GetUser($userId: ID!) { user(id: $userId) { name } }',
        variables: { "userId" => "2" }
      )
      expect(result["data"]["user"]["name"]).to eq("Bob")
    end

    it "applies variable defaults" do
      gql.schema.add_query("greeting", {}, "String") { |_r, args, _c| "Hello, #{args['name']}!" }
      result = gql.execute('query Greet($name: String = "World") { greeting(name: $name) }')
      expect(result["data"]["greeting"]).to eq("Hello, World!")
    end

    it "handles resolver errors gracefully and MASKS the cause in production" do
      # Production (TINA4_DEBUG unset/false): the real cause must never leak to
      # the client — a resolver exception can carry DB errors / credentials.
      prev = ENV.delete("TINA4_DEBUG")
      begin
        gql.schema.add_query("broken", {}, "String") { |_r, _a, _c| raise "boom" }
        result = gql.execute('{ broken }')
        expect(result["errors"]).not_to be_nil
        expect(result["errors"].first["message"]).to eq("Internal server error")
        expect(result["errors"].first["message"]).not_to include("boom")
        expect(result["errors"].first["path"]).to eq(["broken"])
        expect(result["data"]["broken"]).to be_nil
      ensure
        ENV["TINA4_DEBUG"] = prev unless prev.nil?
      end
    end

    it "leaks the real resolver cause ONLY under TINA4_DEBUG" do
      prev = ENV["TINA4_DEBUG"]
      ENV["TINA4_DEBUG"] = "true"
      begin
        gql.schema.add_query("broken", {}, "String") { |_r, _a, _c| raise "boom" }
        result = gql.execute('{ broken }')
        expect(result["errors"].first["message"]).to eq("boom")
        expect(result["errors"].first["path"]).to eq(["broken"])
      ensure
        if prev.nil? then ENV.delete("TINA4_DEBUG") else ENV["TINA4_DEBUG"] = prev end
      end
    end

    it "handles parse errors" do
      result = gql.execute('{ broken(')
      expect(result["errors"]).not_to be_nil
      expect(result["data"]).to be_nil
    end

    it "handles empty query" do
      result = gql.execute('')
      # Empty query produces empty document with no operations
      expect(result["errors"]).not_to be_nil
    end
  end

  describe "#execute with mutations" do
    it "executes a mutation" do
      created = nil
      gql.schema.add_mutation("createUser", { "name" => { type: "String!" } }, "User") do |_r, args, _c|
        created = { "id" => "3", "name" => args["name"] }
        created
      end

      result = gql.execute('mutation { createUser(name: "Eve") { id name } }')
      expect(result["data"]["createUser"]["name"]).to eq("Eve")
      expect(created).not_to be_nil
    end
  end

  describe "#execute with nested objects" do
    it "resolves nested selection sets" do
      gql.schema.add_query("author", { "id" => { type: "ID!" } }, "Author") do |_r, args, _c|
        {
          "id" => args["id"],
          "name" => "Jane",
          "posts" => [
            { "id" => "p1", "title" => "First Post" },
            { "id" => "p2", "title" => "Second Post" },
          ]
        }
      end

      result = gql.execute('{ author(id: "1") { name posts { title } } }')
      expect(result["data"]["author"]["name"]).to eq("Jane")
      expect(result["data"]["author"]["posts"]).to be_an(Array)
      expect(result["data"]["author"]["posts"].first["title"]).to eq("First Post")
    end
  end

  describe "#execute with integer args" do
    it "parses integer arguments correctly" do
      gql.schema.add_query("add", { "x" => { type: "Int" } }, "Int") do |_r, args, _c|
        args["x"].to_i + 20
      end

      result = gql.execute('{ add(x: 10) }')
      expect(result["errors"]).to be_nil
      expect(result["data"]["add"]).to eq(30)
    end
  end

  describe "#handle_request" do
    it "handles a JSON request body" do
      gql.schema.add_query("ping", {}, "String") { |_r, _a, _c| "pong" }
      body = JSON.generate({ "query" => "{ ping }" })
      result = gql.handle_request(body)
      expect(result["data"]["ping"]).to eq("pong")
    end

    it "handles variables in request body" do
      body = JSON.generate({ "query" => 'query($id: ID!) { user(id: $id) { name } }', "variables" => { "id" => "1" } })
      result = gql.handle_request(body)
      expect(result["data"]["user"]["name"]).to eq("Alice")
    end

    it "returns error for invalid JSON" do
      result = gql.handle_request("not json")
      expect(result["errors"]).not_to be_nil
      expect(result["errors"].first["message"]).to include("Invalid JSON")
    end
  end

  # ── SECURITY: recursion depth guard (DoS / stack-overflow protection) ──────
  describe "selection-set depth guard (TINA4_GRAPHQL_MAX_DEPTH)" do
    it "defaults to 50" do
      expect(gql.max_depth).to eq(50)
    end

    it "reads TINA4_GRAPHQL_MAX_DEPTH from the environment" do
      prev = ENV["TINA4_GRAPHQL_MAX_DEPTH"]
      ENV["TINA4_GRAPHQL_MAX_DEPTH"] = "3"
      begin
        expect(Tina4::GraphQL.new.max_depth).to eq(3)
      ensure
        if prev.nil? then ENV.delete("TINA4_GRAPHQL_MAX_DEPTH") else ENV["TINA4_GRAPHQL_MAX_DEPTH"] = prev end
      end
    end

    it "POSITIVE: a shallow query within the limit succeeds" do
      gql.max_depth = 5
      gql.schema.add_query("author", { "id" => { type: "ID!" } }, "Author") do |_r, args, _c|
        { "id" => args["id"], "name" => "Jane", "posts" => [{ "id" => "p1", "title" => "First" }] }
      end
      result = gql.execute('{ author(id: "1") { name posts { title } } }')
      expect(result["errors"]).to be_nil
      expect(result["data"]["author"]["posts"].first["title"]).to eq("First")
    end

    it "NEGATIVE: an over-deep nested query is rejected with a depth error" do
      gql.max_depth = 2
      gql.schema.add_query("author", { "id" => { type: "ID!" } }, "Author") do |_r, args, _c|
        { "id" => args["id"], "name" => "Jane",
          "posts" => [{ "id" => "p1", "title" => "First", "comments" => [{ "id" => "c1", "body" => "Hi" }] }] }
      end
      # author(1) -> posts(2) -> comments(3) exceeds max_depth=2
      result = gql.execute('{ author(id: "1") { posts { comments { body } } } }')
      expect(result["errors"]).not_to be_nil
      expect(result["errors"].map { |e| e["message"] }).to include("Query exceeds maximum depth of 2")
    end

    it "NEGATIVE: a circular fragment is caught by the depth guard (no stack overflow)" do
      gql.max_depth = 10
      # A self-referential record so the recursion is bounded ONLY by the depth
      # guard — without it a circular fragment would recurse until the stack
      # overflows. Each `friend` resolves back to the same record.
      me = { "id" => "1", "name" => "Alice" }
      me["friend"] = me
      gql.schema.add_query("me", {}, "User") { |_r, _a, _c| me }
      query = <<~GQL
        query { me { ...A } }
        fragment A on User { name friend { ...B } }
        fragment B on User { name friend { ...A } }
      GQL
      result = gql.execute(query)
      expect(result["errors"]).not_to be_nil
      expect(result["errors"].map { |e| e["message"] }).to include("Query exceeds maximum depth of 10")
    end

    it "max_depth <= 0 DISABLES the guard (deep query allowed)" do
      gql.max_depth = 0
      gql.schema.add_query("author", { "id" => { type: "ID!" } }, "Author") do |_r, args, _c|
        { "id" => args["id"], "name" => "Jane",
          "posts" => [{ "id" => "p1", "title" => "First", "comments" => [{ "id" => "c1", "body" => "Hi" }] }] }
      end
      result = gql.execute('{ author(id: "1") { posts { comments { body } } } }')
      expect(result["errors"]).to be_nil
      expect(result["data"]["author"]["posts"].first["comments"].first["body"]).to eq("Hi")
    end
  end

  # ── RUBY DIVERGENCE FIX PROOF: directives are now parsed and honored ───────
  # Before the parse_field fix, parse_field never populated :directives, so
  # check_directives received [] and @skip/@include were silently ignored.
  describe "directives are parsed and honored (parse_field fix)" do
    it "parses @directive(args) into the field's :directives array" do
      doc = Tina4::GraphQLParser.new('{ user(id: "1") { name @skip(if: true) } }').parse
      op = doc[:definitions].first
      user_sel = op[:selection_set].first
      name_sel = user_sel[:selection_set].first
      expect(name_sel[:directives]).to eq([{ name: "skip", arguments: { "if" => true } }])
    end

    it "POSITIVE proof: @skip(if: true) OMITS the field" do
      result = gql.execute('{ user(id: "1") { name email @skip(if: true) } }')
      expect(result["errors"]).to be_nil
      expect(result["data"]["user"]).to have_key("name")
      expect(result["data"]["user"]).not_to have_key("email")
    end

    it "POSITIVE proof: @include(if: false) OMITS the field" do
      result = gql.execute('{ user(id: "1") { name email @include(if: false) } }')
      expect(result["errors"]).to be_nil
      expect(result["data"]["user"]).to have_key("name")
      expect(result["data"]["user"]).not_to have_key("email")
    end

    it "@skip(if: false) KEEPS the field" do
      result = gql.execute('{ user(id: "1") { name email @skip(if: false) } }')
      expect(result["data"]["user"]).to have_key("email")
    end

    it "@include(if: true) KEEPS the field" do
      result = gql.execute('{ user(id: "1") { name email @include(if: true) } }')
      expect(result["data"]["user"]).to have_key("email")
    end

    it "honors a directive with a variable argument" do
      result = gql.execute(
        'query($s: Boolean!) { user(id: "1") { name email @skip(if: $s) } }',
        variables: { "s" => true }
      )
      expect(result["data"]["user"]).not_to have_key("email")
    end
  end
end
