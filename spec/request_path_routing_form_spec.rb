# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "spec_helper"
require "tmpdir"
require "stringio"

# The path a middleware reads is the path the router matches.
#
# request.path is the path as sent with every percent-escape decoded once,
# except %2F and %25 - the same single decode Router.match applies
# (Tina4::RoutePath.matchable). A middleware that guards an area by path
# therefore reads /admin/report for /%61dmin/report, exactly as the router
# does. request.raw_path keeps the path as sent.
#
# Real RackApp#call dispatch, a real temp project dir, real routes; no test
# doubles. Case names match tina4-python, tina4-php and tina4-nodejs.
RSpec.describe "Request path routing form" do
  let(:tmp_dir) { Dir.mktmpdir("tina4_rpf") }
  let(:app) { Tina4::RackApp.new(root_dir: tmp_dir) }
  let(:seen) { [] }
  let(:served) { [] }

  before(:each) do
    Tina4::Router.clear!
    Tina4::Middleware.instance_variable_set(:@global_middleware, [])
    seen_list = seen
    served_list = served
    guard = Class.new do
      define_singleton_method(:before_area_guard) do |req, res|
        seen_list << req.path
        next res.json({ error: "blocked" }, 403) if req.path.start_with?("/rpf-admin")

        [req, res]
      end
    end
    Tina4::Middleware.use(guard)
    Tina4::Router.get("/rpf-admin/report") do |request, response|
      served_list << request.path
      response.json({ report: "admin" })
    end.no_auth
    Tina4::Router.get("/rpf-open/{name}") do |request, response|
      served_list << request.path
      response.json({ name: request.params["name"], path: request.path, raw: request.raw_path })
    end.no_auth
  end

  after(:each) do
    Tina4::Router.clear!
    Tina4::Middleware.instance_variable_set(:@global_middleware, [])
    FileUtils.rm_rf(tmp_dir)
  end

  def call(path)
    status, _headers, body = app.call(
      "REQUEST_METHOD" => "GET", "PATH_INFO" => path, "QUERY_STRING" => "",
      "HTTP_HOST" => "localhost", "SERVER_NAME" => "localhost", "SERVER_PORT" => "7147",
      "REMOTE_ADDR" => "127.0.0.1", "rack.input" => StringIO.new("")
    )
    text = +""
    body.each { |chunk| text << chunk }
    [status, text]
  end

  it "a path guard sees an escaped letter decoded" do
    status, = call("/%72pf-admin/report")
    expect(status).to eq(403)
    expect(seen).to eq(["/rpf-admin/report"])
    expect(served).to be_empty
  end

  it "a path guard still refuses the plain path" do
    expect(call("/rpf-admin/report").first).to eq(403)
    expect(served).to be_empty
  end

  it "a percent escape is decoded only once" do
    # "%%37%32" decodes once to the text "%72", never on to "r": no route is
    # /%72pf-admin/report, so nothing is served.
    expect(call("/%%37%32pf-admin/report").first).to eq(404)
    expect(served).to be_empty
  end

  it "a doubled leading slash does not reach a route" do
    expect(call("//rpf-admin/report").first).to eq(404)
    expect(served).to be_empty
  end

  it "an encoded slash stays encoded in the request path" do
    status, text = call("/rpf-open/a%2Fb")
    expect(status).to eq(200)
    expect(JSON.parse(text)).to eq({ "name" => "a/b", "path" => "/rpf-open/a%2Fb", "raw" => "/rpf-open/a%2Fb" })
  end

  it "the request keeps the path as sent" do
    status, text = call("/rpf-open/caf%C3%A9")
    expect(status).to eq(200)
    expect(JSON.parse(text)).to eq({ "name" => "café", "path" => "/rpf-open/café", "raw" => "/rpf-open/caf%C3%A9" })
  end

  it "one trailing slash reaches the route" do
    expect(call("/rpf-open/x/").first).to eq(200)
  end

  it "more than one trailing slash reaches no route" do
    %w[/rpf-open/x// /rpf-open/x///].each do |path|
      expect(call(path).first).to eq(404), path
    end
    expect(served).to be_empty
  end
  it "a dot segment is not resolved before matching" do
    expect(call("/rpf-x/../rpf-open/y").first).to eq(404)
    expect(served).to be_empty
  end

  it "a parameter never carries a parent segment" do
    %w[/rpf-open/.. /rpf-open/%2e%2e /rpf-open/%2E%2E /rpf-open/a%2F..].each do |path|
      expect(call(path).first).to eq(404), path
    end
    expect(served).to be_empty
  end
end
