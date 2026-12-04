# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# The rate limiter's default, its off switch, its settings, its place before the
# auth gate, and its size. The rules, the same in tina4-python, tina4-php and
# tina4-nodejs:
#
# * The limiter is on by default after boot: 100 requests per 60 seconds per
#   client address. TINA4_RATE_LIMIT and TINA4_RATE_WINDOW only change the numbers.
# * TINA4_RATE_LIMIT=off (or false, or 0) switches it off, logged once as
#   "rate limiting disabled".
# * Any other limit or window that is not a positive whole number is logged once
#   and replaced by the default. It never refuses every request and never
#   switches limiting off.
# * A limiter attached to one route counts the requests the auth gate refuses.
# * The table of client addresses is bounded and drops addresses whose window passed.
#
# Real requests through Tina4::TestClient and a real Tina4.initialize! boot. No doubles.

require "spec_helper"
require "open3"
require "rbconfig"
require "tmpdir"

RSpec.describe "Rate limiter settings" do
  let(:tmp_dir) { Dir.mktmpdir("tina4_rate_limit") }
  let(:log_dir) { File.join(tmp_dir, "logs") }
  let(:client) { Tina4::TestClient.new }

  def clear_limiters
    Tina4::RateLimiterMiddleware.reset!
    # Tolerates the ledger's absence so the suite runs against code without one.
    Tina4::RateLimiterMiddleware.instance_variable_set(:@warned, {}) unless Tina4::RateLimiterMiddleware.respond_to?(:reset_warnings!)
    Tina4::RateLimiterMiddleware.reset_warnings! if Tina4::RateLimiterMiddleware.respond_to?(:reset_warnings!)
  end

  before(:each) do
    @saved_env = ENV.to_h.slice("TINA4_RATE_LIMIT", "TINA4_RATE_WINDOW")
    Tina4::Router.clear!
    Tina4::Middleware.clear!
    ENV.delete("TINA4_RATE_LIMIT")
    ENV.delete("TINA4_RATE_WINDOW")
    FileUtils.mkdir_p(log_dir)
    Tina4::Log.configure(log_dir: log_dir, level: "warning", output: "file")
    clear_limiters
    Tina4::Router.post("/rl170/login") { |_request, response| response.json({ error: "wrong password" }, 401) }.no_auth
  end

  after(:each) do
    Tina4::Router.clear!
    Tina4::Middleware.clear!
    ENV.delete("TINA4_RATE_LIMIT")
    ENV.delete("TINA4_RATE_WINDOW")
    ENV.update(@saved_env)
    clear_limiters
    Tina4::Log.reset if Tina4::Log.respond_to?(:reset)
    FileUtils.rm_rf(tmp_dir)
  end

  def statuses(count, path = "/rl170/login", headers: nil)
    seen = Hash.new(0)
    count.times { |i| seen[client.post(path, json: { password: i.to_s }, headers: headers).status] += 1 }
    seen.sort.to_h
  end

  def log_count(needle)
    path = File.join(log_dir, "tina4.log")
    File.exist?(path) ? File.read(path).scan(needle).length : 0
  end

  # ── the switch: a real boot in a child process ───────────────────────────

  def boot_and_count(env_file)
    dir = Dir.mktmpdir("tina4_rate_boot")
    FileUtils.mkdir_p(File.join(dir, "src", "routes"))
    File.write(File.join(dir, ".env"), env_file)
    lib = File.expand_path("../lib", __dir__)
    env = ENV.to_h.reject { |k, _| k.start_with?("TINA4_") }.merge(
      "TINA4_NO_BROWSER" => "true", "TINA4_SECRET" => "rate-limit-settings-secret-0123456789abcdef"
    )
    code = <<~RUBY
      require 'tina4'
      Tina4.initialize!(#{dir.inspect})
      Tina4::Router.post("/rl170/login") { |_q, s| s.json({ error: "wrong password" }, 401) }.no_auth
      client = Tina4::TestClient.new
      seen = Hash.new(0)
      150.times { seen[client.post("/rl170/login", json: {}).status] += 1 }
      puts "STATUSES=" + seen.sort.to_h.inspect
    RUBY
    output, _status = Open3.capture2e(env, RbConfig.ruby, "-I", lib, "-e", code, chdir: dir, unsetenv_others: true)
    FileUtils.rm_rf(dir)
    # Hash#inspect prints {401=>5} before Ruby 3.4 and {401 => 5} from 3.4 on.
    [(output[/STATUSES=(.*)$/, 1] || output).gsub(" => ", "=>"), output]
  end

  it "with no setting the default limit applies after boot" do
    expect(boot_and_count("TINA4_DEBUG=false\n").first).to eq("{401=>100, 429=>50}")
  end

  it "the limit setting changes the number after boot" do
    expect(boot_and_count("TINA4_RATE_LIMIT=5\n").first).to eq("{401=>5, 429=>145}")
  end

  %w[off false 0 OFF].each do |value|
    it "TINA4_RATE_LIMIT=#{value} turns limiting off and says so once" do
      statuses, output = boot_and_count("TINA4_RATE_LIMIT=#{value}\n")
      expect(statuses).to eq("{401=>150}")
      expect(output.scan("rate limiting disabled").length).to eq(1), output
    end
  end

  # ── values that cannot work fall back to the default, logged once ───────

  it "an empty limit is the default and is not logged" do
    ENV["TINA4_RATE_LIMIT"] = ""
    Tina4::Middleware.use(Tina4::RateLimiterMiddleware)
    expect(statuses(105)).to eq({ 401 => 100, 429 => 5 })
    expect(log_count("TINA4_RATE_LIMIT")).to eq(0)
  end

  %w[-1 abc 2.5].each do |value|
    it "a limit of #{value.inspect} uses the default and is logged once" do
      ENV["TINA4_RATE_LIMIT"] = value
      Tina4::Middleware.use(Tina4::RateLimiterMiddleware)
      first = client.post("/rl170/login", json: {})
      expect(first.status).to eq(401), "TINA4_RATE_LIMIT=#{value.inspect} refused the first request"
      expect(first.headers["x-ratelimit-limit"] || first.headers["X-RateLimit-Limit"]).to eq("100")
      expect(statuses(100)).to eq({ 401 => 99, 429 => 1 })
      expect(log_count("TINA4_RATE_LIMIT")).to eq(1)
    end
  end

  %w[0 -1 abc].each do |value|
    it "a window of #{value.inspect} uses the default and is logged once" do
      ENV["TINA4_RATE_LIMIT"] = "3"
      ENV["TINA4_RATE_WINDOW"] = value
      Tina4::Middleware.use(Tina4::RateLimiterMiddleware)
      expect(statuses(5)).to eq({ 401 => 3, 429 => 2 }), "TINA4_RATE_WINDOW=#{value.inspect} switched limiting off"
      expect(log_count("TINA4_RATE_WINDOW")).to eq(1)
    end
  end

  it "the limiter class applies the same rule" do
    ENV["TINA4_RATE_LIMIT"] = "-1"
    ENV["TINA4_RATE_WINDOW"] = "-5"
    limiter = Tina4::RateLimiter.new
    expect([limiter.limit, limiter.window]).to eq([100, 60])
  end

  # ── a route limiter counts the requests the auth gate refuses ────────────

  it "a route limiter counts requests that fail auth" do
    ENV["TINA4_RATE_LIMIT"] = "5"
    Tina4::Router.post("/rl170/orders", middleware: [Tina4::RateLimiterMiddleware]) { |_q, s| s.json({ ok: true }) }
    expect(statuses(8, "/rl170/orders", headers: { "Authorization" => "Bearer wrong-token" })).to eq({ 401 => 5, 429 => 3 })
  end

  it "a route limiter counts once per request that passes auth" do
    ENV["TINA4_RATE_LIMIT"] = "5"
    Tina4::Router.post("/rl170/orders", middleware: [Tina4::RateLimiterMiddleware]) { |_q, s| s.json({ ok: true }) }
    token = Tina4::Auth.get_token({ "sub" => "user-1" })
    expect(statuses(8, "/rl170/orders", headers: { "Authorization" => "Bearer #{token}" })).to eq({ 200 => 5, 429 => 3 })
  end

  # ── the table of addresses is bounded ───────────────────────────────────

  def tracked_by_middleware
    Tina4::RateLimiterMiddleware.instance_variable_get(:@store).size
  end

  def hit_middleware(address)
    request = Struct.new(:ip).new(address)
    Tina4::RateLimiterMiddleware.before_rate_limit(request, Tina4::Response.new)
  end

  it "addresses whose window has passed are dropped" do
    ENV["TINA4_RATE_WINDOW"] = "1"
    limiter = Tina4::RateLimiter.new(limit: 5, window: 1)
    500.times { |i| limiter.check("2001:db8::#{i.to_s(16)}") ; hit_middleware("2001:db8::#{i.to_s(16)}") }
    sleep 1.3
    limiter.check("203.0.113.9")
    hit_middleware("203.0.113.9")
    expect(limiter.entry_count).to eq(1)
    expect(tracked_by_middleware).to eq(1)
  end

  it "the table of addresses has an upper bound" do
    cap = defined?(Tina4::RateLimiter::MAX_TRACKED) ? Tina4::RateLimiter::MAX_TRACKED : 10_000
    limiter = Tina4::RateLimiter.new(limit: 5, window: 60)
    (cap + 50).times do |i|
      address = "2001:db8::#{(i >> 16).to_s(16)}:#{(i & 0xffff).to_s(16)}"
      limiter.check(address)
      hit_middleware(address)
    end
    expect(limiter.entry_count).to be <= cap
    expect(tracked_by_middleware).to be <= cap
  end
end
