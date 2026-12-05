# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "spec_helper"
require "tmpdir"
require "stringio"

# A status set with #status is kept by the body helpers that follow it.
#
# response.status(404) then response.call(data), #json, #html, #text or
# #render answered 200: each reset the status to its default. With no status
# argument they now keep the status already set (ADR-0019 decision 3); an
# explicit argument still wins.
#
# Real RackApp#call dispatch. Case names match tina4-python, tina4-php and
# tina4-nodejs.
RSpec.describe "Response status kept" do
  let(:tmp_dir) { Dir.mktmpdir("tina4_rsk") }
  let(:app) { Tina4::RackApp.new(root_dir: tmp_dir) }

  before(:each) do
    Tina4::Router.clear!
    dir = tmp_dir
    File.write(File.join(dir, "page.twig"), "<p>{{ x }}</p>")
    Tina4::Router.get("/rsk/call") { |_request, response| response.status(404); response.call({ missing: true }) }.no_auth
    Tina4::Router.get("/rsk/call-explicit") { |_request, response| response.status(404); response.call({ created: true }, 201) }.no_auth
    Tina4::Router.get("/rsk/call-default") { |_request, response| response.call({ ok: true }) }.no_auth
    Tina4::Router.get("/rsk/json") { |_request, response| response.status(404); response.json({ missing: true }) }.no_auth
    Tina4::Router.get("/rsk/html") { |_request, response| response.status(404); response.html("<p>gone</p>") }.no_auth
    Tina4::Router.get("/rsk/text") { |_request, response| response.status(404); response.text("gone") }.no_auth
    Tina4::Router.get("/rsk/render") { |_request, response| response.status(404); response.render("page.twig", { "x" => 1 }, template_dir: dir) }.no_auth
    Tina4::Router.get("/rsk/render-default") { |_request, response| response.render("page.twig", { "x" => 1 }, template_dir: dir) }.no_auth
  end

  after(:each) do
    Tina4::Router.clear!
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

  it "a status set before calling the response is kept" do
    status, text = call("/rsk/call")
    expect(status).to eq(404)
    expect(JSON.parse(text)).to eq({ "missing" => true })
  end

  it "an explicit status on the call still wins" do
    expect(call("/rsk/call-explicit").first).to eq(201)
  end

  it "calling a fresh response still answers 200" do
    expect(call("/rsk/call-default").first).to eq(200)
  end

  it "a status set before json is kept" do
    expect(call("/rsk/json").first).to eq(404)
  end

  it "a status set before html is kept" do
    expect(call("/rsk/html").first).to eq(404)
  end

  it "a status set before text is kept" do
    expect(call("/rsk/text").first).to eq(404)
  end

  it "a status set before render is kept" do
    status, text = call("/rsk/render")
    expect(status).to eq(404)
    expect(text).to include("<p>1</p>")
  end

  it "rendering a fresh response still answers 200" do
    expect(call("/rsk/render-default").first).to eq(200)
  end
end
