# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# The GraphQL schema built by from_orm declares its list query as
# `items(limit: Int, offset: Int)`, but the arguments were declared as hashes
# ({ type: "Int" }) and validate_args only understood a bare type string, so
# neither the type check nor the required (`ID!`) check ever ran for them. The
# value went on to Database#fetch, and every driver's apply_limit writes limit
# and offset into the SQL text ("LIMIT n OFFSET m"). An `offset` of
# "(SELECT CASE WHEN ... THEN 2 ELSE 0 END)" answered a yes/no question about
# any readable value, and on PostgreSQL "0; CREATE TABLE ..." ran a second
# statement.
#
# Two walls, each pinned here on its own:
#   1. validate_args reads the type out of a hash declaration, so a non-Int
#      limit/offset and a missing ID! are refused before any resolver runs
#      (python, php and nodejs already refuse them the same way).
#   2. Database#fetch turns limit/offset into an Integer, or raises
#      ArgumentError, before any driver's apply_limit sees them, so no caller
#      can put SQL text there whatever the driver.
require "spec_helper"
require "socket"
require "tmpdir"

class GqlPageItem < Tina4::ORM
  table_name "gql_page_item"
  integer_field :id, primary_key: true
  string_field :name
  string_field :secret
end

GQL_PAGE_GUESS_TRUE  = "(SELECT CASE WHEN (SELECT substr(secret,1,1) FROM gql_page_item WHERE id=1)='s' THEN 2 ELSE 0 END)"
GQL_PAGE_GUESS_FALSE = GQL_PAGE_GUESS_TRUE.sub("'s'", "'x'")

def gql_page_seed(db)
  db.execute("CREATE TABLE gql_page_item (id INTEGER PRIMARY KEY, name VARCHAR(20), secret VARCHAR(20))")
  %w[alpha bravo charlie].each_with_index do |name, index|
    db.execute("INSERT INTO gql_page_item (id, name, secret) VALUES (?, ?, ?)", [index + 1, name, "s#{index}"])
  end
  db.commit if db.respond_to?(:commit)
end

def gql_page_names(result)
  (result.dig("data", "gql_page_items") || []).map { |row| row["name"] }
end

RSpec.describe "GraphQL auto-schema pagination arguments never reach SQL as text" do
  let(:tmp_dir) { Dir.mktmpdir("tina4_gql_page") }
  let(:db)      { Tina4::Database.new("sqlite:///" + File.join(tmp_dir, "page.db")) }
  let(:gql) do
    schema = Tina4::GraphQLSchema.new
    schema.from_orm(GqlPageItem)
    Tina4::GraphQL.new(schema)
  end

  before(:each) do
    Tina4.bind_database(db)
    gql_page_seed(db)
  end

  after(:each) do
    db.close
    FileUtils.rm_rf(tmp_dir)
  end

  it "graphql_list_offset_refuses_sql_text" do
    expect(gql_page_names(gql.execute("{ gql_page_items(offset: 1) { name } }"))).to eq(%w[bravo charlie])

    [GQL_PAGE_GUESS_TRUE, GQL_PAGE_GUESS_FALSE, "abc", "0; CREATE TABLE gql_page_pwned (x INT)"].each do |payload|
      literal = gql.execute("{ gql_page_items(offset: #{payload.inspect}) { name } }")
      variable = gql.execute("query($o: Int) { gql_page_items(offset: $o) { name } }", variables: { "o" => payload })
      [literal, variable].each do |result|
        expect(result["data"]["gql_page_items"]).to be_nil, "offset #{payload} returned #{result['data']}"
        expect(result["errors"].map { |e| e["message"] }.join).to include("expected type Int")
      end
    end
    listed = gql.execute("query($o: Int) { gql_page_items(offset: $o) { name } }", variables: { "o" => ["1"] })
    expect(listed["data"]["gql_page_items"]).to be_nil
  end

  it "graphql_list_limit_refuses_sql_text" do
    [GQL_PAGE_GUESS_TRUE, "abc", "1 OFFSET 2", 1.5, true].each do |payload|
      result = gql.execute("query($l: Int) { gql_page_items(limit: $l) { name } }", variables: { "l" => payload })
      expect(result["data"]["gql_page_items"]).to be_nil, "limit #{payload.inspect} returned #{result['data']}"
      expect(result["errors"].map { |e| e["message"] }.join).to include("expected type Int")
    end
  end

  it "graphql_list_digit_string_int_still_pages" do
    # An Int may arrive as a digit string from JSON variables; it pages as before.
    result = gql.execute("query($l: Int, $o: Int) { gql_page_items(limit: $l, offset: $o) { name } }",
                         variables: { "l" => "1", "o" => "1" })
    expect(result["errors"]).to be_nil
    expect(gql_page_names(result)).to eq(%w[bravo])
  end

  it "graphql_hash_declared_arguments_are_validated" do
    missing = gql.execute("{ gql_page_item { name } }")
    expect(missing["data"]["gql_page_item"]).to be_nil
    expect(missing["errors"].map { |e| e["message"] }.join).to include("is required (type: ID!)")

    schema = Tina4::GraphQLSchema.new
    ran = []
    schema.add_query("custom", { "n" => { type: "Int" }, "s" => { "type" => "String!" } }, "String") do |_r, args, _c|
      ran << args
      "ok"
    end
    custom = Tina4::GraphQL.new(schema)
    expect(custom.execute('{ custom(n: "1; x", s: "a") }')["errors"].map { |e| e["message"] }.join)
      .to include("expected type Int")
    expect(custom.execute("{ custom(n: 1) }")["errors"].map { |e| e["message"] }.join)
      .to include("is required (type: String!)")
    expect(custom.execute('{ custom(n: 1, s: "a") }')["data"]["custom"]).to eq("ok")
    expect(ran).to eq([{ "n" => 1, "s" => "a" }])
  end

  it "graphql_hash_declared_list_and_symbol_arguments_still_work" do
    schema = Tina4::GraphQLSchema.new
    schema.add_query("ids", { "ids" => { type: "[Int!]!" }, "tags" => { type: "[String]" } }, "String") { |_r, a, _c| a["ids"].sum.to_s }
    schema.add_query("sym", { id: { type: "ID!" } }, "String") { |_r, a, _c| "sym #{a['id']}" }
    gql = Tina4::GraphQL.new(schema)
    expect(gql.execute('{ ids(ids: [1, 2], tags: ["a", null]) }')["data"]["ids"]).to eq("3")
    expect(gql.execute('{ ids(ids: [1, "(SELECT 1)"]) }')["errors"].map { |e| e["message"] }.join).to include("expected Int")
    expect(gql.execute("{ ids(ids: [1, null]) }")["errors"].map { |e| e["message"] }.join).to include("expected Int")
    expect(gql.execute("{ ids }")["errors"].map { |e| e["message"] }.join).to include("is required")
    expect(gql.execute('{ sym(id: "7") }')["data"]["sym"]).to eq("sym 7")
  end

  it "database_fetch_refuses_non_integer_limit_and_offset" do
    sql = "SELECT name FROM gql_page_item ORDER BY id"
    [GQL_PAGE_GUESS_TRUE, "abc", "0; DELETE FROM gql_page_item", ["1"], 1.5, Object.new, true].each do |bad|
      expect { db.fetch(sql, [], limit: 10, offset: bad) }.to raise_error(ArgumentError, /offset/), "offset #{bad.inspect}"
      expect { db.fetch(sql, [], limit: bad) }.to raise_error(ArgumentError, /limit/), "limit #{bad.inspect}"
    end
    expect(db.fetch("SELECT COUNT(*) AS n FROM gql_page_item").records.first[:n]).to eq(3)

    expect(db.fetch(sql, [], limit: "2", offset: "1").records.map { |r| r[:name] }).to eq(%w[bravo charlie])
    expect(db.fetch(sql, [], limit: 2.0, offset: 1).records.map { |r| r[:name] }).to eq(%w[bravo charlie])
    expect(db.fetch(sql, [], limit: nil, offset: nil).records.size).to eq(3)
  end
end

# PostgreSQL runs a stacked statement written into OFFSET. Tagged when no server
# is reachable, never dropped from the count (TINA4_TEST_PG_* as in the other
# live specs).
GQLP_PG_HOST = ENV.fetch("TINA4_TEST_PG_HOST", "localhost")
GQLP_PG_PORT = ENV.fetch("TINA4_TEST_PG_PORT", "5432").to_i
GQLP_PG_USER = ENV.fetch("TINA4_TEST_PG_USERNAME", "tina4")
GQLP_PG_PASS = ENV.fetch("TINA4_TEST_PG_PASSWORD", "tina4")
GQLP_PG_DB   = ENV.fetch("TINA4_TEST_PG_DB", "tina4_rb")

def gqlp_pg_reachable?
  TCPSocket.new(GQLP_PG_HOST, GQLP_PG_PORT).tap(&:close)
  require "pg"
  true
rescue StandardError, LoadError
  false
end

RSpec.describe "GraphQL auto-schema pagination on PostgreSQL" do
  let(:db) do
    Tina4::Database.new("postgres://#{GQLP_PG_HOST}:#{GQLP_PG_PORT}/#{GQLP_PG_DB}",
                        username: GQLP_PG_USER, password: GQLP_PG_PASS)
  end

  def pg_table?(name)
    db.fetch_one("SELECT COUNT(*) AS n FROM pg_tables WHERE tablename = ?", [name])[:n].to_i.positive?
  end

  before(:each) do
    skip "[needs:postgres] PostgreSQL not reachable at #{GQLP_PG_HOST}:#{GQLP_PG_PORT}" unless gqlp_pg_reachable?
    Tina4.bind_database(db)
    %w[gql_page_item gql_page_pwned].each { |t| db.execute("DROP TABLE IF EXISTS #{t}") }
    gql_page_seed(db)
  end

  after(:each) do
    next unless gqlp_pg_reachable?

    %w[gql_page_item gql_page_pwned].each { |t| db.execute("DROP TABLE IF EXISTS #{t}") }
    db.close
  end

  it "graphql_list_offset_cannot_stack_a_statement_on_postgres" do
    schema = Tina4::GraphQLSchema.new
    schema.from_orm(GqlPageItem)
    gql = Tina4::GraphQL.new(schema)
    result = gql.execute('{ gql_page_items(offset: "0; CREATE TABLE gql_page_pwned (x INT)") { name } }')
    expect(result["errors"].map { |e| e["message"] }.join).to include("expected type Int")
    guess = gql.execute("{ gql_page_items(offset: #{GQL_PAGE_GUESS_TRUE.sub('substr', 'substring').inspect}) { name } }")
    expect(guess["data"]["gql_page_items"]).to be_nil
    expect { db.fetch("SELECT name FROM gql_page_item", [], offset: "0; CREATE TABLE gql_page_pwned (x INT)") }
      .to raise_error(ArgumentError)
    expect(pg_table?("gql_page_pwned")).to be(false)
  end
end
