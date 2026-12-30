# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# A malformed JSON body reaches the route as text, whatever json gem the app
# resolved (REQ-BODY-DIVERGE).
#
# parse_body hands the route the raw body when JSON.parse refuses it. The
# built-in server reads the body as bytes, and what came out depended on the
# json gem: json 2.6 retagged the bytes as UTF-8 as a side effect of parsing
# them, json 3 parses a copy and leaves them binary. So on json 3 a route
# echoing request.body sent "{bad" back as base64 ("e2JhZA=="), and on json 2.6
# a body with a byte that isn't UTF-8 became a String the JSON writer refuses,
# a 500. tina4-python decodes the body with errors="replace"; Ruby now does the
# same: UTF-8 text, a bad byte as U+FFFD. request.body_raw keeps the bytes.
#
# A real child server on the built-in WebServer and a real socket, plus a real
# Request over a real Rack env. Nothing mocked.

require "spec_helper"
require_relative "support/shapes_wire"
require_relative "support/real_http"

RSpec.describe "A malformed JSON body reaches the route as text", :slow do
  routes = <<~RUBY
    Tina4::Router.post("/malformed/echo") { |request, response| response.json({ body: request.body }) }.no_auth
    Tina4.get("/malformed/alive") { |_request, response| response.json({ alive: true }) }
  RUBY

  before(:all) { @server = ShapesWire.boot(routes, ready_path: "/malformed/alive", prefix: "shapes-rb-malformed") }
  after(:all) { @server&.destroy! }

  def echo(raw)
    ShapesWire.send_request(@server.port, "POST", "/malformed/echo", { "raw" => raw, "content_type" => "application/json" })
  end

  it "echoes the text as sent, never base64" do
    answer = echo("{bad")
    expect([answer[:status], ShapesWire.json(answer)]).to eq([200, { "body" => "{bad" }])
  end

  it "reads a byte that is not UTF-8 as U+FFFD instead of answering 500" do
    answer = echo("{\xFFbad".b)
    expect([answer[:status], ShapesWire.json(answer)]).to eq([200, { "body" => "{\uFFFDbad" }]), answer[:body]
  end

  it "gives request.body as UTF-8 text and leaves request.body_raw as the bytes sent" do
    raw = "{\xFFbad".b
    request = build_request(method: "POST", path: "/malformed/echo", body: raw, content_type: "application/json")
    expect([request.body, request.body.encoding, request.body.valid_encoding?]).to eq(["{\uFFFDbad", Encoding::UTF_8, true])
    expect(request.body_raw.bytes).to eq(raw.bytes)
  end
end
