# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "spec_helper"
require "socket"
require "tmpdir"
require "fileutils"

# Unified cache backend set (parity with Python tests/test_cache_backends.py
# and tests/test_db_query_cache.py::TestPersistentBackend):
#   memory / file / database (always available)
#   redis / valkey / memcached / mongodb (skip when the service is unreachable)
#   + file-fallback for unreachable / wrong-credential backends
#   + credential parsing (URL userinfo and TINA4_CACHE_* env vars)
#   + persistent cross-instance DB cache through the shared backend
#
# Parallel isolation (the docker harness is shared with other agents NOW):
#   redis/valkey use DB index 2; mongo uses db/collection tina4_cache_rb;
#   memcached keys are SHA-hashed + prefixed and deleted individually (no
#   flush_all reliance). The suite is strict about restoring ENV in around
#   blocks because this repo has had spec ENV-contamination issues.
# Strictly snapshot + restore every cache/DB env var these suites touch. This
# repo has had spec ENV-contamination issues, so we are deliberately strict.
# A module-level helper (not a constant inside a describe block) keeps it
# reusable across both example groups without constant collisions.
module CacheBackendsSpecEnv
  KEYS = %w[
    TINA4_CACHE_BACKEND TINA4_CACHE_URL TINA4_CACHE_TTL TINA4_CACHE_MAX_ENTRIES
    TINA4_CACHE_DIR TINA4_CACHE_USERNAME TINA4_CACHE_PASSWORD
    TINA4_DB_CACHE TINA4_DB_CACHE_TTL TINA4_DB_CACHE_BACKEND TINA4_DB_CACHE_URL
    TINA4_AUTO_CACHING TINA4_AUTO_CACHING_TTL TINA4_DATABASE_URL
  ].freeze

  def self.around(example)
    saved = KEYS.each_with_object({}) { |k, h| h[k] = ENV[k] }
    begin
      example.run
    ensure
      KEYS.each do |k|
        if saved[k].nil?
          ENV.delete(k)
        else
          ENV[k] = saved[k]
        end
      end
    end
  end
end

RSpec.describe Tina4::CacheBackends do
  around(:each) { |example| CacheBackendsSpecEnv.around(example) }

  def reachable?(host, port)
    s = Socket.tcp(host, port, connect_timeout: 1)
    s.close
    true
  rescue StandardError
    false
  end

  # Live coordinates from the canonical TINA4_TEST_* names (ADR-0038), CI's
  # default ports as the fallback only.
  def redis_ep = TestServices.endpoint("REDIS", 6379, "localhost")
  def valkey_ep = TestServices.endpoint("VALKEY", 6380, "localhost")
  def memcached_ep = TestServices.endpoint("MEMCACHED", 11_211, "localhost")
  def mongo_ep = TestServices.endpoint("MONGO", 27_017, "localhost")

  # The password Redis: TINA4_TEST_REDIS_AUTH_URL carries host, port, password
  # and db index. The fallback is CI's coordinate.
  def redis_auth_url
    url = ENV["TINA4_TEST_REDIS_AUTH_URL"].to_s.strip
    url.empty? ? "redis://:s3cret@localhost:6381/2" : url
  end

  def redis_auth_ep
    uri = TestServices.parse(redis_auth_url)
    [uri.host, uri.port || 6379]
  end

  # Round-trip contract shared by every backend (mirrors Python _roundtrip).
  def roundtrip(backend, expect_name)
    backend.clear
    backend.set("k1", { "v" => 1, "name" => "Alice" }, 60)
    expect(backend.get("k1")).to eq({ "v" => 1, "name" => "Alice" })
    expect(backend.get("missing")).to be_nil
    st = backend.stats
    expect(st[:backend]).to eq(expect_name)
    expect(st).to include(:hits, :misses, :size)
    expect(backend.delete("k1")).to be(true)
    expect(backend.get("k1")).to be_nil
  end

  # ── Local backends (always available) ────────────────────────────

  describe "local backends" do
    it "memory round-trips" do
      roundtrip(described_class.create_backend(backend: "memory"), "memory")
    end

    it "file round-trips" do
      Dir.mktmpdir do |dir|
        ENV["TINA4_CACHE_DIR"] = dir
        roundtrip(described_class.create_backend(backend: "file"), "file")
      end
    end

    it "database (sqlite) round-trips" do
      Dir.mktmpdir do |dir|
        b = described_class.create_backend(backend: "database", url: "sqlite:///#{dir}/cache.db")
        roundtrip(b, "database")
      ensure
        # Windows cannot remove the temp dir while cache.db is still open.
        b&.instance_variable_get(:@db)&.close
      end
    end

    it "cache_backend_unknown_name_raises" do
      # An unrecognised TINA4_CACHE_BACKEND raises, naming the valid set. It
      # used to fall through to memory, so a typo (redsi) produced a running
      # app with a per-process cache while the operator believed it was Redis.
      expect { described_class.create_backend(backend: "redsi") }
        .to raise_error(ArgumentError, /redsi/)
    end

    it "cache_backend_known_names_do_not_raise" do
      # Negative control: every documented spelling still builds.
      expect(described_class.create_backend(backend: "memory").name).to eq("memory")
      expect(described_class.create_backend(backend: "MEMORY").name).to eq("memory")
    end

    it "memory backend evicts LRU at max_entries" do
      b = described_class.create_backend(backend: "memory", max_entries: 2)
      b.set("a", 1, 60)
      b.set("b", 2, 60)
      b.set("c", 3, 60) # evicts "a"
      expect(b.get("a")).to be_nil
      expect(b.get("c")).to eq(3)
    end

    it "respects TTL expiry (memory)" do
      b = described_class.create_backend(backend: "memory")
      b.set("ttl", "x", 1)
      sleep(1.1)
      expect(b.get("ttl")).to be_nil
    end
  end

  # ── Graceful file-fallback ───────────────────────────────────────

  describe "file fallback" do
    it "an unreachable network backend degrades to a working file cache" do
      Dir.mktmpdir do |dir|
        ENV["TINA4_CACHE_DIR"] = dir
        b = described_class.create_backend(backend: "redis", url: "redis://localhost:6399") # dead port
        expect(b.name).to eq("file")
        b.set("k", { "v" => 1 }, 60)
        expect(b.get("k")).to eq({ "v" => 1 })
      end
    end
  end

  # ── Credential parsing (no live server required) ─────────────────

  describe "credentials" do
    it "parses user:pass from the URL" do
      b = Tina4::CacheBackends::RedisBackend.new(url: "redis://alice:s3cret@127.0.0.1:6399")
      expect(b.instance_variable_get(:@username)).to eq("alice")
      expect(b.instance_variable_get(:@password)).to eq("s3cret")
      expect(b.instance_variable_get(:@host)).to eq("127.0.0.1")
      expect(b.instance_variable_get(:@port)).to eq(6399)
    end

    it "parses a password-only URL (redis://:pass@host)" do
      b = Tina4::CacheBackends::RedisBackend.new(url: "redis://:justpass@127.0.0.1:6399")
      expect(b.instance_variable_get(:@username)).to be_nil
      expect(b.instance_variable_get(:@password)).to eq("justpass")
    end

    it "reads credentials from TINA4_CACHE_USERNAME / TINA4_CACHE_PASSWORD" do
      ENV["TINA4_CACHE_USERNAME"] = "bob"
      ENV["TINA4_CACHE_PASSWORD"] = "pw"
      b = Tina4::CacheBackends::RedisBackend.new(url: "redis://127.0.0.1:6399")
      expect(b.instance_variable_get(:@username)).to eq("bob")
      expect(b.instance_variable_get(:@password)).to eq("pw")
    end

    it "has no credentials when none supplied" do
      ENV.delete("TINA4_CACHE_USERNAME")
      ENV.delete("TINA4_CACHE_PASSWORD")
      b = Tina4::CacheBackends::RedisBackend.new(url: "redis://127.0.0.1:6399")
      expect(b.instance_variable_get(:@username)).to be_nil
      expect(b.instance_variable_get(:@password)).to be_nil
    end

    it "parses the mongo database name from the URL path" do
      b = Tina4::CacheBackends::MongoBackend.new(url: "mongodb://localhost:27017/tina4_cache_rb")
      expect(b.send(:database_from_url, "mongodb://localhost:27017/tina4_cache_rb")).to eq("tina4_cache_rb")
    end
  end

  # ── Network backends (skip when unreachable) ─────────────────────

  describe "redis backend" do
    it "round-trips against redis on 6379 (db index 2)" do
      host, port = redis_ep
      skip "[needs:redis] redis not running at #{host}:#{port}" unless reachable?(host, port)
      b = described_class.create_backend(backend: "redis", url: "redis://#{host}:#{port}/#{TestServices.db_index("REDIS", 2)}")
      roundtrip(b, "redis")
    end
  end

  describe "valkey backend" do
    it "round-trips against valkey on 6380 (db index 2)" do
      host, port = valkey_ep
      skip "[needs:valkey] valkey not running at #{host}:#{port}" unless reachable?(host, port)
      b = described_class.create_backend(backend: "valkey", url: "valkey://#{host}:#{port}/#{TestServices.db_index("VALKEY", 2)}")
      roundtrip(b, "valkey")
    end
  end

  describe "memcached backend" do
    it "round-trips against memcached on 11211 (prefixed, targeted delete)" do
      host, port = memcached_ep
      skip "[needs:memcached] memcached not running at #{host}:#{port}" unless reachable?(host, port)
      b = described_class.create_backend(backend: "memcached", url: "memcached://#{host}:#{port}")
      # roundtrip's clear() flush_all is harmless, but we also exercise a
      # uniquely-prefixed targeted key so we never depend on flush behaviour.
      b.set("isolated-#{Process.pid}", { "x" => 1 }, 60)
      expect(b.get("isolated-#{Process.pid}")).to eq({ "x" => 1 })
      expect(b.delete("isolated-#{Process.pid}")).to be(true)
      roundtrip(b, "memcached")
    end
  end

  describe "mongodb backend" do
    it "round-trips against mongo on 27017 (db/collection tina4_cache_rb)" do
      host, port = mongo_ep
      skip "[needs:mongo] mongodb not running at #{host}:#{port}" unless reachable?(host, port)
      begin
        require "mongo"
      rescue LoadError
        skip "mongo gem not installed"
      end
      b = described_class.create_backend(backend: "mongodb", url: "mongodb://#{host}:#{port}/tina4_cache_rb")
      skip "mongo backend unavailable" unless b.available?
      roundtrip(b, "mongodb")
    end
  end

  # ── Authenticated redis (redis-auth on 6381, requirepass s3cret) ─

  describe "authenticated redis (6381)" do
    it "connects with the right password and round-trips (db index 2)" do
      skip "[needs:redis] auth redis not running" unless reachable?(*redis_auth_ep)
      b = described_class.create_backend(backend: "redis", url: redis_auth_url)
      expect(b.name).to eq("redis") # must connect, NOT fall back to file
      roundtrip(b, "redis")
    end

    it "falls back to file on a wrong password (graceful, not a no-op)" do
      skip "[needs:redis] auth redis not running" unless reachable?(*redis_auth_ep)
      wrong = TestServices.parse(redis_auth_url)
      wrong.password = "wrongpass"
      Dir.mktmpdir do |dir|
        ENV["TINA4_CACHE_DIR"] = dir
        b = described_class.create_backend(backend: "redis", url: wrong.to_s)
        expect(b.name).to eq("file")
        b.set("k", { "v" => 1 }, 60)
        expect(b.get("k")).to eq({ "v" => 1 })
      end
    end
  end
end

# ── Persistent DB query cache through the unified backend ──────────
#
# Mirrors Python tests/test_db_query_cache.py::TestPersistentBackend: persistent
# mode (TINA4_DB_CACHE=true) routes the query cache through the unified backend
# (TINA4_DB_CACHE_BACKEND); the DatabaseResult is serialized and reconstructed
# so a second Database instance reads the same cache (cross-instance hit).
RSpec.describe "Persistent DB query cache backend" do
  around(:each) { |example| CacheBackendsSpecEnv.around(example) }

  def reachable?(host, port)
    s = Socket.tcp(host, port, connect_timeout: 1)
    s.close
    true
  rescue StandardError
    false
  end

  def make_db(dir, name = "qc.db")
    db = Tina4::Database.new("sqlite:///#{dir}/#{name}")
    db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, n TEXT)")
    db.execute("INSERT INTO t (n) VALUES ('a'), ('b')")
    db
  end

  it "memory backend reconstructs the DatabaseResult on a hit" do
    Dir.mktmpdir do |dir|
      ENV["TINA4_DB_CACHE"] = "true"
      ENV["TINA4_DB_CACHE_BACKEND"] = "memory"
      ENV.delete("TINA4_AUTO_CACHING")
      db = make_db(dir)
      db.fetch("SELECT * FROM t ORDER BY id")
      r = db.fetch("SELECT * FROM t ORDER BY id") # hit → reconstructed
      expect(r).to be_a(Tina4::DatabaseResult)
      expect(r.count).to eq(2)
      expect(r.map { |row| row[:n] }).to eq(%w[a b])
      expect(db.cache_stats[:mode]).to eq("persistent")
      expect(db.cache_stats[:hits]).to be >= 1
      expect(db.cache_stats[:backend]).to eq("memory")
    ensure
      db&.close # Windows cannot remove the temp dir while qc.db is open
    end
  end

  it "persistent cache survives a request-boundary reset" do
    Dir.mktmpdir do |dir|
      ENV["TINA4_DB_CACHE"] = "true"
      ENV["TINA4_DB_CACHE_BACKEND"] = "memory"
      ENV.delete("TINA4_AUTO_CACHING")
      db = make_db(dir)
      db.fetch("SELECT * FROM t")
      expect(db.cache_stats[:size]).to eq(1)
      Tina4::Database.reset_request_caches # no-op in persistent mode
      expect(db.cache_stats[:size]).to eq(1)
    ensure
      db&.close # Windows cannot remove the temp dir while qc.db is open
    end
  end

  it "shares a redis backend across separate Database instances" do
    host, port = TestServices.endpoint("REDIS", 6379, "localhost")
    skip "[needs:redis] redis not running at #{host}:#{port}" unless reachable?(host, port)
    ENV["TINA4_DB_CACHE"] = "true"
    ENV["TINA4_DB_CACHE_BACKEND"] = "redis"
    ENV["TINA4_DB_CACHE_URL"] = "redis://#{host}:#{port}/#{TestServices.db_index("REDIS", 2)}" # isolation: own db index
    ENV.delete("TINA4_AUTO_CACHING")
    Dir.mktmpdir do |dir|
      path = "sqlite:///#{dir}/shared.db"
      db1 = Tina4::Database.new(path)
      db1.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, n TEXT)")
      db1.execute("INSERT INTO t (n) VALUES ('x'), ('y')")
      db1.cache_clear # clear shared redis
      db1.fetch("SELECT * FROM t ORDER BY id") # populate shared redis
      db2 = Tina4::Database.new(path) # separate instance, same redis
      r = db2.fetch("SELECT * FROM t ORDER BY id") # cross-instance hit (no query)
      stats = db2.cache_stats
      expect(stats[:hits]).to be >= 1
      expect(stats[:misses]).to eq(0)
      expect(r.map { |row| row[:n] }).to eq(%w[x y])
      expect(stats[:backend]).to eq("redis")
      db2.cache_clear
    ensure
      [db1, db2].each { |db| db&.close } # Windows cannot remove the dir while shared.db is open
    end
  end

  describe "memcached scoping (regression)" do
    mc_host, mc_port = TestServices.endpoint("MEMCACHED", 11_211)
    mc_up = begin
      Socket.tcp(mc_host, mc_port, connect_timeout: 2, &:close)
      true
    rescue StandardError
      false
    end

    before { skip("[needs:memcached] memcached not running on #{mc_host}:#{mc_port}") unless mc_up }

    define_method(:mc_ep) { [mc_host, mc_port] }
    define_method(:mc_url) { "memcached://#{mc_host}:#{mc_port}" }

    def raw_memcached
      sock = Socket.tcp(*mc_ep, connect_timeout: 3)
      yield sock
    ensure
      begin
        sock&.close
      rescue IOError
        nil
      end
    end

    # Regression: size reported the WHOLE SERVER's item count. Memcached was the
    # only backend of the seven that leaked - it read the global curr_items, so
    # size counted every key written by every other application sharing that
    # server. NO MOCK: a second REAL client writes to the same REAL server.
    it "counts OUR entries, not another tenant's" do
      b = Tina4::CacheBackends::MemcachedBackend.new(url: mc_url)
      b.clear
      expect(b.stats[:size]).to eq(0)

      raw_memcached do |sock|
        6.times do |i|
          sock.write("set other:tenant:#{i} 0 60 5\r\nhello\r\n")
          sock.readline
        end
      end

      expect(b.stats[:size]).to eq(0), "size must count OUR entries, not the server's"

      b.set("mine", { "a" => 1 }, 60)
      expect(b.stats[:size]).to eq(1)
      b.clear
    end

    # Regression: clear sent flush_all and wiped the WHOLE server, destroying
    # every other application's keys. cache_clear is public API.
    it "does not wipe another tenant's keys on clear" do
      b = Tina4::CacheBackends::MemcachedBackend.new(url: mc_url)
      b.clear
      b.set("ours", { "a" => 1 }, 60)

      raw_memcached do |sock|
        sock.write("set other:survivor 0 60 5\r\nhello\r\n")
        sock.readline
      end

      b.clear

      expect(b.get("ours")).to be_nil
      expect(b.stats[:size]).to eq(0)

      resp = +""
      raw_memcached do |sock|
        sock.write("get other:survivor\r\n")
        resp << sock.readline until resp.include?("END\r\n")
      end
      expect(resp).to include("hello"), "clear destroyed another tenant's key"

      raw_memcached do |sock|
        sock.write("delete other:survivor\r\n")
        sock.readline
      end
    end
  end
end
