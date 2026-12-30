# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# GraphQL#schema_sdl raised TypeError on any schema built by from_orm (its
# fields are a Hash, and the printer indexed each [name, decl] pair as if it
# were a Hash), printed argument declarations as Ruby hashes, and listed the
# built-in scalars as object types. The dev-admin endpoint that serves it
# called from_orm on the wrong object, so it answered 400 for any app with a
# model. Real SQLite, the real RackApp: no doubles.
require "spec_helper"
require "fileutils"
require "json"
require "stringio"
require "tmpdir"

class SdlSpecGadget < Tina4::ORM
  table_name "sdl_spec_gadget"
  integer_field :id, primary_key: true, auto_increment: true
  string_field :name
  boolean_field :active
end

RSpec.describe "GraphQL schema_sdl" do
  let(:tmp_dir) { Dir.mktmpdir("tina4_gql_sdl") }
  let(:db) { Tina4::Database.new("sqlite:///" + File.join(tmp_dir, "sdl.db")) }

  before(:each) { Tina4.bind_database(db) }

  after(:each) do
    db.close
    FileUtils.rm_rf(tmp_dir)
  end

  def sdl_for(&build)
    schema = Tina4::GraphQLSchema.new
    build.call(schema)
    Tina4::GraphQL.new(schema).schema_sdl
  end

  it "prints a schema built by from_orm" do
    sdl = sdl_for { |s| s.from_orm(SdlSpecGadget) }

    expect(sdl).to include("type SdlSpecGadget {\n")
    expect(sdl).to include("  name: String\n")
    expect(sdl).to include("  active: Boolean\n")
    expect(sdl).to include("input SdlSpecGadgetInput {\n")
  end

  it "prints argument and return types, not Ruby hashes" do
    sdl = sdl_for { |s| s.from_orm(SdlSpecGadget) }

    expect(sdl).to include("type Query {\n")
    expect(sdl).to include("  sdl_spec_gadgets(limit: Int, offset: Int): [SdlSpecGadget]\n")
    expect(sdl).to include("  sdl_spec_gadget(id: ID!): SdlSpecGadget\n")
    expect(sdl).to include("type Mutation {\n")
    expect(sdl).to include("  createSdlSpecGadget(input: SdlSpecGadgetInput!): SdlSpecGadget\n")
    expect(sdl).not_to include("=>")
  end

  it "leaves the built-in scalars out, as Python does" do
    sdl = sdl_for { |s| s.from_orm(SdlSpecGadget) }

    %w[String Int Float Boolean ID].each { |scalar| expect(sdl).not_to include("type #{scalar} {") }
  end

  it "prints a type added as a plain hash of field types" do
    sdl = sdl_for do |s|
      s.add_type("Widget", { "id" => "ID", "label" => "String" })
      s.add_query("widget", { "id" => "ID!" }, "Widget") { |_r, _a, _c| nil }
    end

    expect(sdl).to include("type Widget {\n  id: ID\n  label: String\n}\n")
    expect(sdl).to include("  widget(id: ID!): Widget\n")
  end

  describe "GET /__dev/api/graphql/schema" do
    around(:each) do |example|
      saved = ENV["TINA4_DEBUG"]
      ENV["TINA4_DEBUG"] = "true"
      Tina4::Router.clear!
      example.run
    ensure
      saved.nil? ? ENV.delete("TINA4_DEBUG") : ENV["TINA4_DEBUG"] = saved
      Tina4::Router.clear!
    end

    def get_schema
      env = {
        "REQUEST_METHOD" => "GET", "PATH_INFO" => "/__dev/api/graphql/schema", "SCRIPT_NAME" => "",
        "QUERY_STRING" => "", "SERVER_NAME" => "localhost", "SERVER_PORT" => "7147",
        "SERVER_PROTOCOL" => "HTTP/1.1", "REMOTE_ADDR" => "127.0.0.1", "HTTP_HOST" => "localhost:7147",
        "rack.url_scheme" => "http", "rack.input" => StringIO.new(""), "rack.errors" => StringIO.new
      }
      status, _headers, body = Tina4::RackApp.new.call(env)
      text = +""
      body.each { |chunk| text << chunk.to_s }
      [status, JSON.parse(text)]
    end

    it "answers with the SDL of the app's models" do
      status, payload = get_schema

      expect(payload["error"]).to be_nil
      expect(status).to eq(200)
      expect(payload["sdl"]).to include("type SdlSpecGadget {\n")
      expect(payload["schema"]["types"]).to include("SdlSpecGadget")
    end
  end
end
