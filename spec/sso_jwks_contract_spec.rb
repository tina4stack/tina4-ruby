# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# ADR-0114: SSO verifies the ID token against the provider's JWKS (tina4-nodejs#230).
#
# Runs spec/fixtures/sso_jwks_contract.json, the same executable fixture the other
# three frameworks run. NO DOUBLES: real RSA and EC keys are generated with
# OpenSSL, the discovery document, JWKS, token and UserInfo endpoints are served
# by a real TCPServer speaking HTTP on a loopback socket, every token carries a
# real signature, and the Tina4 Session is a real file Session.
#
# Sso delegates the verification to Tina4::JwksVerifier (lib/tina4/sso_jwks.rb), so
# this spec is that class's test: every case below runs through JwksVerifier#verify.

require "spec_helper"
require "openssl"
require "socket"
require "tmpdir"

RSpec.describe "ADR-0114 SSO JWKS verification" do
  contract = JSON.parse(File.read(File.expand_path("fixtures/sso_jwks_contract.json", __dir__)))
  config = contract["configuration"]
  cases_of = ->(id) { contract["invariants"].find { |inv| inv["id"] == id }["cases"] }

  # Every fixture case this suite runs, by name. Pinned here so the contract audit
  # finds each name in this file, and so a case added to (or dropped from) the
  # fixture fails this suite instead of silently going unrun.
  case_names = [
    "jwks mode needs no client secret or introspection endpoint",
    "discovery without jwks uri fails",
    "negative clock skew fails configuration",
    "negative jwks max age fails configuration",
    "rs256 token from a published key is accepted",
    "es256 token from a published key is accepted",
    "token naming an unpublished kid is rejected",
    "token without a kid is accepted when exactly one published key fits",
    "token without a kid is rejected when several published keys fit",
    "published key without a kid verifies a token without a kid",
    "tampered payload is rejected",
    "token signed by an unpublished key under a published kid is rejected",
    "encryption key cannot verify a token",
    "key published for another algorithm cannot verify a token",
    "alg none is rejected",
    "hs256 signed with the public key is rejected",
    "token without a subject is rejected",
    "wrong issuer is rejected",
    "wrong audience is rejected",
    "audience list containing the client is accepted",
    "authorized party mismatch is rejected",
    "token expired beyond the clock skew is rejected",
    "token expired within the clock skew is accepted",
    "token not yet valid is rejected",
    "token without exp is rejected",
    "token with a non numeric exp is rejected",
    "nonce mismatch is rejected",
    "userinfo for another subject is rejected",
    "key rotation refetches once and then serves from the cache",
    "unknown kid refetches at most once",
    "a removed key stops verifying once the cache is older than the max age",
    "refresh with a new id token updates the identity",
    "refresh id token for another subject clears sso",
    "refresh with a forged id token clears sso",
    "refresh without an id token keeps the identity",
    "introspection userinfo for the same subject is merged",
    "introspection userinfo for another subject is rejected",
    "introspection without a subject takes the userinfo subject",
    "introspection refresh with userinfo for another subject clears sso"
  ]
  python_only = ["jwks without cryptography fails configuration"]

  b64 = ->(raw) { Tina4::Base64.urlsafe_encode64(raw, padding: false) }

  keys = contract["keys"].to_h do |name, spec|
    if spec["kty"] == "RSA"
      private_key = OpenSSL::PKey::RSA.generate(spec["bits"])
      jwk = { "kty" => "RSA", "n" => b64.call(private_key.n.to_s(2)), "e" => b64.call(private_key.e.to_s(2)) }
    else
      private_key = OpenSSL::PKey::EC.generate("prime256v1")
      point = private_key.public_key.to_bn.to_s(2)
      jwk = { "kty" => "EC", "crv" => "P-256", "x" => b64.call(point[1, 32]), "y" => b64.call(point[33, 32]) }
    end
    [name, { private: private_key, jwk: jwk.merge(spec["jwk"]) }]
  end

  # A real OIDC provider: discovery, JWKS, token and UserInfo over real HTTP.
  provider_class = Class.new do
    # +introspection+ set to a response switches the provider into introspection mode.
    attr_accessor :id_token, :userinfo, :with_jwks_uri, :introspection
    attr_reader :issuer, :jwks_fetches

    def initialize(contract, keys)
      @contract = contract
      @keys = keys
      @server = TCPServer.new("127.0.0.1", 0)
      @issuer = "http://127.0.0.1:#{@server.addr[1]}"
      @jwks_fetches = 0
      @with_jwks_uri = true
      @id_token = nil
      @userinfo = contract["userinfo"]
      publish(contract["keys"].select { |_, spec| spec["published"] }.keys)
      @thread = Thread.new { serve }
    end

    def publish(names)
      @published = names.map { |name| @keys[name][:jwk] }
    end

    def stop
      @server.close
      @thread.join(1)
    rescue IOError, Errno::EBADF
      nil
    end

    private

    def serve
      loop { handle(@server.accept) }
    rescue IOError, Errno::EBADF
      nil
    end

    def respond(path)
      case path
      when "/.well-known/openid-configuration"
        document = { "issuer" => @issuer, "authorization_endpoint" => "#{@issuer}/authorize",
                     "token_endpoint" => "#{@issuer}/token", "userinfo_endpoint" => "#{@issuer}/userinfo" }
        document["jwks_uri"] = "#{@issuer}/jwks" if @with_jwks_uri
        document["introspection_endpoint"] = "#{@issuer}/introspect" if @introspection
        document
      when "/jwks"
        @jwks_fetches += 1
        { "keys" => @published }
      when "/userinfo" then @userinfo
      when "/introspect" then @introspection
      when "/token"
        tokens = { "access_token" => "opaque-access-token", "token_type" => "Bearer",
                   "expires_in" => 300, "refresh_token" => "refresh-token" }
        tokens["id_token"] = @id_token unless @id_token.nil?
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
    ensure
      socket.close
    end
  end

  resolve = lambda do |value, issuer, nonce|
    next value.map { |item| resolve.call(item, issuer, nonce) } if value.is_a?(Array)
    next value unless value.is_a?(String)

    case value
    when "$issuer" then issuer
    when "$client_id" then config["client_id"]
    when "$nonce" then nonce
    else value.start_with?("$now") ? Time.now.to_i + value[4..].to_i : value
    end
  end

  # Build and REALLY sign an ID token from a fixture token spec.
  make_token = lambda do |spec, issuer, nonce|
    claims = contract["base_claims"].merge(spec.fetch("claims", {}))
    spec.fetch("remove", []).each { |name| claims.delete(name) }
    claims = claims.transform_values { |value| resolve.call(value, issuer, nonce) }
    header = { "alg" => spec["alg"], "typ" => "JWT" }
    header["kid"] = spec["kid"] unless spec["kid"].nil?
    input = "#{b64.call(JSON.generate(header))}.#{b64.call(JSON.generate(claims))}"
    signature = case spec["alg"]
                when "RS256" then keys[spec["key"]][:private].sign("SHA256", input)
                when "ES256"
                  der = keys[spec["key"]][:private].sign("SHA256", input)
                  OpenSSL::ASN1.decode(der).value.map { |number| number.value.to_s(2).rjust(32, "\0") }.join
                when "HS256" then OpenSSL::HMAC.digest("SHA256", keys[spec["hmac_secret_from"]][:private].public_to_pem, input)
                else ""
                end
    input = "#{input.split('.').first}.#{b64.call(JSON.generate(claims.merge('sub' => 'attacker')))}" if spec["tamper"] == "payload"
    "#{input}.#{b64.call(signature)}"
  end

  around do |example|
    saved = ENV.to_h.slice("TINA4_SSO_CLIENT_SECRET", "TINA4_SSO_CLOCK_SKEW", "TINA4_SSO_JWKS_MAX_AGE")
    saved.each_key { |key| ENV.delete(key) }
    @provider = provider_class.new(contract, keys)
    @sessions = Dir.mktmpdir("tina4-sso-jwks-")
    example.run
  ensure
    @provider&.stop
    FileUtils.rm_rf(@sessions) if @sessions
    saved&.each { |key, value| ENV[key] = value }
  end

  # A fresh Sso for a case: jwks by default, introspection (with its secret) when the case says so.
  define_method(:make_sso) do |overrides = {}, test_case = {}|
    options = { verify: test_case.fetch("verify", config["verify"]), claim_map: config["claim_map"] }
    if options[:verify] == "introspection"
      options[:client_secret] = "tina4-secret"
      response = contract["introspection_response"].except(*test_case.fetch("remove_introspection", []))
      @provider.introspection = response.transform_values { |value| resolve.call(value, @provider.issuer, nil) }
    end
    options[:jwks_max_age] = test_case.dig("options", "jwks_max_age") if test_case.dig("options", "jwks_max_age")
    Tina4::Sso.new({ issuer: @provider.issuer, client_id: config["client_id"], redirect_uri: config["redirect_uri"] }
                     .merge(options).merge(overrides))
  end

  define_method(:real_session) do
    Tina4::Session.new({}, handler: :file, handler_options: { dir: Dir.mktmpdir("s-", @sessions) })
  end

  # login() then callback() through the real provider; returns [result or SsoError, session].
  define_method(:sign_in) do |sso, spec, userinfo = nil|
    session = real_session
    query = URI.decode_www_form(URI(sso.login(session, "/dashboard")).query).to_h
    @provider.id_token = make_token.call(spec, @provider.issuer, query["nonce"])
    @provider.userinfo = contract["userinfo"].merge(userinfo || {})
    [sso.callback(session, { "state" => query["state"], "code" => "code-1" }), session]
  rescue Tina4::SsoError => e
    [e, session]
  end

  define_method(:expect_outcome) do |sso, step, userinfo = nil|
    @provider.publish(step["publish"]) if step["publish"]
    result, session = sign_in(sso, step["token"], userinfo)
    if step["expect"] == "accept"
      expect(result).to be_a(Hash), (result.is_a?(Exception) ? result.message : "")
      expect(result.dig("identity", "issuer")).to eq(@provider.issuer)
      contract["accepted_identity"].each { |key, value| expect(result.dig("identity", key)).to eq(value), key }
      expect(session.get(Tina4::Sso::SESSION_KEY)["identity"]).to eq(result["identity"])
    else
      expect(result).to be_a(Tina4::SsoError), "expected SsoError (#{step['error']})"
      expect(result.message).to include(step["error"])
      expect(session.get(Tina4::Sso::SESSION_KEY)).to be_nil, "a rejected token must create no identity"
    end
    session
  end

  it "runs exactly the fixture's cases" do
    expect(contract["adr"]).to eq("ADR-0114")
    names = contract["invariants"].flat_map { |inv| inv["cases"].map { |c| c["name"] } } - python_only
    expect(names).to eq(case_names)
  end

  it "jwks mode needs no client secret or introspection endpoint" do
    sso = make_sso
    expect(sso.client_secret).to be_nil
    metadata = sso.discover
    expect(metadata).not_to have_key("introspection_endpoint")
    expect(metadata["jwks_uri"]).not_to be_empty
    expect_outcome(sso, cases_of.call("id-token-signature-verifies-against-published-keys").first)
  end

  it "discovery without jwks uri fails" do
    @provider.with_jwks_uri = false
    expect { make_sso.discover }.to raise_error(Tina4::SsoError, /jwks_uri/)
  end

  it "negative clock skew fails configuration" do
    expect(make_sso.clock_skew).to eq(config["clock_skew"])
    expect { make_sso(clock_skew: -1) }.to raise_error(Tina4::SsoError, /TINA4_SSO_CLOCK_SKEW/)
  end

  it "negative jwks max age fails configuration" do
    expect(make_sso.jwks_max_age).to eq(config["jwks_max_age"])
    expect { make_sso(jwks_max_age: -1) }.to raise_error(Tina4::SsoError, /TINA4_SSO_JWKS_MAX_AGE/)
  end

  %w[id-token-signature-verifies-against-published-keys id-token-algorithm-is-pinned id-token-claims-are-strict
     userinfo-subject-must-match-the-verified-token].each do |id|
    cases_of.call(id).reject { |c| c["refresh_userinfo"] }.each do |test_case|
      it test_case["name"] do
        expect_outcome(make_sso({}, test_case), test_case, test_case["userinfo"])
      end
    end
  end

  cases_of.call("userinfo-subject-must-match-the-verified-token").select { |c| c["refresh_userinfo"] }.each do |test_case|
    it test_case["name"] do
      sso = make_sso({}, test_case)
      session = expect_outcome(sso, test_case.merge("expect" => "accept"))
      @provider.userinfo = contract["userinfo"].merge(test_case["refresh_userinfo"])
      expect { sso.refresh(session) }.to raise_error(Tina4::SsoError, /#{Regexp.escape(test_case['error'])}/)
      expect(session.get(Tina4::Sso::SESSION_KEY)).to be_nil, "a failed refresh must clear SSO"
    end
  end

  cases_of.call("jwks-cache-refetches-sparingly-and-expires").each do |test_case|
    it test_case["name"] do
      sso = make_sso({}, test_case)
      test_case["steps"].each do |step|
        next @provider.publish(step["publish"]) if step["publish"]
        # Real wall-clock time: the cache max age is real time.
        next sleep(step["sleep_seconds"]) if step["sleep_seconds"]

        expect_outcome(sso, step)
        expect(@provider.jwks_fetches).to eq(step["jwks_fetches"]), step.to_s
      end
    end
  end

  cases_of.call("refresh-verifies-a-returned-id-token").each do |test_case|
    it test_case["name"] do
      sso = make_sso
      session = expect_outcome(sso, cases_of.call("id-token-signature-verifies-against-published-keys").first)
      spec = test_case["refresh_token"]
      @provider.id_token = spec.nil? ? nil : make_token.call(spec, @provider.issuer, nil)
      if test_case["expect"] == "accept"
        identity = sso.refresh(session)
        expect(identity["roles"]).to eq(test_case["expect_roles"])
        expect(session.get(Tina4::Sso::SESSION_KEY).dig("identity", "roles")).to eq(test_case["expect_roles"])
        expect(session.get(Tina4::Sso::SESSION_KEY)["access_token"]).to eq("opaque-access-token")
      else
        expect { sso.refresh(session) }.to raise_error(Tina4::SsoError, /#{Regexp.escape(test_case['error'])}/)
        expect(session.get(Tina4::Sso::SESSION_KEY)).to be_nil, "a failed refresh must clear SSO"
      end
    end
  end
end
