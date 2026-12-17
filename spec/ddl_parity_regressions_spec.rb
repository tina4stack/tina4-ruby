# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# Four Ruby-only DDL divergences from the Python master, found while porting
# ADR-0122 (foreign key index + opt-in constraint). Each one stopped a foreign
# key case from working on a real engine:
#
# 1. PostgreSQL: the driver sent INTEGER PRIMARY KEY AUTOINCREMENT raw, so
#    every migration `tina4ruby generate model` writes failed there.
# 2. MSSQL: a FreeTDS session starts with ANSI_NULL_DFLT_ON off, so a column
#    declared without NULL came out NOT NULL (ON DELETE SET NULL could not even
#    be created). pymssql turns it on when it connects.
# 3. Firebird: ORM#save left an auto_increment key NULL (no generator draw), so
#    no row could be inserted into a create_table'd Firebird table.
# 4. foreign_key_field never defaulted nullable: true, so create_table wrote
#    every foreign key column NOT NULL.
#
# Real engines only (the lab's TINA4_TEST_* coordinates). No mocks.

require "spec_helper"
require "tmpdir"
require "socket"

class DdlRegFbAuto < Tina4::ORM
  table_name "ddlreg_fb_auto"
  integer_field :id, primary_key: true, auto_increment: true
  string_field :name
end

class DdlRegParent < Tina4::ORM
  table_name "ddlreg_parent"
  integer_field :id, primary_key: true, auto_increment: true
end

class DdlRegChild < Tina4::ORM
  table_name "ddlreg_child"
  integer_field :id, primary_key: true, auto_increment: true
  foreign_key_field :parent_id, references: DdlRegParent, related_name: :ddlreg_children
end

RSpec.describe "DDL parity regressions found by the ADR-0122 port" do
  def reachable?(host, port)
    Socket.tcp(host, port, connect_timeout: 3) { true }
  rescue StandardError
    false
  end

  def server_db(engine)
    prefix, port, database, user, password = {
      "postgres" => ["PG", "55432", "tina4_rb", "tina4", "tina4"],
      "mssql" => ["MSSQL", "1433", "tina4_test", "sa", "TinaSQL123!Secure"]
    }.fetch(engine)
    host = ENV.fetch("TINA4_TEST_#{prefix}_HOST", "127.0.0.1")
    port = ENV.fetch("TINA4_TEST_#{prefix}_PORT", port).to_i
    skip "[needs:#{engine}] #{engine} unreachable at #{host}:#{port} (set TINA4_TEST_#{prefix}_*)" unless reachable?(host, port)
    Tina4::Database.new("#{engine}://#{host}:#{port}/#{ENV.fetch("TINA4_TEST_#{prefix}_DB", database)}",
                        username: ENV.fetch("TINA4_TEST_#{prefix}_USERNAME", user),
                        password: ENV.fetch("TINA4_TEST_#{prefix}_PASSWORD", password))
  end

  def firebird_db
    url = ENV["TINA4_TEST_FIREBIRD_URL"]
    skip "[needs:firebird] TINA4_TEST_FIREBIRD_URL not set (needs a live Firebird)" if url.nil? || url.empty?
    Tina4::Database.new(url, username: ENV.fetch("TINA4_TEST_FIREBIRD_USERNAME", "SYSDBA"),
                             password: ENV.fetch("TINA4_TEST_FIREBIRD_PASSWORD", "masterkey"))
  end

  def drop(db, *tables)
    tables.each do |table|
      db.execute("DROP TABLE #{table}") if db.table_exists?(table)
    rescue StandardError
      nil
    end
  end

  it "postgres runs a create table written with integer primary key autoincrement" do
    db = server_db("postgres")
    begin
      drop(db, "ddlreg_pg_auto")
      db.execute("CREATE TABLE IF NOT EXISTS ddlreg_pg_auto (id INTEGER PRIMARY KEY AUTOINCREMENT, name VARCHAR(20))")
      db.execute("INSERT INTO ddlreg_pg_auto (name) VALUES (?)", ["a"])
      db.execute("INSERT INTO ddlreg_pg_auto (name) VALUES (?)", ["b"])
      ids = db.fetch("SELECT id AS i FROM ddlreg_pg_auto ORDER BY id", [], no_cache: true).records.map { |r| r.values.first.to_i }
      expect(ids).to eq([1, 2])
      # A query that merely mentions the word is sent as written.
      row = db.fetch_one("SELECT 'INTEGER PRIMARY KEY AUTOINCREMENT' AS w", [], no_cache: true)
      expect(row.values.first).to eq("INTEGER PRIMARY KEY AUTOINCREMENT")
    ensure
      drop(db, "ddlreg_pg_auto")
      db.close
    end
  end

  it "mssql columns declared without null are nullable" do
    db = server_db("mssql")
    begin
      drop(db, "ddlreg_ms_null")
      db.execute("CREATE TABLE ddlreg_ms_null (id INTEGER IDENTITY(1,1) PRIMARY KEY, a INTEGER, b VARCHAR(10))")
      nullable = db.fetch("SELECT name AS n, is_nullable AS x FROM sys.columns WHERE object_id = OBJECT_ID(?)",
                          ["ddlreg_ms_null"], no_cache: true).records
                   .to_h { |r| [r[:n], r[:x]] }
      expect(nullable).to eq("id" => false, "a" => true, "b" => true)
      db.execute("INSERT INTO ddlreg_ms_null (a, b) VALUES (?, ?)", [nil, nil])
      expect(db.fetch_one("SELECT COUNT(*) AS c FROM ddlreg_ms_null WHERE a IS NULL", [], no_cache: true).values.first.to_i).to eq(1)
    ensure
      drop(db, "ddlreg_ms_null")
      db.close
    end
  end

  it "firebird orm insert draws an auto increment id from the generator" do
    db = firebird_db
    begin
      drop(db, "ddlreg_fb_auto")
      Tina4.bind_database(db)
      expect(DdlRegFbAuto.create_table).to be(true)
      first = DdlRegFbAuto.new(name: "a")
      second = DdlRegFbAuto.new(name: "b")
      expect(first.save).to be_truthy, "first insert refused: #{first.errors.inspect}"
      expect(second.save).to be_truthy, "second insert refused: #{second.errors.inspect}"
      expect(first.id).to be_a(Integer)
      expect(second.id).to eq(first.id + 1)
      rows = db.fetch("SELECT id AS i, name AS n FROM ddlreg_fb_auto ORDER BY id", [], no_cache: true).records
      expect(rows.map { |r| [r[:i].to_i, r[:n].to_s.strip] }).to eq([[first.id, "a"], [second.id, "b"]])
      expect(DdlRegFbAuto.find(second.id).name).to eq("b")
    ensure
      drop(db, "ddlreg_fb_auto")
      db.close
    end
  end

  it "a foreign key field column is nullable by default" do
    Dir.mktmpdir("ddlreg") do |dir|
      db = Tina4::Database.new("sqlite:///#{File.join(dir, 'reg.db')}")
      begin
        Tina4.bind_database(db)
        expect(DdlRegParent.create_table).to be(true)
        expect(DdlRegChild.create_table).to be(true)
        notnull = db.fetch("SELECT name AS n, \"notnull\" AS x FROM pragma_table_info(?)", ["ddlreg_child"], no_cache: true)
                    .records.to_h { |r| [r[:n], r[:x].to_i] }
        expect(notnull["parent_id"]).to eq(0)
        expect(DdlRegChild.field_definitions[:parent_id][:nullable]).to be(true)
        # An optional relationship saves with no parent.
        expect(DdlRegChild.new(parent_id: nil).save).to be_truthy
      ensure
        db.close
      end
    end
  end
end
