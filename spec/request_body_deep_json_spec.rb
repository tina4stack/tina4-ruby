# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# A JSON body nested deeper than the parser follows is malformed JSON (feature
# 143, SHP-15's parser half).
#
# JSON.parse stops at 100 levels with JSON::NestingError. A body of 100000
# nested lists must reach the route the way any other malformed JSON does -
# request.body holds the raw text - and the server must go on answering. In
# tina4-python the same body raised RecursionError while the request was built,
# and the client got a dropped connection or a bare 500 before any route ran.
#
# A real child server on the built-in WebServer, a real loopback socket.
# Nothing mocked.

require "spec_helper"
require_relative "support/shapes_wire"
require_relative "support/real_http"

RSpec.describe "A JSON body nested deeper than the parser follows", :slow do
  depth = 100_000

  routes = <<~RUBY
    Tina4::Router.post("/deep/echo") do |request, response|
      body = request.body
      response.json({ type: body.class.name, length: body.is_a?(String) ? body.length : nil })
    end.no_auth
    Tina4.get("/deep/alive") { |_request, response| response.json({ alive: true }) }
  RUBY

  before(:all) { @server = ShapesWire.boot(routes, ready_path: "/deep/alive", prefix: "shapes-rb-deep") }
  after(:all) { @server&.destroy! }

  def post_nested(levels)
    ShapesWire.send_request(@server.port, "POST", "/deep/echo", { "nested_list_depth" => levels })
  end

  it "reaches the route as malformed JSON, the raw text, and the server goes on answering" do
    answer = post_nested(depth)
    expect(answer[:status]).to eq(200), answer[:body][0, 300]
    expect(ShapesWire.json(answer)).to eq({ "type" => "String", "length" => depth * 2 })

    alive = ShapesWire.send_request(@server.port, "GET", "/deep/alive")
    expect([alive[:status], ShapesWire.json(alive)]).to eq([200, { "alive" => true }])
  end

  it "still parses a body the parser can follow" do
    answer = post_nested(40)
    expect([answer[:status], ShapesWire.json(answer)]).to eq([200, { "type" => "Array", "length" => nil }])
  end

  it "reads a too-deep JSON body as its raw text in the request itself" do
    raw = ("[" * depth) + ("]" * depth)
    request = build_request(method: "POST", path: "/deep/echo", body: raw, content_type: "application/json")
    expect(request.body).to eq(raw)
  end
end
