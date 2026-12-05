# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "spec_helper"
require "tmpdir"
require "stringio"

# The shared response cache honours the response's own freshness lifetime.
#
# RFC 9111 s4.2.1 reads the lifetime from s-maxage, then max-age, then Expires;
# s4.2.4 forbids serving a stale response, and must-revalidate (s5.2.2.2)
# forbids it without revalidation, which this cache cannot do. So a response
# that is stale on arrival (max-age=0, s-maxage=0, Expires: 0) is never stored,
# and an entry never outlives the lifetime the response states. ADR-0020's
# opt-in for a response to an authorised request (public / s-maxage /
# must-revalidate) is unchanged for a response that is still fresh - the
# positive control below pins it - and since the 2026-12-05 amendment such an
# entry is served to the same credential only.
#
# Real RackApp#call dispatch, real tokens, the real cache. Case names match
# tina4-python, tina4-php and tina4-nodejs.
RSpec.describe "Response cache freshness" do
  let(:tmp_dir) { Dir.mktmpdir("tina4_rcf") }
  let(:app) { Tina4::RackApp.new(root_dir: tmp_dir) }

  before(:each) do
    @prior_secret = ENV["TINA4_SECRET"]
    ENV["TINA4_SECRET"] = "response-cache-freshness-secret-0123456789ab"
    Tina4::Router.clear!
    Tina4.cache_instance.clear_cache
  end

  after(:each) do
    Tina4::Router.clear!
    Tina4.cache_instance.clear_cache
    ENV["TINA4_SECRET"] = @prior_secret
    FileUtils.rm_rf(tmp_dir)
  end

  # A secured, cached route whose body names the caller.
  def route(name, headers)
    path = "/rcf/#{name}"
    Tina4::Router.get(path, middleware: [Tina4::ResponseCache]) do |request, response|
      headers.each { |key, value| response.headers[key] = value }
      response.json({ page_for: (request.user || {})["sub"] })
    end.secure
    path
  end

  def get_as(path, user)
    # One token per user per example: a cached entry is served to the same
    # credential only (ADR-0020 rule 1 as amended 2026-12-05).
    @tokens ||= {}
    token = (@tokens[user] ||= Tina4::Auth.get_token({ "sub" => user }, expires_in: 600))
    status, headers, body = app.call(
      "REQUEST_METHOD" => "GET", "PATH_INFO" => path, "QUERY_STRING" => "",
      "HTTP_HOST" => "localhost", "SERVER_NAME" => "localhost", "SERVER_PORT" => "7147",
      "REMOTE_ADDR" => "127.0.0.1", "rack.input" => StringIO.new(""),
      "HTTP_AUTHORIZATION" => "Bearer #{token}"
    )
    text = +""
    body.each { |chunk| text << chunk }
    [status, headers, JSON.parse(text)]
  end

  {
    "max-age-zero-must-revalidate" => { "Cache-Control" => "max-age=0, must-revalidate" },
    "public-max-age-zero" => { "Cache-Control" => "public, max-age=0" },
    "s-maxage-zero" => { "Cache-Control" => "s-maxage=0" },
    "public-expires-zero" => { "Cache-Control" => "public", "Expires" => "0" }
  }.each do |name, headers|
    it "response cache does not store a response that is stale on arrival (#{name})" do
      path = route(name, headers)
      expect(get_as(path, "alice")[2]).to eq({ "page_for" => "alice" })
      status, _headers, body = get_as(path, "bob")
      expect(status).to eq(200)
      expect(body).to eq({ "page_for" => "bob" })
    end
  end

  it "response cache keeps an entry no longer than its own lifetime" do
    path = route("s-maxage-one", { "Cache-Control" => "public, s-maxage=1" })
    expect(x_cache(get_as(path, "alice"))).to eq("MISS")
    # Still fresh: the opt-in stands, the stored page is served (to the same
    # credential only).
    expect(x_cache(get_as(path, "alice"))).to eq("HIT")
    sleep 1.3
    # Past its own lifetime (the configured TTL is 60): never served stale.
    expect(x_cache(get_as(path, "alice"))).to eq("MISS")
  end

  it "response cache still serves a fresh public response" do
    path = route("public-fresh", { "Cache-Control" => "public, max-age=60" })
    expect(get_as(path, "alice")[2]).to eq({ "page_for" => "alice" })
    result = get_as(path, "alice")
    expect(result[2]).to eq({ "page_for" => "alice" })
    expect(x_cache(result)).to eq("HIT")
  end

  def x_cache(result)
    result[1].find { |k, _| k.to_s.downcase == "x-cache" }&.last
  end
end
