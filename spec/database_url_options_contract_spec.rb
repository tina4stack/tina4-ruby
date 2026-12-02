# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# Database URL query options -- ADR-0113 (tina4-nodejs#229, Feature 4 decision
# 4). The SAME case names are proven in all four frameworks; the shared fixture
# is tina4-documentation/plan/v3/fixtures/database_url_options_contract.json.
#
# Real engines only, no doubles: the lab PostgreSQL (TLS off), MySQL, SQL Server
# and Firebird. "Refused BEFORE connecting" is proven by pointing the URL at a
# closed port: a check that ran after the connect would surface the refused
# connection instead of the option error.
#
# Before this change Ruby handed the whole postgres URL to libpq (so libpq
# keywords already worked there), dropped the MySQL and Firebird query apart
# from Firebird's charset, and put the SQL Server query INTO the database name.
#
# Env contract (identical to migration_contract_spec.rb): TINA4_TEST_PG_*,
# TINA4_TEST_MYSQL_*, TINA4_TEST_MSSQL_*, TINA4_TEST_FIREBIRD_URL.

require "spec_helper"
require "socket"
require "securerandom"
require "json"
require "tmpdir"
require_relative "support/real_log_capture"

RSpec.describe "Tina4 database URL query options contract (ADR-0113)" do
  include RealLogCapture

  DBOPT_PG_HOST = ENV.fetch("TINA4_TEST_PG_HOST", "127.0.0.1")
  DBOPT_PG_PORT = ENV.fetch("TINA4_TEST_PG_PORT", "55432").to_i
  DBOPT_PG_USER = ENV.fetch("TINA4_TEST_PG_USERNAME", "tina4")
  DBOPT_PG_PASS = ENV.fetch("TINA4_TEST_PG_PASSWORD", "tina4")
  DBOPT_PG_DB   = ENV.fetch("TINA4_TEST_PG_DB", "tina4_rb")

  DBOPT_MYSQL_HOST = ENV.fetch("TINA4_TEST_MYSQL_HOST", "127.0.0.1")
  DBOPT_MYSQL_PORT = ENV.fetch("TINA4_TEST_MYSQL_PORT", "3306").to_i
  DBOPT_MYSQL_USER = ENV.fetch("TINA4_TEST_MYSQL_USERNAME", "tina4")
  DBOPT_MYSQL_PASS = ENV.fetch("TINA4_TEST_MYSQL_PASSWORD", "tina4")
  DBOPT_MYSQL_DB   = ENV.fetch("TINA4_TEST_MYSQL_DB", "tina4_test")

  DBOPT_MSSQL_HOST = ENV.fetch("TINA4_TEST_MSSQL_HOST", "127.0.0.1")
  DBOPT_MSSQL_PORT = ENV.fetch("TINA4_TEST_MSSQL_PORT", "1433").to_i
  DBOPT_MSSQL_USER = ENV.fetch("TINA4_TEST_MSSQL_USERNAME", "sa")
  DBOPT_MSSQL_PASS = ENV.fetch("TINA4_TEST_MSSQL_PASSWORD", "TinaSQL123!Secure")
  DBOPT_MSSQL_DB   = ENV.fetch("TINA4_TEST_MSSQL_DB", "tina4_test")

  # A port nothing listens on: reaching the driver's connect would fail with
  # "connection refused", never with an option error.
  DBOPT_CLOSED = "127.0.0.1:1"

  # A value that must never appear in any message.
  DBOPT_SECRET = "s3cr3t-0pt10n-v4lue"

  def tcp_reachable?(host, port, timeout: 1.0)
    Socket.tcp(host, port, connect_timeout: timeout) { true }
  rescue StandardError
    false
  end

  def need!(engine, host, port)
    skip "[needs:#{engine}] #{engine} not reachable at #{host}:#{port}" unless tcp_reachable?(host, port)
  end

  def pg_url(query)
    need!("postgres", DBOPT_PG_HOST, DBOPT_PG_PORT)
    "postgres://#{DBOPT_PG_HOST}:#{DBOPT_PG_PORT}/#{DBOPT_PG_DB}?#{query}"
  end

  def pg_db(query)
    Tina4::Database.new(pg_url(query), username: DBOPT_PG_USER, password: DBOPT_PG_PASS)
  end

  def mysql_db(query)
    need!("mysql", DBOPT_MYSQL_HOST, DBOPT_MYSQL_PORT)
    Tina4::Database.new("mysql://#{DBOPT_MYSQL_HOST}:#{DBOPT_MYSQL_PORT}/#{DBOPT_MYSQL_DB}?#{query}",
                        username: DBOPT_MYSQL_USER, password: DBOPT_MYSQL_PASS)
  end

  def mssql_db(query)
    need!("mssql", DBOPT_MSSQL_HOST, DBOPT_MSSQL_PORT)
    Tina4::Database.new("mssql://#{DBOPT_MSSQL_HOST}:#{DBOPT_MSSQL_PORT}/#{DBOPT_MSSQL_DB}?#{query}",
                        username: DBOPT_MSSQL_USER, password: DBOPT_MSSQL_PASS)
  end

  # The option refusal itself, out of the first-use error. The prefix before it
  # is Database's own connection-target display (the redacted URL, query and
  # all), which ADR-0113 leaves unchanged; the refusal must not add the value.
  def refusal(error)
    error.message[/DatabaseUrl: .*\z/m].to_s
  end

  # The error the first real use raises (Database degrades at boot and
  # re-raises the connect cause at the point of use).
  def first_use_error(db, probe = "SELECT 1 AS one")
    db.fetch_one(probe)
    nil
  rescue StandardError => e
    e
  ensure
    db.close
  end

  # ── query-is-options-not-database ───────────────────────────────────────

  it "query_string_never_reaches_the_database_name" do
    {
      "postgres://u:p@h:5432/sales?sslmode=require" => "sales",
      "mysql://u:p@h/sales?charset=latin1" => "sales",
      "mssql://u:p@h:1433/sales?encrypt=true&readOnlyIntent=true" => "sales",
      "sqlserver://u:p@h/sales?encrypt=false" => "sales",
      "firebird://u:p@h:3050//var/lib/firebird/app.fdb?charset=NONE" => "/var/lib/firebird/app.fdb"
    }.each do |url, database|
      parsed = Tina4::DatabaseUrl.new(url)
      expect(parsed.database).to eq(database), url
      expect(parsed.dsn).not_to include("?")
    end

    # A "?" inside the password is not the query (the shared last-@ rule).
    parsed = Tina4::DatabaseUrl.new("mssql://u:pa?ss@h/sales?encrypt=false")
    expect([parsed.password, parsed.database, parsed.options]).to eq(["pa?ss", "sales", { "encrypt" => ["false"] }])

    # The driver itself connects to the name before the "?" (the tiny_tds
    # parse used to keep the whole tail): proven live in
    # mssql_database_name_excludes_the_query.
  end

  it "query_options_are_percent_decoded_in_order" do
    parsed = Tina4::DatabaseUrl.new("postgres://h/db?b=2&a=%C3%A9&&b=x%2By+z&flag")
    expect(parsed.options).to eq("b" => ["2", "x+y+z"], "a" => ["é"], "flag" => [""])
    expect(parsed.options.keys).to eq(%w[b a flag])

    # A malformed escape is refused by name, never echoed.
    expect { Tina4::DatabaseUrl.new("postgres://h/db?sslpassword=#{DBOPT_SECRET}%zz") }
      .to raise_error(ArgumentError) { |e|
        expect(e.message).to eq("DatabaseUrl: malformed percent-encoding in the query")
        expect(e.message).not_to include(DBOPT_SECRET)
      }

    # sqlite / odbc are parsed raw and mongodb keeps its query for the driver.
    expect(Tina4::DatabaseUrl.new("mongodb://h/app?replicaSet=rs0").options).to eq({})
  end

  # ── unknown-option-refused ──────────────────────────────────────────────

  it "unsupported_option_is_refused_without_echoing_its_value" do
    {
      "mysql" => ["mysql://u:p@#{DBOPT_CLOSED}/db?ssl-ca=#{DBOPT_SECRET}",
                  "DatabaseUrl: unsupported option 'ssl-ca' for mysql (supported: charset)"],
      "mssql" => ["mssql://u:p@#{DBOPT_CLOSED}/db?readOnlyIntent=#{DBOPT_SECRET}",
                  "DatabaseUrl: unsupported option 'readOnlyIntent' for mssql " \
                  "(supported: encrypt, trustServerCertificate)"],
      "firebird" => ["firebird://u:p@#{DBOPT_CLOSED}//tmp/x.fdb?driver=#{DBOPT_SECRET}",
                     "DatabaseUrl: unsupported option 'driver' for firebird (supported: charset)"]
    }.each do |engine, (url, message)|
      error = first_use_error(Tina4::Database.new(url))
      expect(error).to be_a(Tina4::DatabaseConnectionError), engine
      expect(error.message).to include(message)
      expect(refusal(error)).not_to include(DBOPT_SECRET)
    end

    # A value outside the allowed set is refused by key, value not echoed.
    error = first_use_error(Tina4::Database.new("mssql://u:p@#{DBOPT_CLOSED}/db?encrypt=#{DBOPT_SECRET}"))
    expect(error.message).to include("DatabaseUrl: invalid value for option 'encrypt' for mssql (expected: true, false)")
    expect(refusal(error)).not_to include(DBOPT_SECRET)
  end

  it "repeated_option_is_refused" do
    error = first_use_error(Tina4::Database.new("mysql://u:p@#{DBOPT_CLOSED}/db?charset=latin1&charset=utf8mb4"))
    expect(error.message).to include("DatabaseUrl: option 'charset' is given more than once")

    error = first_use_error(Tina4::Database.new("postgres://u:p@#{DBOPT_CLOSED}/db?sslmode=disable&sslmode=require"))
    expect(error.message).to include("DatabaseUrl: option 'sslmode' is given more than once")
  end

  # ── postgres-options-reach-the-server ───────────────────────────────────

  it "postgres_application_name_reaches_the_server" do
    marker = "a2rb_#{SecureRandom.hex(4)}"
    db = pg_db("application_name=#{marker}")
    begin
      row = db.fetch_one("SELECT current_setting('application_name') AS app")
      expect(row[:app]).to eq(marker)
    ensure
      db.close
    end
  end

  it "postgres_sslmode_require_refuses_a_plaintext_server" do
    # The lab / CI PostgreSQL runs with ssl=off, so sslmode=require must NOT
    # connect - it used to in three of four frameworks, in plain text.
    plain = pg_db("sslmode=disable")
    begin
      expect(plain.fetch_one("SHOW ssl")[:ssl]).to eq("off"), "precondition: the server has TLS off"
    ensure
      plain.close
    end

    error = first_use_error(pg_db("sslmode=require"))
    expect(error).to be_a(Tina4::DatabaseConnectionError)
    expect(error.message).to match(/SSL/i)
  end

  it "postgres_endpoint_keys_in_query_are_refused" do
    %w[host hostaddr port dbname user password passfile service].each do |key|
      error = first_use_error(Tina4::Database.new("postgres://u:p@#{DBOPT_CLOSED}/db?#{key}=#{DBOPT_SECRET}"))
      expect(error.message).to include(
        "DatabaseUrl: option '#{key}' is not allowed in the query for postgres (set it in the URL itself)"
      ), key
      expect(refusal(error)).not_to include(DBOPT_SECRET)
    end

    # Live: a query password/dbname never overrides the URL's own target.
    error = first_use_error(pg_db("dbname=postgres"))
    expect(error.message).to include("option 'dbname' is not allowed in the query")
  end

  # ── mysql-charset-reaches-the-server ────────────────────────────────────

  it "mysql_charset_option_sets_the_connection_charset" do
    db = mysql_db("charset=latin1")
    begin
      expect(db.fetch_one("SELECT @@character_set_client AS cs")[:cs]).to eq("latin1")
    ensure
      db.close
    end
  end

  # ── mssql-encrypt-honoured-or-refused ───────────────────────────────────

  it "mssql_database_name_excludes_the_query" do
    db = mssql_db("encrypt=false&trustServerCertificate=true")
    begin
      expect(db.fetch_one("SELECT DB_NAME() AS name")[:name]).to eq(DBOPT_MSSQL_DB)
    ensure
      db.close
    end
  end

  it "mssql_encrypt_is_honoured_or_refused_never_ignored" do
    # tiny_tds sits on FreeTDS, which cannot require TLS per connection, so
    # encrypt=true is REFUSED before connecting - never a plain-text session.
    ["encrypt=true", "encrypt=true&trustServerCertificate=true"].each do |query|
      error = first_use_error(mssql_db(query))
      expect(error).to be_a(Tina4::DatabaseConnectionError), query
      expect(error.message).to include(
        "DatabaseUrl: option 'encrypt=true' is not supported by the tiny_tds driver: " \
        "it cannot require TLS per connection"
      )
    end
  end

  # ── firebird-unknown-option-refused ─────────────────────────────────────

  it "firebird_unknown_option_is_refused" do
    url = (ENV["TINA4_TEST_FIREBIRD_URL"] || "").strip
    skip "[needs:firebird] TINA4_TEST_FIREBIRD_URL not set (needs a live Firebird)" if url.empty?
    joiner = url.include?("?") ? "&" : "?"

    ok = Tina4::Database.new("#{url}#{joiner}charset=UTF8", username: "SYSDBA", password: "masterkey")
    begin
      expect(ok.fetch_one("SELECT 1 AS N FROM RDB$DATABASE")[:n].to_i).to eq(1)
    ensure
      ok.close
    end

    error = first_use_error(Tina4::Database.new("#{url}#{joiner}charset=UTF8&role=#{DBOPT_SECRET}",
                                                username: "SYSDBA", password: "masterkey"),
                            "SELECT 1 AS N FROM RDB$DATABASE")
    expect(error).not_to be_nil, "the unknown option was ignored: the connection opened"
    expect(error.message).to include("DatabaseUrl: unsupported option 'role' for firebird (supported: charset)")
    expect(refusal(error)).not_to include(DBOPT_SECRET)
  end

  # ── secret-valued-url-options-redacted ──────────────────────────────────

  # Keys whose VALUE is redacted wherever a URL is shown: named password, pass,
  # pwd, passwd or sslpassword, or containing password, secret or token.
  DBOPT_SECRET_KEYS = %w[password pass pwd passwd sslpassword PASSWORD api_token client_secret].freeze

  it "secret_valued_url_options_are_redacted_everywhere" do
    DBOPT_SECRET_KEYS.each do |key|
      sentinel = "zq#{key.downcase.delete('_')}#{SecureRandom.hex(4)}"
      url = pg_url("sslmode=require&#{key}=#{sentinel}")
      shown = []

      # The shared redaction rule, and every rendering of the parsed value.
      shown << Tina4::DatabaseUrl.redact(url)
      expect(shown.last).to include("sslmode=require"), "a non-secret option must stay visible"
      expect(shown.last).to include("#{key}=***")
      parsed = Tina4::DatabaseUrl.new(url)
      shown << parsed.to_safe_string << parsed.inspect << parsed.to_s << parsed.to_json << JSON.generate(parsed)

      # A real failed connect against the lab PostgreSQL (TLS off, so
      # sslmode=require never connects; libpq or Tina4 refuses the other keys):
      # the error text, connection-target prefix included, and the real log.
      error = nil
      log = capture_real_log(level: "DEBUG") do
        error = first_use_error(pg_db("sslmode=require&#{key}=#{sentinel}"))
      end
      expect(error).to be_a(Tina4::DatabaseConnectionError)
      shown << error.message << log

      # A real connect that succeeds logs its target too.
      if key == "sslpassword"
        connected_log = capture_real_log(level: "DEBUG") do
          db = pg_db("sslmode=disable&#{key}=#{sentinel}")
          begin
            expect(db.fetch_one("SELECT 1 AS one")[:one].to_i).to eq(1)
          ensure
            db.close
          end
        end
        shown << connected_log
      end

      # The dev MCP env_list, with the URL as the configured database.
      saved = ENV["TINA4_DATABASE_URL"]
      begin
        ENV["TINA4_DATABASE_URL"] = url
        Dir.mktmpdir("tina4-mcp-env") do |tmp|
          Dir.chdir(tmp) do
            server = Tina4::McpServer.new("/redaction-options", name: "Redaction Options")
            Tina4::McpDevTools.register(server)
            body = server.handle_message({
              "jsonrpc" => "2.0", "id" => 1, "method" => "tools/call",
              "params" => { "name" => "env_list", "arguments" => {} }
            }).to_s
            expect(body).to include("sslmode=require")
            shown << body
          end
        end
      ensure
        saved.nil? ? ENV.delete("TINA4_DATABASE_URL") : ENV["TINA4_DATABASE_URL"] = saved
      end

      leaks = shown.map(&:to_s).select { |text| text.include?(sentinel) }
      expect(leaks).to eq([]), "the value of '#{key}' was shown"
    end
  end
end
