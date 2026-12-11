# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# Binary bytes bound as a query parameter reach a binary column byte for byte,
# NULs included, and come back as the same bytes.
#
# The PostgreSQL driver handed every bound parameter to the pg gem as TEXT, and
# libpq cannot carry a NUL in a text parameter: a payload with a NUL anywhere
# raised `ArgumentError: string contains null byte`, so no NUL-bearing bytes
# could reach a bytea column through a bound parameter, from execute or from an
# ORM save. Ruby's spelling of the Python master's `bytes` is an ASCII-8BIT
# String (the sqlite3 gem binds it as a BLOB, MssqlDriver as a 0x literal);
# such a String, or one that is not valid UTF-8, now goes to PostgreSQL as a
# binary bytea parameter, as psycopg2 sends `bytes`. Text still goes as text.
#
# The other drivers run the same cases, so a NUL regression on any engine the
# run can reach fails here too. They found two more bugs, fixed with this one:
# MSSQL read every (MAX) value back cut to 4096 bytes (FreeTDS's default
# TEXTSIZE), and ORM#load(filter) appended a literal LIMIT 1 that Firebird and
# MSSQL reject. SQLite has its own guard in spec/sqlite_blob_nul_spec.rb.
#
# NO MOCKS: real engines, every byte checked on the way in (server-side length)
# and on the way out (fetch, fetch_one, ORM find_by_id and load).

require "spec_helper"
require "securerandom"
require "socket"
require "uri"
require_relative "support/live_postgres"
require_relative "support/firebird_watchdog"

# Top level, unique name and table (see autocrud_contract_spec.rb).
class BinaryParamNulItem < Tina4::ORM
  table_name "bin_nul_rb_item"
  integer_field :id, primary_key: true
  blob_field :data
  string_field :note
end

module BinaryParamNulSpec
  TABLE = "bin_nul_rb_item"

  def self.reachable?(host, port)
    TCPSocket.new(host, port).tap(&:close)
    true
  rescue StandardError
    false
  end

  def self.gem?(name)
    require name
    true
  rescue LoadError
    false
  end

  def self.value(row, key)
    row[key] || row[key.to_s] || row[key.to_s.upcase.to_sym] || row[key.to_s.upcase]
  end

  def self.payloads
    @payloads ||= begin
      big = SecureRandom.random_bytes(65_536).b
      (0...big.bytesize).step(5) { |i| big.setbyte(i, 0) }
      {
        "9 bytes starting with a NUL" => "\x00\x01\xffab\x00cd\x00".b,
        "64 KiB with many NULs" => big,
        "bytes ending in a space" => "\x00\xfe tail ".b,
        "bytes ending in a newline" => "\x00\x01\x02line\n".b
      }.freeze
    end
  end

  # Tagged UTF-8 but not valid UTF-8, so it can never be text: it binds as
  # bytes too (Tina4::DatabaseAdapter.binary_string?).
  INVALID_UTF8 = "\xff\xfe\x00\xc3(".dup.force_encoding(Encoding::UTF_8).freeze

  PG_URL = ENV["TINA4_TEST_PG_URL"] || LivePostgres.url
  MYSQL_HOST = ENV.fetch("TINA4_TEST_MYSQL_HOST", "127.0.0.1")
  MYSQL_PORT = ENV.fetch("TINA4_TEST_MYSQL_PORT", "3306").to_i
  MSSQL_HOST = ENV.fetch("TINA4_TEST_MSSQL_HOST", "localhost")
  MSSQL_PORT = ENV.fetch("TINA4_TEST_MSSQL_PORT", "1433").to_i
  MSSQL_URL = ENV["TINA4_TEST_MSSQL_URL"].to_s
  FB_URL = ENV["TINA4_TEST_FIREBIRD_URL"].to_s

  ENGINES = {
    "PostgreSQL" => {
      skip: lambda {
        uri = URI.parse(PG_URL)
        if !gem?("pg") then "[needs:postgres] pg gem not installed - PostgreSQL not reachable"
        elsif !reachable?(uri.host, uri.port || 5432) then "[needs:postgres] PostgreSQL not reachable at #{uri.host}:#{uri.port}"
        end
      },
      connect: lambda {
        Tina4::Database.new(PG_URL, username: ENV.fetch("TINA4_TEST_PG_USERNAME", "tina4"),
                                    password: ENV.fetch("TINA4_TEST_PG_PASSWORD", "tina4"))
      },
      create: "CREATE TABLE #{TABLE} (id INTEGER PRIMARY KEY, data BYTEA, note VARCHAR(40), body TEXT)",
      drop: "DROP TABLE IF EXISTS #{TABLE}",
      length: "octet_length(data)",
      bare_select: "SELECT ? AS v"
    },
    "MySQL" => {
      skip: lambda {
        if !gem?("mysql2") then "[needs:mysql] mysql2 gem not installed - MySQL not reachable"
        elsif !reachable?(MYSQL_HOST, MYSQL_PORT) then "[needs:mysql] MySQL not reachable at #{MYSQL_HOST}:#{MYSQL_PORT}"
        end
      },
      connect: lambda {
        Tina4::Database.new("mysql://#{MYSQL_HOST}:#{MYSQL_PORT}/#{ENV.fetch('TINA4_TEST_MYSQL_DB', 'tina4_test')}",
                            username: ENV.fetch("TINA4_TEST_MYSQL_USERNAME", "tina4"),
                            password: ENV.fetch("TINA4_TEST_MYSQL_PASSWORD", "tina4"))
      },
      create: "CREATE TABLE #{TABLE} (id INTEGER PRIMARY KEY, data LONGBLOB, note VARCHAR(40), body LONGTEXT) " \
              "CHARACTER SET utf8mb4",
      drop: "DROP TABLE IF EXISTS #{TABLE}",
      length: "LENGTH(data)",
      # MySQL types a bare `SELECT ?` column by the connection charset, so it
      # comes back text whatever was bound (the Python master returns a str
      # there too); the CAST names the column binary.
      bare_select: "SELECT CAST(? AS BINARY) AS v"
    },
    "MSSQL" => {
      skip: lambda {
        if !gem?("tiny_tds") then "[needs:mssql] tiny_tds gem not installed - MSSQL not reachable"
        elsif !reachable?(MSSQL_HOST, MSSQL_PORT) then "[needs:mssql] MSSQL not reachable at #{MSSQL_HOST}:#{MSSQL_PORT}"
        end
      },
      connect: lambda {
        query = MSSQL_URL.empty? ? "" : URI.parse(MSSQL_URL).query.to_s
        url = "mssql://#{MSSQL_HOST}:#{MSSQL_PORT}/#{ENV.fetch('TINA4_TEST_MSSQL_DB', 'tina4_test')}"
        url += "?#{query}" unless query.empty?
        Tina4::Database.new(url, username: ENV.fetch("TINA4_TEST_MSSQL_USERNAME", "sa"),
                                 password: ENV.fetch("TINA4_TEST_MSSQL_PASSWORD", "TinaSQL123!Secure"))
      },
      create: "CREATE TABLE #{TABLE} (id INT PRIMARY KEY, data VARBINARY(MAX) NULL, note NVARCHAR(40) NULL, " \
              "body NVARCHAR(MAX) NULL)",
      drop: "IF OBJECT_ID('#{TABLE}', 'U') IS NOT NULL DROP TABLE #{TABLE}",
      length: "DATALENGTH(data)",
      bare_select: "SELECT ? AS v"
    },
    "Firebird" => {
      skip: lambda {
        if FB_URL.empty? then "[needs:firebird] TINA4_TEST_FIREBIRD_URL not set - firebird case skipped"
        elsif !gem?("fb") then "[needs:firebird] fb gem not installed - firebird case skipped"
        else
          uri = URI.parse(FB_URL)
          "[needs:firebird] firebird not reachable at #{uri.host}:#{uri.port}" unless reachable?(uri.host, uri.port || 3050)
        end
      },
      connect: lambda {
        Tina4::Database.new(FB_URL, username: ENV.fetch("TINA4_TEST_FIREBIRD_USERNAME", "SYSDBA"),
                                    password: ENV.fetch("TINA4_TEST_FIREBIRD_PASSWORD", "masterkey"))
      },
      create: "CREATE TABLE #{TABLE} (id INTEGER NOT NULL PRIMARY KEY, data BLOB SUB_TYPE BINARY, note VARCHAR(40), " \
              "body BLOB SUB_TYPE TEXT)",
      drop: "DROP TABLE #{TABLE}",
      length: "OCTET_LENGTH(data)"
    }
  }.freeze
end

RSpec.describe "Binary bytes with NULs through a bound parameter" do
  BinaryParamNulSpec::ENGINES.each do |engine, cfg|
    context engine, firebird_watchdog: engine == "Firebird" do
      table = BinaryParamNulSpec::TABLE

      before(:all) { @skip_reason = cfg[:skip].call }

      before(:each) do
        skip(@skip_reason) if @skip_reason
        @previous_db = Tina4.database
        @db = cfg[:connect].call
        begin
          @db.execute(cfg[:drop])
        rescue StandardError
          nil
        end
        @db.execute(cfg[:create])
      end

      after(:each) do
        Tina4.bind_database(@previous_db) if defined?(@previous_db)
        next unless @db

        begin
          @db.execute(cfg[:drop])
        rescue StandardError
          nil
        ensure
          @db.close rescue nil
        end
      end

      def expect_stored_bytes(cfg, payload)
        row = @db.fetch_one("SELECT #{cfg[:length]} AS n FROM #{BinaryParamNulSpec::TABLE} WHERE id = 1", [],
                            no_cache: true)
        expect(BinaryParamNulSpec.value(row, :n).to_i).to eq(payload.bytesize)
      end

      def expect_same_bytes(actual, payload)
        expect(actual).to be_a(String)
        expect(actual.encoding).to eq(Encoding::ASCII_8BIT)
        expect(actual.bytesize).to eq(payload.bytesize)
        expect(actual).to eq(payload.b)
      end

      BinaryParamNulSpec.payloads.each do |label, payload|
        it "keeps every byte through execute and fetch (#{label})" do
          @db.execute("INSERT INTO #{table} (id, data) VALUES (?, ?)", [1, payload])

          expect_stored_bytes(cfg, payload)
          one = @db.fetch_one("SELECT data FROM #{table} WHERE id = ?", [1], no_cache: true)
          expect_same_bytes(BinaryParamNulSpec.value(one, :data), payload)
          rows = @db.fetch("SELECT data FROM #{table} WHERE id = ?", [1], no_cache: true).records
          expect_same_bytes(BinaryParamNulSpec.value(rows.first, :data), payload)
        end

        it "keeps every byte through ORM save and load (#{label})" do
          Tina4.bind_database(@db)
          expect(BinaryParamNulItem.new(id: 1, data: payload).save).to be_truthy

          expect_stored_bytes(cfg, payload)
          expect_same_bytes(BinaryParamNulItem.find_by_id(1).data, payload)
          loaded = BinaryParamNulItem.new
          expect(loaded.load("id = ?", [1])).to be(true)
          expect_same_bytes(loaded.data, payload)
        end
      end

      it "binds invalid UTF-8 as bytes through execute and fetch" do
        payload = BinaryParamNulSpec::INVALID_UTF8
        @db.execute("INSERT INTO #{table} (id, data) VALUES (?, ?)", [1, payload])

        expect_stored_bytes(cfg, payload)
        one = @db.fetch_one("SELECT data FROM #{table} WHERE id = ?", [1], no_cache: true)
        expect_same_bytes(BinaryParamNulSpec.value(one, :data), payload)
      end

      if cfg[:bare_select]
        it "sends bytes typed as binary where no column says what they are" do
          payload = BinaryParamNulSpec.payloads["9 bytes starting with a NUL"]
          row = @db.fetch_one(cfg[:bare_select], [payload], no_cache: true)
          expect_same_bytes(BinaryParamNulSpec.value(row, :v), payload)
        end
      end

      it "reads a long text value whole" do
        # 10,000 characters, 20,000 bytes as UTF-16: FreeTDS cut an
        # NVARCHAR(MAX) at 4096 bytes (2048 characters) until TEXTSIZE was set.
        text = ("Zoë-" * 2500).freeze
        @db.execute("INSERT INTO #{table} (id, body) VALUES (?, ?)", [1, text])

        row = @db.fetch_one("SELECT body FROM #{table} WHERE id = ?", [1], no_cache: true)
        body = BinaryParamNulSpec.value(row, :body)
        expect(body.b.bytesize).to eq(text.bytesize)
        expect(body.b).to eq(text.b)
      end

      it "still binds plain UTF-8 text as text" do
        text = "Zoë naïve"
        # A text parameter compared with an INTEGER column only works when it
        # goes as text: as a binary parameter the server reads "1" as a binary
        # integer and refuses it.
        @db.execute("INSERT INTO #{table} (id, note) VALUES (?, ?)", ["1", text])

        row = @db.fetch_one("SELECT id, note FROM #{table} WHERE id = ? AND note = ?", ["1", text], no_cache: true)
        expect(row).not_to be_nil
        note = BinaryParamNulSpec.value(row, :note)
        expect(note.b).to eq(text.b)
        # tina4: the fb gem hands Firebird VARCHAR text back ASCII-8BIT (bytes
        # intact, tag lost) - tracked separately; every other engine tags UTF-8.
        expect(note.encoding).to eq(Encoding::UTF_8) unless engine == "Firebird"
        expect(BinaryParamNulSpec.value(row, :id).to_i).to eq(1)
      end
    end
  end
end
