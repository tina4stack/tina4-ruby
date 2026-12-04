# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# `auth_required`, as the dev-admin route list (/__dev/api/routes) and the dev
# MCP route_list tool report it, must be what the gates actually enforce.
#
# The dev-admin list read auth_handler only, so every plain POST/PUT/DELETE -
# which the bearer gate 401s - showed as open. route_list read auth_required
# only, so a legacy auth_handler route - which 403s - showed as open.
#
# Property: for every row, auth_required equals whether an anonymous request
# through TestClient (the same gates as the live server) is refused.
# Real Router, real DevAdmin dispatch, real MCP dispatch, no mocks.

require "spec_helper"
require "json"
require "stringio"
require "tmpdir"

RSpec.describe "route lists report what the auth gates enforce" do
  let(:client) { Tina4::TestClient.new }

  expected = {
    ["GET", "/rl/get"] => false,
    ["GET", "/rl/get-secure"] => true,
    ["GET", "/rl/get-legacy"] => true,
    ["POST", "/rl/post"] => true,
    ["POST", "/rl/post-noauth"] => false,
    ["PUT", "/rl/put"] => true,
    ["PATCH", "/rl/patch-noauth"] => false,
    ["DELETE", "/rl/delete"] => true,
    ["POST", "/rl/post-role-noauth"] => true
  }

  around(:each) do |ex|
    saved = %w[TINA4_API_KEY TINA4_CSRF TINA4_SECRET TINA4_DEBUG].to_h { |k| [k, ENV[k]] }
    ENV.delete("TINA4_API_KEY")
    ENV["TINA4_SECRET"] = "route-list-auth-secret-0123456789"
    ENV["TINA4_CSRF"] = "false"
    ENV["TINA4_DEBUG"] = "true"
    Dir.mktmpdir("tina4rl") do |tmp|
      Dir.chdir(tmp) { ex.run }
    end
  ensure
    Tina4::Router.clear!
    saved.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  before(:each) do
    Tina4::Router.clear!
    ok = ->(_request, response) { response.json({ ok: true }) }
    Tina4::Router.get("/rl/get", &ok)
    Tina4::Router.get("/rl/get-secure", &ok).secure
    Tina4::Router.add("GET", "/rl/get-legacy", ok, auth_handler: ->(_env) { false })
    Tina4::Router.post("/rl/post", &ok)
    Tina4::Router.post("/rl/post-noauth", &ok).no_auth
    Tina4::Router.put("/rl/put", &ok)
    Tina4::Router.patch("/rl/patch-noauth", &ok).no_auth
    Tina4::Router.delete("/rl/delete", &ok)
    Tina4::Router.post("/rl/post-role-noauth", &ok).role("admin").no_auth
  end

  def refused_anonymously?(method, path)
    res = case method
          when "GET" then client.get(path)
          when "DELETE" then client.delete(path)
          else client.public_send(method.downcase, path, json: { x: 1 })
          end
    expect([200, 401, 403]).to include(res.status), "#{method} #{path} answered #{res.status}"
    [401, 403].include?(res.status)
  end

  def dev_admin_rows
    env = { "REQUEST_METHOD" => "GET", "PATH_INFO" => "/__dev/api/routes", "QUERY_STRING" => "",
            "REMOTE_ADDR" => "127.0.0.1", "rack.input" => StringIO.new("") }
    status, _, body = Tina4::DevAdmin.handle_request(env)
    expect(status).to eq(200)
    JSON.parse(body.first)["routes"]
  end

  def route_list_rows
    server = Tina4::McpServer.new("/__dev/mcp", name: "route-list-auth")
    Tina4::McpDevTools.register(server)
    raw = server.handle_message(JSON.generate("jsonrpc" => "2.0", "id" => 1, "method" => "tools/call",
                                              "params" => { "name" => "route_list", "arguments" => {} }))
    JSON.parse(JSON.parse(raw).dig("result", "content", 0, "text"))
  end

  expected.each do |(method, path), protected_route|
    it "the gate #{protected_route ? 'refuses' : 'answers'} an anonymous #{method} #{path}" do
      expect(refused_anonymously?(method, path)).to eq(protected_route)
    end

    it "the dev-admin route list reports #{method} #{path} as the gate enforces it" do
      row = dev_admin_rows.find { |r| r["method"] == method && r["path"] == path }
      expect(row).not_to be_nil
      expect(row["auth_required"]).to eq(refused_anonymously?(method, path))
      expect(row["auth_required"]).to eq(protected_route)
    end

    it "MCP route_list reports #{method} #{path} as the gate enforces it" do
      row = route_list_rows.find { |r| r["method"] == method && r["path"] == path }
      expect(row).not_to be_nil
      expect(row["auth_required"]).to eq(refused_anonymously?(method, path))
      expect(row["auth_required"]).to eq(protected_route)
    end
  end
end
