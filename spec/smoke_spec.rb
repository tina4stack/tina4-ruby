# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "spec_helper"
require_relative "support/real_http"
require_relative "support/real_env"
require_relative "support/spec_browser"
require_relative "support/real_socket_pair"
require "tmpdir"
require "fileutils"
require "json"
require "digest"

# Comprehensive smoke test for Tina4 Ruby framework.
# Validates all key features work end-to-end using in-memory/temp resources.

RSpec.describe "Tina4 Smoke Test" do
  # Define a REAL, temporarily-named Tina4::ORM subclass for one example, then
  # take the constant away again. This replaces rspec-mocks' `stub_const`: the
  # class was always a genuine ORM subclass talking to a genuine SQLite
  # database (never a double), but `stub_const` is the mocking library's
  # constant machinery, and this file is meant to be provably free of it.
  # Object.const_set / remove_const is the plain-Ruby equivalent with the same
  # per-example lifecycle, which is what keeps ORM.inherited (lib/tina4/orm.rb:49)
  # from accumulating stale subclasses across the suite.
  def define_temp_model(name, &body)
    Object.send(:remove_const, name) if Object.const_defined?(name, false)
    Object.const_set(name, Class.new(Tina4::ORM, &body)).tap do
      (@temp_model_names ||= []) << name
    end
  end

  after(:each) do
    Array(@temp_model_names).each do |name|
      Object.send(:remove_const, name) if Object.const_defined?(name, false)
    end
    @temp_model_names = nil
  end

  # ────────────────────────────────────────────────────────────────────────
  # 1. Router
  # ────────────────────────────────────────────────────────────────────────
  describe "Router" do
    before { Tina4::Router.clear! }

    it "registers and matches a GET route" do
      Tina4::Router.get("/smoke/hello") { |_req, _res| "hello" }
      route, params = Tina4::Router.match("GET", "/smoke/hello")
      expect(route).not_to be_nil
      expect(route.method).to eq("GET")
      expect(params).to eq({})
    end

    it "registers and matches a POST route" do
      Tina4::Router.post("/smoke/data") { |_req, _res| "posted" }
      route, _params = Tina4::Router.match("POST", "/smoke/data")
      expect(route).not_to be_nil
      expect(route.method).to eq("POST")
    end

    it "extracts brace-style params {id}" do
      Tina4::Router.get("/smoke/users/{id}") { |_req, _res| "user" }
      route, params = Tina4::Router.match("GET", "/smoke/users/42")
      expect(route).not_to be_nil
      expect(params[:id]).to eq("42")
    end

    it "extracts typed params {id:int}" do
      Tina4::Router.add("GET", "/smoke/items/{id:int}", proc { "item" })
      route, params = Tina4::Router.match("GET", "/smoke/items/7")
      expect(route).not_to be_nil
      expect(params[:id]).to eq(7)
    end

    it "extracts multiple params" do
      Tina4::Router.get("/smoke/{a}/and/{b}") { "pair" }
      route, params = Tina4::Router.match("GET", "/smoke/foo/and/bar")
      expect(route).not_to be_nil
      expect(params[:a]).to eq("foo")
      expect(params[:b]).to eq("bar")
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 2. ORM
  # ────────────────────────────────────────────────────────────────────────
  describe "ORM" do
    let(:db) do
      Tina4::Database.new(":memory:", driver_name: "sqlite")
    end

    before do
      db.execute("CREATE TABLE IF NOT EXISTS smoke_widgets (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT, weight REAL)")
      # Define a fresh model class each time to avoid cross-test pollution
      define_temp_model("SmokeWidget") do
        table_name "smoke_widgets"
        integer_field :id, primary_key: true, auto_increment: true
        string_field :name
        float_field :weight
      end
      SmokeWidget.db = db
    end

    after { db.close }

    it "saves, loads, and converts to hash" do
      w = SmokeWidget.new(name: "Bolt", weight: 1.5)
      expect(w.save).to be_truthy
      expect(w.id).not_to be_nil

      loaded = SmokeWidget.new
      expect(loaded.load("id = ?", [w.id])).to be true
      expect(loaded.name).to eq("Bolt")

      h = loaded.to_h
      expect(h[:name]).to eq("Bolt")
      expect(h[:weight]).to eq(1.5)
    end

    it "deletes a record" do
      w = SmokeWidget.create(name: "Temp", weight: 0.1)
      expect(w.persisted?).to be true
      expect(w.delete).to be true
      expect(SmokeWidget.find_by_id(w.id)).to be_nil
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 3. Database (SQLite in-memory CRUD)
  # ────────────────────────────────────────────────────────────────────────
  describe "Database" do
    let(:db) { Tina4::Database.new(":memory:", driver_name: "sqlite") }
    after { db.close }

    it "creates tables, inserts, selects, updates, deletes" do
      db.execute("CREATE TABLE smoke_items (id INTEGER PRIMARY KEY, val TEXT)")

      # Insert
      db.insert(:smoke_items, { id: 1, val: "alpha" })
      db.insert(:smoke_items, { id: 2, val: "beta" })

      # Select
      rows = db.fetch("SELECT * FROM smoke_items ORDER BY id")
      expect(rows.count).to eq(2)
      expect(rows.first[:val]).to eq("alpha")

      # Update
      db.update(:smoke_items, { val: "ALPHA" }, { id: 1 })
      row = db.fetch_one("SELECT val FROM smoke_items WHERE id = ?", [1])
      expect(row[:val]).to eq("ALPHA")

      # Delete
      db.delete(:smoke_items, { id: 2 })
      expect(db.fetch("SELECT * FROM smoke_items").count).to eq(1)

      # table_exists?
      expect(db.table_exists?("smoke_items")).to be true
      expect(db.table_exists?("no_such_table")).to be false
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 4. Frond templates
  # ────────────────────────────────────────────────────────────────────────
  describe "Frond templates" do
    let(:tmpdir) { Dir.mktmpdir("tina4_frond") }
    let(:engine) { Tina4::Frond.new(template_dir: tmpdir) }
    after { FileUtils.rm_rf(tmpdir) }

    it "renders variables" do
      result = engine.render_string("Hello {{ name }}!", { name: "Tina4" })
      expect(result).to eq("Hello Tina4!")
    end

    it "applies filters" do
      result = engine.render_string("{{ word | upper }}", { word: "hello" })
      expect(result).to eq("HELLO")
    end

    it "supports template inheritance" do
      File.write(File.join(tmpdir, "base.html"), "START{% block body %}default{% endblock %}END")
      File.write(File.join(tmpdir, "child.html"), "{% extends 'base.html' %}{% block body %}custom{% endblock %}")

      result = engine.render("child.html")
      expect(result).to include("START")
      expect(result).to include("custom")
      expect(result).to include("END")
      expect(result).not_to include("default")
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 5. Error templates
  # ────────────────────────────────────────────────────────────────────────
  describe "Error templates" do
    it "renders a 404 error page" do
      html = Tina4::Template.render_error(404)
      expect(html).to include("404")
    end

    it "renders a 500 error page" do
      html = Tina4::Template.render_error(500)
      expect(html).to include("500")
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 6. Sessions (file handler)
  # ────────────────────────────────────────────────────────────────────────
  describe "Sessions" do
    let(:tmpdir) { Dir.mktmpdir("tina4_sessions") }
    let(:client) { Tina4::TestClient.new(Tina4::RackApp.new(root_dir: tmpdir)) }

    before do
      Tina4::Router.clear!
      # The file handler, in a throwaway directory.
      set_real_env("TINA4_SESSION_BACKEND" => nil, "TINA4_SESSION_PATH" => File.join(tmpdir, "sessions"))
      Tina4::Router.post("/smoke/session") do |req, res|
        req.session["user"] = "alice"
        res.json({ ok: true })
      end.no_auth
      Tina4::Router.get("/smoke/session") { |req, res| res.json({ user: req.session["user"] }) }
      Tina4::Router.post("/smoke/session/end") do |req, res|
        req.session.destroy
        res.json({ ok: true })
      end.no_auth
    end

    after do
      Tina4::Router.clear!
      FileUtils.rm_rf(tmpdir)
    end

    it "creates, reads, and destroys a session" do
      browser = SpecBrowser.new(client)
      expect(browser.post("/smoke/session").status).to eq(200)
      session_id = browser.session_id
      expect(session_id).not_to be_nil

      # Read back on the next request, through the cookie
      expect(browser.get("/smoke/session").json["user"]).to eq("alice")
      # ...and not by a browser without it
      expect(SpecBrowser.new(client).get("/smoke/session").json["user"]).to be_nil

      # Destroy, then present the old id again: the data is gone
      expect(browser.post("/smoke/session/end").status).to eq(200)
      replay = client.get("/smoke/session", headers: { "Cookie" => "#{Tina4::Session.cookie_name}=#{session_id}" })
      expect(replay.json["user"]).to be_nil
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 7. Auth / JWT
  # ────────────────────────────────────────────────────────────────────────
  describe "Auth/JWT" do
    let(:tmpdir) { Dir.mktmpdir("tina4_auth") }
    before { Tina4::Auth.setup(tmpdir) }
    after { FileUtils.rm_rf(tmpdir) }

    it "creates and validates a token" do
      token = Tina4::Auth.create_token({ "sub" => "user1" })
      expect(token).to be_a(String)

      result = Tina4::Auth.validate_token(token)
      expect(result[:valid]).to be true
      expect(result[:payload]["sub"]).to eq("user1")
    end

    it "rejects an expired token" do
      # An already-expired token, signed with the real key (get_token always
      # stamps its own exp, and a lifetime of 0 or less now means the default).
      now = Time.now.to_i
      token = Tina4::Auth.hmac_encode({ "sub" => "expired", "iat" => now - 120, "exp" => now - 60 }, ENV["TINA4_SECRET"])
      result = Tina4::Auth.validate_token(token)
      expect(result[:valid]).to be false
      expect(result[:error]).to include("expired").or include("Expired").or include("Signature")
    end

    it "hashes and checks a password" do
      hash = Tina4::Auth.hash_password("s3cret!")
      # PBKDF2-SHA256 hash starts with "pbkdf2_sha256$"
      expect(hash.to_s).to start_with("pbkdf2_sha256$")
      expect(Tina4::Auth.check_password("s3cret!", hash.to_s)).to be true
      expect(Tina4::Auth.check_password("wrong", hash.to_s)).to be false
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 8. Middleware
  # ────────────────────────────────────────────────────────────────────────
  describe "Middleware" do
    let(:tmpdir) { Dir.mktmpdir("tina4_mw") }
    let(:client) { Tina4::TestClient.new(Tina4::RackApp.new(root_dir: tmpdir)) }
    let(:log) { [] }

    before do
      Tina4::Middleware.clear!
      Tina4::Router.clear!
      calls = log
      Tina4::Router.get("/smoke/mw") { |_req, res| calls << :handler; res.json({ ok: true }) }
    end

    after do
      Tina4::Middleware.clear!
      Tina4::Router.clear!
      FileUtils.rm_rf(tmpdir)
    end

    it "runs before and after hooks" do
      calls = log
      Tina4::Middleware.before { |_req, _res| calls << :before; true }
      Tina4::Middleware.after  { |_req, _res| calls << :after }

      response = client.get("/smoke/mw")
      expect(response.status).to eq(200)
      expect(log).to eq([:before, :handler, :after])
    end

    it "halts on before returning false" do
      Tina4::Middleware.before { |_req, _res| false }

      client.get("/smoke/mw")
      expect(log).not_to include(:handler)
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 9. Queue
  # ────────────────────────────────────────────────────────────────────────
  describe "Queue" do
    let(:tmpdir) { Dir.mktmpdir("tina4_queue") }
    after { FileUtils.rm_rf(tmpdir) }

    it "pushes and pops a job with correct payload" do
      backend = Tina4::QueueBackends::LiteBackend.new(dir: tmpdir)
      queue = Tina4::Queue.new(topic: "smoke.jobs", backend: backend)

      msg = queue.produce("smoke.jobs", { action: "test", value: 42 })
      expect(msg).to be_a(Tina4::Job)
      expect(msg.payload[:action]).to eq("test")

      received = nil
      queue.consume("smoke.jobs", iterations: 1) { |job| received = job; job.complete }

      expect(received).not_to be_nil
      expect(received.payload["action"]).to eq("test")
      expect(received.payload["value"]).to eq(42)
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 10. GraphQL
  # ────────────────────────────────────────────────────────────────────────
  describe "GraphQL" do
    it "adds types, queries, mutations and executes" do
      schema = Tina4::GraphQLSchema.new

      user_type = Tina4::GraphQLType.new("User", :object, fields: {
        "id" => { type: "ID" },
        "name" => { type: "String" }
      })
      schema.add_type(user_type)

      schema.add_query("user", type: "User", args: { "id" => { type: "ID!" } }) do |_root, args, _ctx|
        { "id" => args["id"], "name" => "Alice" }
      end

      schema.add_mutation("createUser", type: "User", args: { "name" => { type: "String!" } }) do |_root, args, _ctx|
        { "id" => "99", "name" => args["name"] }
      end

      gql = Tina4::GraphQL.new(schema)

      # Execute query
      result = gql.execute('{ user(id: "1") { id name } }')
      expect(result["data"]["user"]["name"]).to eq("Alice")

      # Execute mutation
      result = gql.execute('mutation { createUser(name: "Bob") { id name } }')
      expect(result["data"]["createUser"]["name"]).to eq("Bob")
    end

    it "auto-generates from ORM class" do
      db = Tina4::Database.new(":memory:", driver_name: "sqlite")
      db.execute("CREATE TABLE smoke_gql_items (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT)")

      define_temp_model("SmokeGqlItem") do
        table_name "smoke_gql_items"
        integer_field :id, primary_key: true, auto_increment: true
        string_field :title
      end
      SmokeGqlItem.db = db

      schema = Tina4::GraphQLSchema.new
      schema.from_orm(SmokeGqlItem)

      expect(schema.types["SmokeGqlItem"]).not_to be_nil
      expect(schema.queries).to have_key("smoke_gql_item")
      expect(schema.mutations).to have_key("createSmokeGqlItem")
      db.close
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 11. Swagger
  # ────────────────────────────────────────────────────────────────────────
  describe "Swagger" do
    before { Tina4::Router.clear! }

    it "generates an OpenAPI spec" do
      Tina4::Router.get("/api/smoke/items") { "items" }
      Tina4::Router.post("/api/smoke/items") { "create" }

      spec = Tina4::Swagger.generate
      expect(spec["openapi"]).to eq("3.0.3")
      expect(spec["paths"]).to have_key("/api/smoke/items")
      expect(spec["paths"]["/api/smoke/items"]).to have_key("get")
      expect(spec["paths"]["/api/smoke/items"]).to have_key("post")
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 12. i18n / Localization
  # ────────────────────────────────────────────────────────────────────────
  describe "i18n" do
    before do
      @previous_locale = Tina4::Localization.current_locale
      Tina4::Localization.current_locale = "en"
    end

    after { Tina4::Localization.current_locale = @previous_locale }

    it "translates a key and switches locale" do
      Tina4::Localization.add("en", "smoke_greeting", "Hello")
      Tina4::Localization.add("fr", "smoke_greeting", "Bonjour")

      expect(Tina4::Localization.t("smoke_greeting")).to eq("Hello")

      Tina4::Localization.current_locale = "fr"
      expect(Tina4::Localization.t("smoke_greeting")).to eq("Bonjour")
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 13. FakeData
  # ────────────────────────────────────────────────────────────────────────
  describe "FakeData" do
    it "produces deterministic data with the same seed" do
      fake1 = Tina4::FakeData.new(seed: 123)
      fake2 = Tina4::FakeData.new(seed: 123)

      expect(fake1.name).to eq(fake2.name)
      expect(fake1.email).to eq(fake2.email)
      expect(fake1.integer(min: 0, max: 10_000)).to eq(fake2.integer(min: 0, max: 10_000))
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 14. Migrations
  # ────────────────────────────────────────────────────────────────────────
  describe "Migrations" do
    let(:tmpdir) { Dir.mktmpdir("tina4_migrations") }
    let(:db) { Tina4::Database.new(":memory:", driver_name: "sqlite") }
    after do
      db.close
      FileUtils.rm_rf(tmpdir)
    end

    it "runs a SQL migration and verifies the table" do
      migration = Tina4::Migration.new(db, migrations_dir: tmpdir)

      # Create a SQL migration file
      File.write(File.join(tmpdir, "001_create_smoke_logs.sql"),
        "CREATE TABLE smoke_logs (id INTEGER PRIMARY KEY, message TEXT);")

      results = migration.run
      expect(results).not_to be_empty
      expect(results.first[:status]).to eq("success")
      expect(db.table_exists?("smoke_logs")).to be true
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 15. AutoCRUD
  # ────────────────────────────────────────────────────────────────────────
  describe "AutoCRUD" do
    before do
      Tina4::Router.clear!
      Tina4::AutoCrud.clear!
    end

    it "registers a model and creates REST routes" do
      db = Tina4::Database.new(":memory:", driver_name: "sqlite")
      db.execute("CREATE TABLE smoke_products (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)")

      define_temp_model("SmokeProduct") do
        table_name "smoke_products"
        integer_field :id, primary_key: true, auto_increment: true
        string_field :name
      end
      SmokeProduct.db = db

      Tina4::AutoCrud.register(SmokeProduct)
      Tina4::AutoCrud.generate_routes

      # Verify routes exist
      route_get, _ = Tina4::Router.match("GET", "/api/smoke_products")
      route_post, _ = Tina4::Router.match("POST", "/api/smoke_products")
      route_single, _ = Tina4::Router.match("GET", "/api/smoke_products/1")
      route_put, _ = Tina4::Router.match("PUT", "/api/smoke_products/1")
      route_del, _ = Tina4::Router.match("DELETE", "/api/smoke_products/1")

      expect(route_get).not_to be_nil
      expect(route_post).not_to be_nil
      expect(route_single).not_to be_nil
      expect(route_put).not_to be_nil
      expect(route_del).not_to be_nil

      db.close
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 16. Response Cache
  # ────────────────────────────────────────────────────────────────────────
  describe "ResponseCache" do
    it "caches a response and returns it on hit" do
      cache = Tina4::ResponseCache.new(ttl: 60)
      expect(cache.enabled?).to be true

      # Internal store/lookup are private — middleware-only public API.
      # Use the @internal test seam to exercise the same code path.
      cache._internal_store("GET", "/cached", 200, "application/json", '{"ok":true}')

      hit = cache._internal_lookup("GET", "/cached")
      expect(hit).not_to be_nil
      expect(hit.body).to eq('{"ok":true}')
      expect(hit.status_code).to eq(200)
    end

    it "returns nil for non-GET" do
      cache = Tina4::ResponseCache.new(ttl: 60)
      cache._internal_store("POST", "/cached", 200, "text/plain", "body")
      expect(cache._internal_lookup("POST", "/cached")).to be_nil
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 17. SQL Translation
  # ────────────────────────────────────────────────────────────────────────
  describe "SQLTranslator" do
    it "converts || to CONCAT (literal-safe operand chain)" do
      result = Tina4::SQLTranslator.concat_pipes_to_func("SELECT a || b FROM t")
      expect(result).to eq("SELECT CONCAT(a, b) FROM t")
    end

    it "converts ILIKE to LOWER LIKE" do
      result = Tina4::SQLTranslator.ilike_to_like("name ILIKE '%x%'")
      expect(result).to eq("LOWER(name) LIKE LOWER('%x%')")
    end

    it "converts TRUE/FALSE to 1/0" do
      result = Tina4::SQLTranslator.boolean_to_int("SELECT * FROM t WHERE active = TRUE")
      expect(result).to eq("SELECT * FROM t WHERE active = 1")
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 18. AI Detection
  # ────────────────────────────────────────────────────────────────────────
  describe "AI Detection" do
    it "returns tool list and is_installed works for an empty directory" do
      tmpdir = Dir.mktmpdir("tina4_ai")
      expect(Tina4::AI::AI_TOOLS).to be_an(Array)
      expect(Tina4::AI::AI_TOOLS).not_to be_empty
      # No AI tools should be installed in an empty dir
      none_installed = Tina4::AI::AI_TOOLS.none? { |t| Tina4::AI.is_installed(tmpdir, t) }
      expect(none_installed).to be true
      FileUtils.rm_rf(tmpdir)
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 19. DevMailbox
  # ────────────────────────────────────────────────────────────────────────
  describe "DevMailbox" do
    let(:tmpdir) { Dir.mktmpdir("tina4_mailbox") }
    after { FileUtils.rm_rf(tmpdir) }

    it "captures an email and reads it back" do
      mailbox = Tina4::DevMailbox.new(mailbox_dir: tmpdir)
      result = mailbox.capture(
        to: "test@localhost",
        subject: "Smoke test email",
        body: "This is a test."
      )
      expect(result[:success]).to be true
      expect(result[:id]).not_to be_nil

      msg = mailbox.read(result[:id])
      expect(msg[:subject]).to eq("Smoke test email")
      expect(msg[:to]).to include("test@localhost")
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 20. Static files (MIME detection)
  # ────────────────────────────────────────────────────────────────────────
  describe "Static files / MIME" do
    it "detects common MIME types" do
      expect(Tina4::Response::MIME_TYPES[".html"]).to eq("text/html")
      expect(Tina4::Response::MIME_TYPES[".css"]).to eq("text/css")
      expect(Tina4::Response::MIME_TYPES[".js"]).to eq("application/javascript")
      expect(Tina4::Response::MIME_TYPES[".png"]).to eq("image/png")
      expect(Tina4::Response::MIME_TYPES[".json"]).to eq("application/json")
      expect(Tina4::Response::MIME_TYPES[".pdf"]).to eq("application/pdf")
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 21. DotEnv
  # ────────────────────────────────────────────────────────────────────────
  describe "DotEnv" do
    let(:tmpdir) { Dir.mktmpdir("tina4_env") }
    after { FileUtils.rm_rf(tmpdir) }

    it "loads env vars from a .env file" do
      File.write(File.join(tmpdir, ".env"), "SMOKE_TEST_VAR=\"smoke_value\"\n")
      set_real_env("SMOKE_TEST_VAR" => nil) # unset now, restored after the example
      Tina4::Env.load_env(tmpdir)
      expect(ENV["SMOKE_TEST_VAR"]).to eq("smoke_value")
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 22. WSDL
  # ────────────────────────────────────────────────────────────────────────
  describe "WSDL" do
    it "creates a service definition with operations" do
      svc = Tina4::WSDL::Service.new(name: "SmokeService")
      svc.add_operation("GetItem",
        input_params: { id: :integer },
        output_params: { name: :string, price: :float }
      ) { |params| { name: "Widget", price: 9.99 } }

      wsdl = svc.generate_wsdl("http://localhost/soap")
      expect(wsdl).to include("SmokeService")
      expect(wsdl).to include("GetItem")
      expect(wsdl).to include("definitions")
      expect(wsdl).to include("http://localhost/soap")
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 23. WebSocket
  # ────────────────────────────────────────────────────────────────────────
  describe "WebSocket" do
    it "computes a valid accept key from client key + GUID" do
      client_key = "dGhlIHNhbXBsZSBub25jZQ=="
      accept = Tina4::Base64.strict_encode64(
        Digest::SHA1.digest("#{client_key}#{Tina4::WebSocket::GUID}")
      )
      # The accept key should be a non-empty Base64 string
      expect(accept).to be_a(String)
      expect(accept).not_to be_empty
      # Verify the GUID constant is the RFC 6455 §1.3 magic value: a wrong GUID
      # makes every real browser refuse the upgrade (raw clients still connect).
      expect(Tina4::WebSocket::GUID).to eq("258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
      expect(accept).to eq("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
    end

    it "builds a valid WebSocket frame" do
      framework, peer = RealSocketPair.open
      conn = Tina4::WebSocketConnection.new("test-id", framework)
      conn.send_text("hi")
      # What crossed the real socket
      frame = RealSocketPair.read_frame(peer)
      expect(frame.bytesize).to eq(4)
      # First byte: FIN + opcode 1 (text)
      expect(frame.bytes[0]).to eq(0x81)
      # Second byte: length 2 (no mask)
      expect(frame.bytes[1]).to eq(2)
      expect(frame.byteslice(2, 2)).to eq("hi")
    ensure
      RealSocketPair.close_all(framework, peer)
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 24. Events
  # ────────────────────────────────────────────────────────────────────────
  describe "Events" do
    after { Tina4::Events.clear }

    it "supports on and emit" do
      received = nil
      Tina4::Events.on("smoke.test") { |data| received = data }
      Tina4::Events.emit("smoke.test", "payload")
      expect(received).to eq("payload")
    end

    it "supports once (fires only once)" do
      count = 0
      Tina4::Events.once("smoke.once") { count += 1 }
      Tina4::Events.emit("smoke.once")
      Tina4::Events.emit("smoke.once")
      expect(count).to eq(1)
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 25. Service Runner (cron matching)
  # ────────────────────────────────────────────────────────────────────────
  describe "ServiceRunner" do
    it "matches a cron pattern" do
      # "* * * * *" matches everything
      expect(Tina4::ServiceRunner.match_cron?("* * * * *")).to be true

      # Exact minute match
      now = Time.now
      pattern = "#{now.min} #{now.hour} * * *"
      expect(Tina4::ServiceRunner.match_cron?(pattern, now)).to be true

      # Non-matching minute
      bad_min = (now.min + 1) % 60
      bad_pattern = "#{bad_min} #{now.hour} * * *"
      expect(Tina4::ServiceRunner.match_cron?(bad_pattern, now)).to be false
    end

    it "matches step patterns like */5" do
      t = Time.new(2026, 1, 1, 12, 0, 0) # minute = 0
      expect(Tina4::ServiceRunner.match_cron?("*/5 * * * *", t)).to be true

      t2 = Time.new(2026, 1, 1, 12, 3, 0) # minute = 3
      expect(Tina4::ServiceRunner.match_cron?("*/5 * * * *", t2)).to be false
    end
  end

  # ────────────────────────────────────────────────────────────────────────
  # 26. Container (DI)
  # ────────────────────────────────────────────────────────────────────────
  describe "Container" do
    before { Tina4::Container.reset }

    it "registers and resolves an instance" do
      Tina4::Container.register(:smoke_svc, "hello_service")
      expect(Tina4::Container.get(:smoke_svc)).to eq("hello_service")
    end

    it "registers and resolves a transient factory" do
      call_count = 0
      Tina4::Container.register(:smoke_transient) { call_count += 1; "lazy_value" }
      expect(Tina4::Container.get(:smoke_transient)).to eq("lazy_value")
      # Second get calls factory again (transient)
      Tina4::Container.get(:smoke_transient)
      expect(call_count).to eq(2)
    end

    it "registers and resolves a singleton factory" do
      call_count = 0
      Tina4::Container.singleton(:smoke_singleton) { call_count += 1; "singleton_value" }
      expect(Tina4::Container.get(:smoke_singleton)).to eq("singleton_value")
      # Second get returns memoized instance
      Tina4::Container.get(:smoke_singleton)
      expect(call_count).to eq(1)
    end

    it "raises on unknown service" do
      expect { Tina4::Container.get(:nonexistent) }.to raise_error(KeyError)
    end
  end
end
