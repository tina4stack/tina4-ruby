# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# SSO sign-in, identity choice and sign-out, through the mounted /auth routes.
#
# NO DOUBLES: a real OpenID provider (discovery, JWKS, token, introspection,
# UserInfo and end-session) runs on a loopback TCPServer inside this spec, its
# RSA keys are generated here, every ID token carries a real signature, and every
# request goes through Tina4::TestClient into the real RackApp, auth gate and
# file Session.

require "spec_helper"
require "openssl"
require "socket"
require "tmpdir"
require "uri"

RSpec.describe "SSO sign-in checks through the mounted routes" do
  client_id = "client-1"
  subject_id = "subject-1"
  b64 = ->(raw) { Tina4::Base64.urlsafe_encode64(raw, padding: false) }
  keys = %w[k1 k2].to_h do |kid|
    private_key = OpenSSL::PKey::RSA.generate(2048)
    jwk = { "kty" => "RSA", "kid" => kid, "use" => "sig", "alg" => "RS256",
            "n" => b64.call(private_key.n.to_s(2)), "e" => b64.call(private_key.e.to_s(2)) }
    [kid, { private: private_key, jwk: jwk }]
  end

  provider_class = Class.new do
    attr_accessor :id_token, :expires_in, :published
    attr_reader :issuer, :jwks_fetches

    def initialize(client_id, subject_id)
      @client_id = client_id
      @subject_id = subject_id
      @server = TCPServer.new("127.0.0.1", 0)
      @issuer = "http://127.0.0.1:#{@server.addr[1]}"
      @jwks_fetches = 0
      @expires_in = 3600
      @thread = Thread.new do
        loop { Thread.new(@server.accept) { |socket| handle(socket) } }
      rescue IOError, Errno::EBADF
        nil
      end
    end

    def stop
      @server.close
      @thread.join(1)
    rescue IOError, Errno::EBADF
      nil
    end

    private

    def respond(path)
      case path
      when "/.well-known/openid-configuration"
        { "issuer" => @issuer, "authorization_endpoint" => "#{@issuer}/authorize",
          "token_endpoint" => "#{@issuer}/token", "introspection_endpoint" => "#{@issuer}/introspect",
          "userinfo_endpoint" => "#{@issuer}/userinfo", "jwks_uri" => "#{@issuer}/jwks",
          "end_session_endpoint" => "#{@issuer}/logout" }
      when "/jwks"
        @jwks_fetches += 1
        { "keys" => @published }
      when "/userinfo" then { "sub" => @subject_id, "email" => "ada@example.test" }
      when "/introspect"
        { "active" => true, "iss" => @issuer, "client_id" => @client_id, "sub" => @subject_id,
          "preferred_username" => "ada" }
      when "/token"
        tokens = { "access_token" => "AT-1", "refresh_token" => "RT-SECRET-1", "token_type" => "Bearer",
                   "id_token" => @id_token }
        tokens["expires_in"] = @expires_in unless @expires_in.nil?
        tokens
      end
    end

    def handle(socket)
      request_line = socket.gets.to_s
      length = 0
      while (line = socket.gets) && line != "\r\n"
        name, value = line.split(":", 2)
        length = value.to_i if name.casecmp?("content-length")
      end
      socket.read(length) if length.positive?
      body = respond(request_line.split[1].to_s.split("?").first)
      payload = body.nil? ? "{}" : JSON.generate(body)
      status = body.nil? ? "404 Not Found" : "200 OK"
      socket.write("HTTP/1.1 #{status}\r\nContent-Type: application/json\r\nContent-Length: #{payload.bytesize}\r\nConnection: close\r\n\r\n#{payload}")
    rescue StandardError
      nil
    ensure
      socket.close rescue nil
    end
  end

  let(:client) { Tina4::TestClient.new }

  before(:each) do
    @saved_env = ENV.to_h.select { |key, _| key.start_with?("TINA4_") }
    %w[TINA4_SSO_VERIFY TINA4_SSO_POST_LOGOUT_REDIRECT_URI TINA4_SSO_CLOCK_SKEW TINA4_SSO_SCOPES
       TINA4_SSO_CLAIM_MAP TINA4_API_KEY TINA4_CSRF].each { |key| ENV.delete(key) }
    @dir = Dir.mktmpdir("tina4-sso-signin")
    @provider = provider_class.new(client_id, subject_id)
    @provider.published = [keys["k1"][:jwk]]
    ENV["TINA4_SECRET"] = "k" * 48
    ENV["TINA4_SESSION_BACKEND"] = "file"
    ENV["TINA4_SESSION_PATH"] = File.join(@dir, "sessions")
    ENV["TINA4_SSO_ISSUER"] = @provider.issuer
    ENV["TINA4_SSO_CLIENT_ID"] = client_id
    ENV["TINA4_SSO_CLIENT_SECRET"] = "s3cret"
    ENV["TINA4_SSO_REDIRECT_URI"] = "http://127.0.0.1:7145/auth/callback"
    Tina4::Router.clear!
    Tina4::Sso.instance_variable_set(:@mounted, false)
    Tina4::Router.get("/me") { |request, response| response.json({ user: request.user }) }.secure
    expect(Tina4::Sso.mount_configured).to be(true)
  end

  after(:each) do
    Tina4::Router.clear!
    Tina4::Sso.instance_variable_set(:@mounted, false)
    @provider.stop
    ENV.keys.select { |key| key.start_with?("TINA4_") }.each { |key| ENV.delete(key) }
    @saved_env.each { |key, value| ENV[key] = value }
    FileUtils.rm_rf(@dir)
  end

  define_method(:claims) do |nonce, overrides = {}|
    now = Time.now.to_i
    { "iss" => @provider.issuer, "aud" => client_id, "sub" => subject_id, "exp" => now + 300,
      "iat" => now, "nonce" => nonce }.merge(overrides).compact
  end

  define_method(:sign) do |payload, key: "k1", kid: "k1", alg: "RS256"|
    input = "#{b64.call(JSON.generate("alg" => alg, "typ" => "JWT", "kid" => kid))}.#{b64.call(JSON.generate(payload))}"
    signature = alg == "RS256" ? keys[key][:private].sign(OpenSSL::Digest.new("SHA256"), input) : ""
    "#{input}.#{b64.call(signature)}"
  end

  def cookie_of(response, old = nil)
    line = response.get_all("set-cookie").find { |value| value.start_with?("#{Tina4::Session.cookie_name}=") }
    line ? { "Cookie" => line.split(";").first } : old
  end

  def start
    response = client.get("/auth/login")
    query = URI.decode_www_form(URI(response.headers["location"]).query).to_h
    [cookie_of(response), query["state"], query["nonce"]]
  end

  def sign_in(token = nil)
    cookie, state, nonce = start
    @provider.id_token = token ? token.call(nonce) : sign(claims(nonce))
    response = client.get("/auth/callback?code=abc&state=#{state}", headers: cookie)
    [response, cookie_of(response, cookie)]
  end

  def stored_records
    Dir.glob(File.join(@dir, "sessions", "*")).count { |file| File.file?(file) && File.read(file).include?("RT-SECRET-1") }
  end

  def query_of(location)
    URI.decode_www_form(URI(location).query.to_s).to_h
  end

  # ── the ID token is verified in the default (introspection) mode ───────────

  it "introspection mode accepts a properly signed id token" do
    response, cookie = sign_in
    expect(response.status).to eq(302), response.body
    expect(client.get("/me", headers: cookie).json["user"]["subject"]).to eq(subject_id)
  end

  {
    "unsigned" => [->(t, n) { t.sign(t.claims(n), alg: "none") }, "algorithm is not allowed"],
    "signed by an unpublished key" => [->(t, n) { t.sign(t.claims(n), key: "k2") }, "signature is invalid"],
    "from another issuer" => [->(t, n) { t.sign(t.claims(n, "iss" => "https://issuer.invalid")) }, "issuer mismatch"],
    "for another audience" => [->(t, n) { t.sign(t.claims(n, "aud" => "another-app")) }, "audience mismatch"],
    "for another authorized party" => [->(t, n) { t.sign(t.claims(n, "azp" => "another-app")) }, "authorized party"],
    "long expired" => [->(t, n) { t.sign(t.claims(n, "exp" => 1)) }, "has expired"],
    "issued in the future" => [->(t, n) { t.sign(t.claims(n, "iat" => Time.now.to_i + 600)) }, "issued in the future"],
    "without iat" => [->(t, n) { t.sign(t.claims(n, "iat" => nil)) }, "iat is missing or invalid"],
    "without a subject" => [->(t, n) { t.sign(t.claims(n, "sub" => nil)) }, "no subject"],
    "for another subject" => [->(t, n) { t.sign(t.claims(n, "sub" => "someone-else")) }, "subject does not match"]
  }.each do |label, (make, error)|
    it "introspection mode refuses an id token #{label}" do
      response, cookie = sign_in(->(nonce) { make.call(self, nonce) })
      expect(response.status).to eq(400), "#{label}: #{response.status} #{response.body}"
      expect(response.json["message"]).to include(error)
      expect(client.get("/me", headers: cookie).status).to eq(401)
    end
  end

  it "introspection mode refetches the key set for an unknown kid" do
    response, = sign_in
    expect(response.status).to eq(302), response.body
    expect(@provider.jwks_fetches).to eq(1)
    @provider.published = [keys["k2"][:jwk]]
    response, = sign_in(->(nonce) { sign(claims(nonce), key: "k2", kid: "k2") })
    expect(response.status).to eq(302), response.body
    expect(@provider.jwks_fetches).to eq(2)
    response, = sign_in(->(nonce) { sign(claims(nonce), key: "k2", kid: "k2") })
    expect(response.status).to eq(302), response.body
    expect(@provider.jwks_fetches).to eq(2), "a known kid is served from the cache"
  end

  # ── the callback state ─────────────────────────────────────────────────────

  it "a wrong state leaves the pending sign-in in place" do
    cookie, state, nonce = start
    @provider.id_token = sign(claims(nonce))
    expect(client.get("/auth/callback?code=abc&state=wrong-state", headers: cookie).status).to eq(400)
    right = client.get("/auth/callback?code=abc&state=#{state}", headers: cookie)
    expect(right.status).to eq(302), right.body
    again = client.get("/auth/callback?code=abc&state=#{state}", headers: cookie_of(right, cookie))
    expect(again.status).to eq(400), "a matching state is still single-use"
  end

  ["caf%C3%A9", "%00", "a" * 5000].each do |state|
    it "an unusual state (#{state[0, 12]}) is refused with 400" do
      cookie, = start
      response = client.get("/auth/callback?code=abc&state=#{state}", headers: cookie)
      expect(response.status).to eq(400), response.body
      expect(response.json["error"]).to eq("SSO_CALLBACK_FAILED")
    end
  end

  # ── a token and a live SSO session on one request: the token decides ───────

  it "a valid token decides the identity over a live SSO session" do
    response, cookie = sign_in
    expect(response.status).to eq(302), response.body
    other = Tina4::Auth.get_token({ "sub" => "someone-else" })
    me = client.get("/me", headers: cookie.merge("Authorization" => "Bearer #{other}"))
    expect(me.status).to eq(200), me.body
    expect(me.json["user"]["sub"]).to eq("someone-else")
    expect(me.json["user"]).not_to have_key("subject")
    expect(client.get("/me", headers: cookie).json["user"]["subject"]).to eq(subject_id)
  end

  it "an invalid token is refused even with a live SSO session" do
    _, cookie = sign_in
    expect(client.get("/me", headers: cookie.merge("Authorization" => "Bearer not-a-token")).status).to eq(401)
  end

  # ── sign-out ───────────────────────────────────────────────────────────────

  it "sign-out sends the provider an absolute return address" do
    _, cookie = sign_in
    response = client.post("/auth/logout", json: {}, headers: cookie)
    expect(response.status).to eq(302), response.body
    expect(query_of(response.headers["location"])["post_logout_redirect_uri"]).to eq("http://127.0.0.1:7145/")
  end

  it "the sign-out return address keeps the local path" do
    _, cookie = sign_in
    response = client.post("/auth/logout?return_to=/bye", json: {}, headers: cookie)
    expect(query_of(response.headers["location"])["post_logout_redirect_uri"]).to eq("http://127.0.0.1:7145/bye")
  end

  it "sign-out works after the provider token lifetime and clears the provider's tokens" do
    @provider.expires_in = 1
    response, cookie = sign_in
    expect(response.status).to eq(302), response.body
    expect(client.get("/me", headers: cookie).status).to eq(200)
    expect(stored_records).to eq(1)
    sleep 1.5
    expect(client.get("/me", headers: cookie).status).to eq(401)
    response = client.post("/auth/logout", json: {}, headers: cookie)
    expect(response.status).to eq(302), response.body
    expect(stored_records).to eq(0), "the provider's tokens must leave the session store"
  end

  it "sign-out without a session still answers" do
    response = client.post("/auth/logout", json: {})
    expect(response.status).to eq(302), response.body
  end
end
