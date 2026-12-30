# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# Shapes contract (feature 143, ADR-0124) - the Ruby runner.
#
# The answer key is tina4-documentation/plan/v3/fixtures/shapes_contract.json;
# a byte-identical copy lives in spec/fixtures/. Every case reads its input and
# its expected answer from that file, so the four frameworks are held to the
# same rows. The read cases are pure logic over their input. The route cases
# boot a REAL child server (the built-in WebServer) and talk to it over a real
# loopback socket. Nothing is mocked.
#
# AC-1 (SHP-01, an app with no shape answers byte for byte as before) is its
# own file, spec/shapes_no_shape_unchanged_spec.rb, because its recording is
# made on the release before shapes, where this file cannot even load.

require "spec_helper"
require_relative "support/shapes_wire"
require_relative "support/shapes_contract_shapes"

RSpec.describe "Shapes contract (shapes_contract.json)" do
  fixture = JSON.parse(File.read(File.join(__dir__, "fixtures", "shapes_contract.json"), encoding: "UTF-8"))
  cases = fixture["invariants"].flat_map { |inv| inv["cases"] }.to_h { |c| [c["id"], c] }
  shapes = ShapesContractShapes::ALL

  let(:cases) { cases }

  def canonical(value, field = nil)
    ShapesContractShapes.canonical(value, field)
  end

  def problems_of(shape, data)
    shape.read(data)
  rescue Tina4::ShapeError => e
    e.problems.map { |problem| problem.transform_keys(&:to_s) }
  else
    raise "#{shape.name}.read(#{data.inspect[0, 200]}) raised nothing"
  end

  def nested_lists(depth)
    value = []
    (depth - 1).times { value = [value] }
    value
  end

  def expect_case(shape, given, expected_then)
    if expected_then.key?("problems")
      expect(problems_of(shape, given)).to eq(expected_then["problems"]), given.inspect[0, 300]
    else
      expect(canonical(shape.read(given))).to eq(expected_then["clean"]), given.inspect[0, 300]
    end
  end

  def expect_rows(case_id, shape)
    cases[case_id]["given"]["rows"].each { |row| expect_case(shape, row["data"], row) }
  end

  # ── The fixture itself ───────────────────────────────────────────────

  it "declares every shape the fixture names, field for field and in order" do
    kind_names = { whole: "whole", number: "number", yesno: "yesno", date: "date", text: "text",
                   shape: "shape", list: "list" }
    fixture["shapes"].each do |name, spec|
      shape = shapes.fetch(name)
      expect(shape.refuse_unknown?).to eq(spec["refuse_unknown"] == true), name
      expect(shape.fields.keys).to eq(spec["fields"].map { |f| f["name"] }), name
      spec["fields"].each do |f|
        field = shape.fields.fetch(f["name"])
        where = "#{name}.#{f['name']}"
        expect(kind_names.fetch(field.kind)).to eq(f["kind"]), where
        if f["kind"] == "shape"
          expect(field.of).to equal(shapes.fetch(f["of"])), where
        elsif f["kind"] == "list"
          if f["of"].is_a?(String)
            expect([field.of.kind, field.of.of]).to eq([:shape, shapes.fetch(f["of"])]), where
          else
            expect(kind_names.fetch(field.of.kind)).to eq(f["of"]["kind"]), where
          end
        end
        expect(field.required == true).to eq(f["required"] == true), where
        expect(field.default).to eq(f["default"]), where
        { "min_value" => :min, "max_value" => :max, "min_length" => :min_length,
          "max_length" => :max_length, "choices" => :choices }.each do |key, rule|
          expect(field.rules[rule]).to eq(f[key]), "#{where} #{key}"
        end
        expect(field.rules[:pattern]&.source).to eq(f["regex"]), where
      end
    end
  end

  it "holds the limits the fixture states" do
    expect(Tina4::Shapes::MAX_DEPTH).to eq(fixture["limits"]["max_depth"])
    expect(Tina4::Shapes::Convert::WHOLE_MAX).to eq(fixture["limits"]["whole_number_max"])
    expect(-Tina4::Shapes::Convert::WHOLE_MAX).to eq(fixture["limits"]["whole_number_min"])
  end

  # ── AC-4 to AC-9: reading ─────────────────────────────────────────────

  %w[SHP-04 SHP-05 SHP-06 SHP-07 SHP-08 SHP-09 SHP-10 SHP-11].each do |id|
    it "#{id}: #{cases[id]['name']}" do
      given = cases[id]["given"]
      expect_case(shapes.fetch(given["shape"]), given["data"], cases[id]["then"])
    end
  end

  it "SHP-04 gives back instances of the declared shapes with real types" do
    order = ShapesContractShapes::OrderIn.read(cases["SHP-04"]["given"]["data"])
    expect(order.lines[0]).to be_a(ShapesContractShapes::LineIn)
    expect(order.address).to be_a(ShapesContractShapes::AddressIn)
    expect(order.lines[0].quantity).to eq(2).and be_an(Integer)
    expect(order[:customer]).to eq("Ada")
    expect(order.to_h[:lines][1]).to eq({ product: "cake", quantity: 1, price: nil, gift: false })
  end

  it "SHP-06 copies a default afresh on every read" do
    first = ShapesContractShapes::OrderIn.read(cases["SHP-06"]["given"]["data"])
    first.tags << "changed"
    expect(ShapesContractShapes::OrderIn.read(cases["SHP-06"]["given"]["data"]).tags).to eq([])
  end

  it "SHP-10 leaves no trace of a field the shape does not name" do
    order = ShapesContractShapes::OrderIn.read(cases["SHP-10"]["given"]["data"])
    expect(order).not_to respond_to(:is_admin)
    expect(order[:is_admin]).to be_nil
    expect(order.address.to_h.keys).to eq(%i[street city])
  end

  it "SHP-12: #{cases['SHP-12']['name']}" do
    expect_rows("SHP-12", ShapesContractShapes::OrderIn)
  end

  it "SHP-14: #{cases['SHP-14']['name']}" do
    cases["SHP-14"]["given"]["rows"].each do |row|
      data = { "name" => "x", "extra" => nested_lists(row["extra_list_depth"]) }
      expect_case(ShapesContractShapes::DeepIn, data, row)
    end
  end

  it "SHP-26: #{cases['SHP-26']['name']}" do
    expect_rows("SHP-26", ShapesContractShapes::FormIn)
  end

  it "SHP-27: #{cases['SHP-27']['name']}" do
    expect_rows("SHP-27", ShapesContractShapes::FormRequiredIn)
  end

  # ── AC-10: the conversion table ──────────────────────────────────────

  converters = { "whole" => :to_whole, "number" => :to_number, "date" => :to_date }

  %w[SHP-16 SHP-17 SHP-18 SHP-19 SHP-20 SHP-25].each do |id|
    it "#{id}: #{cases[id]['name']}" do
      given = cases[id]["given"]
      shape = shapes.fetch(given["shape"])
      field = shape.fields.fetch("value")
      given["accepted"].each do |row|
        expect(canonical(shape.read({ "value" => row["in"] })["value"], field)).to eq(row["out"]), row.inspect
      end
      given["refused"].each do |row|
        expect(problems_of(shape, { "value" => row["in"] })).to eq([{ "field" => "value", "message" => row["problem"] }]),
                                                                row.inspect
      end
      given.fetch("not_given", []).each do |row|
        # Read as the field left out (null here, no default), while the
        # converter alone still refuses it.
        expect(canonical(shape.read({ "value" => row["in"] })["value"], field)).to eq(row["out"]), row.inspect
        ok, tail = Tina4::Shapes::Convert.public_send(converters.fetch(given["kind"]), row["in"])
        expect([ok, "value #{tail}"]).to eq([false, row["converter_refuses"]]), row.inspect
      end
    end
  end

  it "SHP-21: #{cases['SHP-21']['name']}" do
    expect_rows("SHP-21", ShapesContractShapes::CharsIn)
  end

  it "counts characters in a body that arrived as raw bytes" do
    bytes = "caf\u00e9!".b
    expect(problems_of(ShapesContractShapes::CharsIn, { "word" => bytes })).to eq(
      [{ "field" => "word", "message" => "word must be at most 4 characters" }]
    )
    expect(ShapesContractShapes::CharsIn.read({ "word" => "caf\u00e9".b }).word).to eq("caf\u00e9")
  end

  it "refuses text whose bytes are not UTF-8 instead of raising" do
    expect(problems_of(ShapesContractShapes::RulesIn, { "code" => "AB\xFFC".b })).to eq(
      [{ "field" => "code", "message" => "code must be a string" }]
    )
  end

  it "refuses empty text in a list of whole numbers: the rule is for a field, not an item" do
    counts = Class.new(Tina4::Shape) { list_field :counts, of: :integer }
    expect(problems_of(counts, { "counts" => ["1", ""] })).to eq(
      [{ "field" => "counts[1]", "message" => "counts[1] must be an integer" }]
    )
  end

  it "checks the rules on the items of a list of scalars" do
    words = Class.new(Tina4::Shape) { list_field :words, of: :string, item: { max_length: 2 } }
    expect(problems_of(words, { "words" => %w[ab abc] })).to eq(
      [{ "field" => "words[1]", "message" => "words[1] must be at most 2 characters" }]
    )
  end

  it "refuses a whole number of thousands of digits with the range words, never Integer()" do
    expect(problems_of(ShapesContractShapes::ValueWhole, { "value" => "9" * 5000 })).to eq(
      [{ "field" => "value", "message" => "value must be at most 9007199254740991" }]
    )
    expect(problems_of(ShapesContractShapes::ValueWhole, { "value" => "-#{'9' * 5000}" })).to eq(
      [{ "field" => "value", "message" => "value must be at least -9007199254740991" }]
    )
    expect(problems_of(ShapesContractShapes::ValueWhole, { "value" => "0b11" })).to eq(
      [{ "field" => "value", "message" => "value must be an integer" }]
    )
  end

  it "refuses a date its offset moves out of the years 0001 to 9999" do
    %w[0001-01-01T00:30:00+01:00 9999-12-31T23:30:00-01:00].each do |text|
      expect(problems_of(ShapesContractShapes::ValueDate, { "value" => text })).to eq(
        [{ "field" => "value", "message" => "value must be a valid date" }]
      ), text
    end
  end

  it "SHP-28: #{cases['SHP-28']['name']}" do
    expect_rows("SHP-28", ShapesContractShapes::PatternIn)
    rows = cases["SHP-28"]["given"]["rows"]
    rows.each do |row|
      expect(row["validator"]).to eq("regex(code, AB|CD)")
      validator = Tina4::Validator.new(row["data"]).regex("code", "AB|CD")
      expect(validator.errors.map { |e| e[:message] }).to eq((row["problems"] || []).map { |p| p["message"] }), row["data"].inspect
    end
    expect(rows.size).to eq(6)

    # Swagger publishes the pattern anchored, ^(?:AB|CD)$.
    component = Tina4::Swagger.send(:shape_schema, ShapesContractShapes::PatternIn, {})
    expect(component).to eq(cases["SHP-28"]["then"]["swagger_component"])
  end

  # ── AC-11: the Validator's words ─────────────────────────────────────

  validator_rules = {
    "min_length(code, 3)" => ->(v) { v.min_length("code", 3) },
    "max_length(code, 5)" => ->(v) { v.max_length("code", 5) },
    "regex(code, ^[A-Z]+$)" => ->(v) { v.regex("code", "^[A-Z]+$") },
    "min(size, 1)" => ->(v) { v.min("size", 1) },
    "max(size, 10)" => ->(v) { v.max("size", 10) },
    "integer(size)" => ->(v) { v.integer("size") },
    "in_list(colour, [red, green])" => ->(v) { v.in_list("colour", %w[red green]) }
  }

  it "SHP-22: #{cases['SHP-22']['name']}" do
    cases["SHP-22"]["given"]["rows"].each do |row|
      expect(problems_of(ShapesContractShapes::RulesIn, row["data"])).to eq(row["problems"]), row["data"].inspect
      next unless row["validator"]

      validator = Tina4::Validator.new(row["data"])
      validator_rules.fetch(row["validator"]).call(validator)
      expect(validator.errors.map { |e| e[:message] }).to eq(row["problems"].map { |p| p["message"] }), row["validator"]
    end
  end

  # ── Declaring a shape ────────────────────────────────────────────────

  it "refuses at declaration a field kind a shape cannot read" do
    %i[blob_field json_field point_field].each do |refused|
      expect { Class.new(Tina4::Shape) { public_send(refused, :payload) } }
        .to raise_error(TypeError, /can't be read from outside data/), refused.to_s
    end
    expect { Class.new(Tina4::Shape) { foreign_key_field :user_id, references: "User" } }
      .to raise_error(TypeError, /can't be read from outside data/)
    expect { Class.new(Tina4::Shape) { shape_field :address, Hash } }.to raise_error(TypeError, /Tina4::Shape class/)
    expect { Class.new(Tina4::Shape) { list_field :things, of: Hash } }.to raise_error(TypeError, /list_field takes of:/)
    expect { Class.new(Tina4::Shape) { list_field :lines, of: ShapesContractShapes::LineIn, item: { max: 1 } } }
      .to raise_error(TypeError, /takes no rules/)
    expect { Class.new(Tina4::Shape) { integer_field :age, length: 3 } }.to raise_error(ArgumentError, /length/)
  end

  it "reads a field the way a Ruby caller writes it, with Symbol keys" do
    expect(canonical(ShapesContractShapes::AddressIn.read({ street: "a", city: "b" }))).to eq({ "street" => "a", "city" => "b" })
  end

  it "gives a subclass its parent's fields, then its own, and its refuse_unknown setting" do
    named = Class.new(Tina4::Shape) do
      refuse_unknown
      string_field :name, required: true
    end
    person = Class.new(named) { integer_field :age }
    expect(person.fields.keys).to eq(%w[name age])
    expect(canonical(person.read({ "name" => "Ada", "age" => "36" }))).to eq({ "name" => "Ada", "age" => 36 })
    expect(problems_of(person, { "name" => "Ada", "role" => "x" })).to eq([{ "field" => "role", "message" => "role is not allowed" }])
    expect(named.fields.keys).to eq(%w[name])
  end

  it "takes only a shape on a route" do
    route = Tina4::Route.new("POST", "/shapes/unit", proc {})
    expect(route.accepts).to be_nil
    expect(route.accepts(ShapesContractShapes::OrderIn)).to equal(route)
    expect(route.accepts).to equal(ShapesContractShapes::OrderIn)
    expect { route.accepts(Hash) }.to raise_error(ArgumentError, /Tina4::Shape class/)
    expect { route.accepts(nil) }.to raise_error(ArgumentError, /Tina4::Shape class/)
  end

  # ── AC-2, AC-3, AC-8, AC-9, AC-12, AC-13: over a real server ─────────

  describe "on a route, over a real server", :slow do
    routes = <<~RUBY
      require #{File.expand_path('support/shapes_contract_shapes', __dir__).inspect}
      include ShapesContractShapes

      CALLS = { n: 0 }
      CALLS_LOCK = Mutex.new
      def count_call = CALLS_LOCK.synchronize { CALLS[:n] += 1 }

      def plain(value)
        case value
        when Tina4::Shape then value.to_h.transform_values { |v| plain(v) }
        when Array then value.map { |v| plain(v) }
        when Time then value.strftime("%Y-%m-%dT%H:%M:%S.%LZ")
        else value
        end
      end

      # Lets a request through only with X-Let-In, so the spec can show the
      # route's own before-middleware runs before the shape is read.
      class LetInMiddleware
        def self.before_let_in(request, response)
          return nil if request.header("x-let-in") == "yes"

          response.json({ error: "kept out" }, 403)
          false
        end
      end

      shaped = proc do |request, response|
        count_call
        response.json({ body: request.body, data: plain(request.data) })
      end

      Tina4::Router.post("/shapes/orders", &shaped).accepts(OrderIn).no_auth
      Tina4::Router.post("/shapes/strict", &shaped).no_auth.accepts(StrictIn)
      Tina4::Router.post("/shapes/form", &shaped).accepts(FormIn).no_auth
      Tina4::Router.post("/shapes/secured", &shaped).accepts(OrderIn)
      Tina4::Router.post("/shapes/guarded", &shaped).accepts(OrderIn).no_auth.middleware(LetInMiddleware)
      Tina4::Router.post("/shapes/plain") do |request, response|
        count_call
        response.json({ body: request.body, data: request.data })
      end.no_auth
      Tina4.get("/shapes/calls") { |_request, response| response.json({ calls: CALLS[:n] }) }
    RUBY

    before(:all) do
      @server = ShapesWire.boot(routes, ready_path: "/shapes/calls", prefix: "shapes-rb-contract",
                                        env: { "TINA4_SWAGGER_ENABLED" => "true" })
    end

    after(:all) { @server&.destroy! }

    def send_to(path, request = nil, method: "POST", headers: {})
      ShapesWire.send_request(@server.port, method, path, request, headers: headers)
    end

    def calls
      answer = send_to("/shapes/calls", method: "GET")
      expect(answer[:status]).to eq(200)
      ShapesWire.json(answer)["calls"]
    end

    it "SHP-02: #{cases['SHP-02']['name']}" do
      given = cases["SHP-02"]["given"]
      expected = cases["SHP-02"]["then"]
      answer = send_to("/shapes/orders", given["request"])
      expect(answer[:status]).to eq(expected["/shapes/orders"]["status"]), answer[:body]
      expect(ShapesWire.json(answer)["code"]).to eq(expected["/shapes/orders"]["code"])
      answer = send_to("/shapes/plain", given["request"])
      expect(answer[:status]).to eq(expected["/shapes/plain"]["status"]), answer[:body]
      expect(ShapesWire.json(answer)).to eq(expected["/shapes/plain"]["json_body"])
    end

    it "SHP-03: #{cases['SHP-03']['name']}" do
      expected = cases["SHP-03"]["then"]
      before = calls
      answer = send_to("/shapes/orders", cases["SHP-03"]["given"]["request"])
      expect(answer[:status]).to eq(expected["status"]), answer[:body]
      expect(ShapesWire.json(answer)).to eq(expected["json_body"])
      expect(calls - before).to eq(expected["calls_added"])
    end

    it "SHP-23: #{cases['SHP-23']['name']}" do
      expected = cases["SHP-23"]["then"]
      before = calls
      answer = send_to("/shapes/orders", cases["SHP-23"]["given"]["request"])
      expect(answer[:status]).to eq(expected["status"]), answer[:body]
      expect(ShapesWire.json(answer)).to eq(expected["json_body"])
      # The envelope's keys come in the order the Validator idiom sends.
      expect(ShapesWire.json(answer).keys).to eq(%w[error code message status errors])
      expect(calls - before).to eq(expected["calls_added"])
    end

    it "SHP-13: #{cases['SHP-13']['name']}" do
      expected = cases["SHP-13"]["then"]["each_row"]
      cases["SHP-13"]["given"]["rows"].each do |row|
        before = calls
        answer = send_to("/shapes/orders", row["request"])
        expect(answer[:status]).to eq(expected["status"]), "#{row.inspect}: #{answer[:body]}"
        expect(ShapesWire.json(answer)).to eq(expected["json_body"]), row.inspect
        expect(calls - before).to eq(expected["calls_added"]), row.inspect
      end
    end

    it "SHP-15: #{cases['SHP-15']['name']}" do
      expected = cases["SHP-15"]["then"]["each_row"]
      cases["SHP-15"]["given"]["rows"].each do |row|
        before = calls
        answer = send_to("/shapes/orders", row["request"])
        expect(answer[:status]).to eq(expected["status"]), "#{row.inspect}: #{answer[:body][0, 300]}"
        expect(ShapesWire.json(answer)["code"]).to eq(expected["code"]), row.inspect
        expect(calls - before).to eq(expected["calls_added"]), row.inspect
      end
    end

    it "SHP-11 on a route: a shape that refuses unknown fields answers 400 with each one" do
      answer = send_to("/shapes/strict", { "json" => cases["SHP-11"]["given"]["data"] })
      expect(answer[:status]).to eq(400), answer[:body]
      expect(ShapesWire.json(answer)["errors"]).to eq(cases["SHP-11"]["then"]["problems"])
    end

    it "reads a form post the way a form sends it: a blank input is a field left out" do
      answer = send_to("/shapes/form", { "raw" => "count=&price=2.50&due=&size=&label=x",
                                         "content_type" => "application/x-www-form-urlencoded" })
      expect(answer[:status]).to eq(200), answer[:body]
      expect(ShapesWire.json(answer)["data"]).to eq({ "count" => nil, "price" => 2.5, "due" => nil, "size" => 3, "label" => "x" })
    end

    it "reads the shape after the auth gate: a caller with no token gets 401, not the shape's 400" do
      before = calls
      answer = send_to("/shapes/secured", { "json" => { "lines" => "none" } })
      expect(answer[:status]).to eq(401), answer[:body]
      expect(answer[:body]).not_to include("VALIDATION_FAILED")
      expect(calls).to eq(before)
    end

    it "reads the shape after the route's before-middleware" do
      before = calls
      kept_out = send_to("/shapes/guarded", { "json" => { "lines" => "none" } })
      expect([kept_out[:status], ShapesWire.json(kept_out)]).to eq([403, { "error" => "kept out" }])
      let_in = send_to("/shapes/guarded", { "json" => { "lines" => "none" } }, headers: { "X-Let-In" => "yes" })
      expect(let_in[:status]).to eq(400), let_in[:body]
      expect(ShapesWire.json(let_in)["code"]).to eq("VALIDATION_FAILED")
      expect(calls).to eq(before)
    end

    it "SHP-24: #{cases['SHP-24']['name']}" do
      expected = cases["SHP-24"]["then"]
      answer = send_to("/swagger/openapi.json", method: "GET")
      expect(answer[:status]).to eq(200), answer[:body][0, 300]
      spec = ShapesWire.json(answer)
      expected["request_bodies"].each do |path, body|
        expect(spec["paths"][path]["post"]["requestBody"]).to eq(body), path
      end
      expected["components"].each do |name, schema|
        expect(spec["components"]["schemas"][name]).to eq(schema), name
      end
      # The route without a shape keeps the request body it always had.
      expect(spec["paths"]["/shapes/plain"]["post"]["requestBody"]).to eq(
        { "content" => { "application/json" => { "schema" => { "type" => "object" } } } }
      )
    end
  end
end
