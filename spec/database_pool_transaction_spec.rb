# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "spec_helper"
require "tmpdir"

# Regression tests for the pool round-robin transaction bug.
#
# Before the driver-pin fix, every Database method call rotated to a
# different pooled connection. Result: start_transaction began on driver A,
# the executes autocommitted on drivers B and C, and the final commit/
# rollback landed on driver D — meaningless. Rollbacks were silently
# no-op'd and writes leaked through.
#
# These tests fail (3 rows leaking despite rollback) before the
# Thread.current[@tx_pin_key] pin in Database#current_driver and pass after
# it. Mirrors tina4-python TestPoolTransactionAtomicity.
RSpec.describe Tina4::Database, "pool transaction atomicity" do
  let(:tmpdir) { Dir.mktmpdir }

  after do
    FileUtils.rm_rf(tmpdir)
  end

  describe "with pool > 0" do
    let(:db_path) { File.join(tmpdir, "pool.db") }
    let(:db) { Tina4::Database.new("sqlite:///" + db_path, pool: 4) }

    before do
      db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, val TEXT)")
      db.commit rescue nil
    end

    after do
      db.close rescue nil
    end

    it "rolls back every insert under pool>0" do
      db.start_transaction
      db.execute("INSERT INTO t (id, val) VALUES (1, 'a')")
      db.execute("INSERT INTO t (id, val) VALUES (2, 'b')")
      db.execute("INSERT INTO t (id, val) VALUES (3, 'c')")
      db.rollback

      row = db.fetch_one("SELECT count(*) AS n FROM t")
      n = (row["n"] || row[:n]).to_i
      expect(n).to eq(0),
        "rollback() leaked #{n} of 3 rows under pool=4 — driver pin not honoured"
    end

    it "commits every insert as one atomic batch under pool>0" do
      db.start_transaction
      db.execute("INSERT INTO t (id, val) VALUES (10, 'x')")
      db.execute("INSERT INTO t (id, val) VALUES (20, 'y')")
      db.execute("INSERT INTO t (id, val) VALUES (30, 'z')")
      db.commit

      row = db.fetch_one("SELECT count(*) AS n FROM t")
      n = (row["n"] || row[:n]).to_i
      expect(n).to eq(3), "commit() persisted only #{n} of 3 rows under pool=4"
    end

    # Every connection another thread can borrow at once: the whole pool, when
    # nothing is pinned. A short TINA4_DB_POOL_TIMEOUT turns a still-pinned
    # connection into a fast failure instead of a 30s wait.
    def borrowable_from_another_thread
      before = ENV["TINA4_DB_POOL_TIMEOUT"]
      ENV["TINA4_DB_POOL_TIMEOUT"] = "0.3"
      Thread.new do
        borrowed = Array.new(4) { db.checkout }
        borrowed.each { |driver| db.checkin(driver) }
        borrowed
      rescue Tina4::DatabasePoolExhausted
        []
      end.value
    ensure
      before.nil? ? ENV.delete("TINA4_DB_POOL_TIMEOUT") : ENV["TINA4_DB_POOL_TIMEOUT"] = before
    end

    it "releases the driver pin after commit (the connection is lendable again)" do
      db.start_transaction
      pinned_during = db.current_driver
      expect(db.current_driver.equal?(pinned_during)).to be true
      db.commit

      expect(borrowable_from_another_thread).to include(pinned_during),
        "after commit() the pin was not released - the connection could not be lent again"
    end

    it "releases the driver pin after rollback (the connection is lendable again)" do
      db.start_transaction
      pinned_during = db.current_driver
      db.rollback

      expect(borrowable_from_another_thread).to include(pinned_during),
        "after rollback() the pin was not released - the connection could not be lent again"
    end

    it "pins to the same driver for every call inside a transaction" do
      db.start_transaction
      drivers = 5.times.map { db.current_driver.object_id }
      db.rollback

      expect(drivers.uniq.length).to eq(1),
        "current_driver rotated #{drivers.uniq.length} times inside a transaction — pin broken"
    end

    it "makes a standalone write visible across pooled connections (autocommit on)" do
      # No start_transaction — standalone writes must auto-commit on their own
      # connection so any round-robin connection sees them.
      db.execute("INSERT INTO t (id, val) VALUES (100, 'p')")
      db.execute("INSERT INTO t (id, val) VALUES (200, 'q')")

      counts = 8.times.map do
        row = db.fetch_one("SELECT count(*) AS n FROM t")
        (row["n"] || row[:n]).to_i
      end
      expect(counts).to all(eq(2)),
        "standalone write not visible from a round-robin connection (got #{counts.inspect})"
    end
  end

  describe "with pool = 0 (no regression)" do
    it "single-connection mode still rolls back correctly" do
      path = File.join(tmpdir, "nopool.db")
      d = Tina4::Database.new("sqlite:///" + path, pool: 0)
      d.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, val TEXT)")
      d.commit rescue nil

      d.start_transaction
      d.execute("INSERT INTO t (id, val) VALUES (1, 'r')")
      d.rollback

      row = d.fetch_one("SELECT count(*) AS n FROM t")
      n = (row["n"] || row[:n]).to_i
      d.close
      expect(n).to eq(0), "pool=0 broke after the pin fix: #{n} rows leaked"
    end

    it "single-connection mode still commits correctly" do
      path = File.join(tmpdir, "nopool_commit.db")
      d = Tina4::Database.new("sqlite:///" + path, pool: 0)
      d.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, val TEXT)")
      d.commit rescue nil

      d.start_transaction
      d.execute("INSERT INTO t (id, val) VALUES (1, 'a')")
      d.execute("INSERT INTO t (id, val) VALUES (2, 'b')")
      d.commit

      row = d.fetch_one("SELECT count(*) AS n FROM t")
      n = (row["n"] || row[:n]).to_i
      d.close
      expect(n).to eq(2)
    end
  end
end
