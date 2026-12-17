# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "spec_helper"
require "securerandom"
require "socket"
require "stringio"
require "uri"

# CACHE CONTRACT - a swallowed backend error is logged, not silent.
#
# cache_contract.json invariant `a-swallowed-backend-error-is-logged`
# (ADR-0024 amendment 2026-12-17, per-operation warning, throttled):
#
#   A Redis/Valkey cache operation that swallows a backend error to stay
#   fail-open (get -> miss, set -> no-op, delete -> false, clear -> partial,
#   stats -> size 0) logs a WARNING naming the operation - get, set, delete,
#   clear or stats, never the wire command - so a degrading cache is visible.
#   At most one warning per operation per 60 seconds; the next one carries how
#   many were held back (Tina4::CacheBackends::SwallowedErrorLog, file
#   swallowed_error_log.rb). Fail-open is unchanged: the operation never
#   raises, and a genuine miss logs nothing. Building a backend that cannot be
#   reached logs the factory's fallback line only, never "serving fail-open".
#
# Every error here is real and comes from a real server or a real closed port:
#
# - WRONGTYPE: a list planted at the cache's own key; the string GET draws it.
# - NOPERM: the backend signs in as its own ACL user; the spec then takes every
#   command but SELECT away from that user (ACL SETUSER <user> -@all +select).
#   Redis applies it to the open connection, so every operation on both
#   transports gets a real NOPERM reply. This is how set, delete, clear and
#   stats are made to fail on a live server: none of them has a data-dependent
#   error.
# - A dropped connection: ACL DELUSER makes the server close the user's
#   connections, and the reconnect is refused.
# - An unreachable port: a port bound, read and released, so connect fails at
#   the OS level. The backend built there uses the raw transport.
#
# Each case runs on both transports the backend has: the `redis` gem and the
# zero-dependency raw RESP. The zero-dependency CI leg removes the gem and sets
# TINA4_TEST_NO_REDIS_DRIVER=1, so only the raw examples are defined there; any
# other run without the gem FAILS the gem examples rather than skipping them.
module CacheSwallowContract
  PREFIX = "tina4:cache:"
  OPS = %w[get set delete clear stats].freeze
  TRANSPORTS = (ENV["TINA4_TEST_NO_REDIS_DRIVER"] == "1" ? %w[raw] : %w[raw gem]).freeze

  module_function

  def redis_url
    ENV["TINA4_TEST_REDIS_URL"] || "redis://127.0.0.1:6379"
  end

  def reachable?
    uri = URI.parse(redis_url)
    TCPSocket.new(uri.host || "127.0.0.1", uri.port || 6379).close
    true
  rescue StandardError
    false
  end

  # Run one command as the spec's own administrator, on the URL's database and
  # with its password, over the framework's raw RESP session. Needs no gem; an
  # error reply raises.
  def admin(*args)
    Tina4::CacheBackends::RedisBackend.new(url: redis_url).send(:resp_exchange, *args)
  end

  def closed_port
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    server.close
    port
  end

  # Select which of the backend's two shipped transports runs (the pattern
  # cache_clear_invalidates_spec uses). Not a stand-in: both open real sockets
  # to the real server.
  def pin(backend, transport)
    if transport == "raw"
      backend.instance_variable_set(:@client, nil)
      backend.instance_variable_set(:@use_raw, true)
    elsif backend.instance_variable_get(:@client).nil?
      raise "the redis gem is not loaded; only the zero-dependency leg (TINA4_TEST_NO_REDIS_DRIVER=1) may run without it"
    end
    backend
  end

  def backend(transport, url = redis_url)
    be = Tina4::CacheBackends::RedisBackend.new(url: url)
    raise "the cache could not reach the lab redis at #{url}" unless be.available?

    pin(be, transport)
  end

  # A throwaway ACL user with every right; returns [user, url].
  def acl_user_url
    uri = URI.parse(redis_url)
    user = "tina4_swallow_#{SecureRandom.hex(4)}"
    password = SecureRandom.hex(12)
    admin("ACL", "SETUSER", user, "on", ">#{password}", "~*", "&*", "+@all")
    [user, "redis://#{user}:#{password}@#{uri.host}:#{uri.port || 6379}#{uri.path}"]
  end

  def drop_user(user)
    admin("ACL", "DELUSER", user)
  rescue StandardError
    nil
  end

  # What Tina4::Log really writes, with the console raised to debug for the
  # block (spec_helper pins the suite to TINA4_LOG_LEVEL=NONE).
  def capture
    original = $stdout
    buffer = StringIO.new
    Tina4::Log.configure(output: "stdout", level: "debug")
    $stdout = buffer
    yield
    buffer.string
  ensure
    $stdout = original
    Tina4::Log.reset
  end

  def lines(out, op)
    out.lines.select { |line| line.include?("Cache #{op} failed") }
  end

  def run_every_op(be)
    raise "get" unless be.get("swallowed").nil?

    be.set("swallowed", { "v" => 1 }, 60)
    raise "delete" unless be.delete("swallowed") == false

    be.clear
    raise "stats" unless be.stats[:size].zero?
  end
end

RSpec.describe "cache swallowed backend error warning" do
  before do
    skip "[needs:redis] no reachable redis at #{CacheSwallowContract.redis_url}" unless CacheSwallowContract.reachable?
  end

  def expect_one_line_per_op(out)
    CacheSwallowContract::OPS.each do |op|
      expect(CacheSwallowContract.lines(out, op).size).to eq(1), "expected exactly one '#{op}' warning; captured: #{out}"
    end
    %w[setex del\  scan ping].each do |wire|
      expect(out.downcase).not_to include("cache #{wire}"), "a wire command named the op: #{out}"
    end
  end

  CacheSwallowContract::TRANSPORTS.each do |transport|
    context "on the #{transport} transport" do
      it "a swallowed backend error is logged" do
        be = CacheSwallowContract.backend(transport)
        key = "p07_err_#{transport}"
        CacheSwallowContract.admin("DEL", CacheSwallowContract::PREFIX + key)
        CacheSwallowContract.admin("RPUSH", CacheSwallowContract::PREFIX + key, "a", "b")

        out = CacheSwallowContract.capture { expect(be.get(key)).to be_nil }

        expect(CacheSwallowContract.lines(out, "get").size).to eq(1), "a swallowed get must log one warning: #{out}"
        expect(out).to include("fail-open")
        expect(out).to include("WRONGTYPE")
      ensure
        CacheSwallowContract.admin("DEL", CacheSwallowContract::PREFIX + key)
      end

      it "a genuine miss logs nothing" do
        be = CacheSwallowContract.backend(transport)
        key = "p07_absent_#{transport}"
        CacheSwallowContract.admin("DEL", CacheSwallowContract::PREFIX + key)

        out = CacheSwallowContract.capture do
          expect(be.get(key)).to be_nil
          be.set(key, 1, 60)
          be.delete(key)
          be.stats
        end

        expect(out).not_to include("fail-open"), "a healthy cache must log nothing: #{out}"
      end

      it "a swallowed op never raises" do
        be = CacheSwallowContract.backend(transport)
        key = "p07_noraise_#{transport}"
        CacheSwallowContract.admin("DEL", CacheSwallowContract::PREFIX + key)
        CacheSwallowContract.admin("RPUSH", CacheSwallowContract::PREFIX + key, "a", "b")

        expect { expect(be.get(key)).to be_nil }.not_to raise_error
      ensure
        CacheSwallowContract.admin("DEL", CacheSwallowContract::PREFIX + key)
      end

      it "every operation logs its own swallowed error" do
        user, url = CacheSwallowContract.acl_user_url
        be = CacheSwallowContract.backend(transport, url)
        be.set("swallowed", 1, 60) # live and permitted first
        CacheSwallowContract.admin("ACL", "SETUSER", user, "-@all", "+select")

        out = CacheSwallowContract.capture { CacheSwallowContract.run_every_op(be) }

        expect_one_line_per_op(out)
        expect(out.downcase).to include("noperm").or(include("no permissions")),
                                "the server's own error should be logged: #{out}"
      ensure
        CacheSwallowContract.drop_user(user) if user
      end

      it "a dropped connection is logged" do
        user, url = CacheSwallowContract.acl_user_url
        be = CacheSwallowContract.backend(transport, url)
        expect(be.get("dropped")).to be_nil # a clean miss while live
        CacheSwallowContract.drop_user(user)

        out = CacheSwallowContract.capture { expect(be.get("dropped")).to be_nil }

        expect(CacheSwallowContract.lines(out, "get").size).to eq(1), "a lost connection must log one warning: #{out}"
      ensure
        CacheSwallowContract.drop_user(user) if user
      end
    end
  end

  it "building an unreachable backend logs no fail-open line" do
    url = "redis://127.0.0.1:#{CacheSwallowContract.closed_port}"
    be = nil
    fallback = nil

    out = CacheSwallowContract.capture do
      be = Tina4::CacheBackends::RedisBackend.new(url: url)
      Dir.mktmpdir("tina4-swallow") do |dir|
        fallback = Tina4::CacheBackends.create_backend(backend: "redis", url: url, cache_dir: dir)
      end
    end

    expect(be.available?).to be(false)
    expect(fallback.name).to eq("file")
    expect(out).to include("falling back to 'file'"), "the fallback must still be logged: #{out}"
    expect(out).not_to include("fail-open"), "building a backend must not claim fail-open: #{out}"
  end

  it "an unreachable backend logs each operation" do
    be = Tina4::CacheBackends::RedisBackend.new(url: "redis://127.0.0.1:#{CacheSwallowContract.closed_port}")

    out = CacheSwallowContract.capture { CacheSwallowContract.run_every_op(be) }

    expect_one_line_per_op(out)
  end

  it "the warning is throttled per operation" do
    be = Tina4::CacheBackends::RedisBackend.new(url: "redis://127.0.0.1:#{CacheSwallowContract.closed_port}")

    out = CacheSwallowContract.capture do
      5.times { be.get("outage") }
      be.set("outage", 1, 60)
    end
    expect(CacheSwallowContract.lines(out, "get").size).to eq(1), "five failed gets inside the window log once: #{out}"
    expect(CacheSwallowContract.lines(out, "set").size).to eq(1), "the window is per operation: #{out}"
    expect(out).not_to include("not logged")

    # A garbage collection must not reset the window or lose the count: the
    # throttle state lived in an ObjectSpace::WeakMap, whose VALUES are weak
    # too, so a GC between two failures dropped it (CI, tina4-ruby#260).
    GC.start(full_mark: true, immediate_sweep: true)

    # The window is 60 seconds; shorten it on this instance and wait it out.
    be.warn_interval = 0.2
    sleep 0.3
    out = CacheSwallowContract.capture { be.get("outage") }
    held = CacheSwallowContract.lines(out, "get")
    expect(held.size).to eq(1), "the window reopens with one line: #{out}"
    expect(held.first).to include("4 more not logged since the last warning")

    # A new window starts at that line, and the count starts again from zero.
    be.warn_interval = 60.0
    out = CacheSwallowContract.capture { 2.times { be.get("outage") } }
    expect(CacheSwallowContract.lines(out, "get")).to be_empty, "a new window holds the next failures back: #{out}"
  end

  it "a rejected select falls back to file" do
    uri = URI.parse(CacheSwallowContract.redis_url)
    uri.path = "/99999"
    resolved = nil

    out = CacheSwallowContract.capture do
      Dir.mktmpdir("tina4-swallow") do |dir|
        resolved = Tina4::CacheBackends.create_backend(backend: "redis", url: uri.to_s, cache_dir: dir)
      end
    end

    expect(resolved.name).to eq("file"), "a rejected SELECT must not leave the cache on database 0"
    expect(out).not_to include("fail-open")
  end
end
