# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# The rate limiter's switch, its settings, what it counts, and its size. The
# rules, the same in tina4-python, tina4-php and tina4-nodejs (ADR-0049: off by
# default in all four; the full contract is spec/rate_limit_contract_spec.rb):
#
# * Setting TINA4_RATE_LIMIT alone switches the limiter on at boot; unset or
#   empty means off. false, 0, no or off switches every limiter that reads it
#   off, logged once (ADR-0101's off list).
# * A limit or window that cannot work stops the boot with a message naming the
#   setting. The policy is read once, at boot.
# * Health and readiness probes are never counted; every other request is,
#   before route matching (a 404 counts) and before the auth gate (a failed
#   sign-in counts). RateLimiterMiddleware on a route shares the global
#   buckets and never counts a request twice.
# * Buckets that have refilled are swept once a window, and a flood of other
#   addresses never resets a client's count.
#
# Real requests through Tina4::TestClient after a real Tina4.initialize! in a
# child process. No doubles.

require "spec_helper"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"

RSpec.describe "Rate limiter settings" do
  def clear_limiters
    Tina4::RateLimiterMiddleware.reset!
    # Tolerates its absence so the suite runs against code without it.
    Tina4::RateLimitPolicy.reset! if defined?(Tina4::RateLimitPolicy)
  end

  before(:each) do
    @saved_env = ENV.to_h.slice("TINA4_RATE_LIMIT", "TINA4_RATE_WINDOW")
    ENV.delete("TINA4_RATE_LIMIT")
    ENV.delete("TINA4_RATE_WINDOW")
    clear_limiters
  end

  after(:each) do
    ENV.delete("TINA4_RATE_LIMIT")
    ENV.delete("TINA4_RATE_WINDOW")
    ENV.update(@saved_env)
    clear_limiters
  end

  # A real boot in a child process, then the given requests through TestClient.
  # Returns [{"METHOD path" => {status => count}}, the child's output, its exit status].
  def boot(env_file, requests)
    dir = Dir.mktmpdir("tina4_rate_boot")
    FileUtils.mkdir_p(File.join(dir, "src", "routes"))
    File.write(File.join(dir, ".env"), env_file)
    lib = File.expand_path("../lib", __dir__)
    env = ENV.to_h.reject { |k, _| k.start_with?("TINA4_") }.merge(
      "TINA4_NO_BROWSER" => "true", "TINA4_SECRET" => "rate-limit-settings-secret-0123456789abcdef"
    )
    code = <<~RUBY
      require 'tina4'
      require 'json'
      Tina4.initialize!(#{dir.inspect})
      Tina4::Router.post("/rl170/login") { |_q, s| s.json({ error: "wrong password" }, 401) }.no_auth
      Tina4::Router.post("/rl170/orders") { |_q, s| s.json({ ok: true }) }
      Tina4::Router.get("/rl170/page") { |_q, s| s.json({ ok: true }) }
      client = Tina4::TestClient.new
      out = {}
      #{requests.inspect}.each do |method, path, count, headers|
        seen = Hash.new(0)
        count.times do
          status = method == "GET" ? client.get(path, headers: headers).status : client.post(path, json: {}, headers: headers).status
          seen[status] += 1
        end
        out["\#{method} \#{path}"] = seen
      end
      puts "RESULT=" + JSON.generate(out)
    RUBY
    output, status = Open3.capture2e(env, RbConfig.ruby, "-I", lib, "-e", code, chdir: dir, unsetenv_others: true)
    FileUtils.rm_rf(dir)
    json = output[/RESULT=(.*)$/, 1]
    [json ? JSON.parse(json) : nil, output, status]
  end

  # ── the switch ───────────────────────────────────────────────────────────

  it "with no setting there is no limiting after boot" do
    result, output, = boot("TINA4_DEBUG=false\n", [["POST", "/rl170/login", 150, nil]])
    expect(result).to eq({ "POST /rl170/login" => { "401" => 150 } }), output
  end

  it "the limit setting alone switches limiting on at boot" do
    result, output, = boot("TINA4_RATE_LIMIT=5\n", [["POST", "/rl170/login", 8, nil]])
    expect(result).to eq({ "POST /rl170/login" => { "401" => 5, "429" => 3 } }), output
  end

  ["false", "0", "no", "off", "OFF"].each do |value|
    it "TINA4_RATE_LIMIT=#{value} turns limiting off and says so once" do
      ENV["TINA4_RATE_LIMIT"] = value
      Tina4::Middleware.clear!
      Tina4::Router.clear!
      Tina4::Router.post("/rl170/login", middleware: [Tina4::RateLimiterMiddleware]) { |_q, s| s.json({}, 401) }.no_auth
      log_dir = Dir.mktmpdir("tina4_rate_log")
      Tina4::Log.configure(log_dir: log_dir, level: "warning", output: "file")
      expect(Tina4::DefaultRateLimiter.attach_from_env).to be(false)
      Tina4::DefaultRateLimiter.attach_from_env
      client = Tina4::TestClient.new
      seen = Hash.new(0)
      150.times { seen[client.post("/rl170/login", json: {}).status] += 1 }
      expect(seen).to eq({ 401 => 150 })
      log = File.read(File.join(log_dir, "tina4.log")) rescue ""
      expect(log.scan("rate limiting disabled").length).to eq(1)
    ensure
      Tina4::Router.clear!
      Tina4::Middleware.clear!
      Tina4::Log.reset if Tina4::Log.respond_to?(:reset)
      FileUtils.rm_rf(log_dir) if log_dir
    end
  end

  # ── values that cannot work stop the boot ─────────────────────────────────

  %w[-1 abc 2.5 5x].each do |value|
    it "a limit of #{value.inspect} stops the boot, naming TINA4_RATE_LIMIT" do
      result, output, status = boot("TINA4_RATE_LIMIT=#{value}\n", [["GET", "/rl170/page", 1, nil]])
      expect(status.success?).to be(false), output
      expect(result).to be_nil
      expect(output).to include("TINA4_RATE_LIMIT=#{value.inspect}")
    end
  end

  %w[0 -1 abc].each do |value|
    it "a window of #{value.inspect} stops the boot, naming TINA4_RATE_WINDOW" do
      result, output, status = boot("TINA4_RATE_LIMIT=3\nTINA4_RATE_WINDOW=#{value}\n", [["GET", "/rl170/page", 1, nil]])
      expect(status.success?).to be(false), output
      expect(result).to be_nil
      expect(output).to include("TINA4_RATE_WINDOW")
    end
  end

  it "the limiter class refuses the same values" do
    ENV["TINA4_RATE_LIMIT"] = "-1"
    expect { Tina4::RateLimiter.new }.to raise_error(Tina4::RateLimitConfigError, /TINA4_RATE_LIMIT/)
  end

  it "the policy is read once, at boot" do
    ENV["TINA4_RATE_LIMIT"] = "5"
    Tina4::Middleware.clear!
    Tina4::Router.clear!
    Tina4::Router.post("/rl170/login") { |_q, s| s.json({}, 401) }.no_auth
    Tina4::DefaultRateLimiter.attach_from_env
    ENV["TINA4_RATE_LIMIT"] = "1000" # not re-read per request
    client = Tina4::TestClient.new
    seen = Hash.new(0)
    8.times { seen[client.post("/rl170/login", json: {}).status] += 1 }
    expect(seen).to eq({ 401 => 5, 429 => 3 })
  ensure
    Tina4::Router.clear!
    Tina4::Middleware.clear!
    Tina4::DefaultRateLimiter.reset!
  end

  # ── what is counted ──────────────────────────────────────────────────────

  it "health and readiness probes are never counted" do
    probes = ["/__health", "/health", "/__ready", "/ready"].map { |p| ["GET", p, 4, nil] }
    result, output, = boot("TINA4_RATE_LIMIT=2\n", probes + [["GET", "/rl170/page", 3, nil]])
    expect(result).not_to be_nil, output
    probes.each { |_, path, _| expect(result["GET #{path}"].keys).not_to include("429"), "#{path} was counted" }
    expect(result["GET /rl170/page"]).to eq({ "200" => 2, "429" => 1 })
  end

  it "a request with no route is counted" do
    result, output, = boot("TINA4_RATE_LIMIT=3\n", [["GET", "/rl170/nowhere", 5, nil]])
    expect(result).to eq({ "GET /rl170/nowhere" => { "404" => 3, "429" => 2 } }), output
  end

  it "the global limiter counts failed sign-ins" do
    result, output, = boot("TINA4_RATE_LIMIT=5\n", [["POST", "/rl170/orders", 8, { "Authorization" => "Bearer wrong-token" }]])
    expect(result).to eq({ "POST /rl170/orders" => { "401" => 5, "429" => 3 } }), output
  end

  it "a route limiter shares the global buckets and counts a request once" do
    ENV["TINA4_RATE_LIMIT"] = "5"
    Tina4::Router.clear!
    Tina4::Router.post("/rl170/orders", middleware: [Tina4::RateLimiterMiddleware]) { |_q, s| s.json({ ok: true }) }
    token = Tina4::Auth.get_token({ "sub" => "user-1" })
    client = Tina4::TestClient.new
    seen = Hash.new(0)
    8.times { seen[client.post("/rl170/orders", json: {}, headers: { "Authorization" => "Bearer #{token}" }).status] += 1 }
    expect(seen).to eq({ 200 => 5, 429 => 3 })
  ensure
    Tina4::Router.clear!
  end

  # ── the table of addresses ───────────────────────────────────────────────

  it "addresses whose window has passed are dropped" do
    limiter = Tina4::RateLimiter.new(limit: 5, window: 1)
    500.times { |i| limiter.check("2001:db8::#{i.to_s(16)}") }
    sleep 1.3
    limiter.check("203.0.113.9")
    expect(limiter.entry_count).to eq(1)
  end

  it "a flood of other addresses never resets a count" do
    limiter = Tina4::RateLimiter.new(limit: 3, window: 60)
    3.times { limiter.check("203.0.113.9") }
    12_000.times { |i| limiter.check("2001:db8::#{(i >> 16).to_s(16)}:#{(i & 0xffff).to_s(16)}") }
    expect(limiter.check("203.0.113.9")[:allowed]).to be(false)
  end
end
