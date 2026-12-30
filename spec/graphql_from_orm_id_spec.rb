# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# from_orm typed an integer primary key as Int, where the Python master (and
# PHP and Node) declare every primary key as ID. Clients that name the type in
# a query, or read it from the schema, saw a different schema per framework.
# Runs against a real SQLite database: no doubles.
require "spec_helper"
require "tmpdir"

class GqlIdGadget < Tina4::ORM
  table_name "gql_id_gadget"
  integer_field :id, primary_key: true, auto_increment: true
  string_field :name
  integer_field :stock
end

class GqlIdSku < Tina4::ORM
  table_name "gql_id_sku"
  string_field :code, primary_key: true, length: 20
  string_field :label
end

RSpec.describe "GraphQL from_orm types the primary key as ID" do
  let(:tmp_dir) { Dir.mktmpdir("tina4_gql_id") }
  let(:db)      { Tina4::Database.new("sqlite:///" + File.join(tmp_dir, "id.db")) }
  let(:schema) do
    s = Tina4::GraphQLSchema.new
    s.from_orm(GqlIdGadget)
    s.from_orm(GqlIdSku)
    s
  end
  let(:gql) { Tina4::GraphQL.new(schema) }

  before(:each) do
    Tina4.bind_database(db)
    expect(GqlIdGadget.create_table).to be true
    expect(GqlIdSku.create_table).to be true
    GqlIdGadget.create(name: "cog", stock: 4)
    GqlIdSku.create(code: "AB-1", label: "bolt")
  end

  after(:each) do
    db.close
    FileUtils.rm_rf(tmp_dir)
  end

  it "declares an integer primary key as ID" do
    expect(schema.types["GqlIdGadget"].fields["id"][:type]).to eq("ID")
  end

  it "declares a string primary key as ID" do
    expect(schema.types["GqlIdSku"].fields["code"][:type]).to eq("ID")
  end

  it "keeps an integer field that is not the key as Int" do
    expect(schema.types["GqlIdGadget"].fields["stock"][:type]).to eq("Int")
  end

  it "still resolves a record by its key and returns the stored value" do
    result = gql.execute("{ gql_id_gadget(id: 1) { id name stock } }")
    expect(result["errors"]).to be_nil
    expect(result["data"]["gql_id_gadget"]).to eq("id" => 1, "name" => "cog", "stock" => 4)
  end

  it "accepts the key as an ID variable" do
    result = gql.execute("query Q($id: ID!) { gql_id_sku(code: $id) { code label } }", variables: { "id" => "AB-1" })
    expect(result["errors"]).to be_nil
    expect(result["data"]["gql_id_sku"]).to eq("code" => "AB-1", "label" => "bolt")
  end
end
