# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "spec_helper"
require "socket"
require "stringio"

# CACHE CONTRACT - a swallowed backend error is logged, not silent (idea 07).
#
# cache_contract.json invariant `a-swallowed-backend-error-is-logged`:
#
#   A Redis/Valkey cache operation that swallows a LIVE backend error to stay
#   fail-open (get -> miss, set -> no-op, delete -> false, clear -> partial)
#   FIRST logs a warning naming the operation, so a silently-degrading cache is
#   visible in the logs. Fail-open itself is UNCHANGED (the op never raises), and
#   a genuine miss (no error) logs nothing.
#
#   Owner-approved (idea 07): fail-open is already the behaviour; what was added
#   is a warning for each swallowed error, so a silently-degrading cache no
#   longer passes without a word.
#
# REAL BACKEND, REAL ERROR. No mocks. A raw RESP write plants a LIST at the
# cache's own (prefixed) key; the cache's string GET then draws a genuine
# WRONGTYPE reply from the live server - a real backend error the cache swallows
# to a miss. Redis itself raises it; nothing stands in for Redis. (A WRONGTYPE,
# unlike a dropped connection, is deterministic and immediate.)
RSpec.describe "cache swallowed backend error warning" do
  PREFIX = "tina4:cache:"

  def redis_url
    ENV["TINA4_TEST_REDIS_URL"] || "redis://127.0.0.1:6379"
  end

  def host_port
    uri = URI.parse(redis_url)
    [uri.host || "127.0.0.1", uri.port || 6379]
  rescue URI::InvalidURIError
    ["127.0.0.1", 6379]
  end

  def require_redis
    host, port = host_port
    TCPSocket.new(host, port).close
  rescue StandardError
    skip "[needs:redis] redis not reachable at #{host_port.join(':')}"
  end

  # Run one raw RESP command against the live server, only to PLANT test state
  # (a list) and clean it up. Nothing stands in for Redis - this IS a second
  # real client on the wire.
  def raw_command(*args)
    host, port = host_port
    sock = TCPSocket.new(host, port)
    wire = +"*#{args.size}\r\n"
    args.each { |a| wire << "$#{a.bytesize}\r\n#{a}\r\n" }
    sock.write(wire)
    sock.gets("\r\n")
    sock.close
  rescue StandardError
    nil
  end

  def plant_list(full_key)
    raw_command("DEL", full_key)
    raw_command("RPUSH", full_key, "a", "b")
  end

  # Capture what Tina4::Log actually writes. Log emits through $stdout.puts, and
  # spec_helper pins the suite to TINA4_LOG_LEVEL=NONE, so raise the console
  # threshold locally (mirrors cache_provider_selection_spec) or the real
  # warning never reaches stdout and the capture is a false negative.
  def captured_warning
    original = $stdout
    buffer = StringIO.new
    $stdout = buffer
    Tina4::Log.configure(output: "stdout", level: "debug")
    yield
    buffer.string.downcase
  ensure
    $stdout = original
    Tina4::Log.reset
  end

  it "a swallowed backend error is logged" do
    require_redis
    key = "p07_err"
    full_key = PREFIX + key
    plant_list(full_key)

    backend = Tina4::CacheBackends::RedisBackend.new(url: redis_url)
    logged = captured_warning { expect(backend.get(key)).to be_nil }

    expect(logged).to include("cache"), "warning missing 'cache'; captured: #{logged.inspect}"
    expect(logged).to include("get"), "warning must name the op; captured: #{logged.inspect}"
    expect(logged).to include("fail-open"), "warning missing 'fail-open'; captured: #{logged.inspect}"

    raw_command("DEL", full_key)
  end

  it "a genuine miss logs nothing" do
    require_redis
    key = "p07_absent"
    raw_command("DEL", PREFIX + key)

    backend = Tina4::CacheBackends::RedisBackend.new(url: redis_url)
    logged = captured_warning { expect(backend.get(key)).to be_nil }

    expect(logged).not_to include("fail-open"),
                           "a clean cache miss must log nothing; captured: #{logged.inspect}"
  end

  it "a swallowed op never raises" do
    require_redis
    key = "p07_noraise"
    full_key = PREFIX + key
    plant_list(full_key)

    backend = Tina4::CacheBackends::RedisBackend.new(url: redis_url)
    # Must return the fail-open value, never raise, whatever the server said.
    expect { expect(backend.get(key)).to be_nil }.not_to raise_error

    raw_command("DEL", full_key)
  end
end
