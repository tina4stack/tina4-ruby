# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# A JSON body whose text escapes half of a surrogate pair (\ud800 with no low
# half, or a lone \udc00) holds no valid text, so it is read as malformed JSON:
# the route never receives a parsed Hash. The same cases run in all four
# frameworks; Ruby already behaved this way, so this pins it. Real Rack
# dispatch through TestClient.
require "spec_helper"
require "tmpdir"

RSpec.describe "JSON body with an unpaired surrogate escape" do
  let(:tmp_dir) { Dir.mktmpdir("tina4_json_body") }
  let(:client) { Tina4::TestClient.new(Tina4::RackApp.new(root_dir: tmp_dir)) }

  before(:each) do
    Tina4::Router.clear!
    Tina4::Router.post("/json/signup") do |req, res|
      body = req.body
      if body.is_a?(Hash)
        res.json({ parsed: true, body: body })
      else
        res.json({ parsed: false }, 400)
      end
    end.no_auth
  end

  after(:each) do
    Tina4::Router.clear!
    FileUtils.rm_rf(tmp_dir)
  end

  def post(text)
    client.post("/json/signup", body: text, headers: { "Content-Type" => "application/json" })
  end

  {
    "lone high" => '{"password":"\ud800"}',
    "lone low" => '{"password":"a\udfffb"}',
    "high then not low" => '{"password":"\ud800A"}',
    "in a key" => '{"\ud800":"key"}',
    "nested" => '{"a":[{"b":"\udbff"}]}',
  }.each do |name, text|
    it "reads a JSON body with an unpaired surrogate as malformed: #{name}" do
      r = post(text)
      expect(r.status).to eq(400)
      expect(r.json).to eq({ "parsed" => false })
    end
  end

  {
    "a full pair" => ['{"password":"😀"}', { "password" => "\u{1F600}" }],
    "an escaped backslash" => ['{"password":"\\\\ud800"}', { "password" => '\ud800' }],
    "plain" => ['{"password":"ok"}', { "password" => "ok" }],
  }.each do |name, (text, expected)|
    it "still parses a JSON body with valid text: #{name}" do
      r = post(text)
      expect(r.status).to eq(200)
      expect(r.json).to eq({ "parsed" => true, "body" => expected })
    end
  end
end
