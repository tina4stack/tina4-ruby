# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# A cached response to a request with credentials is served to those credentials only.
#
# ADR-0020 rule 1, as amended on 2026-12-05: a response to a request that
# carried credentials (a Bearer token, the API key, or a session cookie whose
# session holds a signed-in identity) may still be stored when it says
# `public`, `s-maxage` or `must-revalidate`, but it is stored under a hash of
# those credentials. Another caller, anonymous or not, cannot build that key
# and so never receives it. The raw credential is never part of a key.
# Responses to anonymous requests keep the old rules, including being served to
# a caller who happens to hold a token.
#
# The cache is attached app-wide (`Tina4::Middleware.use(Tina4::ResponseCache)`),
# which runs it ahead of the auth gate. Real RackApp dispatch through
# Tina4::TestClient, real tokens, real sessions, the real cache. Case names
# match tina4-python, tina4-php and tina4-nodejs.
require "spec_helper"
require "json"

RSpec.describe "Response cache per credential" do
  api_key = "per-credential-api-key-0123456789"
  let(:client) { Tina4::TestClient.new }

  before(:each) do
    @prior = { "TINA4_SECRET" => ENV["TINA4_SECRET"], "TINA4_API_KEY" => ENV["TINA4_API_KEY"] }
    ENV["TINA4_SECRET"] = "response-cache-per-credential-secret-0123456789"
    ENV["TINA4_API_KEY"] = api_key
    Tina4::Router.clear!
    Tina4::Middleware.clear!
    Tina4.cache_instance.clear_cache
    Tina4::Middleware.use(Tina4::ResponseCache)
  end

  after(:each) do
    Tina4::Middleware.clear!
    Tina4::Router.clear!
    Tina4.cache_instance.clear_cache
    @prior.each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }
  end

  # A route whose body names the caller, sent with the given Cache-Control.
  def page(name, cache_control, secure: true)
    path = "/rcpc/#{name}"
    route = Tina4::Router.get(path) do |request, response|
      user = request.user.is_a?(Hash) ? request.user : {}
      who = user["sub"] || (request.headers["authorization"].to_s.empty? ? "anonymous" : "api-key")
      response.headers["Cache-Control"] = cache_control
      response.json({ page_for: who })
    end
    secure ? route.secure : route.no_auth
    path
  end

  def bearer(user)
    { "Authorization" => "Bearer #{Tina4::Auth.get_token({ 'sub' => user }, expires_in: 600)}" }
  end

  # Sign in through a real route and return the session cookie it set.
  def session_cookie(user)
    Tina4::Router.get("/rcpc-login") do |request, response|
      request.session.set("token", Tina4::Auth.get_token({ "sub" => request.query["user"] }, expires_in: 600))
      response.json({ signed_in: request.query["user"] })
    end.no_auth
    result = client.get("/rcpc-login?user=#{user}")
    expect(result.status).to eq(200)
    line = result.get_all("Set-Cookie").first
    expect(line).not_to be_nil, "the sign-in route set no session cookie"
    { "Cookie" => line.split(";", 2).first }
  end

  def json(result)
    JSON.parse(result.body)
  end

  def x_cache(result)
    result.headers.find { |k, _| k.to_s.downcase == "x-cache" }&.last
  end

  ["public", "must-revalidate", "public, s-maxage=60"].each do |cache_control|
    slug = cache_control.delete(" ,=")

    it "response_cache_does_not_serve_a_credentialed_page_to_an_anonymous_caller (#{cache_control})" do
      path = page("anon-#{slug}", cache_control)
      expect(json(client.get(path, headers: bearer("alice")))).to eq({ "page_for" => "alice" })
      anonymous = client.get(path)
      expect(anonymous.status).to eq(401)
      expect(anonymous.body).not_to include("alice")
    end

    it "response_cache_does_not_serve_a_credentialed_page_to_another_credential (#{cache_control})" do
      path = page("other-#{slug}", cache_control)
      expect(json(client.get(path, headers: bearer("alice")))).to eq({ "page_for" => "alice" })
      other = client.get(path, headers: bearer("bob"))
      expect(other.status).to eq(200)
      expect(json(other)).to eq({ "page_for" => "bob" })
      expect(x_cache(other)).to eq("MISS")
    end

    it "response_cache_serves_a_credentialed_page_again_to_the_same_credential (#{cache_control})" do
      path = page("same-#{slug}", cache_control)
      alice = bearer("alice")
      expect(x_cache(client.get(path, headers: alice))).to eq("MISS")
      client.get(path, headers: bearer("bob"))
      client.get(path)
      again = client.get(path, headers: alice)
      expect(again.status).to eq(200)
      expect(json(again)).to eq({ "page_for" => "alice" })
      expect(x_cache(again)).to eq("HIT")
    end
  end

  it "response_cache_partitions_a_signed_in_session_by_credential" do
    path = page("session", "public")
    alice = session_cookie("alice")
    bob = session_cookie("bob")
    expect(json(client.get(path, headers: alice))).to eq({ "page_for" => "alice" })
    expect(client.get(path).status).to eq(401)
    other = client.get(path, headers: bob)
    expect(json(other)).to eq({ "page_for" => "bob" })
    expect(x_cache(other)).to eq("MISS")
    again = client.get(path, headers: alice)
    expect(json(again)).to eq({ "page_for" => "alice" })
    expect(x_cache(again)).to eq("HIT")
  end

  it "response_cache_partitions_the_api_key_by_credential" do
    path = page("api-key", "public")
    key = { "Authorization" => "Bearer #{api_key}" }
    expect(json(client.get(path, headers: key))).to eq({ "page_for" => "api-key" })
    expect(client.get(path).status).to eq(401)
    expect(json(client.get(path, headers: bearer("bob")))).to eq({ "page_for" => "bob" })
    again = client.get(path, headers: key)
    expect(json(again)).to eq({ "page_for" => "api-key" })
    expect(x_cache(again)).to eq("HIT")
  end

  it "response_cache_stores_only_a_hash_of_the_credential" do
    path = page("hash-only", "public")
    alice = bearer("alice")
    session = session_cookie("carol")
    expect(client.get(path, headers: alice).status).to eq(200)
    expect(client.get(path, headers: session).status).to eq(200)

    store = Tina4.cache_instance.instance_variable_get(:@store)
    keys = store.keys.select { |key| key.include?(path) }
    expect(keys.size).to eq(2), keys.inspect
    keys.each { |key| expect(key).to include("#credential=") }
    everything = keys.map { |key| [key, store[key].to_a] }.inspect
    expect(everything).not_to include(alice["Authorization"].delete_prefix("Bearer "))
    expect(everything).not_to include(api_key)
    expect(everything).not_to include(session["Cookie"].split("=", 2).last)
  end

  it "response_cache_still_serves_an_anonymous_page_to_a_credentialed_caller" do
    path = page("anonymous-page", "public", secure: false)
    first = client.get(path)
    expect(json(first)).to eq({ "page_for" => "anonymous" })
    expect(x_cache(first)).to eq("MISS")
    later = client.get(path, headers: bearer("alice"))
    expect(json(later)).to eq({ "page_for" => "anonymous" })
    expect(x_cache(later)).to eq("HIT")
  end
end
