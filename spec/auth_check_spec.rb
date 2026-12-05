# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


# Tests for the expanded _check_auth logic in RackApp#handle_route.
# Covers three token sources (Bearer header, body formToken, session token),
# the FreshToken response header, and priority ordering.
#
# Every request goes through the real front controller (Tina4::TestClient ->
# RackApp#call). A session token gets into the session the way it does in an
# app: a sign-in route stores it, the pipeline answers with the session
# cookie, and the browser sends that cookie back. Nothing is built by hand.
#
# Run: bundle exec rspec spec/auth_check_spec.rb

require "spec_helper"
require "json"
require "uri"
require "fileutils"
require_relative "support/real_env"
require_relative "support/spec_browser"

RSpec.describe "RackApp auth check (header / body / session)" do
  let(:tmp_dir) { Dir.mktmpdir("tina4_auth_check_test") }
  let(:app) { Tina4::RackApp.new(root_dir: tmp_dir) }
  let(:client) { Tina4::TestClient.new(app) }

  before(:each) do
    Tina4::Router.clear!
    # HMAC mode: a real secret, and a key directory holding no RS256 pair.
    set_real_env(
      "TINA4_SECRET" => "auth-check-test-secret-012345678",
      "TINA4_API_KEY" => nil,
      "TINA4_SESSION_PATH" => File.join(tmp_dir, "sessions")
    )
    Tina4::Auth.keys_root = tmp_dir

    # Register a secured POST route that echoes auth payload
    Tina4::Router.post("/secure/action") do |req, res|
      res.json({ ok: true, user: req.user || {} }, 200)
    end

    # Register a secured GET route for session token testing
    Tina4::Router.get("/secure/dashboard") { |req, res|
      res.json({ ok: true, user: req.user || {} }, 200)
    }.secure

    # A sign-in route: stores the token it is given in the session, as an
    # app's login handler does after checking a password.
    Tina4::Router.post("/signin") do |req, res|
      req.session.set("token", req.body["token"])
      res.json({ signed_in: true })
    end.no_auth
  end

  after(:each) do
    Tina4::Router.clear!
    Tina4::Auth.keys_root = Dir.pwd
    FileUtils.rm_rf(tmp_dir)
  end

  # A browser whose session holds +token+, signed in through the real route.
  def signed_in_browser(token)
    browser = SpecBrowser.new(client)
    response = browser.post("/signin", json: { "token" => token })
    expect(response.status).to eq(200)
    expect(browser.session_id).not_to be_nil, "signing in set no session cookie"
    browser
  end

  def bearer(token)
    { "Authorization" => "Bearer #{token}" }
  end

  # ── 1. Valid Bearer header passes ──────────────────────────────

  it "allows request with valid Bearer header" do
    token = Tina4::Auth.get_token({ "sub" => "header-user" })

    response = client.post("/secure/action", headers: bearer(token))
    expect(response.status).to eq(200)

    parsed = response.json
    expect(parsed["ok"]).to eq(true)
    expect(parsed["user"]["sub"]).to eq("header-user")
  end

  # ── 2. Invalid Bearer header fails with 401 ───────────────────

  it "returns 401 for invalid Bearer header" do
    # An API client (Accept: application/json) so the negotiated 401
    # (ERR-DEC-02, #342) returns the JSON envelope, not the HTML error page.
    response = client.post("/secure/action",
                           headers: bearer("invalid.token.here").merge("Accept" => "application/json"))
    expect(response.status).to eq(401)

    parsed = response.json
    expect(parsed["error"]).to be(true)
    expect(parsed["code"]).to eq("UNAUTHORIZED")
  end

  # ── 3. Valid formToken in body passes ──────────────────────────

  # frond.js puts the auth token it received as a FreshToken into the formToken
  # field; that identity token passes. A Frond form token ("type" => "form")
  # proves where a write came from, not who sent it, and is refused (ADR-0079).
  it "refuses a Frond form token in the body" do
    token = Tina4::Auth.get_token({ "type" => "form", "context" => "checkout" })

    response = client.post("/secure/action", json: { "formToken" => token })
    expect(response.status).to eq(401)
    expect(response.headers).not_to have_key("FreshToken")
  end

  it "allows request with valid formToken in JSON body" do
    token = Tina4::Auth.get_token({ "user_id" => 1, "context" => "checkout" })

    response = client.post("/secure/action", json: { "formToken" => token, "name" => "Test" })
    expect(response.status).to eq(200)

    parsed = response.json
    expect(parsed["ok"]).to eq(true)
    expect(parsed["user"]["user_id"]).to eq(1)
  end

  it "allows request with valid formToken in URL-encoded body" do
    token = Tina4::Auth.get_token({ "user_id" => 1 })
    form_body = "name=Test&formToken=#{URI.encode_www_form_component(token)}"

    response = client.post("/secure/action", body: form_body,
                                             headers: { "Content-Type" => "application/x-www-form-urlencoded" })
    expect(response.status).to eq(200)
    expect(response.json["ok"]).to eq(true)
  end

  # ── 4. FreshToken header is returned when body token validates ─

  it "returns FreshToken header when formToken in body validates" do
    token = Tina4::Auth.get_token({ "user_id" => 1, "context" => "checkout" })

    response = client.post("/secure/action", json: { "formToken" => token })
    expect(response.status).to eq(200)
    expect(response.headers).to have_key("FreshToken")
    expect(response.headers["FreshToken"]).not_to be_nil
    expect(response.headers["FreshToken"]).not_to be_empty

    # The fresh token should itself be valid
    expect(Tina4::Auth.valid_token(response.headers["FreshToken"])).to be_truthy
  end

  it "does NOT return FreshToken header when Bearer header is used" do
    token = Tina4::Auth.get_token({ "sub" => "header-user" })

    response = client.post("/secure/action", headers: bearer(token))
    expect(response.status).to eq(200)
    expect(response.headers).not_to have_key("FreshToken")
  end

  # ── 5. Valid session token passes ──────────────────────────────

  it "allows request with valid token stored in session" do
    browser = signed_in_browser(Tina4::Auth.get_token({ "sub" => "session-user" }))

    response = browser.get("/secure/dashboard")
    expect(response.status).to eq(200)

    parsed = response.json
    expect(parsed["ok"]).to eq(true)
    expect(parsed["user"]["sub"]).to eq("session-user")
  end

  it "returns 401 on the same secured route for a browser that never signed in" do
    # The negative control for the session case: the route itself is secured,
    # so the 200 above came from the session token and nothing else.
    expect(SpecBrowser.new(client).get("/secure/dashboard").status).to eq(401)
  end

  # ── 6. All invalid returns 401 ─────────────────────────────────

  it "returns 401 when no token is provided at all" do
    expect(client.post("/secure/action").status).to eq(401)
  end

  it "returns 401 for invalid formToken in body" do
    response = client.post("/secure/action", json: { "formToken" => "garbage.invalid.token" })
    expect(response.status).to eq(401)
  end

  it "returns 401 for expired session token" do
    # An already-expired token, signed with the real key (get_token always
    # stamps its own exp, and a lifetime of 0 or less now means the default).
    now = Time.now.to_i
    expired_token = Tina4::Auth.hmac_encode({ "sub" => "expired-user", "iat" => now - 120, "exp" => now - 60 }, ENV["TINA4_SECRET"])
    browser = signed_in_browser(expired_token)

    expect(browser.get("/secure/dashboard").status).to eq(401)
  end

  # ── 7. Priority chain: header > body > session ─────────────────

  it "prefers Bearer header over body formToken" do
    header_token = Tina4::Auth.get_token({ "sub" => "header-user", "source" => "header" })
    body_token = Tina4::Auth.get_token({ "sub" => "body-user", "source" => "body" })

    response = client.post("/secure/action", json: { "formToken" => body_token }, headers: bearer(header_token))
    expect(response.status).to eq(200)
    expect(response.json["user"]["source"]).to eq("header")

    # No FreshToken because header was used, not body
    expect(response.headers).not_to have_key("FreshToken")
  end

  it "prefers body formToken over session token" do
    browser = signed_in_browser(Tina4::Auth.get_token({ "sub" => "session-user", "source" => "session" }))
    body_token = Tina4::Auth.get_token({ "sub" => "body-user", "source" => "body" })

    response = browser.post("/secure/action", json: { "formToken" => body_token })
    expect(response.status).to eq(200)
    expect(response.json["user"]["source"]).to eq("body")

    # FreshToken should be present because body token was used
    expect(response.headers).to have_key("FreshToken")
  end
end
