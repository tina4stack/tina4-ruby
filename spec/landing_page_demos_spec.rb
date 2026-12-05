# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# The demos live in tina4stack/tina4-demos. The framework ships no demo code:
# the welcome page links to the demos and makes no request of its own, and the
# dev admin has no gallery endpoints.
#
# Driven through a REAL Tina4::RackApp#call - a real GET /, and real requests
# to the gated /__dev dispatch. No doubles.

require "spec_helper"
require_relative "support/real_env"
require "tmpdir"
require "fileutils"

RSpec.describe "Demos on the welcome page" do
  demos_repo = "https://github.com/tina4stack/tina4-demos"
  ruby_demos = "#{demos_repo}/tree/main/ruby"
  # Anything on the page that would send a request (a script call, or an inline
  # handler that makes one).
  network_calls = /\bfetch\s*\(|XMLHttpRequest|sendBeacon|EventSource|new\s+WebSocket|import\s*\(/

  let(:tmp_dir) { Dir.mktmpdir("tina4_landing_demos") }

  before(:each) do
    Tina4::Router.clear!
    set_real_env("TINA4_DEBUG" => "true")
  end

  after(:each) do
    Tina4::Router.clear!
    FileUtils.rm_rf(tmp_dir)
  end

  def call(method, path, json: nil)
    env = {
      "REQUEST_METHOD" => method,
      "PATH_INFO" => path,
      "SCRIPT_NAME" => "",
      "QUERY_STRING" => "",
      "HTTP_HOST" => "localhost:7147",
      "SERVER_NAME" => "localhost",
      "SERVER_PORT" => "7147",
      "SERVER_PROTOCOL" => "HTTP/1.1",
      "REMOTE_ADDR" => "127.0.0.1",
      "rack.url_scheme" => "http",
      "rack.input" => StringIO.new(""),
      "rack.errors" => StringIO.new
    }
    unless json.nil?
      raw = JSON.generate(json)
      env["CONTENT_TYPE"] = "application/json"
      env["CONTENT_LENGTH"] = raw.bytesize.to_s
      env["rack.input"] = StringIO.new(raw)
      env["HTTP_ORIGIN"] = "http://localhost:7147"
    end
    status, _headers, body = Tina4::RackApp.new(root_dir: tmp_dir).call(env)
    text = +""
    body.each { |chunk| text << chunk.to_s }
    [status, text]
  end

  def landing
    status, body = call("GET", "/")
    expect(status).to eq(200)
    body
  end

  it "links to the demos repository" do
    body = landing
    expect(body).to include('id="demos"')
    expect(body).to include(%(href="#{ruby_demos}"))
    expect(body).to include(%(href="#{demos_repo}"))
    expect(body).to include('href="#demos"')
  end

  it "makes no network call" do
    body = landing
    # The whole page, not just its <script> elements: the Getting Started
    # sample is the only other code on it, and it makes no such call either.
    expect(body).not_to match(network_calls)
    expect(body).not_to include("/__dev/api/")
    expect(body.downcase).not_to include("<form")
  end

  it "has no gallery endpoints in the dev admin" do
    # A dev endpoint that exists answers this caller, so the 404s below are the
    # missing routes, not the gate.
    expect(call("GET", "/__dev/api/status").first).to eq(200)
    expect(call("GET", "/__dev/api/gallery").first).to eq(404)
    expect(call("POST", "/__dev/api/gallery/deploy", json: { name: "auth" }).first).to eq(404)
  end

  it "ships no gallery folder in the gem" do
    expect(Dir.exist?(File.expand_path("../lib/tina4/gallery", __dir__))).to be(false)
  end
end
