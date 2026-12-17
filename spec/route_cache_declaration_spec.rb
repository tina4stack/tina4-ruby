# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

#
# A route declared cached is response-cached - the runner for cache_contract.json
# a-route-declared-cached-is-response-cached.
#
# spec/fixtures/cache_contract.json is a byte-identical copy of
# tina4-documentation/plan/v3/fixtures/cache_contract.json; the Python, PHP and
# Node suites read the same file and carry the same case names.
#
# `.cache` used to set a flag no dispatch path read, so the documented per-route
# cache did nothing: the handler ran on every request. Every case runs against a
# REAL Tina4::WebServer over real HTTP, and each handler counts its own calls, so
# a HIT is proven by the handler NOT running. Ruby's cache stamps X-Cache: MISS
# on a response it did not store, so "not stored" is read from the call count
# and the absence of a HIT, never from the MISS header.

require "spec_helper"
require "net/http"
require "socket"
require "tmpdir"
require "fileutils"
require "json"

RSpec.describe "Route cache declaration (cache_contract.json)" do
  fixture = JSON.parse(File.read(File.join(__dir__, "fixtures", "cache_contract.json")))
  values = fixture.fetch("route_cache_declaration")
  declared_ttl = values.fetch("declared_ttl")
  default_ttl = values.fetch("default_ttl")
  response_max_age = values.fetch("response_max_age")
  hit_wait_seconds = values.fetch("hit_wait_seconds")

  def get(path)
    Net::HTTP.start("127.0.0.1", @port, open_timeout: 5, read_timeout: 15) do |http|
      http.request(Net::HTTP::Get.new(path))
    end
  end

  def calls(response)
    JSON.parse(response.body).fetch("calls")
  end

  before(:all) do
    @saved_env = %w[TINA4_SECRET TINA4_CACHE_BACKEND TINA4_CACHE_TTL TINA4_OVERRIDE_CLIENT TINA4_NO_AI_PORT
                    TINA4_DEBUG TINA4_SESSION_PATH TINA4_SESSION_BACKEND].to_h { |k| [k, ENV[k]] }
    @dir = Dir.mktmpdir("tina4-route-cache-declaration")
    ENV["TINA4_SECRET"] = "route-cache-declaration-secret-0123456789"
    ENV["TINA4_CACHE_BACKEND"] = "memory"
    ENV.delete("TINA4_CACHE_TTL")
    ENV["TINA4_OVERRIDE_CLIENT"] = "true"
    ENV["TINA4_NO_AI_PORT"] = "true"
    ENV["TINA4_SESSION_PATH"] = File.join(@dir, "sessions")
    ENV["TINA4_SESSION_BACKEND"] = "file"
    ENV.delete("TINA4_DEBUG")
    Tina4.clear_cache
    server = TCPServer.new("127.0.0.1", 0)
    @port = server.addr[1]
    server.close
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
    Tina4.clear_cache
    FileUtils.remove_entry(@dir) if @dir && Dir.exist?(@dir)
    @saved_env.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  before(:each) do
    Tina4::Router.clear!
    Tina4::Middleware.clear!
    Tina4.clear_cache
    counts = Hash.new(0)
    count = ->(name) { counts[name] += 1 }
    stamp = "#{Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)}"
    @base = "/route-cache-#{stamp}"
    base = @base
    Tina4::Router.get("#{base}/chained") { |_q, r| r.json({ "calls" => count.call("chained") }) }.cache(declared_ttl)
    Tina4::Router.get("#{base}/chained-default") { |_q, r| r.json({ "calls" => count.call("default") }) }.cache
    Tina4::Router.get("#{base}/no-store") do |_q, r|
      r.header("Cache-Control", "no-store")
      r.json({ "calls" => count.call("no-store") })
    end.cache(declared_ttl)
    Tina4::Router.get("#{base}/max-age") do |_q, r|
      r.header("Cache-Control", "max-age=#{response_max_age}")
      r.json({ "calls" => count.call("max-age") })
    end.cache(declared_ttl)
    Tina4::Router.get("#{base}/form") do |_q, r|
      r.html(Tina4::Frond.new.render_string("{{ form_token_value() }}"))
    end.cache(declared_ttl)
    Tina4::Router.get("#{base}/plain") { |_q, r| r.json({ "calls" => count.call("plain") }) }
    Tina4::Router.get("#{base}/ttl-clock") { |_q, r| r.json({ "calls" => count.call("ttl-clock") }) }.cache(declared_ttl)
    Tina4::Router.get("#{base}/miss-lifetime") do |_q, r|
      r.header("Cache-Control", "max-age=#{response_max_age}")
      r.json({ "calls" => count.call("miss-lifetime") })
    end.cache(declared_ttl)
    Tina4::Router.get("#{base}/listed-then-cache", middleware: ["ResponseCache"]) do |_q, r|
      r.json({ "calls" => count.call("listed-then-cache") })
    end.cache
    Tina4::Router.get("#{base}/listed-then-cache-ttl", middleware: ["ResponseCache:#{response_max_age}"]) do |_q, r|
      r.json({ "calls" => count.call("listed-then-cache-ttl") })
    end.cache(declared_ttl)
    Tina4::Router.get("#{base}/cache-ttl-then-listed") do |_q, r|
      r.json({ "calls" => count.call("cache-ttl-then-listed") })
    end.cache(declared_ttl).middleware("ResponseCache:#{response_max_age}")
    Tina4::Router.get("#{base}/cache-then-listed") do |_q, r|
      r.json({ "calls" => count.call("cache-then-listed") })
    end.cache.middleware("ResponseCache:#{response_max_age}")
  end

  after(:each) do
    Tina4::Router.clear!
    Tina4::Middleware.clear!
  end

  it "a route declared cached is served from the response cache" do
    first = get("#{@base}/chained")
    second = get("#{@base}/chained")
    expect(second["X-Cache"]).to eq("HIT")
    expect(calls(first)).to eq(1)
    expect(calls(second)).to eq(1), "the handler ran again"
  end

  it "a route declared cached keeps its own ttl" do
    get("#{@base}/chained")
    hit = get("#{@base}/chained")
    expect(hit["X-Cache"]).to eq("HIT")
    expect(hit["X-Cache-TTL"].to_i).to be_between(response_max_age + 1, declared_ttl)
  end

  it "a route declared cached without a ttl uses the default ttl" do
    first = get("#{@base}/chained-default")
    hit = get("#{@base}/chained-default")
    expect(first["X-Cache-TTL"]).to eq(default_ttl.to_s)
    expect(hit["X-Cache"]).to eq("HIT")
    expect(hit["X-Cache-TTL"].to_i).to be_between(declared_ttl + 1, default_ttl)
    expect(calls(hit)).to eq(1)
  end

  it "a route declared cached never stores a no store response" do
    first = get("#{@base}/no-store")
    second = get("#{@base}/no-store")
    expect(second["X-Cache"]).not_to eq("HIT")
    expect(calls(second)).to eq(calls(first) + 1)
  end

  it "a route declared cached keeps a response no longer than its own max age" do
    get("#{@base}/max-age")
    hit = get("#{@base}/max-age")
    expect(hit["X-Cache"]).to eq("HIT")
    expect(hit["X-Cache-TTL"].to_i).to be_between(1, response_max_age)
    expect(calls(hit)).to eq(1)
  end

  it "a route declared cached never stores a page with a cookie bound form token" do
    first = get("#{@base}/form")
    second = get("#{@base}/form")
    expect(first.body.strip).to match(/\A[\w-]+\.[\w-]+\.[\w-]+\z/)
    expect(first["Cache-Control"]).to eq("no-store")
    expect(second["X-Cache"]).not_to eq("HIT")
    expect(second.body.strip).not_to eq(first.body.strip), "the next visitor must get its own token"
  end

  it "a route not declared cached is not cached" do
    first = get("#{@base}/plain")
    second = get("#{@base}/plain")
    expect(second["X-Cache"]).to be_nil
    expect(calls(second)).to eq(calls(first) + 1)
  end

  it "a route declared cached that also lists the response cache runs one cache" do
    { "listed-then-cache" => [declared_ttl + 1, default_ttl],
      "listed-then-cache-ttl" => [response_max_age + 1, declared_ttl],
      "cache-ttl-then-listed" => [response_max_age + 1, declared_ttl],
      "cache-then-listed" => [1, response_max_age] }.each do |name, (low, high)|
      route = Tina4::Router.routes.find { |r| r.path == "#{@base}/#{name}" }
      expect(route.middleware.count { |mw| Tina4::ResponseCache.middleware_entry?(mw) }).to eq(1), name
      first = get("#{@base}/#{name}")
      hit = get("#{@base}/#{name}")
      expect(hit["X-Cache"]).to eq("HIT"), name
      expect(calls(hit)).to eq(calls(first)), "#{name}: the handler ran again"
      expect(hit["X-Cache-TTL"].to_i).to be_between(low, high), "#{name}: TTL #{hit['X-Cache-TTL']}"
    end
  end

  # -- x-cache-ttl-reports-the-entry-lifetime ---------------------------------

  it "a miss reports the lifetime the entry was stored with" do
    miss = get("#{@base}/miss-lifetime")
    expect(miss["X-Cache"]).to eq("MISS")
    expect(miss["X-Cache-TTL"]).to eq(response_max_age.to_s)
  end

  it "a hit reports the seconds the entry has left" do
    miss = get("#{@base}/ttl-clock")
    expect(miss["X-Cache"]).to eq("MISS")
    expect(miss["X-Cache-TTL"]).to eq(declared_ttl.to_s)
    sleep hit_wait_seconds
    hit = get("#{@base}/ttl-clock")
    expect(hit["X-Cache"]).to eq("HIT")
    expected = declared_ttl - hit_wait_seconds
    expect(hit["X-Cache-TTL"].to_i).to be_between(expected - 1, expected)
    expect(calls(hit)).to eq(1)
  end

  it "a response the cache does not store carries no x cache header" do
    2.times do
      response = get("#{@base}/no-store")
      expect(response["X-Cache"]).to be_nil
      expect(response["X-Cache-TTL"]).to be_nil
    end
  end

  it "lists a route declared cached as cached" do
    route = Tina4::Router.routes.find { |r| r.path == "#{@base}/chained" }
    plain = Tina4::Router.routes.find { |r| r.path == "#{@base}/plain" }
    expect(route.cached).to be(true)
    expect(plain.cached).to be(false)
  end
end
