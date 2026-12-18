# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

#
# Middleware hook-result contract - the Ruby runner for middleware_contract.json
# (Feature 33, ADR-0045 as amended 2026-12-08). A byte-identical copy of the
# fixture lives in spec/fixtures/.
#
# The fixture is executable data: this runner READS it and, for every scope and
# case, registers GET /mw/<scope>/<case id> with the probe middleware between
# two witness middlewares. The probe applies the case's `given` in place and
# returns what the case names; each case sends one real HTTP request per scope
# and asserts the case's `then`.
#
# NO MOCKS: a REAL Tina4::WebServer on a real loopback socket, REAL HTTP, and
# the REAL log file (spec/support/real_log_capture.rb).

require "spec_helper"
require "json"
require "net/http"
require "socket"
require "tmpdir"
require "fileutils"
require_relative "support/real_log_capture"

module MwContract
  FIXTURE_PATH = File.join(__dir__, "fixtures", "middleware_contract.json")
  FIXTURE = JSON.parse(File.read(FIXTURE_PATH, encoding: "utf-8"))
  CASES = FIXTURE["invariants"].flat_map { |inv| inv["cases"] }.to_h { |c| [c["id"], c] }
  BY_PATH = CASES.transform_keys(&:downcase)

  def self.case_for(request, scope)
    prefix = "/mw/#{scope}/"
    path = request.path.to_s
    return nil unless path.start_with?(prefix)

    BY_PATH[path.delete_prefix(prefix)]
  end

  def self.act(phase, scope, request, response)
    kase = case_for(request, scope)
    return nil if kase.nil? || kase["given"]["phase"] != phase

    given = kase["given"]
    sets = given["sets"] || {}
    response.status(sets["status"]) if sets.key?("status")
    response.text(sets["text"]) if sets.key?("text")
    response.header(*sets["header"]) if sets.key?("header")
    case given["returns"]
    when "nothing" then nil
    when "pair" then [request, response]
    when "foreign_pair" then [request, Tina4::Response.new]
    when "false" then false
    when "true" then true
    when "text" then "nope"
    when "own_response" then response
    when "response"
      spec = given["response"]
      fresh = Tina4::Response.new
      fresh.text(spec["text"], spec["status"])
      fresh.header("Location", spec["location"]) if spec["location"]
      fresh
    else raise ArgumentError, "unknown returns: #{given["returns"]}"
    end
  end

  def self.probe(scope, pre_match: false)
    Class.new do
      define_singleton_method(:before_probe) do |request, response|
        kase = MwContract.case_for(request, scope)
        next false if kase && kase["given"]["before_returns"] == "false"

        MwContract.act("before", scope, request, response)
      end
      define_singleton_method(:after_probe) { |request, response| MwContract.act("after", scope, request, response) }
      define_singleton_method(:pre_match?) { true } if pre_match
    end
  end

  def self.witness(scope, number, pre_match: false)
    Class.new do
      define_singleton_method(:before_witness) do |request, response|
        response.header("X-W#{number}-Before", "1") if request.path.to_s.start_with?("/mw/#{scope}/")
        nil
      end
      define_singleton_method(:after_witness) do |request, response|
        response.header("X-W#{number}-After", "1") if request.path.to_s.start_with?("/mw/#{scope}/")
        nil
      end
      define_singleton_method(:pre_match?) { true } if pre_match
    end
  end

  RouteProbe = probe("route")
  RouteW1 = witness("route", 1)
  RouteW2 = witness("route", 2)
  GlobalProbe = probe("global")
  GlobalW1 = witness("global", 1)
  GlobalW2 = witness("global", 2)
  PreMatchProbe = probe("pre_match", pre_match: true)
  PreMatchW1 = witness("pre_match", 1, pre_match: true)
  PreMatchW2 = witness("pre_match", 2, pre_match: true)
  PROBE_CLASS = { "route" => "RouteProbe", "global" => "GlobalProbe", "pre_match" => "PreMatchProbe" }.freeze
end

RSpec.describe "Middleware hook-result contract (middleware_contract.json)" do
  include RealLogCapture

  def mw_free_port
    server = TCPServer.new("127.0.0.1", 0)
    server.addr[1]
  ensure
    server&.close
  end

  def mw_get(path)
    Net::HTTP.start("127.0.0.1", @port, open_timeout: 5, read_timeout: 10) do |http|
      request = Net::HTTP::Get.new(path)
      request["Accept"] = "application/json"
      response = http.request(request)
      headers = {}
      response.each_header { |name, _| headers[name.downcase] = response.get_fields(name) }
      [response.code.to_i, headers, response.body.to_s]
    end
  end

  def one_header(headers, name)
    values = headers[name.downcase] || []
    expect(values.length).to be <= 1, "#{name} sent #{values.length} times: #{values}"
    values.first
  end

  def run_case(id)
    kase = MwContract::CASES.fetch(id)
    want = kase["then"]
    MwContract::FIXTURE["scopes"].each do |scope|
      where = "#{id} [#{scope}]"
      status = headers = body = nil
      log = capture_real_log(level: "DEBUG") { status, headers, body = mw_get("/mw/#{scope}/#{id.downcase}") }
      expect(status).to eq(want["status"]), "#{where}: #{status} #{body}"
      expect(body).to eq(want["body"]), where if want.key?("body")
      expect(JSON.parse(body)).to eq(want["json_body"]), where if want.key?("json_body")
      if want.key?("json_code")
        envelope = JSON.parse(body)
        expect(envelope["code"]).to eq(want["json_code"]), "#{where}: #{body}"
        expect(envelope["status"]).to eq(want["status"]), where
      end
      expect(one_header(headers, "location")).to eq(want["location"]), where if want.key?("location")
      (want["header_values"] || {}).each { |name, value| expect(one_header(headers, name)).to eq(value), "#{where}: #{name}" }
      (want["headers_present"] || []).each { |name| expect(one_header(headers, name)).not_to be_nil, "#{where}: missing #{name}" }
      (want["headers_absent"] || []).each { |name| expect(one_header(headers, name)).to be_nil, "#{where}: present #{name}" }
      cookie_names = (headers["set-cookie"] || []).map { |v| v.split("=", 2).first.strip }
      (want["cookies_present"] || []).each { |name| expect(cookie_names).to include(name), "#{where}: no Set-Cookie for #{name}" }
      next unless want["logged"]

      wanted = "#{MwContract::PROBE_CLASS[scope]}.#{kase["given"]["phase"]}_probe"
      wanted += " #{want["log_contains"]}" if want["log_contains"]
      expect(log).to include(wanted), "#{where}: the log does not name #{wanted}"
    end
  end

  before(:all) do
    @saved_env = %w[TINA4_OVERRIDE_CLIENT TINA4_NO_AI_PORT].to_h { |k| [k, ENV[k]] }
    ENV["TINA4_OVERRIDE_CLIENT"] = "true"
    ENV["TINA4_NO_AI_PORT"] = "true"
    @dir = Dir.mktmpdir("tina4-mw-contract")
    @port = mw_free_port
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
  end

  before(:each) do
    [MwContract::GlobalW1, MwContract::GlobalProbe, MwContract::GlobalW2,
     MwContract::PreMatchW1, MwContract::PreMatchProbe, MwContract::PreMatchW2].each { |klass| Tina4::Router.use(klass) }
    handler = proc do |request, response|
      response.header("X-Handler", "ran")
      extra = MwContract::BY_PATH.dig(request.path.to_s.split("/").last, "given", "handler_sets") || {}
      response.header(*extra["header"]) if extra["header"]
      response.cookie(*extra["cookie"]) if extra["cookie"]
      response.header("Content-Disposition", extra["content_disposition"]) if extra["content_disposition"]
      response.json({ "handler" => "ran" }, 200)
    end
    MwContract::BY_PATH.each_key do |id|
      Tina4::Router.get("/mw/route/#{id}", &handler).middleware(MwContract::RouteW1, MwContract::RouteProbe, MwContract::RouteW2)
      Tina4::Router.get("/mw/global/#{id}", &handler)
      Tina4::Router.get("/mw/pre_match/#{id}", &handler)
    end
  end

  it "the fixture copy is the shared contract" do
    source = File.read(__FILE__).downcase
    missing = MwContract::CASES.keys.reject { |id| source.include?(id.downcase.delete("-")) }
    expect(missing).to eq([])
    expect(MwContract::FIXTURE["_comment"].join("\n")).to include("tina4-ruby/spec/fixtures/middleware_contract.json")
    expect(MwContract::FIXTURE["scopes"]).to eq(%w[route global pre_match])
    expect(MwContract::CASES.size).to eq(24)
  end

  # ── before-hook-result-table ───────────────────────────────────────────────

  it "mwb01 a before hook that returns a response answers with it and the handler never runs" do
    run_case("MW-B01")
  end

  it "mwb02 a before hook that returns a redirect response sends it with its location" do
    run_case("MW-B02")
  end

  it "mwb03 a before hook that returns false on an untouched response sends the canonical 403" do
    run_case("MW-B03")
  end

  it "mwb04 a before hook that returns false keeps the response it set" do
    run_case("MW-B04")
  end

  it "mwb05 a before hook that returns nothing continues to the handler" do
    run_case("MW-B05")
  end

  it "mwb06 a before hook that returns the request and response pair continues to the handler" do
    run_case("MW-B06")
  end

  it "mwb07 a before hook that leaves a 401 and returns nothing stops the chain" do
    run_case("MW-B07")
  end

  it "mwb08 a before hook that leaves a 401 and returns the pair stops the chain" do
    run_case("MW-B08")
  end

  it "mwb09 a before hook that leaves exactly 400 stops the chain" do
    run_case("MW-B09")
  end

  it "mwb10 a before hook that leaves a status below 400 continues to the handler" do
    run_case("MW-B10")
  end

  it "mwb11 a before hook that returns true is a protocol error and a clean 500" do
    run_case("MW-B11")
  end

  it "mwb12 a before hook that returns a string is a protocol error and a clean 500" do
    run_case("MW-B12")
  end

  it "mwb13 a before hook that returns a pair of other objects is a protocol error and a clean 500" do
    run_case("MW-B13")
  end

  it "mwb14 a before hook that leaves a bare 401 with no body stops the chain" do
    run_case("MW-B14")
  end

  # ── after-hook-result-table ────────────────────────────────────────────────

  it "mwa01 an after hook that returns a response replaces it and the after chain continues" do
    run_case("MW-A01")
  end

  it "mwa02 an after hook that returns nothing keeps the response and the after chain continues" do
    run_case("MW-A02")
  end

  it "mwa03 an after hook that returns false is a protocol error, a clean 500, and the after chain continues" do
    run_case("MW-A03")
  end

  it "mwa04 an after hook that returns the request and response pair keeps the response, logs a warning, and the after chain continues" do
    run_case("MW-A04")
  end

  it "mwa05 an after hook that returns true is a protocol error, a clean 500, and the after chain continues" do
    run_case("MW-A05")
  end

  it "mwa06 an after hook that leaves a 401 does not stop the after chain" do
    run_case("MW-A06")
  end

  it "mwa07 an after hook that returns the response it was given keeps the after chain going" do
    run_case("MW-A07")
  end

  it "mwa08 an after hook replaces the response after its own before hook refused" do
    run_case("MW-A08")
  end

  it "mwa09 a clean 500 from an after hook keeps the fields the request set and drops the failed body's" do
    run_case("MW-A09")
  end

  it "mwa10 an after hook that returns a pair with another response is a protocol error, a clean 500, and the after chain continues" do
    run_case("MW-A10")
  end
end
