# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

#
# CORS - the runner for cors_contract.json (ADR-0018, ADR-0048, ADR-0066).
#
# tina4-documentation/plan/v3/fixtures/cors_contract.json names these cases; the
# Python, PHP and Node suites carry the same names.
#
#   * deny by default: no policy grants nobody; an allow-list grants only its own;
#   * a same-origin request (Origin equals the request's own scheme + host) is
#     neither warned about nor granted anything - with or without a policy;
#   * the warning for a refused origin names it, says how to add THAT origin
#     and never advises '*';
#   * refusals are remembered by REASON, never by origin (bounded diagnostics);
#   * ADR-0048 (accepted 2026-12-08): a default app applies the policy with no
#     registration; '*' with credentials stops startup naming both settings; an
#     allowed actual response exposes X-Request-ID (configurable), a preflight
#     and a refusal expose nothing; one policy is resolved after .env loads and
#     validated, so every policy.invalid vector in the fixture stops boot naming
#     its key, every policy.valid vector boots and grants as listed, and
#     changing the environment after startup changes nothing.
#
# NO MOCKS: a REAL Tina4::WebServer, REAL HTTP requests, the REAL log file
# (spec/support/real_log_capture.rb) and the real warn-once ledger, emptied
# between cases with CorsMiddleware.reset! (the policy is re-read with it).
# The startup cases boot a REAL child process through app.rb
# (Tina4.initialize! + Tina4::WebServer). The fixture is a byte-identical copy
# (spec/fixtures/cors_contract.json); the startup vectors are read from it.

require "spec_helper"
require "net/http"
require "socket"
require "tmpdir"
require "fileutils"
require "json"
require "rbconfig"
require_relative "support/real_log_capture"
require_relative "support/process_group"

module CorsContractBoot
  FIXTURE = JSON.parse(File.read(File.expand_path("fixtures/cors_contract.json", __dir__)))
  POLICY = FIXTURE["policy"]
  KEYS = POLICY["keys"]
  LIB = File.expand_path("../lib", __dir__)

  ROUTES = <<~RUBY
    Tina4::Router.post("/cors-contract/save") { |_request, response| response.json({ "saved" => true }) }.no_auth
    Tina4::Router.post("/cors-contract/environ") do |_request, response|
      # Rewrites the process environment AFTER startup. The policy must not follow it.
      ENV["TINA4_CORS_ORIGINS"] = "https://other.example"
      ENV["TINA4_CORS_EXPOSE_HEADERS"] = "X-Changed"
      response.json({ "changed" => true })
    end.no_auth
  RUBY

  APP = <<~RUBY
    require "tina4"
    Tina4.initialize!(__dir__)
    Tina4::WebServer.new(Tina4::RackApp.new(root_dir: __dir__), host: "127.0.0.1", port: ENV["TINA4_PORT"].to_i).start
  RUBY

  module_function

  def free_port
    server = TCPServer.new("127.0.0.1", 0)
    server.addr[1]
  ensure
    server&.close
  end

  def listening?(port)
    TCPSocket.new("127.0.0.1", port).close
    true
  rescue StandardError
    false
  end

  # A project whose app registers NO CORS middleware; returns [dir, port, env].
  def project(env, dotenv: nil)
    dir = Dir.mktmpdir("tina4-cors-boot")
    FileUtils.mkdir_p(File.join(dir, "src", "routes"))
    File.write(File.join(dir, "src", "routes", "cors_contract.rb"), ROUTES)
    File.write(File.join(dir, "app.rb"), APP)
    File.write(File.join(dir, ".env"), dotenv) if dotenv
    port = free_port
    child_env = KEYS.to_h { |key| [key, nil] }.merge(
      "TINA4_PORT" => port.to_s, "TINA4_HOST" => "127.0.0.1", "PORT" => nil, "HOST" => nil,
      "TINA4_SECRET" => "cors-contract-ruby-secret-0123456789abcdef", "TINA4_DEBUG" => "false",
      "TINA4_SUPPRESS" => "true", "TINA4_OVERRIDE_CLIENT" => "true", "TINA4_NO_AI_PORT" => "true",
      "TINA4_NO_BROWSER" => "true", "TINA4_AUTO_MIGRATE" => "false", "TINA4_DATABASE_URL" => nil,
      "TINA4_CSRF" => nil, "TINA4_RATE_LIMIT" => nil
    ).merge(env)
    [dir, port, child_env]
  end

  def spawn_app(dir, env)
    log = File.join(dir, "server.log")
    pid = Process.spawn(env, RbConfig.ruby, "-I#{LIB}", File.join(dir, "app.rb"),
                        chdir: dir, out: log, err: log, **ProcessGroup.spawn_options)
    [pid, log]
  end

  def reap(pid)
    ProcessGroup.kill(pid)
    Process.wait(pid)
  rescue Errno::ESRCH, Errno::ECHILD
    nil
  end

  # Start app.rb and wait for it to stop on its own: [exit status or nil, output, listened].
  # A server that starts is a failure of the case, so it is killed after 30 s.
  def boot_expecting_refusal(env)
    dir, port, child_env = project(env)
    pid, log = spawn_app(dir, child_env)
    listened = false
    status = nil
    deadline = Time.now + 30
    while Time.now < deadline
      listened ||= listening?(port)
      done = Process.waitpid(pid, Process::WNOHANG)
      if done
        status = $?.exitstatus
        break
      end
      sleep 0.2
    end
    reap(pid) if status.nil?
    [status, (File.read(log) rescue ""), listened]
  ensure
    FileUtils.remove_entry(dir) if dir && Dir.exist?(dir)
  end

  # Serve app.rb with env until the block returns; yields the port.
  def serving(env, dotenv: nil)
    dir, port, child_env = project(env, dotenv: dotenv)
    pid, log = spawn_app(dir, child_env)
    deadline = Time.now + 30
    until listening?(port)
      raise "app.rb never listened on #{port}:\n#{File.read(log) rescue ''}" if Process.waitpid(pid, Process::WNOHANG) || Time.now > deadline

      sleep 0.1
    end
    yield port
  ensure
    reap(pid) if pid
    FileUtils.remove_entry(dir) if dir && Dir.exist?(dir)
  end

  def post(port, origin, path = "/cors-contract/save")
    Net::HTTP.start("127.0.0.1", port, open_timeout: 5, read_timeout: 5) do |http|
      request = Net::HTTP::Post.new(path)
      request["Origin"] = origin
      request["Content-Type"] = "application/json"
      request.body = "{}"
      response = http.request(request)
      response.each_header.to_h
    end
  end
end

RSpec.describe "CORS contract (cors_contract.json)" do
  include RealLogCapture

  let(:allowed_origin) { "https://allowed.example" }
  let(:other_origin) { "https://other.example" }
  let(:cors_reasons) { %w[unconfigured denied wildcard_credentials] }

  def contract_free_port
    server = TCPServer.new("127.0.0.1", 0)
    server.addr[1]
  ensure
    server&.close
  end

  def own_origin
    "http://127.0.0.1:#{@port}"
  end

  # POST as origin; returns [status, headers-with-lowercase-names].
  def cors_post(origin)
    Net::HTTP.start("127.0.0.1", @port, open_timeout: 5, read_timeout: 5) do |http|
      request = Net::HTTP::Post.new("/cors-contract/save")
      request["Origin"] = origin
      request["Content-Type"] = "application/json"
      request.body = "{}"
      response = http.request(request)
      [response.code.to_i, response.each_header.to_h]
    end
  end

  def cors_preflight(origin)
    Net::HTTP.start("127.0.0.1", @port, open_timeout: 5, read_timeout: 5) do |http|
      request = Net::HTTP::Options.new("/cors-contract/save")
      request["Origin"] = origin
      request["Access-Control-Request-Method"] = "POST"
      response = http.request(request)
      [response.code.to_i, response.each_header.to_h]
    end
  end

  # Run the block under a fresh ledger and the given policy; returns [value, CORS log lines].
  def under_policy(origins, env = {})
    origins.nil? ? ENV.delete("TINA4_CORS_ORIGINS") : ENV["TINA4_CORS_ORIGINS"] = origins
    CorsContractBoot::KEYS.each { |key| ENV.delete(key) unless key == "TINA4_CORS_ORIGINS" }
    env.each { |key, value| ENV[key] = value }
    Tina4::CorsMiddleware.reset!
    result = nil
    log = capture_real_log(level: "DEBUG") { result = yield }
    [result, log.lines.grep(/CORS:/)]
  end

  def access_control(headers)
    headers.keys.select { |name| name.start_with?("access-control-") }
  end

  before(:all) do
    @saved_env = (CorsContractBoot::KEYS + %w[TINA4_OVERRIDE_CLIENT TINA4_NO_AI_PORT]).to_h { |k| [k, ENV[k]] }
    ENV.delete("TINA4_CORS_CREDENTIALS")
    ENV["TINA4_OVERRIDE_CLIENT"] = "true"
    ENV["TINA4_NO_AI_PORT"] = "true"
    @dir = Dir.mktmpdir("tina4-cors-contract")
    @port = contract_free_port
    @server = Tina4::WebServer.new(Tina4::RackApp.new(root_dir: @dir), host: "127.0.0.1", port: @port)
    @thread = Thread.new { @server.start }
    deadline = Time.now + 10
    begin
      TCPSocket.new("127.0.0.1", @port).close
    rescue Errno::ECONNREFUSED, Errno::EADDRNOTAVAIL
      raise "server never came up" if Time.now > deadline

      sleep 0.05
      retry
    end
  end

  after(:all) do
    @server&.stop
    @thread&.join(5)
    FileUtils.remove_entry(@dir) if @dir && Dir.exist?(@dir)
    @saved_env.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    Tina4::CorsMiddleware.reset!
  end

  before(:each) do
    Tina4::Router.post("/cors-contract/save") { |_request, response| response.json({ "saved" => true }) }.no_auth
  end

  it "a cross origin request is denied by default" do
    (status, headers), = under_policy(nil) { cors_post(other_origin) }
    expect(status).to eq(200)
    expect(headers).not_to have_key("access-control-allow-origin")
  end

  it "only a listed origin is granted" do
    (listed, unlisted), = under_policy(allowed_origin) { [cors_post(allowed_origin)[1], cors_post(other_origin)[1]] }
    expect(listed["access-control-allow-origin"]).to eq(allowed_origin)
    expect(unlisted).not_to have_key("access-control-allow-origin")
  end

  it "a same origin request is neither warned about nor granted" do
    [nil, allowed_origin].each do |policy|
      (status, headers), warnings = under_policy(policy) { cors_post(own_origin) }
      expect(status).to eq(200)
      expect(access_control(headers)).to eq([]), "policy=#{policy.inspect}: granted #{access_control(headers)}"
      expect(warnings).to eq([]), "policy=#{policy.inspect}: a same-origin request was warned about"
    end
  end

  it "a different port or scheme is cross origin" do
    _, port_warnings = under_policy(nil) { cors_post("http://127.0.0.1:#{@port + 1}") }
    _, scheme_warnings = under_policy(nil) { cors_post("https://127.0.0.1:#{@port}") }
    expect(port_warnings.length).to eq(1), "an Origin on another port is cross-origin"
    expect(scheme_warnings.length).to eq(1), "an Origin with another scheme is cross-origin"
  end

  it "a refused origin warning names the origin and never advises a wildcard" do
    [nil, allowed_origin].each do |policy|
      _, warnings = under_policy(policy) { cors_post(other_origin) }
      expect(warnings.length).to eq(1), "policy=#{policy.inspect}: #{warnings.inspect}"
      expect(warnings.first).to include(other_origin)
      expect(warnings.first).to include("TINA4_CORS_ORIGINS")
      expect(warnings.first).not_to include("*")
    end
  end

  it "many refused origins produce one warning per reason and no per origin ledger" do
    [nil, allowed_origin].each do |policy|
      _, warnings = under_policy(policy) { 30.times { |number| cors_post("https://probe#{number}.attacker.example") } }
      expect(warnings.length).to eq(1), "policy=#{policy.inspect}: 30 refused origins logged #{warnings.length} warnings"
      expect(Tina4::CorsMiddleware.warned_reasons - cors_reasons).to eq([])
    end
  end

  # ---------------------------------------------------------------- ADR-0048

  it "a default app applies the cors policy without registering it" do
    expect(CorsContractBoot::ROUTES + CorsContractBoot::APP).not_to include("CorsMiddleware")
    headers = CorsContractBoot.serving({ "TINA4_CORS_ORIGINS" => allowed_origin }) do |port|
      CorsContractBoot.post(port, allowed_origin)
    end
    expect(headers["access-control-allow-origin"]).to eq(allowed_origin), "a default app applied no CORS policy: #{headers}"
  end

  it "a wildcard origin with credentials fails startup naming both settings" do
    status, output, listened = CorsContractBoot.boot_expecting_refusal(
      "TINA4_CORS_ORIGINS" => "*", "TINA4_CORS_CREDENTIALS" => "true"
    )
    expect(status).not_to be_nil, "'*' with credentials started a server:\n#{output}"
    expect(status).not_to eq(0), "'*' with credentials exited cleanly:\n#{output}"
    expect(listened).to be(false), "the server listened with a policy that cannot work"
    expect(output).to include("TINA4_CORS_ORIGINS").and include("TINA4_CORS_CREDENTIALS")
  end

  it "a listed origin with credentials starts and grants credentials" do
    (_, headers), = under_policy(allowed_origin, "TINA4_CORS_CREDENTIALS" => "true") { cors_post(allowed_origin) }
    expect(headers["access-control-allow-origin"]).to eq(allowed_origin)
    expect(headers["access-control-allow-credentials"]).to eq("true")
  end

  it "an allowed response exposes x request id by default" do
    (_, listed), = under_policy(allowed_origin) { cors_post(allowed_origin) }
    (_, wildcard), = under_policy("*") { cors_post(other_origin) }
    [listed, wildcard].each do |headers|
      expect(headers["access-control-expose-headers"]).to eq(CorsContractBoot::POLICY["expose_headers_default"]), headers.inspect
    end
  end

  it "expose headers is configurable" do
    configured = CorsContractBoot::POLICY["expose_headers_configured"]
    (_, headers), = under_policy(allowed_origin, "TINA4_CORS_EXPOSE_HEADERS" => configured["env"]) { cors_post(allowed_origin) }
    expect(headers["access-control-expose-headers"]).to eq(configured["header"])
  end

  it "a preflight and a refused response carry no expose headers" do
    ((status, preflight), (_, refused)), = under_policy(allowed_origin) { [cors_preflight(allowed_origin), cors_post(other_origin)] }
    expect(status).to eq(204)
    expect(preflight["access-control-allow-origin"]).to eq(allowed_origin)
    expect(preflight).not_to have_key("access-control-expose-headers"), "a preflight exposed headers"
    expect(refused).not_to have_key("access-control-expose-headers"), "a refused origin was told what to read"
  end

  it "a policy set only in dotenv is applied" do
    headers = CorsContractBoot.serving({}, dotenv: "TINA4_CORS_ORIGINS=#{allowed_origin}\nTINA4_CORS_EXPOSE_HEADERS=X-From-Dotenv\n") do |port|
      CorsContractBoot.post(port, allowed_origin)
    end
    expect(headers["access-control-allow-origin"]).to eq(allowed_origin), ".env policy not applied: #{headers}"
    expect(headers["access-control-expose-headers"]).to eq("X-From-Dotenv")
  end

  it "an invalid cors setting fails startup naming the setting" do
    failures = CorsContractBoot::POLICY["invalid"].map do |vector|
      Thread.new do
        status, output, listened = CorsContractBoot.boot_expecting_refusal(vector["env"])
        if status.nil? || status.zero? || listened
          "#{vector['env']} started (exit #{status.inspect}) - #{vector['why']}"
        elsif !vector["names"].all? { |name| output.include?(name) }
          "#{vector['env']} stopped without naming #{vector['names']}: #{output[-300..] || output}"
        end
      end
    end.map(&:value).compact
    expect(failures).to eq([]), failures.join("\n")
  end

  it "a valid cors setting starts and grants as listed" do
    CorsContractBoot::POLICY["valid"].each do |vector|
      headers = CorsContractBoot.serving(vector["env"]) { |port| CorsContractBoot.post(port, vector["origin"]) }
      expect(headers["access-control-allow-origin"]).to eq(vector["allow_origin"]), "#{vector['env']}: #{headers}"
      expect(headers["access-control-allow-credentials"]).to eq(vector["allow_credentials"]), "#{vector['env']}: #{headers}"
    end
  end

  it "the policy does not change after startup" do
    listed, other = CorsContractBoot.serving({ "TINA4_CORS_ORIGINS" => allowed_origin }) do |port|
      CorsContractBoot.post(port, allowed_origin, "/cors-contract/environ")
      [CorsContractBoot.post(port, allowed_origin), CorsContractBoot.post(port, other_origin)]
    end
    expect(listed["access-control-allow-origin"]).to eq(allowed_origin), "the policy followed the environment: #{listed}"
    expect(listed["access-control-expose-headers"]).to eq(CorsContractBoot::POLICY["expose_headers_default"])
    expect(other).not_to have_key("access-control-allow-origin"), "an origin set after startup was granted: #{other}"
  end
end
