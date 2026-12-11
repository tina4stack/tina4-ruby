# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# Feature 8: health must always be served, whatever the route table holds.
#
# The bug this pinned (measured 2026-07-31, tina4-ruby 3.13.94):
#
#   Tina4::Router.any("/{slug}") { ... }   # an ordinary CMS catch-all
#   Tina4::Health.register!
#   -> routes table contains ONLY ["ANY /{slug}"]; health never registered
#   -> GET /__health is answered by the catch-all: {"page":"cms catch-all"}
#
# The cause was an idempotency guard called with its arguments swapped
# (find_route("/health", "GET") against find_route(METHOD, PATH)), which an ANY
# route made fire. Asking the router "does something answer here" can never
# distinguish "health is registered" from "something else matches".
#
# ADR-0046 removed the question. Health and readiness are no longer routes:
# they are the SYSTEM tier, answered by the dispatcher before the route table
# (Tina4::Health.answer, DispatchPipeline#system_route). So a catch-all, a
# repeated registration and a cleared route table can neither suppress nor
# duplicate them. The case names below are the fixture's
# (health_contract.json, invariant registration-cannot-be-suppressed); their
# bodies prove the same promise through the real dispatcher.
#
# No mocks: the real Router, the real Health module, the real RackApp.

require "spec_helper"

RSpec.describe "Tina4::Health.register! registration" do
  before do
    Tina4::Router.clear!
    Tina4::Health.reset!
  end

  after do
    Tina4::Router.clear!
    Tina4::Health.reset!
  end

  def registered_paths
    Tina4::Router.routes.map { |route| "#{route.method} #{route.path}" }.sort
  end

  # [status, parsed body] for a real GET through the real dispatcher.
  def dispatch(path)
    env = {
      "REQUEST_METHOD" => "GET", "PATH_INFO" => path, "QUERY_STRING" => "",
      "SERVER_NAME" => "localhost", "SERVER_PORT" => "7147", "REMOTE_ADDR" => "127.0.0.1",
      "rack.input" => StringIO.new("")
    }
    status, _headers, body = Tina4::RackApp.new.call(env)
    text = +""
    body.each { |chunk| text << chunk }
    [status, JSON.parse(text)]
  end

  def expect_health_at(*paths)
    paths.each do |path|
      status, payload = dispatch(path)
      expect(status).to eq(200), "#{path}: #{payload}"
      expect(payload).to include("status" => "ok", "framework" => "tina4-ruby")
      expect(payload).not_to have_key("page")
    end
  end

  it "registers both the configured path and the legacy /health" do
    Tina4::Health.register!
    expect_health_at("/__health", "/health")
    # Served by the system tier, so not one entry in the application table.
    expect(registered_paths).to eq([])
  end

  it "still registers health when the app has a catch-all ANY route" do
    Tina4::Router.any("/{slug}") { |_request, response| response.json({ page: "cms catch-all" }) }

    Tina4::Health.register!

    expect_health_at("/__health", "/health")
    expect(dispatch("/about")).to eq([200, { "page" => "cms catch-all" }])
  end

  it "registers the health handler itself, not the catch-all, when an ANY route exists" do
    Tina4::Health.register!
    # Declared AFTER the built-ins, as route discovery does: still never reached.
    Tina4::Router.any("/{slug}") { |_request, response| response.json({ page: "cms catch-all" }) }

    expect_health_at("/__health")
  end

  it "does not duplicate routes when called more than once" do
    Tina4::Router.get("/app") { |_request, response| response.json({ ok: true }) }
    Tina4::Health.register!
    first = registered_paths

    Tina4::Health.register!
    Tina4::Health.boot!
    Tina4::Health.boot!

    expect(registered_paths).to eq(first)
    expect_health_at("/__health", "/health")
  end

  it "re-registers after Router.clear! wipes the table" do
    Tina4::Health.register!
    Tina4::Router.clear!
    expect(registered_paths).to be_empty

    # Nothing to re-register: the system tier never lived in the table.
    expect_health_at("/__health", "/health")
  end
end
