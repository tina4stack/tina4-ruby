# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# Health and readiness (ADR-0046) - the Ruby runner for health_contract.json v3.
#
# spec/fixtures/health_contract.json is a byte-identical copy of
# tina4-documentation/plan/v3/fixtures/health_contract.json. Its data sections
# (paths, path_validation, transport, readiness) drive the cases below; the case
# names are the fixture's, so scripts/audit-contract-fixtures.py can find them.
#
# No doubles. Every behavioural case boots a REAL `ruby app.rb` (Tina4.run! on
# the built-in server) and talks to it over a REAL loopback socket. Readiness
# checks hit the REAL lab PostgreSQL (TINA4_TEST_PG_URL): a slow check is a real
# pg_sleep, an unreachable database is a real closed port, and a hung one is a
# real TCP listener that accepts and never answers - a blackholed database.
#
# NOTE ON CONSTANTS: none at describe level (they land on Object and leak into
# other spec files). Everything is a method.

require "spec_helper"
require "json"
require "net/http"
require "open3"
require "securerandom"
require "socket"
require "tmpdir"
require "uri"
require_relative "support/shutdown_probe"
require "tina4/cli"

# A switchable TCP proxy in front of the real PostgreSQL. Forwarding, it is a
# plain relay; blackholed, it is a listener that accepts and never answers -
# every byte in either direction is read and dropped, and a new connection is
# held without ever being forwarded. That is exactly what a database behind a
# dead network path looks like from the application.
class HealthContractBlackholeProxy
  attr_reader :port

  def initialize(host, port)
    @target = [host, port]
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.addr[1]
    @blackhole = false
    @sockets = []
    @lock = Mutex.new
    @acceptor = Thread.new { accept_loop }
  end

  def blackhole! = @blackhole = true
  def restore! = @blackhole = false

  def close
    @acceptor.kill
    @server.close
    @lock.synchronize { @sockets.each { |s| s.close rescue nil } } # rubocop:disable Style/RescueModifier
  end

  private

  def accept_loop
    loop do
      client = @server.accept
      @lock.synchronize { @sockets << client }
      next if @blackhole # held, never forwarded, never answered

      upstream = TCPSocket.new(*@target)
      @lock.synchronize { @sockets << upstream }
      Thread.new { pump(client, upstream) }
      Thread.new { pump(upstream, client) }
    end
  rescue IOError, SystemCallError
    nil
  end

  def pump(from, to)
    loop do
      data = from.readpartial(16_384)
      to.write(data) unless @blackhole
    end
  rescue IOError, SystemCallError
    nil
  end
end

RSpec.describe "Health and readiness contract (ADR-0046)" do
  def fixture
    @fixture ||= JSON.parse(File.read(File.join(__dir__, "fixtures", "health_contract.json"), encoding: "UTF-8"))
  end

  def pg_url = ENV.fetch("TINA4_TEST_PG_URL", "")

  def needs_pg!
    skip("[needs:postgres] TINA4_TEST_PG_URL is not set") if pg_url.empty?
  end

  def system_paths = %w[/health /__health /ready /__ready]

  # The application every case boots. What it registers is chosen by TEST_*
  # environment variables, so one source serves every case.
  def app_source
    "#{ShutdownProbe.load_guard}\n" + <<~'RUBY'
      HITS = ENV["TEST_HITS_FILE"]

      def record_hit(tag, request)
        File.open(HITS, "a") { |sink| sink.puts("#{tag} #{request.path}") } if HITS
      end

      # A dependency-style global middleware that runs before route matching:
      # every request it sees is a 503, except /through.
      class HealthContractBlocker
        def self.pre_match? = true

        def self.before_block(request, response)
          record_hit("pre", request)
          return [request, response] if request.path == "/through"

          response.call("blocked by middleware", 503)
        end
      end

      # Post-match global middleware (before and after) and a route's own.
      class HealthContractRecorder
        def self.before_record(request, response)
          record_hit("post", request)
          [request, response]
        end

        # ADR-0045: an after hook returns nil to keep the response (the
        # [request, response] pair there is a protocol error and a 500).
        def self.after_record(request, _response)
          record_hit("after", request)
          nil
        end
      end

      class HealthContractRouteRecorder
        def self.before_route_record(request, response)
          record_hit("route", request)
          [request, response]
        end
      end

      if ENV["TEST_BLOCKING_MW"] == "1"
        Tina4::Middleware.use(HealthContractBlocker)
        Tina4::Middleware.use(HealthContractRecorder)
      end

      # An in-flight request for the drain case. WALL-CLOCK bounded, not one
      # sleep: a signal can end a blocking sleep early and fake a drain.
      Tina4::Router.get("/slow") do |request, response|
        record_hit("slow", request)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + Float(ENV.fetch("TEST_SLOW_SECONDS", "4"))
        sleep(0.02) while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        response.call("drained")
      end

      Tina4::Router.get("/register-more") do |_request, response|
        5.times { |n| Tina4::Router.get("/late/#{n}") { |_q, r| r.call("late") } }
        response.call("registered")
      end

      conflict = ENV.fetch("TEST_CONFLICT", "")
      unless conflict.empty?
        method, path = conflict.split(":", 2)
        Tina4::Router.add(method, path, ->(_request, response) { response.call("app route") })
      end

      Tina4::Router.any("/{slug}", middleware: [HealthContractRouteRecorder]) do |request, response|
        response.call("cms page #{request.path.delete_prefix('/')}")
      end

      modes = ENV.fetch("TEST_READY_MODES", "").split(",")
      Tina4::Readiness.register("alpha") { true } if modes.include?("pass")
      Tina4::Readiness.register("epsilon", -> { true }) if modes.include?("lambda")
      Tina4::Readiness.register("beta") { false } if modes.include?("fail")
      if modes.include?("throw")
        Tina4::Readiness.register("gamma") { raise "db.internal.example:5432 password=hunter2" }
      end
      Tina4::Readiness.register("delta") { "yes" } if modes.include?("malformed")
      if modes.include?("hang")
        Tina4::Readiness.register("hang") do
          record_hit("hang", Struct.new(:path).new("started"))
          sleep 30
          true
        end
      end
      LIVE = Tina4::Database.new(ENV["TEST_PG_URL"]) if modes.include?("pg")
      MONGO = Tina4::Database.new(ENV["TEST_MONGO_URL"]) if modes.include?("mongo")
      DEAD = Tina4::Database.new(ENV["TEST_DEAD_URL"], pool: 1) if modes.include?("dead_db")
      DEAD.close if modes.include?("close_dead")
      if modes.include?("pg_sleep")
        SLEEPER = Tina4::Database.new(ENV["TEST_PG_URL"], pool: 3)
        Tina4::Readiness.register("slow") { !SLEEPER.fetch_one("SELECT pg_sleep(10) AS slept").nil? }
      end
      if modes.include?("two_slow")
        PAIR = Tina4::Database.new(ENV["TEST_PG_URL"], pool: 3)
        Tina4::Readiness.register("slow_a") { !PAIR.fetch_one("SELECT pg_sleep(1.5) AS slept").nil? }
        Tina4::Readiness.register("slow_b") { !PAIR.fetch_one("SELECT pg_sleep(1.5) AS slept").nil? }
      end
      Tina4::Readiness.unregister("database") if modes.include?("unregister_db")

      Tina4.run!(__dir__)
    RUBY
  end

  def unbundled(&block)
    defined?(Bundler) ? Bundler.with_unbundled_env(&block) : yield
  end

  # The child's environment: the probe settings come only from +env+ (or .env).
  def child_env(port, env)
    ShutdownProbe.base_env(
      "TINA4_OVERRIDE_CLIENT" => "true", "TINA4_DEFAULT_WEBSERVER" => "true",
      "TINA4_PORT" => port.to_s, "TINA4_HOST" => "127.0.0.1", "PORT" => nil, "HOST" => nil,
      "TINA4_HEALTH_PATH" => nil, "TINA4_READINESS_PATH" => nil, "TINA4_READINESS_TIMEOUT" => nil,
      "TINA4_RATE_LIMIT" => nil, "TINA4_CORS_ORIGINS" => nil, "TINA4_DATABASE_URL" => nil,
      "TINA4_DATABASE_CONNECT_TIMEOUT" => nil, "TINA4_ENV_FILE" => nil,
      # The child runs outside the suite's bundle; CI installs the database
      # drivers into the bundle path, so hand the child the same gem path.
      "GEM_PATH" => Gem.path.join(File::PATH_SEPARATOR)
    ).merge(env)
  end

  def write_project(dotenv: nil)
    dir = SpecTmpdir.create("tina4-health-contract")
    File.write(File.join(dir, "app.rb"), app_source)
    File.write(File.join(dir, ".env"), dotenv) if dotenv
    dir
  end

  # Boot a real server and wait until it serves /health; the caller destroys it.
  def serve(env = {})
    serve_project(write_project, env)
  end

  def serve_with_dotenv(dotenv, env = {})
    serve_project(write_project(dotenv: dotenv), env)
  end

  def serve_project(dir, env)
    port = ShutdownProbe.free_port
    log_path = File.join(dir, "server.log")
    pid = unbundled do
      spawn(child_env(port, env), RbConfig.ruby, "app.rb", chdir: dir, out: log_path, err: log_path,
                                                             **ProcessGroup.spawn_options)
    end
    server = ShutdownProbe::Server.new(pid, port, dir, log_path)
    @servers << server
    server.wait_until_serving!("/health", timeout: 60, require_log: %r{Server:\s+http://127\.0\.0\.1:#{port}\b})
  end

  # Run the app and require it to REFUSE to start; return what it printed.
  # A child that boots instead (the refusal is broken) is killed after
  # 60 seconds, so a regression fails this case rather than hanging it.
  def boot_must_fail(env)
    dir = write_project
    log_path = File.join(dir, "boot.log")
    pid = unbundled do
      spawn(child_env(ShutdownProbe.free_port, env), RbConfig.ruby, "app.rb",
            chdir: dir, out: log_path, err: log_path, **ProcessGroup.spawn_options)
    end
    deadline = monotonic + 60
    status = nil
    while status.nil? && monotonic < deadline
      _pid, status = Process.waitpid2(pid, Process::WNOHANG)
      sleep 0.1 if status.nil?
    end
    if status.nil?
      ProcessGroup.kill(pid)
      Process.wait(pid)
    end
    output = File.read(log_path, mode: "rb").force_encoding(Encoding::UTF_8).scrub
    expect(status).not_to be_nil, "the server started although it must refuse to:\n#{output}"
    expect(status.success?).to be(false), "the server exited 0 although it must refuse to start:\n#{output}"
    output
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  # [status, headers (lower-case names, first value), body]
  def exchange(port, method, path, headers = {}, timeout: 15)
    Net::HTTP.start("127.0.0.1", port, open_timeout: 5, read_timeout: timeout) do |http|
      response = http.send_request(method, path, nil, headers)
      [response.code.to_i, response.each_header.to_h, response.body.to_s]
    end
  end

  def ready(port, path = "/__ready")
    status, _headers, body = exchange(port, "GET", path)
    [status, JSON.parse(body), body]
  end

  def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def hits_file
    @hits_file ||= File.join(SpecTmpdir.create("tina4-health-hits"), "hits.txt").tap { |f| File.write(f, "") }
  end

  def hits = File.read(hits_file).split("\n")

  before { @servers = [] }
  after { @servers.each(&:destroy!) }

  it "the runner reads fixture version 3" do
    expect(fixture["version"]).to eq(3)
    expect(fixture["adr"]).to eq("ADR-0046")
  end

  # ── system-route-tier ───────────────────────────────────────────────────

  describe "system-route-tier" do
    it "a blocking global middleware does not run on health or ready" do
      server = serve("TEST_BLOCKING_MW" => "1", "TEST_HITS_FILE" => hits_file)
      File.write(hits_file, "") # the boot wait's own /health probes count nothing either
      # The middleware is live: an application path IS refused by it, and one
      # it lets through meets the post-match and the route middleware too.
      expect(exchange(server.port, "GET", "/some-page")[0]).to eq(503)
      expect(exchange(server.port, "GET", "/through")[0]).to eq(200)
      seen = hits
      expect(seen).to eq(["pre /some-page", "pre /through", "post /through", "route /through", "after /through"])

      system_paths.each do |path|
        status, _headers, body = exchange(server.port, "GET", path)
        expect(status).to eq(200), "#{path}: #{body}"
      end
      expect(hits).to eq(seen), "application middleware ran on a system route"
    end

    it "an exact application route on a reserved path fails startup" do
      %w[GET:/health POST:/__ready].each do |conflict|
        output = boot_must_fail("TEST_CONFLICT" => conflict)
        expect(output).to include(conflict.split(":", 2)[1])
        expect(output).to include("reserved")
      end
    end

    it "a parameterised catch-all does not shadow health" do
      server = serve
      expect(exchange(server.port, "GET", "/about")[2]).to eq("cms page about")
      %w[/health /__health /health/].each do |path|
        status, _headers, body = exchange(server.port, "GET", path)
        expect(status).to eq(200)
        expect(JSON.parse(body)["status"]).to eq("ok"), body
      end
      expect(ready(server.port, "/ready")[1]["checks"]).to eq({})
    end
  end

  # ── strict-path-validation ──────────────────────────────────────────────

  describe "strict-path-validation" do
    it "every invalid path in the fixture is refused" do
      %w[TINA4_HEALTH_PATH TINA4_READINESS_PATH].each do |variable|
        fixture["path_validation"]["invalid"].each do |value|
          expect { Tina4::Health.resolve_paths(variable => value) }
            .to raise_error(Tina4::SystemRouteError, /#{variable}/), "#{variable}=#{value.inspect} was accepted"
        end
      end
    end

    it "every valid path in the fixture is accepted" do
      fixture["path_validation"]["valid"].each do |value|
        expect(Tina4::Health.resolve_paths("TINA4_HEALTH_PATH" => value).health).to eq(value)
        next if value == "/__health"

        expect(Tina4::Health.resolve_paths("TINA4_READINESS_PATH" => value).ready).to eq(value)
      end
    end

    it "an unset or empty path selects the default" do
      [{}, { "TINA4_HEALTH_PATH" => "", "TINA4_READINESS_PATH" => "" }].each do |env|
        paths = Tina4::Health.resolve_paths(env)
        expect([paths.health, paths.ready]).to eq([fixture["paths"]["default"], fixture["paths"]["readiness_default"]])
      end
    end

    it "a colliding readiness path is refused" do
      fixture["path_validation"]["collisions"].each do |env|
        expect { Tina4::Health.resolve_paths(env) }.to raise_error(Tina4::SystemRouteError), env.inspect
      end
    end

    it "an alias named as its own primary is allowed" do
      fixture["path_validation"]["allowed_overlaps"].each do |env|
        expect { Tina4::Health.resolve_paths(env) }.not_to raise_error
      end
    end

    it "an invalid health path fails startup" do
      output = boot_must_fail("TINA4_HEALTH_PATH" => "/health/")
      expect(output).to include("TINA4_HEALTH_PATH")
    end

    it "a colliding readiness path fails startup" do
      output = boot_must_fail("TINA4_READINESS_PATH" => "/health")
      expect(output).to include("TINA4_READINESS_PATH")
    end

    it "a dotenv health path is honoured" do
      server = serve_with_dotenv("TINA4_HEALTH_PATH=/from-dotenv\n")
      status, _headers, body = exchange(server.port, "GET", "/from-dotenv")
      expect(status).to eq(200)
      expect(JSON.parse(body)["status"]).to eq("ok"), body
      # The default primary path is no longer a system path: the app's
      # catch-all answers it. The /health alias survives.
      expect(exchange(server.port, "GET", "/__health")[2]).to eq("cms page __health")
      expect(JSON.parse(exchange(server.port, "GET", "/health")[2])["status"]).to eq("ok")
    end

    it "the os environment wins over a dotenv health path" do
      server = serve_with_dotenv("TINA4_HEALTH_PATH=/from-dotenv\n", "TINA4_HEALTH_PATH" => "/from-os")
      expect(exchange(server.port, "GET", "/from-os")[0]).to eq(200)
      expect(exchange(server.port, "GET", "/from-dotenv")[2]).to eq("cms page from-dotenv")
    end
  end

  # ── transport-headers-and-methods ───────────────────────────────────────

  describe "transport-headers-and-methods" do
    # Rate limiting at ONE request per window and CORS for every origin: a
    # system path that were counted or decorated would show it at once.
    def transport_server
      serve("TEST_BLOCKING_MW" => "1", "TEST_HITS_FILE" => hits_file,
            "TINA4_RATE_LIMIT" => "1", "TINA4_CORS_ORIGINS" => "*").tap { File.write(hits_file, "") }
    end

    it "get and head carry no store and no validators" do
      server = transport_server
      transport = fixture["transport"]
      system_paths.each do |path|
        transport["success_methods"].each do |method|
          # An If-None-Match a cache might send must never turn into a 304.
          status, headers, = exchange(server.port, method, path, { "If-None-Match" => "*", "Origin" => "https://example.com" })
          expect(status).to eq(200), "#{method} #{path}"
          transport["required_headers"].each do |name, value|
            expect(headers[name.downcase]).to eq(value), "#{method} #{path}: #{headers}"
          end
          transport["forbidden_headers"].each do |name|
            expect(headers).not_to have_key(name.downcase), "#{method} #{path}: #{headers}"
          end
          expect(headers["content-type"]).to start_with(transport["content_type"])
          # Framework transport only: no CORS, no rate-limit headers.
          expect(headers.keys.grep(/\Aaccess-control-|\Ax-ratelimit-/)).to eq([]), "#{method} #{path}: #{headers}"
          expect(headers["x-request-id"]).not_to be_nil
          expect(headers["x-content-type-options"]).to eq("nosniff")
        end
      end
      expect(hits).to eq([])
    end

    it "head has no body" do
      server = transport_server
      system_paths.each do |path|
        get_status, get_headers, = exchange(server.port, "GET", path)
        status, headers, body = exchange(server.port, "HEAD", path)
        expect(status).to eq(get_status)
        expect(body).to eq("")
        expect(headers["content-type"]).to eq(get_headers["content-type"])
      end
    end

    it "options answers 204 with allow" do
      server = transport_server
      expected = fixture["transport"]["options"]
      system_paths.each do |path|
        # A CORS preflight is not let in front of the system tier either.
        [{}, { "Origin" => "https://example.com", "Access-Control-Request-Method" => "GET" }].each do |extra|
          status, headers, = exchange(server.port, "OPTIONS", path, extra)
          expect(status).to eq(expected["status"]), "#{path} #{extra}"
          expect(headers["allow"]).to eq(expected["allow"])
          expect(headers.keys.grep(/\Aaccess-control-/)).to eq([])
        end
      end
    end

    it "other methods answer 405 with allow" do
      server = transport_server
      transport = fixture["transport"]
      system_paths.each do |path|
        transport["refused_methods"].each do |method|
          status, headers, body = exchange(server.port, method, path)
          expect(status).to eq(transport["refused_status"]), "#{method} #{path}"
          expect(headers["allow"]).to eq(transport["options"]["allow"])
          expect(JSON.parse(body)).to include("error" => "Method Not Allowed", "status" => 405)
        end
      end
      expect(hits).to eq([]), "a refused method fell through to the application"
    end
  end

  # ── monotonic-uptime ────────────────────────────────────────────────────

  describe "monotonic-uptime" do
    it "uptime never decreases across requests" do
      server = serve
      seen = (%w[/health /__ready /__health /ready] * 3).map do |path|
        uptime = JSON.parse(exchange(server.port, "GET", path)[2])["uptime"]
        expect(uptime).to be >= 0
        expect(uptime.round(2)).to eq(uptime)
        uptime
      end
      sleep 1.1
      seen << JSON.parse(exchange(server.port, "GET", "/health")[2])["uptime"]
      expect(seen).to eq(seen.sort)
      expect(seen.last - seen.first).to be >= 1.0, "uptime did not advance with real time: #{seen}"
    end

    it "registering routes does not reset uptime" do
      server = serve
      sleep 1.2
      before = JSON.parse(exchange(server.port, "GET", "/health")[2])["uptime"]
      expect(exchange(server.port, "GET", "/register-more")[0]).to eq(200)
      expect(exchange(server.port, "GET", "/late/3")[2]).to eq("late")
      after = JSON.parse(exchange(server.port, "GET", "/health")[2])["uptime"]
      expect(before).to be >= 1.0
      expect(after).to be >= before
    end
  end

  # ── readiness-endpoint ──────────────────────────────────────────────────

  describe "readiness-endpoint" do
    it "no checks is ready with an empty checks object" do
      server = serve
      status, body, = ready(server.port)
      expect(status).to eq(200)
      expect(body.keys).to eq(fixture["readiness_body"]["keys"])
      expect(body["status"]).to eq("ok")
      expect(body["checks"]).to eq({})
      expect(body["framework"]).to eq(fixture["body"]["framework"]["ruby"])
    end

    it "a passing check is ready" do
      server = serve("TEST_READY_MODES" => "pass,lambda")
      status, body, = ready(server.port)
      expect(status).to eq(200), body.inspect
      expect(body["status"]).to eq("ok")
      expect(body["checks"].transform_values { |c| c["status"] }).to eq("alpha" => "ok", "epsilon" => "ok")
    end

    it "a failing check is not ready" do
      server = serve("TEST_READY_MODES" => "pass,fail")
      status, body, = ready(server.port)
      expect([status, body["status"]]).to eq([503, "error"])
      expect(body["checks"]["beta"]["status"]).to eq("error")
      expect(body["checks"]["alpha"]["status"]).to eq("ok")
    end

    it "a throwing check is not ready" do
      server = serve("TEST_READY_MODES" => "throw")
      status, body, = ready(server.port)
      expect(status).to eq(503)
      expect(body["checks"]["gamma"]["status"]).to eq("error")
    end

    it "a malformed result is not ready" do
      server = serve("TEST_READY_MODES" => "malformed")
      status, body, = ready(server.port)
      expect(status).to eq(503)
      expect(body["checks"]["delta"]["status"]).to eq("error")
    end

    it "the readiness body is exact sorted and redacted" do
      server = serve("TEST_READY_MODES" => "throw,malformed,fail,pass")
      status, body, raw = ready(server.port)
      expect(status).to eq(503)
      expect(body.keys).to eq(fixture["readiness_body"]["keys"])
      expect(body["checks"].keys).to eq(%w[alpha beta delta gamma]), raw
      body["checks"].each do |name, check|
        expect(check.keys).to eq(fixture["readiness_body"]["check_keys"]), name
        expect(fixture["readiness_body"]["check_status_values"]).to include(check["status"])
        expect(check["latency_ms"]).to be_a(Integer)
        expect(check["latency_ms"]).to be >= 0
      end
      %w[hunter2 db.internal RuntimeError backtrace].each do |secret|
        expect(raw).not_to include(secret), "readiness leaked #{secret.inspect}: #{raw}"
      end
    end

    it "a failed readiness leaves liveness at 200" do
      server = serve("TEST_READY_MODES" => "fail,throw")
      expect(ready(server.port)[0]).to eq(503)
      %w[/health /__health].each do |path|
        status, _headers, body = exchange(server.port, "GET", path)
        expect(status).to eq(200)
        expect(JSON.parse(body)["status"]).to eq("ok")
      end
    end

    it "the custom readiness path and ready alias both answer" do
      server = serve("TINA4_READINESS_PATH" => "/ops/ready", "TEST_READY_MODES" => "fail")
      %w[/ops/ready /ready].each do |path|
        status, body, = ready(server.port, path)
        expect(status).to eq(503), path
        expect(body["checks"]["beta"]["status"]).to eq("error")
      end
      expect(exchange(server.port, "GET", "/__ready")[2]).to eq("cms page __ready")
    end

    it "the debug readiness body also carries the version" do
      server = serve("TINA4_DEBUG" => "true")
      status, body, = ready(server.port)
      expect(status).to eq(200)
      expect(body.keys).to eq(fixture["readiness_body"]["debug_keys"])
      expect(body["version"]).to eq(Tina4::VERSION)
    end
  end

  # ── readiness-during-shutdown ───────────────────────────────────────────

  # One HTTP/1.1 request on an open socket; the head may be held back.
  def send_head(socket, path, finish: true)
    socket.write("GET #{path} HTTP/1.1\r\nHost: 127.0.0.1\r\n#{finish ? "\r\n" : ''}")
  end

  # [status, headers (lower-case names), body] read off +socket+, by Content-Length.
  def read_answer(socket)
    head = +""
    head << socket.readpartial(1) until head.end_with?("\r\n\r\n")
    lines = head.split("\r\n")
    headers = lines.drop(1).to_h { |line| line.split(":", 2).then { |k, v| [k.downcase, v.to_s.strip] } }
    [lines.first.split(" ")[1].to_i, headers, socket.read(headers.fetch("content-length").to_i)]
  end

  def wait_for(what, timeout: 10)
    deadline = monotonic + timeout
    sleep 0.05 until yield || monotonic >= deadline
    expect(yield).to be(true), "timed out waiting for #{what}"
  end

  def refused?(port)
    TCPSocket.new("127.0.0.1", port).close
    false
  rescue Errno::ECONNREFUSED
    true
  end

  describe "readiness-during-shutdown" do
    before { skip(ProcessGroup::POSIX_SIGNALS) unless ProcessGroup.signals_deliverable? }

    it "readiness is not ready while shutdown drains" do
      # ADR-0047 x ADR-0046 on a REAL signal: the moment graceful shutdown
      # starts, readiness answers 503 with checks {} - the passing check is not
      # run - while liveness stays 200 and an in-flight request still drains.
      #
      # Ruby's built-in server closes every IDLE keep-alive connection at
      # QUIESCING (ADR-0047: no new request starts on one), so the only probe
      # that can still ask is one whose request the server was already reading
      # when the signal landed. Each probe connection is opened and used BEFORE
      # the signal, then sends the head of its next request without the final
      # CRLF, and completes it after the listener has closed.
      server = serve("TEST_READY_MODES" => "pass", "TINA4_SHUTDOWN_TIMEOUT" => "20",
                     "TEST_HITS_FILE" => hits_file)
      probe = TCPSocket.new("127.0.0.1", server.port)
      live = TCPSocket.new("127.0.0.1", server.port)
      send_head(probe, "/__ready")
      status, _headers, body = read_answer(probe)
      expect([status, JSON.parse(body)["checks"].keys]).to eq([200, ["alpha"]])
      send_head(live, "/health")
      expect(read_answer(live)[0]).to eq(200)

      slow = Thread.new { exchange(server.port, "GET", "/slow", timeout: 30) }
      wait_for("the slow request to start") { hits.include?("slow /slow") }
      send_head(probe, "/__ready", finish: false)
      send_head(live, "/health", finish: false)
      sleep 0.3 # both heads are being read: the connections are busy, not idle

      server.signal("TERM")
      wait_for("the listener to close") { refused?(server.port) }
      expect(slow.alive?).to be(true), "the slow request finished before the probe could see the drain"

      probe.write("\r\n")
      status, _headers, body = read_answer(probe)
      answer = JSON.parse(body)
      expect(status).to eq(503), body
      expect(answer.keys).to eq(fixture["readiness_body"]["keys"])
      expect(answer["status"]).to eq("error")
      expect(answer["checks"]).to eq({})

      live.write("\r\n")
      expect(read_answer(live)[0]).to eq(200), "a draining process is still alive"

      drained = slow.value
      expect([drained[0], drained[2]]).to eq([200, "drained"])
      exit_status = server.wait_for_exit(30)
      expect(exit_status&.exitstatus).to eq(0), server.log
    ensure
      [probe, live].each { |socket| socket&.close }
    end
  end

  # ── readiness-registry (the registry itself; no I/O to double) ──────────

  describe "readiness-registry" do
    before { Tina4::Readiness.reset! }
    after { Tina4::Readiness.reset! }

    it "a duplicate name fails registration" do
      Tina4::Readiness.register("database") { true }
      expect { Tina4::Readiness.register("database") { false } }.to raise_error(ArgumentError, /already registered/)
      expect(Tina4::Readiness.run(1).last["database"][:status]).to eq("ok"), "the duplicate replaced the first check"
    end

    it "an invalid name fails registration" do
      fixture["readiness"]["invalid_names"].each do |name|
        expect { Tina4::Readiness.register(name) { true } }.to raise_error(ArgumentError), name.inspect
      end
      fixture["readiness"]["valid_names"].each { |name| Tina4::Readiness.register(name) { true } }
      expect(Tina4::Readiness.list.map { |c| c[:name] }).to eq(fixture["readiness"]["valid_names"].sort)
    end

    it "a check that is not callable fails registration" do
      expect { Tina4::Readiness.register("cache", "yes") }.to raise_error(ArgumentError, /callable/)
    end

    it "unregister downgrades a check" do
      expect(Tina4::Readiness.register_framework("database") { true }).to be(true)
      expect(Tina4::Readiness.unregister("database")).to be(true)
      expect(Tina4::Readiness.register_framework("database") { true }).to be(false)
      expect(Tina4::Readiness.list).to eq([]), "a downgraded framework check came back"
      Tina4::Readiness.register("payments") { true }
      expect(Tina4::Readiness.unregister("payments")).to be(true)
      Tina4::Readiness.register("payments") { true } # an application check may come back
      expect(Tina4::Readiness.list).to eq([{ name: "payments", owner: "application" }])
    end

    it "clearing application checks keeps framework checks" do
      Tina4::Readiness.register_framework("database") { true }
      Tina4::Readiness.register("payments") { true }
      Tina4::Readiness.clear_application_checks
      expect(Tina4::Readiness.list).to eq([{ name: "database", owner: "framework" }])
    end

    it "an unregistered dead database no longer withdraws traffic" do
      needs_pg!
      server = serve("TEST_READY_MODES" => "dead_db,unregister_db",
                     "TEST_DEAD_URL" => "postgres://127.0.0.1:#{ShutdownProbe.free_port}/gone")
      status, body, = ready(server.port)
      expect(status).to eq(200), body.inspect
      expect(body["checks"]).to eq({})
    end
  end

  # ── readiness-deadline ──────────────────────────────────────────────────

  describe "readiness-deadline" do
    it "a hanging check is bounded by the readiness timeout" do
      needs_pg!
      # A real pg_sleep(10) against a 1.5s deadline answers at the deadline.
      server = serve("TEST_READY_MODES" => "pg_sleep", "TEST_PG_URL" => pg_url, "TINA4_READINESS_TIMEOUT" => "1.5")
      started = monotonic
      status, body, = ready(server.port)
      elapsed = monotonic - started
      expect(status).to eq(503)
      expect(body["checks"]["slow"]["status"]).to eq("error")
      expect(elapsed).to be_between(1.4, 3.5), "readiness took #{elapsed.round(2)}s against a 1.5s deadline"
      expect(body["checks"]["slow"]["latency_ms"]).to be >= 1400
      expect(body["checks"]["database"]["status"]).to eq("ok")
      # A second probe while the first sleep is still running is bounded too,
      # and joins that sleep instead of starting another.
      started = monotonic
      expect(ready(server.port)[0]).to eq(503)
      expect(monotonic - started).to be < 3.5
    end

    it "a hung check is joined by the next probe, not started again" do
      # Without this, a dependency that hangs pins one more thread per probe.
      server = serve("TEST_READY_MODES" => "hang", "TEST_HITS_FILE" => hits_file, "TINA4_READINESS_TIMEOUT" => "0.5")
      3.times do
        started = monotonic
        status, body, = ready(server.port)
        expect(status).to eq(503)
        expect(body["checks"]["hang"]["status"]).to eq("error")
        expect(monotonic - started).to be < 2.5
      end
      expect(hits).to eq(["hang started"])
    end

    it "every invalid timeout in the fixture is refused" do
      fixture["readiness"]["timeout_invalid"].each do |value|
        expect { Tina4::Health.resolve_timeout("TINA4_READINESS_TIMEOUT" => value) }
          .to raise_error(Tina4::SystemRouteError, /TINA4_READINESS_TIMEOUT/), value.inspect
      end
    end

    it "every valid timeout in the fixture is accepted" do
      fixture["readiness"]["timeout_valid"].each do |value|
        expect(Tina4::Health.resolve_timeout("TINA4_READINESS_TIMEOUT" => value)).to eq(Float(value))
      end
      expect(Tina4::Health.resolve_timeout({})).to eq(fixture["readiness"]["timeout_default_seconds"])
    end

    it "an invalid readiness timeout fails startup" do
      output = boot_must_fail("TINA4_READINESS_TIMEOUT" => "abc")
      expect(output).to include("TINA4_READINESS_TIMEOUT")
    end
  end

  # ── readiness-concurrency ───────────────────────────────────────────────

  describe "readiness-concurrency" do
    it "two slow checks run concurrently" do
      needs_pg!
      # Two real pg_sleep(1.5) checks finish in ~1.5s, not the 3s a serial run takes.
      server = serve("TEST_READY_MODES" => "two_slow", "TEST_PG_URL" => pg_url, "TINA4_READINESS_TIMEOUT" => "5")
      started = monotonic
      status, body, = ready(server.port)
      elapsed = monotonic - started
      expect(status).to eq(200), body.inspect
      expect([body["checks"]["slow_a"]["status"], body["checks"]["slow_b"]["status"]]).to eq(%w[ok ok])
      expect(elapsed).to be < 2.6, "two 1.5s checks took #{elapsed.round(2)}s: they ran one after the other"
    end
  end

  # ── readiness-database ──────────────────────────────────────────────────

  describe "readiness-database" do
    it "an open database registers a database check" do
      Tina4::Readiness.reset!
      db = Tina4::Database.new("sqlite:///#{File.join(SpecTmpdir.create('tina4-ready-db'), 'ready.db')}")
      expect(Tina4::Readiness.list).to include({ name: "database", owner: "framework" })
    ensure
      db&.close
      Tina4::Readiness.reset!
    end

    it "a reachable database is ready" do
      needs_pg!
      server = serve("TEST_READY_MODES" => "pg", "TEST_PG_URL" => pg_url)
      status, body, = ready(server.port)
      expect(status).to eq(200), body.inspect
      expect(body["checks"].keys).to eq(["database"])
      expect(body["checks"]["database"]["status"]).to eq("ok")
    end

    it "an unreachable database is not ready" do
      needs_pg!
      server = serve("TEST_READY_MODES" => "dead_db",
                     "TEST_DEAD_URL" => "postgres://127.0.0.1:#{ShutdownProbe.free_port}/gone")
      status, body, raw = ready(server.port)
      expect(status).to eq(503)
      expect(body["checks"]["database"]["status"]).to eq("error")
      expect(raw).not_to include("127.0.0.1")
      expect(raw).not_to include("gone")
      # Liveness is not readiness: a dead database never restarts the pod.
      expect(exchange(server.port, "GET", "/health")[0]).to eq(200)
    end

    it "a reachable mongodb is ready and an unreachable one is not" do
      mongo = ENV.fetch("TINA4_TEST_MONGO_URI", "")
      skip("[needs:mongodb] TINA4_TEST_MONGO_URI is not set") if mongo.empty?
      # MongoDB has no SQL: the probe is its own ping, bounded by timeout_ms.
      live = serve("TEST_READY_MODES" => "mongo", "TEST_MONGO_URL" => "#{mongo.chomp('/')}/tina4_readiness")
      status, body, = ready(live.port)
      expect(status).to eq(200), body.inspect
      expect(body["checks"]["database"]["status"]).to eq("ok")

      dead = serve("TEST_READY_MODES" => "mongo", "TINA4_READINESS_TIMEOUT" => "1.5",
                   "TEST_MONGO_URL" => "mongodb://127.0.0.1:#{ShutdownProbe.free_port}/gone")
      started = monotonic
      status, body, = ready(dead.port)
      expect(status).to eq(503)
      expect(body["checks"]["database"]["status"]).to eq("error")
      expect(monotonic - started).to be < 3.5
    end

    it "a closed database is not probed" do
      needs_pg!
      server = serve("TEST_READY_MODES" => "dead_db,close_dead",
                     "TEST_DEAD_URL" => "postgres://127.0.0.1:#{ShutdownProbe.free_port}/gone")
      status, body, = ready(server.port)
      expect(status).to eq(200), body.inspect
      expect(body["checks"]["database"]["status"]).to eq("ok")
    end

    it "a blackholed database probe is bounded and recovers" do
      needs_pg!
      # ADR-0046 decision B on a REAL blackhole: the probe's statement and its
      # reconnect are bounded by the driver itself, not only by the endpoint
      # answering at the deadline. An unbounded driver call would hang on the
      # blackholed socket forever, every later probe would join it, and
      # readiness would never come back once the database did.
      target = URI.parse(pg_url)
      proxy = HealthContractBlackholeProxy.new(target.host, target.port)
      proxied = pg_url.sub("#{target.host}:#{target.port}", "127.0.0.1:#{proxy.port}")
      server = serve("TEST_READY_MODES" => "dead_db", "TEST_DEAD_URL" => proxied, "TINA4_READINESS_TIMEOUT" => "1.5")
      expect(ready(server.port)[0]).to eq(200)

      proxy.blackhole!
      2.times do # the first probe hangs on the statement, the second on the reconnect
        started = monotonic
        status, body, = ready(server.port)
        elapsed = monotonic - started
        expect(status).to eq(503)
        expect(body["checks"]["database"]["status"]).to eq("error")
        expect(elapsed).to be < 3.5, "a blackholed database held readiness for #{elapsed.round(2)}s"
        expect(exchange(server.port, "GET", "/health", timeout: 5)[0]).to eq(200)
      end

      proxy.restore!
      recovered_at = nil
      started = monotonic
      while monotonic - started < 6
        if ready(server.port)[0] == 200
          recovered_at = monotonic - started
          break
        end
        sleep 0.25
      end
      expect(recovered_at).not_to be_nil, "readiness never recovered after the database came back"
    ensure
      proxy&.close
    end
  end

  # ── readiness-rate-limit ────────────────────────────────────────────────

  describe "readiness-rate-limit" do
    it "a degraded rate limit provider is not ready" do
      # ADR-0046 decision D x ADR-0049: a SHARED rate-limit provider is an
      # activated dependency. The outage is REAL: the lab Redis sits behind a
      # TCP relay, and the relay is cut. The limiter fails open and reports
      # degraded; the rate_limit check reads that flag with no network call of
      # its own, so readiness withdraws the instance at once.
      redis = ENV.fetch("TINA4_TEST_REDIS_URL", "")
      skip("[needs:redis] TINA4_TEST_REDIS_URL is not set") if redis.empty?
      uri = URI.parse(redis)
      relay = HealthContractBlackholeProxy.new(uri.host, uri.port || 6379)
      db = uri.path.to_s.delete("/")
      server = serve("TINA4_RATE_LIMIT" => "1000", "TINA4_RATE_WINDOW" => "60",
                     "TINA4_RATE_LIMIT_URL" => "redis://127.0.0.1:#{relay.port}/#{db.empty? ? 0 : db}" \
                                               "?prefix=t46-#{SecureRandom.hex(4)}")
      status, body, = ready(server.port)
      expect(status).to eq(200), body.inspect
      expect(body["checks"]["rate_limit"]["status"]).to eq("ok")
      expect(exchange(server.port, "GET", "/a-page")[0]).to eq(200)

      relay.close
      sleep 0.2
      expect(exchange(server.port, "GET", "/a-page")[0]).to eq(200), "the limiter fails open"
      started = monotonic
      status, body, raw = ready(server.port)
      expect(monotonic - started).to be < 1.0, "the rate_limit check made a network call"
      expect(status).to eq(503), raw
      expect(body["checks"]["rate_limit"]["status"]).to eq("error")
      expect(raw).not_to include(relay.port.to_s)
      expect(exchange(server.port, "GET", "/health")[0]).to eq(200)
    ensure
      relay&.close
    end
  end

  # ── dockerfile-healthcheck ──────────────────────────────────────────────

  describe "dockerfile-healthcheck" do
    # Every Dockerfile the repo ships: the base image, and the one
    # `tina4ruby init` scaffolds (generated for real, through the CLI).
    def shipped_dockerfiles
      root = File.expand_path("..", __dir__)
      scaffold = Dir.mktmpdir("tina4-health-scaffold")
      Dir.chdir(scaffold) do
        original = $stdout
        $stdout = StringIO.new
        begin
          Tina4::CLI.new.run(%w[init app])
        ensure
          $stdout = original
        end
      end
      { "Dockerfile" => File.read(File.join(root, "Dockerfile")),
        "scaffolded Dockerfile" => File.read(File.join(scaffold, "app", "Dockerfile")) }
    ensure
      FileUtils.rm_rf(scaffold) if scaffold
    end

    # HEALTHCHECK instructions, continuation lines joined.
    def healthchecks(source)
      source.gsub("\\\n", " ").lines.map(&:strip).select { |line| line.upcase.start_with?("HEALTHCHECK") }
    end

    # The probe program, as Docker would run it: the exec-form CMD array.
    def probe_command(check)
      JSON.parse(check[/CMD\s+(\[.*\])\s*\z/, 1])
    end

    it "every shipped dockerfile has one healthcheck on health" do
      shipped_dockerfiles.each do |name, source|
        checks = healthchecks(source)
        expect(checks.length).to eq(1), "#{name}: #{checks.length} HEALTHCHECK instructions"
        check = checks.first
        %w[--interval=30s --timeout=3s --start-period=10s --retries=3].each do |option|
          expect(check).to include(option), "#{name}: #{check}"
        end
        expect(check).not_to match(/curl|wget/), "the runtime-native probe needs no extra tool"
        command = probe_command(check)
        expect(command.first).to eq("ruby")
        script = command.last
        expect(script).to include("'/health'")
        expect(script).not_to include("/__health")
        # The client gives up before Docker's 3s timeout does.
        client = script.scan(/(?:open|read)_timeout: ([\d.]+)/).flatten.map(&:to_f)
        expect(client.length).to eq(2)
        expect(client.sum).to be < 3
      end
    end

    it "the healthcheck probe exits 0 on a 2xx and 1 otherwise" do
      server = serve("TEST_READY_MODES" => "fail")
      script = probe_command(healthchecks(shipped_dockerfiles["Dockerfile"]).first).last
      run = lambda do |port, path|
        program = script.sub("7147", port.to_s).sub("'/health'", "'#{path}'")
        _out, status = unbundled { Open3.capture2e(RbConfig.ruby, "-rnet/http", "-e", program) }
        status.exitstatus
      end
      expect(run.call(server.port, "/health")).to eq(0)
      expect(run.call(server.port, "/ready")).to eq(1), "a 503 must be unhealthy"
      expect(run.call(ShutdownProbe.free_port, "/health")).to eq(1), "a refused connection must be unhealthy"
    end
  end
end
