# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "spec_helper"
require "stringio"
require "tmpdir"

# X-Forwarded-Proto (and X-Forwarded-Host) count for HSTS and the CORS
# same-origin check only when they come from a proxy listed in
# TINA4_TRUSTED_PROXIES. The same cases exist in the other three frameworks.
# Real Rack dispatch for HSTS, the real same-origin check; no mocks.
RSpec.describe "Forwarded proto trust" do
  let(:tmp_dir) { Dir.mktmpdir("tina4_forwarded_trust") }
  let(:app) { Tina4::RackApp.new(root_dir: tmp_dir) }
  let(:hsts) { "31536000" }

  before(:each) do
    @saved = %w[TINA4_HSTS TINA4_TRUSTED_PROXIES].to_h { |k| [k, ENV[k]] }
    @saved.each_key { |k| ENV.delete(k) }
    Tina4::Router.clear!
    Tina4::Middleware.clear!
    Tina4::Router.get("/forwarded-probe") { |_q, s| s.call("ok", Tina4::HTTP_OK) }
    Tina4::SecurityHeadersMiddleware.attach
  end

  after(:each) do
    Tina4::Router.clear!
    Tina4::Middleware.clear!
    @saved.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    FileUtils.rm_rf(tmp_dir)
  end

  def env_from(peer, extra = {})
    {
      "REQUEST_METHOD" => "GET", "PATH_INFO" => "/forwarded-probe", "QUERY_STRING" => "",
      "HTTP_HOST" => "app.example", "SERVER_NAME" => "app.example", "SERVER_PORT" => "80",
      "REMOTE_ADDR" => peer, "HTTP_X_FORWARDED_PROTO" => "https", "HTTP_ORIGIN" => "https://app.example",
      "rack.input" => StringIO.new(""), "rack.url_scheme" => "http"
    }.merge(extra)
  end

  def hsts_header(peer)
    _status, headers, _body = app.call(env_from(peer))
    headers.transform_keys { |k| k.to_s.downcase }["strict-transport-security"]
  end

  it "forwarded proto from an unlisted peer does not turn on hsts" do
    ENV["TINA4_HSTS"] = hsts
    expect(hsts_header("203.0.113.9")).to be_nil
  end

  it "forwarded proto from a listed proxy turns on hsts" do
    ENV["TINA4_HSTS"] = hsts
    ENV["TINA4_TRUSTED_PROXIES"] = "127.0.0.1"
    expect(hsts_header("127.0.0.1")).to eq("max-age=#{hsts}; includeSubDomains")
  end

  it "forwarded proto from an unlisted peer does not make an https origin same origin" do
    expect(Tina4::CorsMiddleware.same_origin?(env_from("203.0.113.9"))).to be(false)
  end

  it "forwarded proto from a listed proxy decides the same origin scheme" do
    ENV["TINA4_TRUSTED_PROXIES"] = "127.0.0.1"
    expect(Tina4::CorsMiddleware.same_origin?(env_from("127.0.0.1"))).to be(true)
  end

  it "forwarded host from an unlisted peer does not decide the same origin host" do
    env = env_from("203.0.113.9", "HTTP_HOST" => "other.example", "HTTP_X_FORWARDED_HOST" => "app.example",
                                  "HTTP_ORIGIN" => "http://app.example")
    expect(Tina4::CorsMiddleware.same_origin?(env)).to be(false)
  end
end
