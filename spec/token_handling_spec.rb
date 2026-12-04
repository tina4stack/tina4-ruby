# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# Token handling, driven through the real Rack dispatch (RackApp#call) wherever
# a route is involved. The same rules hold in all four frameworks:
#
#   * TINA4_API_KEY sent as Bearer opens a secured route with NO user attached,
#     and only from the Bearer slot; a role guard still refuses it.
#   * A Bearer token that is presented and fails verification is a 401, even
#     next to a valid session or a live SSO session. The body slot is the one
#     carve-out (ADR-0079 s1.3): a body token that fails (an expired or invalid
#     form token) is skipped, as if no body token had been sent.
#   * A lifetime of 0 means the configured default; a negative one falls back
#     to it.
#   * One lifetime rule for every helper: the argument (minutes), else
#     TINA4_TOKEN_EXPIRES_IN, else TINA4_TOKEN_LIMIT, else 60. A setting that is
#     not a positive whole number falls back to 60.
#   * Only a JSON object is a token payload; anything else is refused, not raised.
#   * The FreshToken the gate returns for a body token never outlives the token
#     that was presented.
#   * The API-key check compares bytes, so any text is refused, never raised.
#   * A malformed stored password hash is refused.

require "spec_helper"
require "json"
require "base64"
require "openssl"
require "stringio"

RSpec.describe "Token handling" do
  secret = "token-handling-secret-0123456789abcdef"
  api_key = "A" * 40

  let(:tmp_dir) { Dir.mktmpdir("tina4_token_handling") }
  let(:app) { Tina4::RackApp.new(root_dir: tmp_dir) }

  before(:each) do
    Tina4::Router.clear!
    @saved_env = %w[TINA4_SECRET TINA4_API_KEY TINA4_TOKEN_LIMIT TINA4_TOKEN_EXPIRES_IN].to_h { |k| [k, ENV[k]] }
    ENV["TINA4_SECRET"] = secret
    ENV["TINA4_API_KEY"] = api_key
    ENV.delete("TINA4_TOKEN_LIMIT")
    ENV.delete("TINA4_TOKEN_EXPIRES_IN")
    Tina4::Auth.instance_variable_set(:@private_key, nil)
    Tina4::Auth.instance_variable_set(:@public_key, nil)
    Tina4::Auth.instance_variable_set(:@keys_dir, File.join(tmp_dir, ".keys"))

    Tina4::Router.get("/tok/secure") { |req, res| res.json({ user: req.user }) }.secure
    Tina4::Router.post("/tok/write") { |req, res| res.json({ user: req.user }) }
    Tina4::Router.get("/tok/admin") { |req, res| res.json({ user: req.user }) }.secure.role("admin")
    Tina4::Router.get("/tok/login") do |req, res|
      req.session.set("token", Tina4::Auth.get_token({ "sub" => "u1" }))
      res.json({ ok: true })
    end
    Tina4::Router.get("/tok/sso-login") do |req, res|
      # A live provider-verified identity, as the SSO callback stores it.
      req.session.set("_tina4_sso", { "identity" => { "issuer" => "https://id.test", "subject" => "s1" }, "expires_at" => 0 })
      res.json({ ok: true })
    end
  end

  after(:each) do
    Tina4::Router.clear!
    @saved_env.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    Tina4::Auth.instance_variable_set(:@keys_dir, nil)
    FileUtils.rm_rf(tmp_dir)
  end

  def call(method, path, headers: {}, body: nil)
    env = { "REQUEST_METHOD" => method, "PATH_INFO" => path, "QUERY_STRING" => "", "HTTP_HOST" => "localhost",
            "SERVER_NAME" => "localhost", "SERVER_PORT" => "7147", "REMOTE_ADDR" => "127.0.0.1",
            "rack.input" => StringIO.new(body ? JSON.generate(body) : ""), "HTTP_ACCEPT" => "application/json" }
    env["CONTENT_TYPE"] = "application/json" if body
    headers.each { |k, v| env["HTTP_#{k.upcase.tr('-', '_')}"] = v }
    app.call(env)
  end

  def bearer(token) = { "AUTHORIZATION" => "Bearer #{token}" }

  def session_cookie(path = "/tok/login")
    _status, headers, _body = call("GET", path)
    Array(headers["set-cookie"] || headers["Set-Cookie"]).join("
").split("
").first.to_s.split(";").first
  end

  def expired_form_token
    minted_at = Time.now - 3600
    allow(Time).to receive(:now).and_return(minted_at)
    token = Tina4::Auth.get_token({ "type" => "form", "nonce" => "n" }, expires_in: 1)
    allow(Time).to receive(:now).and_call_original
    token
  end

  def claims(token)
    part = token.split(".")[1]
    JSON.parse(Base64.urlsafe_decode64(part + "=" * (-part.length % 4)))
  end

  def lifetime(token)
    c = claims(token)
    c.key?("exp") ? c["exp"] - c["iat"] : nil
  end

  def form_token
    Tina4::Frond.new.render_string("{{ form_token_value() }}", {})
  end

  define_method(:sign) do |payload_json|
    b64 = ->(s) { Base64.urlsafe_encode64(s, padding: false) }
    input = b64.call('{"alg":"HS256","typ":"JWT"}') + "." + b64.call(payload_json)
    input + "." + b64.call(OpenSSL::HMAC.digest("SHA256", secret, input))
  end

  # ── API key as Bearer ──────────────────────────────────────────

  it "opens a secured route for the API key as Bearer with no user attached" do
    status, _h, body = call("GET", "/tok/secure", headers: bearer(api_key))
    expect(status).to eq(200)
    expect(JSON.parse(body.join)).to eq({ "user" => nil })
    expect(call("POST", "/tok/write", headers: bearer(api_key))[0]).to eq(200)
  end

  it "forbids the API key on a role-guarded route" do
    expect(call("GET", "/tok/admin", headers: bearer(api_key))[0]).to eq(403)
  end

  it "does not accept the API key from the body formToken field" do
    expect(call("POST", "/tok/write", body: { formToken: api_key })[0]).to eq(401)
  end

  # ── A failed Bearer is a 401; a failed body token is skipped ───

  it "answers 401 for an invalid Bearer even with a valid session" do
    cookie = session_cookie
    expect(call("POST", "/tok/write", headers: { "COOKIE" => cookie })[0]).to eq(200)
    expect(call("POST", "/tok/write", headers: bearer("not-a-token").merge("COOKIE" => cookie))[0]).to eq(401)
  end

  it "answers 401 for an invalid Bearer even with a live SSO session" do
    cookie = session_cookie("/tok/sso-login")
    expect(call("POST", "/tok/write", headers: { "COOKIE" => cookie })[0]).to eq(200)
    expect(call("POST", "/tok/write", headers: bearer("not-a-token").merge("COOKIE" => cookie))[0]).to eq(401)
  end

  it "falls through to the session past an expired form token in the body" do
    cookie = session_cookie
    token = expired_form_token
    expect(Tina4::Auth.valid_token(token)).to be_nil
    expect(call("POST", "/tok/write", headers: { "COOKIE" => cookie }, body: { formToken: token })[0]).to eq(200)
  end

  it "falls through to the session past an invalid body token" do
    cookie = session_cookie
    expect(call("POST", "/tok/write", headers: { "COOKIE" => cookie }, body: { formToken: "not-a-token" })[0]).to eq(200)
  end

  it "still answers 401 for an invalid body token alone" do
    expect(call("POST", "/tok/write", body: { formToken: "not-a-token" })[0]).to eq(401)
  end

  # ── One lifetime rule for every helper ─────────────────────────

  %w[TINA4_TOKEN_EXPIRES_IN TINA4_TOKEN_LIMIT].each do |name|
    it "honours #{name} in every mint helper" do
      ENV[name] = "5"
      p = { "sub" => "u1" }
      expect(lifetime(Tina4::Auth.get_token(p))).to eq(300)
      expect(lifetime(Tina4::Auth.get_token(p, secret: secret))).to eq(300)
      expect(lifetime(Tina4::Auth.refresh_token(Tina4::Auth.get_token(p)))).to eq(300)
      expect(lifetime(form_token)).to eq(300)
    end
  end

  it "prefers TINA4_TOKEN_EXPIRES_IN over TINA4_TOKEN_LIMIT" do
    ENV["TINA4_TOKEN_EXPIRES_IN"] = "5"
    ENV["TINA4_TOKEN_LIMIT"] = "7"
    expect(lifetime(Tina4::Auth.get_token({ "sub" => "u1" }))).to eq(300)
  end

  it "still lets an explicit lifetime win" do
    ENV["TINA4_TOKEN_EXPIRES_IN"] = "5"
    expect(lifetime(Tina4::Auth.get_token({ "sub" => "u1" }, expires_in: 2))).to eq(120)
    expect(lifetime(Tina4::Auth.refresh_token(Tina4::Auth.get_token({ "sub" => "u1" }), expires_in: 2))).to eq(120)
  end

  %w[0 -5 abc 1.5 5x].each do |value|
    it "falls back to 60 minutes for a lifetime setting of #{value.inspect}" do
      ENV["TINA4_TOKEN_LIMIT"] = value
      expect(lifetime(Tina4::Auth.get_token({ "sub" => "u1" }))).to eq(3600)
      ft = form_token
      expect(lifetime(ft)).to eq(3600)
      expect(Tina4::Auth.valid_token(ft)).not_to be_nil
    end
  end

  [0, -1].each do |value|
    it "gives a token minted with a lifetime of #{value} the configured default lifetime" do
      expect(lifetime(Tina4::Auth.get_token({ "sub" => "u1" }, expires_in: value))).to eq(3600)
      ENV["TINA4_TOKEN_EXPIRES_IN"] = "5"
      expect(lifetime(Tina4::Auth.get_token({ "sub" => "u1" }, expires_in: value))).to eq(300)
      expect(lifetime(Tina4::Auth.refresh_token(Tina4::Auth.get_token({ "sub" => "u1" }), expires_in: value))).to eq(300)
    end
  end

  # ── Only a JSON object is a payload ────────────────────────────

  ['[1,2]', '[]', '"x"', '5', 'null', 'true'].each do |payload_json|
    it "refuses a token whose payload is #{payload_json}" do
      token = sign(payload_json)
      expect(Tina4::Auth.valid_token(token)).to be_nil
      expect(Tina4::Auth.refresh_token(token)).to be_nil
      expect(call("GET", "/tok/secure", headers: bearer(token))[0]).to eq(401)
    end
  end

  it "still verifies an object payload" do
    expect(Tina4::Auth.valid_token(sign('{"sub":"u1"}'))).to eq({ "sub" => "u1" })
  end

  # ── FreshToken never outlives the presented token ──────────────

  it "keeps the expiry of the token a FreshToken replaces" do
    token = Tina4::Auth.get_token({ "sub" => "u1", "role" => "admin" }, expires_in: 1)
    original_exp = claims(token)["exp"]
    3.times do
      status, headers, _body = call("POST", "/tok/write", body: { formToken: token })
      expect(status).to eq(200)
      token = headers["FreshToken"]
      expect(token).to be_a(String)
      expect(claims(token)["exp"]).to be <= original_exp
    end
  end

  # ── API key comparison ─────────────────────────────────────────

  ["café", "#{'A' * 39}é", "", "\x00"].each do |value|
    it "refuses #{value.inspect} as the API key without raising" do
      ENV["TINA4_API_KEY"] = "A" * 40
      expect(Tina4::Auth.validate_api_key(value)).to be(false)
      expect(Tina4::Auth.authenticate_request({ "Authorization" => "Bearer #{value}" })).to be_nil
    end
  end

  it "answers 401, not 500, for a non-ASCII Bearer value of the key's length" do
    ENV["TINA4_API_KEY"] = "AAAA"
    expect(call("POST", "/tok/write", headers: bearer("AAAé"))[0]).to eq(401)
  end

  it "still accepts the key, including a non-ASCII one" do
    expect(Tina4::Auth.validate_api_key(api_key)).to be(true)
    expect(Tina4::Auth.validate_api_key("clé-ü", expected: "clé-ü")).to be(true)
  end

  # ── Malformed stored password hash ─────────────────────────────

  ["0", "-5", "abc", "", "1000x", " 1000", "+1000"].each do |iterations|
    it "refuses a stored hash whose iteration count is #{iterations.inspect}" do
      salt = "aabbccddeeff00112233445566778899"
      good = Tina4::Auth.hash_password("secret123", salt, 1000)
      tail = good.split("$")[3]
      expect(Tina4::Auth.check_password("secret123", good)).to be(true)
      expect(Tina4::Auth.check_password("secret123", "pbkdf2_sha256$#{iterations}$#{salt}$#{tail}")).to be(false)
    end
  end
end
