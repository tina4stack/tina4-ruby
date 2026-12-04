# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "spec_helper"
require "tmpdir"
require "stringio"

# After-hooks on a request the auth gate refuses.
#
# The after pass covers exactly the middleware whose before pass was reached.
# On a refused request that is the application-wide middleware (it runs before
# the gate) and never the route's own middleware (it runs after the gate).
# Before, a refused request ran no after-hook at all, so an application-wide
# acquire/release pair leaked one slot per refused request.
#
# Real RackApp#call dispatch, real tokens; the trace is the hooks' own side
# effect. Case names match tina4-python, tina4-php and tina4-nodejs.
RSpec.describe "After hooks on a refused request" do
  let(:tmp_dir) { Dir.mktmpdir("tina4_ahr") }
  let(:app) { Tina4::RackApp.new(root_dir: tmp_dir) }
  let(:trace) { [] }

  before(:each) do
    @prior_secret = ENV["TINA4_SECRET"]
    ENV["TINA4_SECRET"] = "after-hooks-refused-secret-0123456789abcdef"
    Tina4::Router.clear!
    Tina4::Middleware.instance_variable_set(:@global_middleware, [])
    list = trace
    app_wide = Class.new do
      define_singleton_method(:before_app_wide) { |req, res| list << "app before"; [req, res] }
      define_singleton_method(:after_app_wide) { |req, res| list << "app after"; [req, res] }
    end
    route_pair = Class.new do
      define_singleton_method(:before_route_pair) { |req, res| list << "route before"; [req, res] }
      define_singleton_method(:after_route_pair) { |req, res| list << "route after"; [req, res] }
    end
    Tina4::Middleware.use(app_wide)
    Tina4::Router.get("/ahr/guarded", middleware: [route_pair]) do |_request, response|
      list << "handler"
      response.json({ ok: true })
    end.secure
  end

  after(:each) do
    Tina4::Router.clear!
    Tina4::Middleware.instance_variable_set(:@global_middleware, [])
    ENV["TINA4_SECRET"] = @prior_secret
    FileUtils.rm_rf(tmp_dir)
  end

  def call(headers = {})
    env = {
      "REQUEST_METHOD" => "GET", "PATH_INFO" => "/ahr/guarded", "QUERY_STRING" => "",
      "HTTP_HOST" => "localhost", "SERVER_NAME" => "localhost", "SERVER_PORT" => "7147",
      "REMOTE_ADDR" => "127.0.0.1", "rack.input" => StringIO.new("")
    }.merge(headers)
    app.call(env).first
  end

  it "a refused request runs the app wide after hooks" do
    expect(call).to eq(401)
    expect(trace).to include("app after")
  end

  it "a refused request does not run the routes own after hooks" do
    expect(call).to eq(401)
    expect(trace).to eq(["app before", "app after"])
  end

  it "an allowed request runs every hook pair" do
    token = Tina4::Auth.get_token({ "sub" => "ahr-user" }, expires_in: 600)
    expect(call("HTTP_AUTHORIZATION" => "Bearer #{token}")).to eq(200)
    expect(trace).to eq(["app before", "route before", "handler", "app after", "route after"])
  end
end
