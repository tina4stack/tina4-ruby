# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "spec_helper"
require "tmpdir"

# Lock-in / contract tests for the autocommit durability fix (v3.13.39).
#
# Parity with Python/PHP/Node: autocommit is ON by default. A standalone write
# (execute/insert/update/delete made OUTSIDE an explicit transaction) is
# committed by the framework so it actually persists — visible on a fresh
# connection / a different pooled connection. An UNSET TINA4_AUTOCOMMIT is
# treated as TRUE; TINA4_AUTOCOMMIT=false is strict manual mode. An explicit
# start_transaction()/commit() block stays atomic — a per-statement commit is
# suppressed while the thread holds the transaction pin, so rollback still
# discards every write.
#
# These would catch a silent drift back to "only commit when TINA4_AUTOCOMMIT
# is explicitly truthy" (writes silently not persisting) or a regression that
# broke explicit-transaction atomicity.
RSpec.describe Tina4::Database, "autocommit durability" do
  let(:tmpdir) { Dir.mktmpdir }

  around do |example|
    saved = ENV.key?("TINA4_AUTOCOMMIT") ? ENV["TINA4_AUTOCOMMIT"] : :unset
    example.run
    if saved == :unset
      ENV.delete("TINA4_AUTOCOMMIT")
    else
      ENV["TINA4_AUTOCOMMIT"] = saved
    end
  end

  after { FileUtils.rm_rf(tmpdir) }

  describe "default (TINA4_AUTOCOMMIT unset)" do
    it "treats an unset TINA4_AUTOCOMMIT as autocommit ON" do
      ENV.delete("TINA4_AUTOCOMMIT")
      db = Tina4::Database.new("sqlite:///" + File.join(tmpdir, "default.db"))
      expect(db.instance_variable_get(:@autocommit)).to be true
      db.close
    end

    it "persists a standalone write so a brand-new connection sees it" do
      ENV.delete("TINA4_AUTOCOMMIT")
      path = File.join(tmpdir, "persist.db")

      writer = Tina4::Database.new("sqlite:///" + path)
      writer.execute("CREATE TABLE widgets (id INTEGER PRIMARY KEY, name TEXT)")
      writer.insert("widgets", { id: 1, name: "bolt" })
      writer.update("widgets", { name: "nut" }, { id: 1 })
      writer.close

      # A genuinely fresh Database instance / connection — proves the write was
      # committed, not just buffered on the writer's connection.
      reader = Tina4::Database.new("sqlite:///" + path)
      row = reader.fetch_one("SELECT name FROM widgets WHERE id = 1")
      reader.close
      expect(row["name"] || row[:name]).to eq("nut")
    end

    it "makes a pooled standalone write visible across round-robin connections" do
      ENV.delete("TINA4_AUTOCOMMIT")
      db = Tina4::Database.new("sqlite:///" + File.join(tmpdir, "pool.db"), pool: 4)
      db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, val TEXT)")
      db.insert("t", { id: 1, val: "a" })
      db.insert("t", { id: 2, val: "b" })

      counts = 8.times.map do
        row = db.fetch_one("SELECT count(*) AS n FROM t")
        (row["n"] || row[:n]).to_i
      end
      db.close
      expect(counts).to all(eq(2)),
        "standalone write not committed — not visible from a round-robin connection (#{counts.inspect})"
    end
  end

  describe "explicit transactions stay atomic" do
    it "rolls back every write in an explicit transaction even with autocommit ON" do
      ENV.delete("TINA4_AUTOCOMMIT")
      path = File.join(tmpdir, "txn_rollback.db")
      db = Tina4::Database.new("sqlite:///" + path)
      db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, val TEXT)")

      db.start_transaction
      db.execute("INSERT INTO t (id, val) VALUES (1, 'a')")
      db.insert("t", { id: 2, val: "b" })
      db.rollback

      row = db.fetch_one("SELECT count(*) AS n FROM t")
      n = (row["n"] || row[:n]).to_i
      db.close
      expect(n).to eq(0),
        "autocommit leaked #{n} rows out of a rolled-back explicit transaction — atomicity broken"
    end

    it "commits an explicit transaction as one atomic batch" do
      ENV.delete("TINA4_AUTOCOMMIT")
      path = File.join(tmpdir, "txn_commit.db")
      db = Tina4::Database.new("sqlite:///" + path)
      db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, val TEXT)")

      db.start_transaction
      db.insert("t", { id: 10, val: "x" })
      db.insert("t", { id: 20, val: "y" })
      db.commit

      row = db.fetch_one("SELECT count(*) AS n FROM t")
      n = (row["n"] || row[:n]).to_i
      db.close
      expect(n).to eq(2)
    end
  end

  describe "TINA4_AUTOCOMMIT=false (strict manual mode)" do
    it "reads the flag as OFF" do
      ENV["TINA4_AUTOCOMMIT"] = "false"
      db = Tina4::Database.new("sqlite:///" + File.join(tmpdir, "strict.db"))
      expect(db.instance_variable_get(:@autocommit)).to be false
      db.close
    end

    # Whether the framework commits is observed on the database itself: a raw
    # BEGIN is opened on the driver's own SQLite connection, underneath the
    # framework (which therefore holds no transaction pin). A framework commit
    # after the write ends that transaction, so a second, independent
    # connection sees the row; with no framework commit the row stays inside
    # the open transaction and the second connection does not see it.
    def rows_seen_by_another_connection(path)
      require "sqlite3"
      other = SQLite3::Database.new(path)
      other.execute("SELECT COUNT(*) FROM t").first.first
    ensure
      other&.close
    end

    def write_inside_a_raw_transaction(path)
      db = Tina4::Database.new("sqlite:///" + path)
      db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, val TEXT)")
      db.current_driver.execute("BEGIN")
      db.insert("t", { id: 1, val: "a" })
      seen = rows_seen_by_another_connection(path)
      [db, seen]
    end

    it "does NOT issue a framework commit after a standalone write" do
      # With autocommit OFF the framework must not commit on the caller's
      # behalf: the write's persistence is left entirely to an explicit commit.
      ENV["TINA4_AUTOCOMMIT"] = "false"
      path = File.join(tmpdir, "strict.db")
      db, seen = write_inside_a_raw_transaction(path)
      expect(seen).to eq(0)
      db.current_driver.execute("ROLLBACK")
      expect(rows_seen_by_another_connection(path)).to eq(0)
      db.close
    end

    it "DOES issue a framework commit after a standalone write when autocommit is ON" do
      ENV.delete("TINA4_AUTOCOMMIT")
      path = File.join(tmpdir, "on.db")
      db, seen = write_inside_a_raw_transaction(path)
      expect(seen).to eq(1)
      db.close
    end
  end
end

# Lock-in test for the ORM table-name pluralization default (v3.13.39).
#
# Canonical default is OFF (matching the Python master): the table name is the
# bare class name lowercased. Opt in with a truthy TINA4_ORM_PLURAL_TABLE_NAMES.
RSpec.describe "ORM table-name pluralization default" do
  around do |example|
    saved = ENV.key?("TINA4_ORM_PLURAL_TABLE_NAMES") ? ENV["TINA4_ORM_PLURAL_TABLE_NAMES"] : :unset
    example.run
    if saved == :unset
      ENV.delete("TINA4_ORM_PLURAL_TABLE_NAMES")
    else
      ENV["TINA4_ORM_PLURAL_TABLE_NAMES"] = saved
    end
  end

  # A fresh anonymous ORM subclass per example so @table_name memoization on a
  # named class can't leak between examples.
  def widget_model
    Class.new(Tina4::ORM) do
      def self.name
        "Widget"
      end
    end
  end

  it "does NOT pluralize by default (unset)" do
    ENV.delete("TINA4_ORM_PLURAL_TABLE_NAMES")
    expect(widget_model.table_name).to eq("widget")
  end

  it "does NOT pluralize when explicitly false" do
    ENV["TINA4_ORM_PLURAL_TABLE_NAMES"] = "false"
    expect(widget_model.table_name).to eq("widget")
  end

  it "pluralizes only when explicitly enabled" do
    ENV["TINA4_ORM_PLURAL_TABLE_NAMES"] = "true"
    expect(widget_model.table_name).to eq("widgets")
  end
end
