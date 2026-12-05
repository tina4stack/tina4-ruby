# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# AutoCrud secure_reads: an opt-in token requirement on the read routes.
#
# ADR-0094, as amended on 2026-12-05: register(..., secure_reads: true) and
# discover(..., secure_reads: true) make the list and get-by-id routes require a
# token, exactly as a `.secure` route does, and the route list and Swagger
# report them as secured. The default stays false: reads are public, with no
# change in behaviour.
#
# NO MOCKS: a real SQLite database, real ORM models (one discovered from a real
# model file on disk), real tokens, real RackApp dispatch through
# Tina4::TestClient and the real Swagger generator. Case names match
# tina4-python, tina4-php and tina4-nodejs.
require "spec_helper"
require "tmpdir"
require "json"

# Top level, unique name and table (see autocrud_contract_spec.rb).
class SecureReadItem < Tina4::ORM
  table_name "secure_read_item"
  integer_field :id, primary_key: true, auto_increment: true
  string_field :name
end

RSpec.describe "AutoCrud secure_reads" do
  let(:tmp_dir) { Dir.mktmpdir("tina4_secure_reads") }
  let(:db) { Tina4::Database.new("sqlite:///" + File.join(tmp_dir, "secure_reads.db")) }
  let(:client) { Tina4::TestClient.new }

  before(:each) do
    @prior_secret = ENV["TINA4_SECRET"]
    ENV["TINA4_SECRET"] = "autocrud-secure-reads-secret-0123456789abcdef"
    %w[secure_read_item discovered_read_item].each do |table|
      db.execute("CREATE TABLE #{table} (id INTEGER PRIMARY KEY AUTOINCREMENT, name VARCHAR(50))")
      db.execute("INSERT INTO #{table} (name) VALUES ('first row')")
    end
    Tina4.bind_database(db)
    Tina4::Router.clear!
    Tina4::AutoCrud.clear!
  end

  after(:each) do
    Tina4::Router.clear!
    Tina4::AutoCrud.clear!
    db.close if db.respond_to?(:close)
    ENV["TINA4_SECRET"] = @prior_secret
    FileUtils.rm_rf(tmp_dir)
  end

  def registered(secure_reads)
    if secure_reads
      Tina4::AutoCrud.register(SecureReadItem, secure_reads: true)
    else
      Tina4::AutoCrud.register(SecureReadItem)
    end
    Tina4::AutoCrud.generate_routes
  end

  def token
    { "Authorization" => "Bearer #{Tina4::Auth.get_token({ 'sub' => 'reader' }, expires_in: 600)}" }
  end

  def route(method, path)
    matches = Tina4::Router.list_routes.select { |r| r.method == method && r.path == path }
    expect(matches.size).to eq(1)
    matches.first
  end

  def names(result)
    JSON.parse(result.body)["records"].map { |row| row["name"] }
  end

  it "autocrud_secure_reads_refuses_an_anonymous_list" do
    registered(true)
    result = client.get("/api/secure_read_item")
    expect(result.status).to eq(401)
    expect(result.body).not_to include("first row")
  end

  it "autocrud_secure_reads_refuses_an_anonymous_get_by_id" do
    registered(true)
    result = client.get("/api/secure_read_item/1")
    expect(result.status).to eq(401)
    expect(result.body).not_to include("first row")
  end

  it "autocrud_secure_reads_serves_an_authorised_read" do
    registered(true)
    listed = client.get("/api/secure_read_item", headers: token)
    expect(listed.status).to eq(200)
    expect(names(listed)).to eq(["first row"])
    one = client.get("/api/secure_read_item/1", headers: token)
    expect(one.status).to eq(200)
    expect(JSON.parse(one.body)["data"]["name"]).to eq("first row")
  end

  it "autocrud_secure_reads_is_reported_in_route_lists_and_swagger" do
    registered(true)
    %w[/api/secure_read_item /api/secure_read_item/{id}].each do |path|
      expect(route("GET", path).requires_auth?).to be(true), path
    end
    spec = Tina4::Swagger.generate
    %w[/api/secure_read_item /api/secure_read_item/{id}].each do |path|
      operation = spec["paths"][path]["get"]
      expect(operation["security"].to_a).not_to be_empty, path
      expect(operation["responses"]).to have_key("401")
    end
  end

  it "autocrud_reads_stay_public_by_default" do
    registered(false)
    listed = client.get("/api/secure_read_item")
    expect(listed.status).to eq(200)
    expect(names(listed)).to eq(["first row"])
    one = client.get("/api/secure_read_item/1")
    expect(one.status).to eq(200)
    expect(JSON.parse(one.body)["data"]["name"]).to eq("first row")
    expect(route("GET", "/api/secure_read_item").requires_auth?).to be(false)
    expect(Tina4::Swagger.generate["paths"]["/api/secure_read_item"]["get"]["security"].to_a).to be_empty
    # Writes stay secure by default either way.
    expect(client.post("/api/secure_read_item", json: { name: "x" }).status).to eq(401)
  end

  it "autocrud_discover_honours_secure_reads" do
    models = File.join(tmp_dir, "models")
    Dir.mkdir(models)
    File.write(File.join(models, "discovered_read_item.rb"), <<~RUBY)
      class DiscoveredReadItem < Tina4::ORM
        table_name "discovered_read_item"
        integer_field :id, primary_key: true, auto_increment: true
        string_field :name
      end
    RUBY
    expect(Tina4::AutoCrud.discover(models, secure_reads: true)).to include("DiscoveredReadItem")
    expect(client.get("/api/discovered_read_item").status).to eq(401)
    expect(client.get("/api/discovered_read_item/1").status).to eq(401)
    listed = client.get("/api/discovered_read_item", headers: token)
    expect(listed.status).to eq(200)
    expect(names(listed)).to eq(["first row"])
  end
end
