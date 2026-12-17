# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

#
# TINA4_COEP - the Cross-Origin-Embedder-Policy opt-in (ADR-0097).
#
# tina4-documentation/plan/v3/fixtures/securityheaders_contract.json names these
# cases (invariant secheaders-coep-opt-in); the Python, PHP and Node suites carry
# the same names.
#
#   * unset or blank: no Cross-Origin-Embedder-Policy header at all;
#   * require-corp, credentialless or unsafe-none: sent exactly as written, on a
#     routed response, a static file and a 404 alike;
#   * any other value: no header, one warning naming the value and the three
#     values that work, and the request is still served;
#   * a header a route set itself is kept.
#
# NO MOCKS: a REAL Tina4::WebServer on a real socket, real HTTP requests, the
# REAL log file (spec/support/real_log_capture.rb). TINA4_COEP is read per
# response, so each case sets it in the real process environment.
#
# Mutation-proved: emitting COEP with a default value turns "coep is absent by
# default" red; sending an unrecognised value verbatim turns "an invalid tina4
# coep value sends no header and warns" red.

require "spec_helper"
require "net/http"
require "socket"
require "tmpdir"
require "fileutils"
require_relative "support/real_log_capture"

RSpec.describe "TINA4_COEP contract (securityheaders_contract.json)" do
  include RealLogCapture

  let(:coep) { "cross-origin-embedder-policy" }
  let(:valid_values) { %w[require-corp credentialless unsafe-none] }

  def coep_free_port
    server = TCPServer.new("127.0.0.1", 0)
    server.addr[1]
  ensure
    server&.close
  end

  # GET path; returns [status, headers-with-lowercase-names].
  def coep_get(path)
    Net::HTTP.start("127.0.0.1", @port, open_timeout: 5, read_timeout: 5) do |http|
      response = http.request(Net::HTTP::Get.new(path))
      [response.code.to_i, response.each_header.to_h]
    end
  end

  # Run the block with TINA4_COEP set (or unset); returns [value, TINA4_COEP log lines].
  def with_coep(setting)
    setting.nil? ? ENV.delete("TINA4_COEP") : ENV["TINA4_COEP"] = setting
    result = nil
    log = capture_real_log(level: "DEBUG") { result = yield }
    [result, log.lines.grep(/TINA4_COEP/)]
  ensure
    ENV.delete("TINA4_COEP")
  end

  before(:all) do
    @saved_env = %w[TINA4_COEP TINA4_COOP TINA4_CSP TINA4_OVERRIDE_CLIENT TINA4_NO_AI_PORT].to_h { |k| [k, ENV[k]] }
    ENV.delete("TINA4_COEP")
    ENV.delete("TINA4_COOP")
    ENV["TINA4_CSP"] = "default-src 'self'"
    ENV["TINA4_OVERRIDE_CLIENT"] = "true"
    ENV["TINA4_NO_AI_PORT"] = "true"
    @dir = Dir.mktmpdir("tina4-coep-contract")
    FileUtils.mkdir_p(File.join(@dir, "src", "public"))
    File.write(File.join(@dir, "src", "public", "coep.txt"), "static")
    @port = coep_free_port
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
    # The SAME registration Tina4.initialize! makes at boot (secure-by-default);
    # spec_helper clears global middleware after every example.
    Tina4::SecurityHeadersMiddleware.attach
    Tina4::Router.get("/coep-probe") { |_request, response| response.text("ok") }
    Tina4::Router.get("/coep-own") do |_request, response|
      response.header("Cross-Origin-Embedder-Policy", "credentialless")
      response.text("own")
    end
  end

  it "coep is absent by default" do
    [nil, "", "   "].each do |setting|
      (status, headers), warnings = with_coep(setting) { coep_get("/coep-probe") }
      expect(status).to eq(200)
      expect(headers).not_to have_key(coep), "TINA4_COEP=#{setting.inspect} sent #{headers[coep].inspect}"
      expect(headers["cross-origin-opener-policy"]).to eq("same-origin-allow-popups")
      expect(warnings).to be_empty
    end
  end

  it "a valid tina4 coep value is sent as written" do
    valid_values.each do |value|
      (status, headers), warnings = with_coep(value) { coep_get("/coep-probe") }
      expect(status).to eq(200)
      expect(headers[coep]).to eq(value)
      expect(warnings).to be_empty
    end
  end

  it "an invalid tina4 coep value sends no header and warns" do
    %w[require_corp Require-Corp same-origin].each do |value|
      replies, warnings = with_coep(value) { Array.new(3) { coep_get("/coep-probe") } }
      replies.each do |status, headers|
        expect(status).to eq(200), "a bad TINA4_COEP must never cost a request"
        expect(headers).not_to have_key(coep), "TINA4_COEP=#{value} was sent anyway"
      end
      expect(warnings.size).to eq(1), warnings.join
      expect(warnings.first).to include(value)
      valid_values.each { |named| expect(warnings.first).to include(named) }
    end
  end

  it "coep rides every response" do
    { "/coep-probe" => 200, "/coep.txt" => 200, "/no-such-page" => 404 }.each do |path, want|
      (status, headers), = with_coep("require-corp") { coep_get(path) }
      expect(status).to eq(want), path
      expect(headers[coep]).to eq("require-corp"), "#{path}: #{headers[coep].inspect}"
    end
  end

  it "a route set coep is not overwritten" do
    (status, headers), = with_coep("require-corp") { coep_get("/coep-own") }
    expect(status).to eq(200)
    expect(headers[coep]).to eq("credentialless")
  end
end
