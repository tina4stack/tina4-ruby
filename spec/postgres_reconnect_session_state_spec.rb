# frozen_string_literal: true

# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# ADR-0110 (tina4-python#337): a reconnect no longer drops session state, or
# half a transaction, silently.
#
# Since #244 the PostgreSQL driver replaces a connection the server dropped and
# re-runs the failed statement once. The new connection had none of the old
# one's session state (SET, set_config) and nothing could restore it, so an app
# whose row-level security reads a session setting saw every tenant's rows. And
# the retry was decided by the driver's own @in_transaction flag only: after a
# raw-SQL BEGIN it re-ran the failed statement alone, in autocommit, on the new
# connection.
#
# Now: Database#add_connect_hook hooks run on every connection and are replayed
# after a reconnect, before any statement; TINA4_DB_RECONNECT_RETRY=false
# surfaces the drop; and the retry reads the SERVER's transaction status, so a
# raw BEGIN is never retried alone.
#
# NO MOCKS: a real PostgreSQL; the drop is a real pg_terminate_backend issued
# from a second connection.
require "spec_helper"
require "socket"

PG337_HOST = ENV.fetch("TINA4_TEST_PG_HOST", "localhost")
PG337_PORT = ENV.fetch("TINA4_TEST_PG_PORT", "55432").to_i
PG337_USER = ENV.fetch("TINA4_TEST_PG_USERNAME", "tina4")
PG337_PASS = ENV.fetch("TINA4_TEST_PG_PASSWORD", "tina4")
PG337_DB   = ENV.fetch("TINA4_TEST_PG_DB", "tina4_rb")
PG337_SETTING = "SELECT current_setting('app.tenant', true) AS v, pg_backend_pid() AS p"

RSpec.describe "PostgreSQL reconnect keeps session state honest (ADR-0110)" do
  before(:all) do
    @skip_reason = begin
      require "pg"
      TCPSocket.new(PG337_HOST, PG337_PORT).close
      nil
    rescue LoadError
      "[needs:postgres] pg gem not installed"
    rescue StandardError
      "[needs:postgres] PostgreSQL not reachable at #{PG337_HOST}:#{PG337_PORT}"
    end
  end

  let(:url) { "postgres://#{PG337_HOST}:#{PG337_PORT}/#{PG337_DB}" }

  before(:each) do
    skip(@skip_reason) if @skip_reason
    @saved_retry = ENV.delete("TINA4_DB_RECONNECT_RETRY")
    @open = []
  end

  after(:each) do
    @saved_retry.nil? ? ENV.delete("TINA4_DB_RECONNECT_RETRY") : ENV["TINA4_DB_RECONNECT_RETRY"] = @saved_retry
    (@open || []).each { |db| db.close rescue nil }
  end

  def database(**opts)
    Tina4::Database.new(url, username: PG337_USER, password: PG337_PASS, **opts).tap { |db| @open << db }
  end

  def killer
    @killer ||= database
  end

  def setting(db)
    row = db.fetch_one(PG337_SETTING)
    value = row[:v]
    { v: value.nil? || value.empty? ? nil : value, p: row[:p].to_i }
  end

  def drop(pid)
    expect(pid).to be > 0
    gone = killer.fetch_one("SELECT pg_terminate_backend(#{Integer(pid)}) AS g")[:g]
    expect([true, "t"]).to include(gone)
  end

  it "replays a connect hook on the new connection before the statement is retried" do
    db = database
    runs = 0
    db.add_connect_hook do |driver|
      runs += 1
      driver.execute("SELECT set_config('app.tenant', 'acme', false)")
    end

    before = setting(db)
    expect(before[:v]).to eq("acme")
    runs_before_drop = runs

    drop(before[:p])

    after = setting(db)
    expect(after[:p]).not_to eq(before[:p])
    expect(after[:v]).to eq("acme"), "the reconnect dropped the hook's session state"
    expect(runs).to eq(runs_before_drop + 1)
    expect(setting(db)[:v]).to eq("acme")
  end

  it "runs a hook on each connection a pool opens later" do
    db = database(pool: 2)
    db.add_connect_hook { |driver| driver.execute("SELECT set_config('app.tenant', 'acme', false)") }
    expect(setting(db)[:v]).to eq("acme")
  end

  it "surfaces the drop with TINA4_DB_RECONNECT_RETRY=false, then heals without the old state" do
    ENV["TINA4_DB_RECONNECT_RETRY"] = "false"
    db = database
    db.execute("SELECT set_config('app.tenant', 'acme', false)")
    before = setting(db)
    expect(before[:v]).to eq("acme")

    drop(before[:p])

    expect { setting(db) }.to raise_error(StandardError)
    healed = setting(db)
    expect(healed[:p]).not_to eq(before[:p])
    expect(healed[:v]).to be_nil
  end

  it "never retries a statement alone after a drop inside a raw-SQL BEGIN" do
    driver = Tina4::Drivers::PostgresDriver.new
    driver.connect(url, username: PG337_USER, password: PG337_PASS)
    begin
      driver.execute("DROP TABLE IF EXISTS pg337_raw_begin")
      driver.execute("CREATE TABLE pg337_raw_begin (id int)")
      pid = driver.execute_query("SELECT pg_backend_pid() AS p").first[:p].to_i
      driver.execute("BEGIN")
      driver.execute("INSERT INTO pg337_raw_begin VALUES (1)")
      drop(pid)

      expect { driver.execute("INSERT INTO pg337_raw_begin VALUES (2)") }.to raise_error(PG::Error)
    ensure
      rows = killer.fetch("SELECT id FROM pg337_raw_begin").to_a
      killer.execute("DROP TABLE IF EXISTS pg337_raw_begin")
      driver.close rescue nil
    end
    expect(rows).to eq([]), "half a transaction was committed on its own: #{rows.inspect}"
  end

  it "never leaves a stateless session in use when a hook fails on the replay" do
    db = database
    calls = 0
    fail_on = nil
    db.add_connect_hook do |driver|
      calls += 1
      raise "tenant lookup failed" if calls == fail_on

      driver.execute("SELECT set_config('app.tenant', 'acme', false)")
    end
    before = setting(db)
    fail_on = calls + 1

    drop(before[:p])
    expect { setting(db) }.to raise_error(/tenant lookup failed/)

    expect(setting(db)[:v]).to eq("acme"), "a statement ran on a session whose hook failed"
  end
end
