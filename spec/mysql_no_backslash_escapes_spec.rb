# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# MySQL parameters under the NO_BACKSLASH_ESCAPES SQL mode.
#
# With NO_BACKSLASH_ESCAPES in the session's sql_mode a MySQL server reads a
# backslash inside a string as a plain character. A driver that escapes a quote
# as \' whatever the mode (mysql2 <= 3.24.6 in Node did, GHSA-f763-mv98-7rv9)
# lets a bound value end the string early. MysqlDriver binds every parameter
# through a server-side prepared statement (Mysql2::Client#prepare), so the value
# never becomes SQL text and the mode cannot matter; this spec keeps it that way.
# Parity with tina4-nodejs/test/mysqlNoBackslashEscapes.test.ts.
#
# Every value goes in and out through Tina4's normal parameterised calls
# (Database#insert / execute / fetch / fetch_one) on a real MySQL whose session
# has NO_BACKSLASH_ESCAPES set by a connect hook, and must come back byte for
# byte, matching only its own row. The same checks run again in the default mode.
#
# NO MOCKS: the lab's / CI's real MySQL (TINA4_TEST_MYSQL_*).
#
# Mutation-proof: make MysqlDriver interpolate the parameters into the SQL text
# itself with quote-as-backslash-quote escaping (what mysql2 3.24.6 did) instead
# of preparing them, and every NO_BACKSLASH_ESCAPES case below goes RED.

require "spec_helper"
require "socket"

RSpec.describe "MySQL parameters under NO_BACKSLASH_ESCAPES" do
  NBE_HOST = ENV.fetch("TINA4_TEST_MYSQL_HOST", "127.0.0.1")
  NBE_PORT = ENV.fetch("TINA4_TEST_MYSQL_PORT", "3306").to_i
  NBE_USER = ENV.fetch("TINA4_TEST_MYSQL_USERNAME", "tina4")
  NBE_PASS = ENV.fetch("TINA4_TEST_MYSQL_PASSWORD", "tina4")
  NBE_DB   = ENV.fetch("TINA4_TEST_MYSQL_DB", "tina4_test")
  NBE_TABLE = "_tina4_test_nbe"

  NBE_VALUES = [
    "x' OR 1=1 -- ",
    "x\\' OR 1=1 -- ",
    "x' OR '1'='1",
    "ends with a backslash\\",
    "C:\\temp\\new",
    "it's"
  ].freeze

  def self.tcp_reachable?(host, port)
    Socket.tcp(host, port, connect_timeout: 2) { true }
  rescue StandardError
    false
  end

  NBE_REACHABLE = tcp_reachable?(NBE_HOST, NBE_PORT)

  before do
    skip "[needs:mysql] no reachable MySQL at #{NBE_HOST}:#{NBE_PORT} (set TINA4_TEST_MYSQL_*)" unless NBE_REACHABLE
  end

  after do
    next unless @db

    begin
      @db.execute("DROP TABLE IF EXISTS #{NBE_TABLE}")
    rescue StandardError
      nil
    end
    @db.close
  end

  def open_db(no_backslash_escapes)
    @db = Tina4::Database.new("mysql://#{NBE_HOST}:#{NBE_PORT}/#{NBE_DB}", username: NBE_USER, password: NBE_PASS)
    if no_backslash_escapes
      @db.add_connect_hook do |driver|
        driver.execute("SET SESSION sql_mode = CONCAT(@@SESSION.sql_mode, ',NO_BACKSLASH_ESCAPES')")
      end
    end
    mode = @db.fetch_one("SELECT @@SESSION.sql_mode AS v")[:v].to_s
    expect(mode.include?("NO_BACKSLASH_ESCAPES")).to be(no_backslash_escapes), mode
    @db.execute("DROP TABLE IF EXISTS #{NBE_TABLE}")
    @db.execute("CREATE TABLE #{NBE_TABLE} (id INT AUTO_INCREMENT PRIMARY KEY, name VARCHAR(200) NOT NULL)")
    @db.insert(NBE_TABLE, { name: "alice" })
    @db.insert(NBE_TABLE, { name: "bob" })
    @db
  end

  { "NO_BACKSLASH_ESCAPES" => true, "the default mode" => false }.each do |label, nbe|
    context "in #{label}" do
      NBE_VALUES.each do |value|
        it "matches no other row with #{value.inspect}" do
          db = open_db(nbe)
          rows = db.fetch("SELECT id, name FROM #{NBE_TABLE} WHERE name = ?", [value]).records
          expect(rows).to eq([])
        end

        it "stores #{value.inspect} exactly as passed" do
          db = open_db(nbe)
          db.insert(NBE_TABLE, { name: value })
          id = db.get_last_id.to_i
          stored = db.fetch_one("SELECT name FROM #{NBE_TABLE} WHERE id = ?", [id])
          expect(stored && stored[:name]).to eq(value)
          matched = db.fetch("SELECT id FROM #{NBE_TABLE} WHERE name = ?", [value]).records
          expect(matched.map { |row| row[:id].to_i }).to eq([id])
        end
      end

      it "lets no UPDATE filter value widen the WHERE" do
        db = open_db(nbe)
        db.execute("UPDATE #{NBE_TABLE} SET name = ? WHERE name = ?", ["changed", "nobody' OR 1=1 -- "])
        names = db.fetch("SELECT name FROM #{NBE_TABLE} ORDER BY name").records.map { |row| row[:name] }
        expect(names).to eq(%w[alice bob])
      end
    end
  end
end
