# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "spec_helper"

RSpec.describe Tina4::Health do
  # Pin TINA4_DEBUG for one example and put back whatever was there before.
  def with_debug(value)
    saved = ENV.key?("TINA4_DEBUG") ? ENV["TINA4_DEBUG"] : :absent
    ENV["TINA4_DEBUG"] = value
    yield
  ensure
    saved == :absent ? ENV.delete("TINA4_DEBUG") : ENV["TINA4_DEBUG"] = saved
  end

  # A real GET through the real Rack dispatch pipeline.
  def dispatch_health(path)
    env = {
      "REQUEST_METHOD" => "GET", "PATH_INFO" => path, "QUERY_STRING" => "",
      "SERVER_NAME" => "localhost", "SERVER_PORT" => "7147", "REMOTE_ADDR" => "127.0.0.1",
      "rack.input" => StringIO.new(""), "rack.errors" => $stderr, "rack.url_scheme" => "http"
    }
    status, _headers, body = Tina4::RackApp.new.call(env)
    text = +""
    body.each { |chunk| text << chunk }
    [status, JSON.parse(text)]
  end

  describe "the wire contract by mode (ADR-0078)" do
    # Health is a system route (ADR-0046): a cleared route table still serves it.
    before { Tina4::Router.clear! }

    it "the production body is exactly status uptime and framework" do
      with_debug("false") do
        ["/health", "/__health"].each do |path|
          status, body = dispatch_health(path)
          expect(status).to eq(200)
          expect(body.keys.sort).to eq(%w[framework status uptime]), "#{path} keys outside debug"
        end
      end
    end

    it "the debug body also carries the version" do
      with_debug("true") do
        ["/health", "/__health"].each do |path|
          status, body = dispatch_health(path)
          expect(status).to eq(200)
          expect(body.keys.sort).to eq(%w[framework status uptime version]), "#{path} keys in debug"
          expect(body["version"]).to eq(Tina4::VERSION)
        end
      end
    end
  end

  describe ".status" do
    it "returns a hash with status ok" do
      result = Tina4::Health.status
      expect(result[:status]).to eq("ok")
    end

    it "includes the framework version in debug" do
      with_debug("true") { expect(Tina4::Health.status[:version]).to eq(Tina4::VERSION) }
    end

    it "omits the framework version outside debug" do
      with_debug("false") { expect(Tina4::Health.status).not_to have_key(:version) }
    end

    it "includes uptime as a number" do
      result = Tina4::Health.status
      expect(result[:uptime]).to be_a(Float)
      expect(result[:uptime]).to be >= 0
    end

    it "includes framework name" do
      result = Tina4::Health.status
      expect(result[:framework]).to eq("tina4-ruby")
    end
  end

  describe ".answer (the system tier, ADR-0046)" do
    before { Tina4::Router.clear! }

    around { |example| with_debug("true") { example.run } }

    it "answers GET /health before the route table, with the health payload" do
      env = {
        "REQUEST_METHOD" => "GET",
        "PATH_INFO" => "/health",
        "QUERY_STRING" => "",
        "rack.input" => StringIO.new("")
      }

      status, headers, body = Tina4::Health.answer(env)

      expect(status).to eq(200)
      expect(headers["cache-control"]).to eq("no-store")
      payload = JSON.parse(body.join)
      expect(payload["status"]).to eq("ok")
      expect(payload["framework"]).to eq("tina4-ruby")
      expect(payload["version"]).to eq(Tina4::VERSION)
      expect(Tina4::Router.find_route("GET", "/health")).to be_nil
    end

    it "leaves a path that is not a system path to the application" do
      env = { "REQUEST_METHOD" => "GET", "PATH_INFO" => "/healthy", "rack.input" => StringIO.new("") }
      expect(Tina4::Health.answer(env)).to be_nil
    end
  end

  describe ".handle" do
    around { |example| with_debug("true") { example.run } }

    it "returns JSON health response" do
      env = {
        "REQUEST_METHOD" => "GET",
        "PATH_INFO" => "/health",
        "QUERY_STRING" => "",
        "rack.input" => StringIO.new("")
      }
      request = Tina4::Request.new(env)
      response = Tina4::Response.new

      Tina4::Health.handle(request, response)

      expect(response.status).to eq(200)
      body = JSON.parse(response.body)
      expect(body["status"]).to eq("ok")
      expect(body["framework"]).to eq("tina4-ruby")
      expect(body["version"]).to eq(Tina4::VERSION)
      expect(body["uptime"]).to be_a(Numeric)
    end
  end
end
