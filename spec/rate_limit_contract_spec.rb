# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# ADR-0049 rate limiting, against spec/fixtures/rate_limit_contract.json.
#
# The fixture bytes are the same in tina4-python, tina4-php and tina4-nodejs.
# Its vectors replay through the REAL policy parser, client-address resolver
# (Tina4::Request#ip) and memory store; the bucket vectors hand the store their
# recorded clock readings as arguments (time is an input to the algorithm, not
# a stand-in for anything).
#
# Everything else is real: child servers booted with Tina4.run! over TCP, the
# lab's Redis and Valkey for the shared provider, a raw socket of this spec's
# own to witness what was stored, and a real TCP relay in front of Redis that
# the outage case closes and reopens. No doubles.
require "spec_helper"
require "json"
require "net/http"
require "open3"
require "rbconfig"
require "securerandom"
require "socket"
require "tmpdir"
require "fileutils"
require "uri"

RSpec.describe "Rate limit contract (ADR-0049)" do
  FIXTURE_49 = JSON.parse(File.read(File.join(__dir__, "fixtures", "rate_limit_contract.json")))
  VECTORS_49 = FIXTURE_49["vectors"]
  DENIED_49 = VECTORS_49["wire"]["denied"]
  SECRET_49 = "hunter2-rate-limit-secret"
  LIB_49 = File.expand_path("../lib", __dir__)

  ROUTES_49 = <<~RUBY
    Tina4::Router.get("/rl/page") { |_req, res| res.json({ ok: true }) }
    Tina4::Router.post("/rl/page") { |_req, res| res.json({ ok: true }) }.no_auth
    Tina4::Router.post("/rl/secured") { |_req, res| res.json({ ok: true }) }
    Tina4::Router.get("/rl/spoof") do |_req, res|
      res.header("X-RateLimit-Limit", "999")
      res.header("X-RateLimit-Remaining", "999")
      res.header("X-RateLimit-Reset", "1")
      res.json({ ok: true })
    end
    Tina4::Router.get("/rl/degraded") { |_req, res| res.json({ degraded: Tina4::RateLimiter.degraded? }) }
  RUBY

  RATE_ENV_NAMES_49 = %w[TINA4_RATE_LIMIT TINA4_RATE_WINDOW TINA4_RATE_LIMIT_URL TINA4_TRUSTED_PROXIES
                         TINA4_CORS_ORIGINS WEB_CONCURRENCY TINA4_HEALTH_PATH TINA4_READINESS_PATH].freeze

  # ── a real server in a child process ───────────────────────────────────────

  def free_port
    server = TCPServer.new("127.0.0.1", 0)
    server.addr[1]
  ensure
    server&.close
  end

  def child_env(port, extra)
    env = {
      "TINA4_DEBUG" => "false", "TINA4_NO_BROWSER" => "true", "TINA4_OVERRIDE_CLIENT" => "true",
      "TINA4_NO_AI_PORT" => "true", "TINA4_SUPPRESS" => "true", "TINA4_LOG_LEVEL" => "INFO",
      # Tina4's own server, as for an app that bundles no Puma: the same server
      # in CI and on a developer's machine.
      "TINA4_DEFAULT_WEBSERVER" => "true",
      "TINA4_AUTO_MIGRATE" => "false", "TINA4_SECRET" => "rate-limit-contract-secret-0123456789abcdef",
      "RL_PORT" => port.to_s
    }
    RATE_ENV_NAMES_49.each { |name| env[name] = nil }
    env.merge(extra.transform_values(&:to_s))
  end

  def project_dir
    dir = Dir.mktmpdir("tina4-rl49")
    FileUtils.mkdir_p(File.join(dir, "src", "routes"))
    File.write(File.join(dir, "src", "routes", "rl.rb"), ROUTES_49)
    @dirs << dir
    dir
  end

  def boot_script(dir, port)
    "$stdout.sync = true; require 'tina4'; " \
      "Tina4.run!(#{dir.inspect}, port: #{port}, host: '127.0.0.1', no_browser: true)"
  end

  # A server for one example, reaped in after(:each) by its own PID.
  def start(extra = {})
    dir = project_dir
    port = free_port
    log = File.join(dir, "server-output.log")
    pid = Process.spawn(child_env(port, extra), RbConfig.ruby, "-I", LIB_49, "-e", boot_script(dir, port),
                        chdir: dir, out: log, err: %i[child out])
    @pids << pid
    deadline = Time.now + 60
    loop do
      TCPSocket.new("127.0.0.1", port).close
      return { port: port, log: log }
    rescue SystemCallError
      if Time.now > deadline || Process.wait(pid, Process::WNOHANG)
        raise "the server never served on #{port}:\n#{File.read(log)}"
      end

      sleep 0.1
    end
  end

  # Start a real server that must exit before it ever accepts a connection.
  # Watched for 60 s: a server that accepts, or is still running, fails.
  def boot_fails(extra)
    dir = project_dir
    port = free_port
    log = File.join(dir, "boot-output.log")
    pid = Process.spawn(child_env(port, extra), RbConfig.ruby, "-I", LIB_49, "-e", boot_script(dir, port),
                        chdir: dir, out: log, err: %i[child out])
    @pids << pid
    accepted = false
    status = nil
    deadline = Time.now + 60
    while Time.now < deadline
      _, status = Process.wait2(pid, Process::WNOHANG)
      break if status

      begin
        TCPSocket.new("127.0.0.1", port).close
        accepted = true
        break
      rescue SystemCallError
        sleep 0.1
      end
    end
    output = File.read(log)
    expect(accepted).to be(false), "the server accepted a connection with #{extra}:\n#{output}"
    expect(status).not_to be_nil, "the server was still running 60 s after start with #{extra}:\n#{output}"
    @pids.delete(pid)
    expect(status.success?).to be(false), "the server exited 0 with #{extra}:\n#{output}"
    expect { TCPSocket.new("127.0.0.1", port).close }.to raise_error(SystemCallError)
    output
  end

  def http(server, method, path, headers = {})
    klass = { "GET" => Net::HTTP::Get, "HEAD" => Net::HTTP::Head, "POST" => Net::HTTP::Post,
              "OPTIONS" => Net::HTTP::Options }.fetch(method)
    request = klass.new(path)
    request["Accept-Encoding"] = "identity"
    headers.each { |name, value| request[name] = value }
    request.body = "{}" if method == "POST"
    reply = Net::HTTP.start("127.0.0.1", server[:port], open_timeout: 10, read_timeout: 30) do |conn|
      conn.request(request)
    end
    found = {}
    reply.each_header { |name, value| found[name.downcase] = value }
    [reply.code.to_i, found, reply.body.to_s]
  end

  # HEAD over a raw socket, reading to EOF: Net::HTTP never reads a HEAD body,
  # so it could not see one that was sent.
  def raw_head(server, path)
    sock = TCPSocket.new("127.0.0.1", server[:port])
    sock.write("HEAD #{path} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
    raw = sock.read
    head, _, body = raw.partition("\r\n\r\n")
    lines = head.split("\r\n")
    headers = lines.drop(1).to_h { |line| name, value = line.split(":", 2); [name.downcase, value.to_s.strip] }
    [lines.first.split(" ")[1].to_i, headers, body]
  ensure
    sock&.close
  end

  def rate_headers(headers)
    headers.select { |name, _| name.start_with?("x-ratelimit-") }
  end

  def ip(n)
    "198.51.100.#{n}"
  end

  # ── the lab ─────────────────────────────────────────────────────────────────

  def lab(name)
    value = ENV[name].to_s
    raise "#{name} is not set: point it at the lab (tina4-documentation lab/lab-env.sh ruby)" if value.empty?

    value
  end

  def url_for(lab_url, scheme: "redis", prefix: nil)
    url = scheme + lab_url[lab_url.index("://")..]
    prefix ? "#{url}?prefix=#{prefix}" : url
  end

  def lab_parts(lab_url)
    uri = URI.parse(lab_url)
    db = uri.path.to_s.delete("/")
    [uri.host, uri.port || 6379, db.empty? ? 0 : db.to_i, uri.password && URI.decode_www_form_component(uri.password)]
  end

  # An out-of-band client on the same server, for looking at what was stored:
  # this spec's own socket, never the store's code path.
  def witness(lab_url, *command)
    host, port, db, password = lab_parts(lab_url)
    sock = TCPSocket.new(host, port)
    send_command = lambda do |*args|
      sock.write("*#{args.size}\r\n" + args.map { |a| "$#{a.to_s.bytesize}\r\n#{a}\r\n" }.join)
      read_reply(sock)
    end
    send_command.call("AUTH", password) if password
    send_command.call("SELECT", db)
    send_command.call(*command)
  ensure
    sock&.close
  end

  def read_reply(sock)
    line = sock.gets("\r\n").to_s.chomp("\r\n")
    case line[0]
    when ":" then line[1..].to_i
    when "+" then line[1..]
    when "-" then raise line
    when "$"
      size = line[1..].to_i
      size.negative? ? nil : sock.read(size + 2)[0, size]
    when "*" then Array.new(line[1..].to_i) { read_reply(sock) }
    end
  end

  def delete_prefix(lab_url, prefix)
    cursor = "0"
    loop do
      cursor, keys = witness(lab_url, "SCAN", cursor, "MATCH", "#{prefix}:*", "COUNT", "1000")
      keys.each { |key| witness(lab_url, "DEL", key) }
      break if cursor == "0"
    end
  end

  def policy(url, limit, window = 60)
    Tina4::RateLimitPolicy::Policy.new(enabled: true, off: false, limit: limit, window: window, url: url,
                                       probe_paths: [].freeze)
  end

  before(:each) do
    @pids = []
    @dirs = []
    @saved_env = ENV.to_h.slice(*RATE_ENV_NAMES_49)
    RATE_ENV_NAMES_49.each { |name| ENV.delete(name) }
    Tina4::RateLimitPolicy.reset! if Tina4::RateLimitPolicy.respond_to?(:reset!)
  end

  after(:each) do
    @pids.each do |pid|
      Process.kill("KILL", pid) # our own child, by its PID
      Process.wait(pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end
    @dirs.each { |dir| FileUtils.rm_rf(dir) }
    RATE_ENV_NAMES_49.each { |name| ENV.delete(name) }
    ENV.update(@saved_env)
    Tina4::RateLimitPolicy.reset! if Tina4::RateLimitPolicy.respond_to?(:reset!)
  end

  # ── off-by-default ───────────────────────────────────────────────────────────

  it "the limiter is off by default" do
    server = start
    30.times do
      status, headers, = http(server, "GET", "/rl/page")
      expect(status).to eq(200)
      expect(rate_headers(headers)).to eq({}), headers.inspect
    end
  end

  it "an off value keeps the limiter off" do
    server = start("TINA4_RATE_LIMIT" => "off", "TINA4_RATE_WINDOW" => "1")
    10.times do
      status, headers, = http(server, "GET", "/rl/page")
      expect([status, rate_headers(headers)]).to eq([200, {}])
    end
  end

  # ── policy-vectors ───────────────────────────────────────────────────────────

  it "config vectors resolve" do
    VECTORS_49["config"].each do |vector|
      if vector.key?("error_names")
        expect { Tina4::RateLimitPolicy.parse(vector["env"]) }
          .to raise_error(Tina4::RateLimitConfigError, /#{vector["error_names"]}/), vector.inspect
        next
      end
      policy = Tina4::RateLimitPolicy.parse(vector["env"])
      got = { "enabled" => policy.enabled, "limit" => policy.limit, "window" => policy.window, "url" => policy.url }
      expect(got).to eq(vector["expect"]), vector.inspect
      expect(policy.limit).to be_a(Integer)
    end
  end

  it "true turns the limiter on at 240 per 60 seconds" do
    server = start("TINA4_RATE_LIMIT" => "true")
    status, headers, = http(server, "GET", "/rl/page")
    expect(status).to eq(200)
    expect(headers["x-ratelimit-limit"]).to eq("240")
    expect(headers["x-ratelimit-remaining"]).to eq("239")
    expect(headers["x-ratelimit-reset"].to_i - Time.now.to_i).to be_between(0, 2)
  end

  # ── invalid-config-fails-startup ─────────────────────────────────────────────

  it "a real server refuses to boot on an invalid limit" do
    expect(boot_fails("TINA4_RATE_LIMIT" => "banana")).to include("TINA4_RATE_LIMIT")
    expect(boot_fails("TINA4_RATE_WINDOW" => "oops")).to include("TINA4_RATE_WINDOW")
    expect(boot_fails("TINA4_RATE_LIMIT_URL" => "memcached://127.0.0.1:11211")).to include("TINA4_RATE_LIMIT_URL")
  end

  it "a malformed trusted proxy entry stops the server" do
    expect(boot_fails("TINA4_TRUSTED_PROXIES" => "10.0.0.1,,10.0.0.2")).to include("TINA4_TRUSTED_PROXIES")
  end

  # ── trusted-proxy-vectors ────────────────────────────────────────────────────

  it "trusted proxy vectors resolve" do
    VECTORS_49["trusted_proxies"].each do |vector|
      if vector.key?("error_names")
        expect { Tina4.parse_trusted_proxies(vector["raw"]) }
          .to raise_error(Tina4::TrustedProxyConfigError, /#{vector["error_names"]}/), vector.inspect
        expect { Tina4::RateLimitPolicy.parse({ "TINA4_TRUSTED_PROXIES" => vector["raw"] }) }
          .to raise_error(Tina4::RateLimitConfigError, /TINA4_TRUSTED_PROXIES/), vector.inspect
        next
      end
      networks = Tina4.parse_trusted_proxies(vector["raw"]).map { |net| "#{net}/#{net.prefix}" }
      expect(networks).to eq(vector["expect"]), vector.inspect
    end
  end

  # ── client-identity-vectors ──────────────────────────────────────────────────

  it "client identity vectors resolve" do
    VECTORS_49["identity"].each do |vector|
      ENV["TINA4_TRUSTED_PROXIES"] = vector["trusted"]
      env = { "REQUEST_METHOD" => "GET", "PATH_INFO" => "/", "QUERY_STRING" => "",
              "REMOTE_ADDR" => vector["peer"], "rack.input" => StringIO.new("") }
      vector["headers"].each { |name, value| env["HTTP_#{name.upcase.tr('-', '_')}"] = value }
      address = Tina4::Request.new(env).ip
      key = address.empty? ? FIXTURE_49["constants"]["unknown_peer_key"] : "ip:#{address}"
      expect(key).to eq(vector["key"]), vector.inspect
    end
  end

  it "a malformed forwarded chain cannot choose a bucket" do
    server = start("TINA4_RATE_LIMIT" => "2", "TINA4_TRUSTED_PROXIES" => "127.0.0.1")
    chains = ["198.51.100.2,not-an-ip", "198.51.100.3:443", "[2001:db8::9]"]
    statuses = chains.map { |chain| http(server, "GET", "/rl/page", "X-Forwarded-For" => chain)[0] }
    # Three different malformed chains, one bucket: the socket peer's.
    expect(statuses).to eq([200, 200, 429])
    # A valid chain from the same proxy is a different client with its own bucket.
    expect(http(server, "GET", "/rl/page", "X-Forwarded-For" => "198.51.100.2")[0]).to eq(200)
  end

  # ── token-bucket-vectors ─────────────────────────────────────────────────────

  it "token bucket vectors replay" do
    VECTORS_49["bucket"].each do |sequence|
      store = Tina4::RateLimiter::MemoryStore.new
      sequence["events"].each do |event|
        decision = store.consume(event["key"], sequence["limit"], sequence["window"], event["mono"], event["epoch"])
        got = { "allowed" => decision.allowed, "remaining" => decision.remaining,
                "reset" => decision.reset, "retry_after" => decision.retry_after }
        expect(got).to eq(event["expect"]), "#{sequence['name']}: #{event.inspect}"
        expect(decision.limit).to eq(sequence["limit"])
      end
    end
  end

  it "a rejected attempt consumes no token" do
    server = start("TINA4_RATE_LIMIT" => "1", "TINA4_RATE_WINDOW" => "1")
    expect(http(server, "GET", "/rl/page")[0]).to eq(200)
    # Timed from the answer, not the send: the token was taken before it, so a
    # slow (loaded) server cannot make the wait look too short.
    first = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    refused = 0
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) - first < 0.6
      expect(http(server, "GET", "/rl/page")[0]).to eq(429)
      refused += 1
    end
    expect(refused).to be >= 3
    sleep [0.0, first + 1.15 - Process.clock_gettime(Process::CLOCK_MONOTONIC)].max
    # One token a second: the refusals took nothing, so the next one is here.
    expect(http(server, "GET", "/rl/page")[0]).to eq(200)
  end

  # ── probes-and-preflight-bypass ──────────────────────────────────────────────

  it "classification vectors over a real server" do
    server = start("TINA4_RATE_LIMIT" => "50", "TINA4_TRUSTED_PROXIES" => "127.0.0.1",
                   "TINA4_CORS_ORIGINS" => "https://app.example")
    VECTORS_49["classification"].each_with_index do |vector, n|
      client = { "X-Forwarded-For" => ip(10 + n) }
      status, headers, = http(server, vector["method"], vector["path"], vector["headers"].merge(client))
      expect(status).not_to eq(429), vector.inspect
      expect(rate_headers(headers)).to eq({}), vector.inspect unless vector["counts"]
      _, after, = http(server, "GET", "/rl/page", client)
      expected = 50 - (vector["counts"] ? 2 : 1)
      expect(after["x-ratelimit-remaining"]).to eq(expected.to_s), "#{vector.inspect} #{after.inspect}"
    end
  end

  it "health and readiness never count" do
    server = start("TINA4_RATE_LIMIT" => "2")
    expect(Array.new(3) { http(server, "GET", "/rl/page")[0] }).to eq([200, 200, 429])
    %w[/__health /health /__ready /ready].each do |path|
      3.times do
        status, headers, = http(server, "GET", path)
        expect(status).not_to eq(429), path
        expect(rate_headers(headers)).to eq({}), path
      end
    end
    expect(http(server, "GET", "/__health")[0]).to eq(200)
  end

  # ── wire-429 ─────────────────────────────────────────────────────────────────

  it "the 429 has exact bytes and headers" do
    server = start("TINA4_RATE_LIMIT" => "3")
    3.times { expect(http(server, "GET", "/rl/page")[0]).to eq(200) }
    before = Time.now.to_f
    status, headers, body = http(server, "GET", "/rl/page")
    expect(status).to eq(DENIED_49["status"])
    expect(headers["content-type"].split(";").first.strip).to eq(DENIED_49["content_type_media"])
    expect(headers["cache-control"]).to eq("no-store")
    retry_after = headers["retry-after"]
    expect(retry_after).to match(/\A\d+\z/)
    expect(retry_after.to_i).to be_between(1, 20)
    expect(body).to eq(DENIED_49["body_template"].sub("<retry_after>", retry_after))
    expect(headers["x-ratelimit-limit"]).to eq("3")
    expect(headers["x-ratelimit-remaining"]).to eq("0")
    reset = headers["x-ratelimit-reset"].to_i
    expect(reset).to be_between(before + 55, before + 62), "X-RateLimit-Reset is the absolute epoch the bucket is full"
    example = DENIED_49["example"]
    decision = Tina4::RateLimiter::Decision.new(false, example["limit"], 0, example["reset"], example["retry_after"])
    expect(Tina4::RateLimiter.denied_body(decision)).to eq(example["body"])
  end

  it "a head 429 has no body" do
    server = start("TINA4_RATE_LIMIT" => "1")
    expect(raw_head(server, "/rl/page")[0]).to eq(200)
    status, headers, body = raw_head(server, "/rl/page")
    expect([status, body]).to eq([429, ""])
    expect(headers["retry-after"]).to match(/\A\d+\z/)
    expect(headers["cache-control"]).to eq("no-store")
    expect(headers["x-ratelimit-remaining"]).to eq("0")
  end

  it "the 429 carries cors for an allowed origin" do
    server = start("TINA4_RATE_LIMIT" => "1", "TINA4_CORS_ORIGINS" => "https://app.example")
    origin = { "Origin" => "https://app.example" }
    expect(http(server, "GET", "/rl/page", origin)[0]).to eq(200)
    status, headers, = http(server, "GET", "/rl/page", origin)
    expect(status).to eq(429)
    expect(headers["access-control-allow-origin"]).to eq("https://app.example")
  end

  # ── allowed-headers-framework-owned ──────────────────────────────────────────

  it "allowed responses carry an absolute reset" do
    server = start("TINA4_RATE_LIMIT" => "4", "TINA4_RATE_WINDOW" => "60")
    before = Time.now.to_f
    _, headers, = http(server, "GET", "/rl/page")
    expect(headers["x-ratelimit-limit"]).to eq("4")
    expect(headers["x-ratelimit-remaining"]).to eq("3")
    # one token spent at 4 per 60s: full again 15 seconds from now, as an epoch
    expect(headers["x-ratelimit-reset"].to_i).to be_between(before + 14, before + 17)
  end

  it "a route cannot overwrite the rate headers" do
    server = start("TINA4_RATE_LIMIT" => "5")
    _, headers, = http(server, "GET", "/rl/spoof")
    expect(headers["x-ratelimit-limit"]).to eq("5")
    expect(headers["x-ratelimit-remaining"]).to eq("4")
    expect(headers["x-ratelimit-reset"].to_i).to be > Time.now.to_i
  end

  # ── memory-multi-worker-fails ────────────────────────────────────────────────

  it "topology vectors resolve" do
    VECTORS_49["topology"].each do |vector|
      check = -> { Tina4::RateLimitPolicy.validate_topology!(vector["enabled"], vector["url"], vector["workers"]) }
      if vector.key?("error_names")
        expect(&check).to raise_error(Tina4::RateLimitConfigError, /#{vector["error_names"]}/), vector.inspect
      else
        expect(&check).not_to raise_error
      end
    end
    expect(boot_fails("TINA4_RATE_LIMIT" => "10", "WEB_CONCURRENCY" => "4")).to include("TINA4_RATE_LIMIT_URL")
  end

  # ── shared-provider-redis ────────────────────────────────────────────────────

  it "two coordinators share one redis quota" do
    lab_url = lab("TINA4_TEST_REDIS_URL")
    prefix = "t49-#{SecureRandom.hex(4)}"
    url = url_for(lab_url, prefix: prefix)
    first = Tina4::RateLimiter::Coordinator.new(policy(url, 5))
    second = Tina4::RateLimiter::Coordinator.new(policy(url, 5))
    allowed = Array.new(8) { |n| (n.odd? ? first : second).consume("ip:203.0.113.9").allowed }
    expect(allowed).to eq([true] * 5 + [false] * 3)
    key = "#{prefix}:ip:203.0.113.9"
    expect(witness(lab_url, "EXISTS", key)).to eq(1)
    expect(witness(lab_url, "PTTL", key)).to be_between(1, 60_000)
  ensure
    first&.close
    second&.close
    delete_prefix(lab_url, prefix) if prefix
  end

  def contend(lab_url, url, limit, workers)
    allowed = Queue.new
    ready = Queue.new
    go = Queue.new
    threads = Array.new(workers) do
      Thread.new do
        coordinator = Tina4::RateLimiter::Coordinator.new(policy(url, limit))
        begin
          coordinator.store.ping
          ready << true
          go.pop
          allowed << coordinator.consume("ip:198.51.100.200").allowed
        ensure
          coordinator.close
        end
      end
    end
    workers.times do
      next if ready.pop(timeout: 30)

      threads.each { |thread| thread.join(0) } # surfaces a worker's own error
      raise "a worker never became ready"
    end
    workers.times { go << true }
    threads.each { |thread| thread.join(30) }
    results = Array.new(allowed.size) { allowed.pop }
    expect(results.size).to eq(workers)
    results.count(true)
  end

  it "concurrent consumes never exceed the limit" do
    lab_url = lab("TINA4_TEST_REDIS_URL")
    prefix = "t49-#{SecureRandom.hex(4)}"
    expect(contend(lab_url, url_for(lab_url, prefix: prefix), 20, 60)).to eq(20)
  ensure
    delete_prefix(lab_url, prefix) if prefix
  end

  it "valkey shares a quota too" do
    lab_url = lab("TINA4_TEST_VALKEY_URL")
    prefix = "t49-#{SecureRandom.hex(4)}"
    url = url_for(lab_url, scheme: "valkey", prefix: prefix)
    expect(Tina4::RateLimitPolicy.parse({ "TINA4_RATE_LIMIT_URL" => url }).url).to eq(url)
    expect(contend(lab_url, url, 7, 25)).to eq(7)
  ensure
    delete_prefix(lab_url, prefix) if prefix
  end

  # ── provider-startup-validation ──────────────────────────────────────────────

  it "an unreachable provider stops startup" do
    dead = free_port
    output = boot_fails("TINA4_RATE_LIMIT" => "5", "TINA4_RATE_LIMIT_URL" => "redis://:#{SECRET_49}@127.0.0.1:#{dead}/0")
    expect(output).to include("TINA4_RATE_LIMIT_URL")
    expect(output).to include("unreachable")
    expect(output).not_to include(SECRET_49)
  end

  it "the provider password never appears in errors" do
    dead = free_port
    env = { "TINA4_RATE_LIMIT" => "5", "TINA4_RATE_LIMIT_URL" => "redis://:#{SECRET_49}@127.0.0.1:#{dead}/0" }
    expect { Tina4::RateLimitPolicy.load!(env) }.to raise_error(Tina4::RateLimitConfigError) { |error|
      expect(error.message).to include("TINA4_RATE_LIMIT_URL")
      expect(error.message).not_to include(SECRET_49)
    }
    [":#{SECRET_49}@cache:notaport/0", "#{SECRET_49}@cache:notaport/0", "user:#{SECRET_49}@cache:6379/x"].each do |rest|
      expect { Tina4::RateLimitPolicy.parse({ "TINA4_RATE_LIMIT_URL" => "redis://#{rest}" }) }
        .to raise_error(Tina4::RateLimitConfigError) { |error| expect(error.message).not_to include(SECRET_49) }
    end
  end

  it "a password protected redis is used with the url credentials" do
    lab_url = lab("TINA4_TEST_REDIS_AUTH_URL")
    prefix = "t49-#{SecureRandom.hex(4)}"
    Tina4::RateLimitPolicy.load!({ "TINA4_RATE_LIMIT" => "2", "TINA4_RATE_LIMIT_URL" => url_for(lab_url, prefix: prefix) })
    expect(Array.new(3) { Tina4::RateLimiter.coordinator.consume("ip:203.0.113.1").allowed }).to eq([true, true, false])
    expect(witness(lab_url, "DEL", "#{prefix}:ip:203.0.113.1")).to eq(1)
    wrong = lab_url.sub(%r{://[^@]*@}, "://:wrong-password@")
    expect { Tina4::RateLimitPolicy.load!({ "TINA4_RATE_LIMIT" => "2", "TINA4_RATE_LIMIT_URL" => url_for(wrong, prefix: prefix) }) }
      .to raise_error(Tina4::RateLimitConfigError, /TINA4_RATE_LIMIT_URL/)
  ensure
    delete_prefix(lab_url, prefix) if prefix
  end

  # ── provider-outage-fails-open ───────────────────────────────────────────────

  # A real TCP relay in front of the lab Redis that can be cut and restored.
  class Relay49
    attr_reader :port

    def initialize(target_host, target_port, port = nil)
      @target = [target_host, target_port]
      @sockets = []
      @lock = Mutex.new
      @listener = TCPServer.new("127.0.0.1", port || 0)
      @port = @listener.addr[1]
      @thread = Thread.new { accept_loop }
    end

    def close
      @listener.close unless @listener.closed?
      @thread.join(5)
      @lock.synchronize do
        @sockets.each do |sock|
          sock.close unless sock.closed?
        rescue IOError, SystemCallError
          nil
        end
        @sockets.clear
      end
    end

    private

    def accept_loop
      loop do
        client = @listener.accept
        upstream = TCPSocket.new(*@target)
        @lock.synchronize { @sockets.push(client, upstream) }
        [[client, upstream], [upstream, client]].each { |src, dst| Thread.new { pipe(src, dst) } }
      end
    rescue IOError, SystemCallError
      nil
    end

    def pipe(src, dst)
      loop { dst.write(src.readpartial(65_536)) }
    rescue IOError, SystemCallError
      [src, dst].each { |sock| sock.close unless sock.closed? rescue nil } # rubocop:disable Style/RescueModifier
    end
  end

  it "a provider outage fails open and reports degraded" do
    lab_url = lab("TINA4_TEST_REDIS_URL")
    host, port, db, = lab_parts(lab_url)
    relay = Relay49.new(host, port)
    prefix = "t49-#{SecureRandom.hex(4)}"
    client = { "X-Forwarded-For" => "198.51.100.50" }
    server = start("TINA4_RATE_LIMIT" => "1", "TINA4_RATE_WINDOW" => "60", "TINA4_TRUSTED_PROXIES" => "127.0.0.1",
                   "TINA4_RATE_LIMIT_URL" => "redis://127.0.0.1:#{relay.port}/#{db}?prefix=#{prefix}")
    degraded = lambda do |n|
      status, _, body = http(server, "GET", "/rl/degraded", "X-Forwarded-For" => ip(150 + n))
      expect(status).to eq(200)
      JSON.parse(body)["degraded"]
    end

    status, headers, = http(server, "GET", "/rl/page", client)
    expect([status, headers["x-ratelimit-remaining"]]).to eq([200, "0"])
    expect(http(server, "GET", "/rl/page", client)[0]).to eq(429)
    expect(degraded.call(0)).to be(false)
    relay.close
    sleep 0.2
    3.times do
      status, headers, = http(server, "GET", "/rl/page", client)
      expect(status).to eq(200), "an outage must let the request through"
      expect(rate_headers(headers)).to eq({})
    end
    expect(degraded.call(1)).to be(true)
    expect(File.read(server[:log]).scan("Rate-limit provider").size).to eq(1), "the outage diagnostic is bounded"
    relay = Relay49.new(host, port, relay.port)
    # Back on the same quota in Redis: the bucket is still empty, never a fresh memory one.
    expect(http(server, "GET", "/rl/page", client)[0]).to eq(429)
    expect(degraded.call(2)).to be(false)
  ensure
    relay&.close
    delete_prefix(lab_url, prefix) if prefix
  end
end
