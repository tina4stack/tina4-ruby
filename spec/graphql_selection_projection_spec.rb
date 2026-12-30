# frozen_string_literal: true

# A selection set returns the selected fields, whatever the resolver hands back.
#
# The executor only projected an Array or a Hash. A resolver returning what the
# framework's own calls return was mishandled:
#   * a Tina4::DatabaseResult (`db.fetch`, the book's list-query example) and an
#     ORM record (`Model.find_by_id`, `Model.create`) were passed through whole,
#     so every column came back, selected or not, and a column the type does
#     not declare at all (`hidden_hash` below) went out with them;
#   * a Tina4::ModelCollection (`Model.all`, `Model.where`) is an Array of
#     records, and each record resolved every selected field to null;
#   * a stored `false` came back as null (`row[k] || row[k.to_sym]`).
# Python projects records and collections the same way (getattr on each item).
#
# Projection alone still answered `{ viaFetch { hidden_hash } }`: nothing
# checked a selected field against its type, so a `SELECT *` resolver handed
# out any column a client named. Two GraphQL validation rules (spec 5.3.1 and
# 5.3.3) now run before any resolver, with graphql-js wording, as in Python
# #448, PHP #509 and Node #325 (same cases as their selection-projection tests):
#   * a field the type does not declare is refused;
#   * an object-typed field with no selection set is refused, not sent whole.
#
# Real SQLite file, real ORM, the real GraphQL engine, and the real RackApp
# front controller for the HTTP cases. No doubles.
require "spec_helper"
require "cgi"
require "tmpdir"

class GqlSelItem < Tina4::ORM
  table_name "gql_sel_item"
  integer_field :id, primary_key: true
  string_field :name
  string_field :secret_note
  boolean_field :active
end

RSpec.describe "GraphQL selection sets project framework result types" do
  let(:tmp_dir) { Dir.mktmpdir("tina4_gql_sel") }
  let(:db) { Tina4::Database.new("sqlite:///" + File.join(tmp_dir, "sel.db")) }
  let(:schema) do
    schema = Tina4::GraphQLSchema.new
    schema.from_orm(GqlSelItem)
    database = db
    schema.add_query("viaFetch", {}, "[GqlSelItem]") { |_r, _a, _c| database.fetch("SELECT * FROM gql_sel_item ORDER BY id") }
    schema.add_query("viaAll", {}, "[GqlSelItem]") { |_r, _a, _c| GqlSelItem.all }
    schema.add_query("viaWhere", {}, "[GqlSelItem]") { |_r, _a, _c| GqlSelItem.where("id > ?", [1]) }
    schema.add_query("viaRecords", {}, "[GqlSelItem]") { |_r, _a, _c| [GqlSelItem.find_by_id(1), GqlSelItem.find_by_id(2)] }
    schema.add_query("viaFind", {}, "GqlSelItem") { |_r, _a, _c| GqlSelItem.find_by_id(1) }
    # String-keyed rows holding a real false, the way a resolver maps DB rows.
    schema.add_query("viaRows", {}, "[GqlSelItem]") do |_r, _a, _c|
      database.fetch("SELECT * FROM gql_sel_item ORDER BY id").to_array.map { |row| row.transform_keys(&:to_s).then { |r| r.merge("active" => r["active"].to_i == 1) } }
    end
    schema.add_query("viaRow", {}, "GqlSelItem") { |_r, _a, _c| { "name" => "bravo", "active" => false } }
    schema.add_query("itemCount", {}, "Int") { |_r, _a, _c| 2 }
    schema.add_query("viaNonNull", {}, "[GqlSelItem!]!") { |_r, _a, _c| GqlSelItem.all }
    # A type the schema never declares is not checked.
    schema.add_query("loose", {}, "LooseRow") { |_r, _a, _c| { "anything" => "a-loose" } }
    schema
  end
  let(:gql) { Tina4::GraphQL.new(schema) }

  before(:each) do
    Tina4.bind_database(db)
    db.execute("CREATE TABLE gql_sel_item (id INTEGER PRIMARY KEY, name VARCHAR(20), secret_note VARCHAR(20), " \
               "active BOOLEAN, hidden_hash VARCHAR(40))")
    [[1, "alpha", "s0", 1, "h-alpha"], [2, "bravo", "s1", 0, "h-bravo"]].each do |row|
      db.execute("INSERT INTO gql_sel_item (id, name, secret_note, active, hidden_hash) VALUES (?, ?, ?, ?, ?)", row)
    end
    db.commit if db.respond_to?(:commit)
  end

  after(:each) do
    db.close
    FileUtils.rm_rf(tmp_dir)
  end

  def rows(query, field)
    result = gql.execute(query)
    expect(result["errors"]).to be_nil, result.inspect
    result.dig("data", field)
  end

  def expect_refused(query, message)
    result = gql.execute(query)
    expect(result["data"]).to be_nil, "#{query}: #{result.inspect}"
    expect((result["errors"] || []).map { |e| e["message"] }).to eq([message]), "#{query}: #{result.inspect}"
  end

  it "keeps the from_orm list and single queries to the selected fields" do
    expect(rows("{ gql_sel_items { name } }", "gql_sel_items")).to eq([{ "name" => "alpha" }, { "name" => "bravo" }])
    expect(rows("{ gql_sel_item(id: 1) { name } }", "gql_sel_item")).to eq({ "name" => "alpha" })
  end

  it "projects a DatabaseResult to the selected fields" do
    expect(rows("{ viaFetch { name } }", "viaFetch")).to eq([{ "name" => "alpha" }, { "name" => "bravo" }])
  end

  it "projects an ORM record to the selected fields" do
    expect(rows("{ viaFind { name } }", "viaFind")).to eq({ "name" => "alpha" })
  end

  it "resolves the fields of each record in a ModelCollection" do
    expect(rows("{ viaAll { id name } }", "viaAll")).to eq([{ "id" => 1, "name" => "alpha" }, { "id" => 2, "name" => "bravo" }])
    expect(rows("{ viaWhere { name } }", "viaWhere")).to eq([{ "name" => "bravo" }])
    expect(rows("{ viaRecords { name } }", "viaRecords")).to eq([{ "name" => "alpha" }, { "name" => "bravo" }])
  end

  it "returns a false field as false, not null" do
    expect(rows("{ viaRows { name active } }", "viaRows")).to eq([{ "name" => "alpha", "active" => true }, { "name" => "bravo", "active" => false }])
    expect(rows("{ viaRow { active } }", "viaRow")).to eq({ "active" => false })
  end

  it "refuses a field the type does not declare" do
    message = 'Cannot query field "hidden_hash" on type "GqlSelItem".'
    expect_refused("{ viaFetch { name hidden_hash } }", message)
    expect_refused("{ viaFind { hidden_hash } }", message)
    expect_refused("{ viaFetch { ...F } } fragment F on GqlSelItem { name hidden_hash }", message)
    expect_refused("{ viaFetch { ... on GqlSelItem { hidden_hash } } }", message)
    # The declared name is checked, not the alias, and through list / non-null wrappers.
    expect_refused("{ viaFind { name: hidden_hash } }", message)
    expect_refused("{ viaNonNull { hidden_hash } }", message)
  end

  it "refuses an object-typed field without a selection set" do
    expect_refused("{ viaFetch }", 'Field "viaFetch" of type "[GqlSelItem]" must have a selection of subfields.')
    expect_refused("{ viaFind }", 'Field "viaFind" of type "GqlSelItem" must have a selection of subfields.')
    expect_refused("{ viaNonNull }", 'Field "viaNonNull" of type "[GqlSelItem!]!" must have a selection of subfields.')
  end

  it "still answers scalars and __typename" do
    expect(rows("{ itemCount }", "itemCount")).to eq(2)
    expect(rows("{ viaFind { __typename name } }", "viaFind")["name"]).to eq("alpha")
    expect(rows("{ viaNonNull { name } }", "viaNonNull")).to eq([{ "name" => "alpha" }, { "name" => "bravo" }])
  end

  it "leaves undeclared types and unknown root fields alone" do
    expect(rows("{ loose { anything } }", "loose")).to eq({ "anything" => "a-loose" })
    expect(rows("{ loose }", "loose")).to eq({ "anything" => "a-loose" })
    result = gql.execute("{ noSuchRoot }")
    expect(result).to eq({ "data" => { "noSuchRoot" => nil } })
  end

  it "counts a field with a registered type resolver as declared" do
    Tina4::GraphQL._clear_class_resolvers!
    Tina4::GraphQL.resolve("GqlSelItem", "reviews") { |_item, _args, _ctx| [] }
    with_resolver = Tina4::GraphQL.new(schema)
    result = with_resolver.execute("{ viaFind { name reviews } }")
    expect(result["errors"]).to be_nil, result.inspect
    expect(result.dig("data", "viaFind", "name")).to eq("alpha")
    # Registered on another type, it does not declare the field here.
    Tina4::GraphQL._clear_class_resolvers!
    Tina4::GraphQL.resolve("OtherType", "reviews") { |_item, _args, _ctx| [] }
    expect((Tina4::GraphQL.new(schema).execute("{ viaFind { reviews } }")["errors"] || []).map { |e| e["message"] })
      .to eq(['Cannot query field "reviews" on type "GqlSelItem".'])
  ensure
    Tina4::GraphQL._clear_class_resolvers!
  end

  it "keeps undeclared columns and whole objects out of the HTTP response" do
    Tina4::Router.clear!
    gql.register_route("/graphql")
    ["{ viaFetch }", "{ viaFind }", "{ viaFetch { name hidden_hash } }"].each do |query|
      resp = Tina4::TestClient.new.get("/graphql?query=#{CGI.escape(query)}")
      expect(resp.status).to eq(200)
      expect(resp.body).not_to include("h-alpha"), "#{query}: #{resp.body}"
      expect(JSON.parse(resp.body)["errors"]).not_to be_empty, "#{query}: #{resp.body}"
    end
  ensure
    Tina4::Router.clear!
  end

  it "keeps unselected columns out of the HTTP response" do
    Tina4::Router.clear!
    gql.register_route("/graphql")
    %w[viaFetch viaFind viaAll].each do |field|
      resp = Tina4::TestClient.new.get("/graphql?query=#{CGI.escape("{ #{field} { name } }")}")
      expect(resp.status).to eq(200)
      expect(resp.body).to include("alpha")
      expect(resp.body).not_to include("secret_note"), "#{field}: #{resp.body}"
      expect(resp.body).not_to include("s0"), "#{field}: #{resp.body}"
      expect(resp.body).not_to include("hidden_hash"), "#{field} sent a column its type does not declare: #{resp.body}"
      expect(resp.body).not_to include("h-alpha"), "#{field}: #{resp.body}"
    end
  ensure
    Tina4::Router.clear!
  end
end
