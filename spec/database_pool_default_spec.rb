# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# The default pool (ADR-0074): pool: > TINA4_DB_POOL > 10, opened as needed.
#
# Ruby used to default to ONE connection, so every concurrent request on the
# threaded server queued behind it; ADR-0074 sets the default to 10 in every
# framework. An idle pool still holds one connection - the rest open only when
# every open one is lent out - and an in-memory SQLite database stays one
# connection (a second would be a different, empty database).
#
# NO MOCKS: real PostgreSQL / MySQL (TINA4_TEST_PG_URL / TINA4_TEST_MYSQL_URL),
# real SQLite files, and real concurrent threads whose statements hold a
# connection (pg_sleep / SLEEP) so a second connection is genuinely needed.

require "spec_helper"
require "tina4"
require "tmpdir"

RSpec.describe "Database default pool (ADR-0074)" do
  def with_pool_env(value)
    before = ENV["TINA4_DB_POOL"]
    value.nil? ? ENV.delete("TINA4_DB_POOL") : ENV["TINA4_DB_POOL"] = value
    yield
  ensure
    before.nil? ? ENV.delete("TINA4_DB_POOL") : ENV["TINA4_DB_POOL"] = before
  end

  describe ".resolve_pool_size" do
    it "is 10 when TINA4_DB_POOL is unset" do
      with_pool_env(nil) { expect(Tina4::Database.resolve_pool_size(nil)).to eq(10) }
    end

    it "honours TINA4_DB_POOL, keeps 0 as the single connection, and floors a negative at 0" do
      with_pool_env("4") { expect(Tina4::Database.resolve_pool_size(nil)).to eq(4) }
      with_pool_env("0") { expect(Tina4::Database.resolve_pool_size(nil)).to eq(0) }
      with_pool_env("-3") { expect(Tina4::Database.resolve_pool_size(nil)).to eq(0) }
    end

    it "falls back to 10 on a value that is not a whole number" do
      with_pool_env("lots") { expect(Tina4::Database.resolve_pool_size(nil)).to eq(10) }
    end

    it "lets an explicit pool: win over the environment" do
      with_pool_env("4") { expect(Tina4::Database.resolve_pool_size(2)).to eq(2) }
    end
  end

  describe "SQLite" do
    let(:dir) { Dir.mktmpdir("tina4-pool-default") }
    after { FileUtils.rm_rf(dir) }

    it "keeps an in-memory database on one connection" do
      db = with_pool_env(nil) { Tina4::Database.new("sqlite::memory:") }
      expect(db.pool).to be_nil
      db.execute("CREATE TABLE m (id INTEGER PRIMARY KEY)")
      counts = Array.new(3) { Thread.new { db.fetch_one("SELECT COUNT(*) AS n FROM m") } }.map(&:value)
      expect(counts).to all(include(n: 0))
    ensure
      db&.close
    end

    it "pools a file database, and a write that meets an open transaction waits and lands" do
      db = with_pool_env(nil) { Tina4::Database.new("sqlite:///#{File.join(dir, 'pool.db')}") }
      expect(db.pool_size).to eq(10)
      db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, n TEXT)")
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      writer = Thread.new do
        db.start_transaction
        db.execute("INSERT INTO t (n) VALUES (?)", ["a"])
        sleep 0.3
        db.commit
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      end
      other = Thread.new do
        sleep 0.05
        db.execute("INSERT INTO t (n) VALUES (?)", ["b"])
        :ok
      end
      expect(other.value).to eq(:ok)
      expect(writer.value).to be < 2.0, "the lock holder was stalled by the waiting writer (GVL held during the busy wait)"
      expect(db.fetch_all("SELECT n FROM t ORDER BY id").map { |r| r[:n] }).to eq(%w[a b])
    ensure
      db&.close
    end
  end

  {
    "postgres" => ["TINA4_TEST_PG_URL", ->(s) { "SELECT pg_sleep(#{s}) AS s" }],
    "mysql" => ["TINA4_TEST_MYSQL_URL", ->(s) { "SELECT SLEEP(#{s}) AS s" }]
  }.each do |engine, (env_key, sleep_sql)|
    describe engine do
      let(:url) { ENV[env_key].to_s }
      before { skip "[needs:#{engine}] #{env_key} is not set" if url.empty? }

      it "defaults to a pool of 10 that holds one connection at rest" do
        db = with_pool_env(nil) { Tina4::Database.new(url) }
        expect(db.pool_size).to eq(10)
        expect(db.active_count).to eq(1)
      ensure
        db&.close
      end

      it "opens connections only as concurrency needs them, and reuses them" do
        db = with_pool_env(nil) { Tina4::Database.new(url) }
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        Array.new(3) { Thread.new { db.fetch_one(sleep_sql.call(0.3)) } }.each(&:join)
        took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        expect(took).to be < 0.6, "three concurrent statements queued (#{took.round(2)}s)"
        expect(db.active_count).to eq(3)
        20.times { db.fetch_one("SELECT 1 AS n") }
        expect(db.active_count).to eq(3)
      ensure
        db&.close
      end

      if engine == "postgres"
        # ADR-0110 connect hooks reach the connections the pool opens LATER,
        # as concurrency needs them - not only the one open when it was added.
        it "runs a connect hook on every connection the pool opens later" do
          db = with_pool_env(nil) { Tina4::Database.new(url) }
          db.add_connect_hook { |driver| driver.execute("SET application_name = 'tina4-hooked'") }
          names = Array.new(3) do
            Thread.new { db.fetch_one("SELECT current_setting('application_name') AS name, pg_sleep(0.2) AS s")[:name] }
          end.map(&:value)
          expect(db.active_count).to eq(3)
          expect(names).to all(eq("tina4-hooked"))
        ensure
          db&.close
        end
      end

      it "keeps TINA4_DB_POOL=0 on one connection, where statements take turns" do
        db = with_pool_env("0") { Tina4::Database.new(url) }
        expect(db.pool).to be_nil
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        Array.new(2) { Thread.new { db.fetch_one(sleep_sql.call(0.2)) } }.each(&:join)
        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be >= 0.38
      ensure
        db&.close
      end
    end
  end
end
