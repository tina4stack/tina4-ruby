# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# Single-connection mode lends its one connection exclusively (ADR-0074).
#
# Cross-framework regression for tina4stack/tina4-nodejs#231. In the
# single-connection mode (TINA4_DB_POOL=0; it was the default) two concurrent requests on the
# threaded built-in server shared one driver: request B's plain write ran
# inside request A's open transaction, B's auto-commit committed A's work, and
# A's rollback had nothing left to undo. B's reads also saw A's uncommitted row.
#
# The contract: a transaction owns the single connection until commit/rollback;
# a statement from another request WAITS for it (up to TINA4_DB_POOL_TIMEOUT)
# and then runs on its own. A wait past the timeout fails with an error naming
# TINA4_DB_POOL and leaves the owner's transaction untouched. The ORM, which
# goes through the same Database, follows the same contract.
#
# NO MOCKS: a real Tina4::WebServer child process, two genuinely concurrent
# HTTP requests, and a real database per engine (file SQLite always;
# PostgreSQL / MySQL when TINA4_TEST_PG_URL / TINA4_TEST_MYSQL_URL are set).

require "spec_helper"
require "json"
require "net/http"
require_relative "support/shutdown_probe"

module SingleConnectionProbe
  module_function

  DDL = {
    "sqlite" => "CREATE TABLE t4sc_ledger (id INTEGER PRIMARY KEY AUTOINCREMENT, note VARCHAR(100) NOT NULL)",
    "postgres" => "CREATE TABLE t4sc_ledger (id SERIAL PRIMARY KEY, note VARCHAR(100) NOT NULL)",
    "mysql" => "CREATE TABLE t4sc_ledger (id INT AUTO_INCREMENT PRIMARY KEY, note VARCHAR(100) NOT NULL) ENGINE=InnoDB"
  }.freeze

  def write_app(dir)
    path = File.join(dir, "app.rb")
    File.write(path, <<~RUBY)
      #{ShutdownProbe.load_guard}
      PROJECT_DIR = #{dir.inspect}
      Tina4.initialize!(PROJECT_DIR)
      DB = Tina4::Database.new(ENV.fetch("SC_URL"))
      Tina4.bind_database(DB)
      TABLE = "t4sc_ledger"

      class Ledger < Tina4::ORM
        table_name "t4sc_ledger"
        integer_field :id, primary_key: true, auto_increment: true
        string_field :note
      end

      def hold(request) = (request.query["hold"] || "0.6").to_f
      def note_rows = DB.fetch("SELECT note FROM \#{TABLE} ORDER BY id", [], limit: 1000).records.map { |r| r[:note] || r["note"] || r[:NOTE] }

      Tina4.get("/ping") { |_req, res| res.json({ ok: true }) }
      Tina4.get("/pool") { |_req, res| res.json({ size: DB.pool_size, pooled: !DB.pool.nil? }) }

      Tina4.get("/a/{action}") do |req, res|
        DB.start_transaction
        begin
          DB.execute("INSERT INTO \#{TABLE} (note) VALUES (?)", ["A \#{req.params['action']}"])
          sleep hold(req)
        ensure
          req.params["action"] == "commit" ? DB.commit : DB.rollback
        end
        res.json({ ok: true })
      end

      Tina4.get("/b") do |_req, res|
        sleep 0.2
        begin
          DB.execute("INSERT INTO \#{TABLE} (note) VALUES (?)", ["B auto-committed"])
          res.json({ ok: true })
        rescue StandardError => e
          res.json({ ok: false, error: e.message })
        end
      end

      Tina4.get("/c") do |_req, res|
        sleep 0.2
        res.json({ n: DB.fetch_one("SELECT COUNT(*) AS n FROM \#{TABLE}")[:n].to_i })
      end

      Tina4.get("/m") do |_req, res|
        sleep 0.2
        row = Ledger.new(note: "M orm-saved")
        saved = row.save
        res.json({ ok: !!saved, error: saved ? nil : row.errors })
      end

      Tina4.get("/q") do |_req, res|
        sleep 0.2
        res.json({ n: Ledger.count })
      end

      Tina4.get("/notes") { |_req, res| res.json({ notes: note_rows }) }
      Tina4.get("/reset") do |_req, res|
        DB.execute("DELETE FROM \#{TABLE}")
        res.json({ ok: true })
      end

      application = Tina4::RackApp.new(root_dir: PROJECT_DIR)
      Tina4::WebServer.new(application, host: "127.0.0.1", port: Integer(ENV.fetch("PROBE_PORT"))).start
    RUBY
    path
  end

  def prepare(engine, url)
    db = Tina4::Database.new(url)
    begin
      db.execute("DROP TABLE t4sc_ledger")
    rescue StandardError
      nil
    end
    db.execute(DDL.fetch(engine))
  ensure
    db&.close
  end

  def boot(engine, url)
    dir = SpecTmpdir.create("tina4-single-conn")
    url = "sqlite:///#{File.join(dir, 'ledger.db')}" if engine == "sqlite"
    prepare(engine, url)
    port = ShutdownProbe.free_port
    log_path = File.join(dir, "server.log")
    env = ShutdownProbe.base_env(
      "TINA4_OVERRIDE_CLIENT" => "true", "PROBE_PORT" => port.to_s, "TINA4_SUPPRESS" => "true",
      "TINA4_DB_POOL" => "0", "TINA4_DB_POOL_TIMEOUT" => "4", "TINA4_DATABASE_URL" => nil, "SC_URL" => url
    )
    pid = spawn(env, RbConfig.ruby, write_app(dir), chdir: dir, out: log_path, err: log_path, **ProcessGroup.spawn_options)
    ShutdownProbe::Server.new(pid, port, dir, log_path).wait_until_serving!("/ping")
  end

  def get(server, path)
    Net::HTTP.start("127.0.0.1", server.port, open_timeout: 5, read_timeout: 60) do |http|
      response = http.get(path)
      raise "#{path} -> #{response.code}: #{response.body[0, 400]}\n#{server.log[-2000, 2000]}" unless response.code == "200"

      JSON.parse(response.body)
    end
  end

  # Fire `first`, then `second` at once on another thread; both bodies.
  def concurrently(server, first, second)
    worker = Thread.new { get(server, first) }
    second_body = get(server, second)
    [worker.value, second_body]
  end
end

ENGINES = [["sqlite", nil]]
ENGINES << ["postgres", ENV["TINA4_TEST_PG_URL"]] if ENV["TINA4_TEST_PG_URL"].to_s != ""
ENGINES << ["mysql", ENV["TINA4_TEST_MYSQL_URL"]] if ENV["TINA4_TEST_MYSQL_URL"].to_s != ""

ENGINES.each do |engine, url|
  RSpec.describe "Single-connection transaction isolation (#{engine})" do
    before(:all) { @server = SingleConnectionProbe.boot(engine, url) }
    after(:all) { @server&.destroy! }

    def probe(path) = SingleConnectionProbe.get(@server, path)
    def both(first, second) = SingleConnectionProbe.concurrently(@server, first, second)

    it "runs TINA4_DB_POOL=0 on one connection" do
      expect(probe("/pool")).to eq("size" => 1, "pooled" => false)
    end

    it "rolls back only the owner's write and keeps a concurrent write" do
      probe("/reset")
      _, b = both("/a/rollback", "/b")
      expect(b["ok"]).to be(true), b.inspect
      expect(probe("/notes")["notes"]).to eq(["B auto-committed"])
    end

    it "keeps a committed transaction and a concurrent write" do
      probe("/reset")
      both("/a/commit", "/b")
      expect(probe("/notes")["notes"]).to eq(["A commit", "B auto-committed"])
    end

    it "never shows a concurrent read another request's uncommitted row" do
      probe("/reset")
      _, c = both("/a/rollback", "/c")
      expect(c["n"]).to eq(0)
    end

    it "keeps the ORM out of another request's transaction" do
      probe("/reset")
      _, m = both("/a/rollback", "/m")
      expect(m["ok"]).to be(true), m.inspect
      expect(probe("/notes")["notes"]).to eq(["M orm-saved"])
      probe("/reset")
      _, q = both("/a/rollback", "/q")
      expect(q["n"]).to eq(0)
    end

    it "fails a wait past TINA4_DB_POOL_TIMEOUT closed, naming TINA4_DB_POOL" do
      probe("/reset")
      _, b = both("/a/rollback?hold=6", "/b")
      expect(b["ok"]).to be(false)
      expect(b["error"]).to include("TINA4_DB_POOL")
      expect(probe("/notes")["notes"]).to eq([])
    end
  end
end
