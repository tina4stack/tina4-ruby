# frozen_string_literal: true

# GET /__dev/api/graphql/schema answers with the schema of every ORM model.
#
# It answered 400 whenever any model existed: it called `from_orm` on the
# Tina4::GraphQL object (the method lives on the schema, and takes the class),
# and past that, schema_sdl iterated a type's field Hash as if each entry were
# a hash and raised a TypeError. Python's endpoint builds the same schema with
# gql.schema.from_orm(cls) per model, skipping one that cannot be introspected.
#
# The real dev-admin request handler, a real ORM class. No doubles.
require "spec_helper"
require "stringio"

class DevGqlSchemaItem < Tina4::ORM
  table_name "dev_gql_schema_item"
  integer_field :id, primary_key: true
  string_field :name
end

RSpec.describe "Dev admin GraphQL schema endpoint" do
  around do |example|
    old_debug = ENV["TINA4_DEBUG"]
    ENV["TINA4_DEBUG"] = "true"
    example.run
  ensure
    old_debug.nil? ? ENV.delete("TINA4_DEBUG") : (ENV["TINA4_DEBUG"] = old_debug)
  end

  it "answers 200 with the SDL of the ORM models" do
    env = {
      "REMOTE_ADDR" => "127.0.0.1", "PATH_INFO" => "/__dev/api/graphql/schema",
      "REQUEST_METHOD" => "GET", "QUERY_STRING" => "", "rack.input" => StringIO.new("")
    }
    status, _headers, body = Tina4::DevAdmin.handle_request(env)
    payload = JSON.parse(body.join)
    expect(status).to eq(200), payload.inspect
    expect(payload["schema"]["queries"]).to include("dev_gql_schema_items")
    sdl = payload["sdl"]
    # The primary key is an ID, as in Python, PHP and Node.
    expect(sdl).to include("type DevGqlSchemaItem {\n  id: ID\n  name: String\n}")
    expect(sdl).to include("input DevGqlSchemaItemInput {\n  name: String\n}")
    expect(sdl).to include("  dev_gql_schema_items(limit: Int, offset: Int): [DevGqlSchemaItem]\n")
    expect(sdl).not_to include("type String {")
  end
end
