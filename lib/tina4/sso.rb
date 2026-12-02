# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require_relative "base64"
require "digest"
require "json"
require "net/http"
require "openssl"
require "securerandom"
require "uri"
require_relative "parse_json"

module Tina4
  class SsoError < StandardError; end

  # Provider-neutral, configuration-first OpenID Connect SSO.
  class Sso
    PENDING_KEY = "_tina4_sso_pending"
    SESSION_KEY = "_tina4_sso"

    # ADR-0114: jwks mode verifies the ID token locally. Only these algorithms are
    # accepted, each pinned to the key type (and curve) that may verify it. none,
    # HS* and everything else are refused before any key is touched.
    JWKS_ALGORITHMS = { "RS256" => ["RSA", nil], "ES256" => ["EC", "P-256"] }.freeze

    # At most one unknown-kid JWKS refetch per window (seconds), so a stream of
    # invented kids can never become a provider fetch per request.
    JWKS_REFETCH_COOLDOWN = 60

    # The stored SSO identity, only while it is live (ADR-0079 s5). +stored+ is
    # the reserved _tina4_sso session value. The identity needs an issuer and a
    # subject, and a numeric expires_at that is 0 (the provider gave no
    # lifetime) or still in the future.
    def self.live_session_identity(stored)
      return nil unless stored.is_a?(Hash)

      identity = stored["identity"]
      return nil unless identity.is_a?(Hash) && identity["issuer"] && identity["subject"]

      expires_at = stored.fetch("expires_at", 0)
      return nil unless expires_at.is_a?(Integer) || expires_at.is_a?(Float)
      return nil if expires_at.positive? && Time.now.to_i >= expires_at

      identity
    end

    # When the provider's access token lapses; 0 when it gave no lifetime.
    # Never "now", which is already in the past by the next request.
    def self.expires_at(tokens)
      lifetime = tokens.fetch("expires_in", 0).to_i
      lifetime.positive? ? Time.now.to_i + lifetime : 0
    end
    attr_reader :issuer, :client_id, :client_secret, :redirect_uri, :scopes,
                :verify, :post_logout_redirect_uri, :claim_map, :clock_skew
    @mounted = false

    # TINA4_SSO_CLOCK_SKEW: seconds of leeway on ID-token exp/nbf, a non-negative integer (default 60).
    def self.parse_clock_skew(raw)
      raw = raw.strip.to_i if raw.is_a?(String) && raw.strip.match?(/\A\d+\z/)
      raise SsoError, "TINA4_SSO_CLOCK_SKEW must be a non-negative integer" unless raw.is_a?(Integer) && raw >= 0

      raw
    end

    def initialize(options = {})
      @issuer = (options[:issuer] || ENV["TINA4_SSO_ISSUER"] || "").sub(%r{/$}, "")
      @client_id = options[:client_id] || ENV["TINA4_SSO_CLIENT_ID"] || ""
      @client_secret = options.key?(:client_secret) ? options[:client_secret] : ENV["TINA4_SSO_CLIENT_SECRET"]
      @redirect_uri = options[:redirect_uri] || ENV["TINA4_SSO_REDIRECT_URI"] || ""
      @scopes = options[:scopes] || json_env("TINA4_SSO_SCOPES", %w[openid profile email])
      @verify = (options[:verify] || ENV["TINA4_SSO_VERIFY"] || "introspection").downcase
      @post_logout_redirect_uri = options[:post_logout_redirect_uri] || ENV["TINA4_SSO_POST_LOGOUT_REDIRECT_URI"]
      @claim_map = options[:claim_map] || json_env("TINA4_SSO_CLAIM_MAP", {})
      @clock_skew = self.class.parse_clock_skew(options.key?(:clock_skew) ? options[:clock_skew] : (ENV["TINA4_SSO_CLOCK_SKEW"] || 60))
      @metadata = {}
      @jwks = nil
      @jwks_refetched_at = nil
      validate_config!
    end

    def self.from_issuer(options = {})
      new(options).tap(&:discover)
    end

    def self.configured?
      %w[TINA4_SSO_ISSUER TINA4_SSO_CLIENT_ID TINA4_SSO_REDIRECT_URI].all? { |key| !ENV[key].to_s.empty? }
    end

    def json_env(name, fallback)
      raw = ENV[name]
      raw.nil? || raw.empty? ? fallback : Tina4.parse_json(raw)
    rescue JSON::ParserError => e
      raise SsoError, "#{name} must be valid JSON", cause: e
    end

    def self.secure_url!(value, name)
      uri = URI.parse(value)
      raise SsoError, "#{name} must be an absolute URL" unless uri.absolute? && uri.host

      loopback = %w[localhost 127.0.0.1 ::1].include?(uri.host)
      raise SsoError, "#{name} must use HTTPS except on loopback" unless uri.scheme == "https" || (uri.scheme == "http" && loopback)
    rescue URI::InvalidURIError => e
      raise SsoError, "#{name} must be an absolute URL", cause: e
    end

    def validate_config!
      if @issuer.empty? || @client_id.empty? || @redirect_uri.empty?
        raise SsoError, "TINA4_SSO_ISSUER, TINA4_SSO_CLIENT_ID and TINA4_SSO_REDIRECT_URI are required"
      end
      self.class.secure_url!(@issuer, "issuer")
      self.class.secure_url!(@redirect_uri, "redirect URI")
      raise SsoError, "TINA4_SSO_VERIFY must be introspection or jwks" unless %w[introspection jwks].include?(@verify)
      raise SsoError, "introspection verification requires TINA4_SSO_CLIENT_SECRET" if @verify == "introspection" && @client_secret.to_s.empty?
      raise SsoError, "TINA4_SSO_SCOPES must be a list containing openid" unless @scopes.is_a?(Array) && @scopes.include?("openid")
    end

    def request_json(url, form: nil, bearer: nil, basic: false)
      uri = URI.parse(url)
      request = form ? Net::HTTP::Post.new(uri) : Net::HTTP::Get.new(uri)
      request["Accept"] = "application/json"
      request.set_form_data(form.transform_values(&:to_s)) if form
      request["Authorization"] = "Bearer #{bearer}" if bearer
      request.basic_auth(@client_id, @client_secret) if basic
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.verify_mode = OpenSSL::SSL::VERIFY_PEER if http.use_ssl?
      http.open_timeout = 10
      http.read_timeout = 10
      response = http.request(request)
      raise SsoError, "OIDC provider request failed" unless response.is_a?(Net::HTTPSuccess)
      result = Tina4.parse_json(response.body)
      raise SsoError, "OIDC provider returned a non-object response" unless result.is_a?(Hash)
      result
    rescue JSON::ParserError, IOError, SystemCallError, Timeout::Error => e
      raise SsoError, "OIDC provider request failed", cause: e
    end

    def discover(force = false)
      return @metadata.dup unless @metadata.empty? || force
      result = request_json("#{@issuer}/.well-known/openid-configuration")
      raise SsoError, "OIDC discovery issuer does not exactly match configuration" unless result["issuer"] == @issuer
      required = %w[authorization_endpoint token_endpoint]
      required << (@verify == "introspection" ? "introspection_endpoint" : "jwks_uri")
      required.each do |key|
        raise SsoError, "OIDC discovery is missing #{key}" if result[key].to_s.empty?
        self.class.secure_url!(result[key], key)
      end
      @metadata = result
      result.dup
    end

    def self.safe_return(value)
      return "/" if value.to_s.empty? || !value.start_with?("/") || value.start_with?("//") || value.include?("\\")
      value.each_byte.any? { |byte| byte < 32 } ? "/" : value
    end

    def session(value)
      value.is_a?(Tina4::Session) ? value : value&.session
    end

    def login(request_or_session, return_to = "/")
      current = session(request_or_session)
      raise SsoError, "SSO login requires a Tina4 Session" unless current
      state = SecureRandom.urlsafe_base64(32)
      nonce = SecureRandom.urlsafe_base64(32)
      verifier = SecureRandom.urlsafe_base64(64)
      challenge = Tina4::Base64.urlsafe_encode64(Digest::SHA256.digest(verifier), padding: false)
      current.set(PENDING_KEY, {
                    "state" => state, "nonce" => nonce, "verifier" => verifier,
                    "return_to" => self.class.safe_return(return_to), "created_at" => Time.now.to_i
                  })
      query = URI.encode_www_form(
        client_id: @client_id, redirect_uri: @redirect_uri, response_type: "code",
        scope: @scopes.join(" "), state: state, nonce: nonce,
        code_challenge: challenge, code_challenge_method: "S256"
      )
      "#{discover['authorization_endpoint']}?#{query}"
    end

    def self.secure_equal(left, right)
      a = left.to_s
      b = right.to_s
      a.bytesize == b.bytesize && OpenSSL.fixed_length_secure_compare(a, b)
    end

    def self.jwt_payload(token)
      part = token.split(".")[1].to_s
      Tina4.parse_json(Tina4::Base64.urlsafe_decode64(part.ljust((part.length + 3) / 4 * 4, "=")))
    rescue JSON::ParserError, ArgumentError
      raise SsoError, "provider returned an invalid ID token"
    end

    def introspect(access_token)
      result = request_json(discover["introspection_endpoint"],
                            form: { token: access_token, token_type_hint: "access_token" }, basic: true)
      unless result["active"] == true && result["iss"] == @issuer
        raise SsoError, "OIDC access token is inactive or has the wrong issuer"
      end
      audience = result["aud"] || result["client_id"]
      valid = audience.is_a?(Array) ? audience.include?(@client_id) : audience == @client_id
      valid ||= result["client_id"] == @client_id
      raise SsoError, "OIDC token audience mismatch" unless valid
      result
    end

    # Fetch the provider's key set and REPLACE the cache, so a removed key stops verifying.
    def load_jwks
      keys = request_json(discover["jwks_uri"])["keys"]
      raise SsoError, "OIDC JWKS is malformed" unless keys.is_a?(Array)

      @jwks = keys.each_with_object({}) { |key, cache| cache[key["kid"]] = key if key.is_a?(Hash) && key["kid"].is_a?(String) }
    end

    # The published JWK for kid: cached, with one refetch per cooldown for an unknown kid.
    def signing_key(kid)
      load_jwks if @jwks.nil?
      unless @jwks.key?(kid)
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        if @jwks_refetched_at.nil? || now - @jwks_refetched_at >= JWKS_REFETCH_COOLDOWN
          @jwks_refetched_at = now
          load_jwks
        end
      end
      @jwks.fetch(kid) { raise SsoError, "OIDC ID token signing key is unknown" }
    end

    def self.b64url(part)
      Tina4::Base64.urlsafe_decode64(part.to_s.dup)
    end

    def self.der_integer(bytes)
      OpenSSL::ASN1::Integer.new(OpenSSL::BN.new(bytes, 2))
    end

    # Import a JWK the algorithm may use; its own use/alg must agree. Only an
    # ASN.1 encoding of the public numbers: the crypto stays in OpenSSL.
    def self.public_key(jwk, alg)
      kty, crv = JWKS_ALGORITHMS[alg]
      if jwk["kty"] != kty || (crv && jwk["crv"] != crv) || jwk.fetch("use", "sig") != "sig" || jwk.fetch("alg", alg) != alg
        raise SsoError, "OIDC ID token signing key does not match its algorithm"
      end

      spki = if kty == "RSA"
               numbers = OpenSSL::ASN1::Sequence.new([der_integer(b64url(jwk["n"])), der_integer(b64url(jwk["e"]))])
               OpenSSL::ASN1::Sequence.new([
                 OpenSSL::ASN1::Sequence.new([OpenSSL::ASN1::ObjectId.new("rsaEncryption"), OpenSSL::ASN1::Null.new(nil)]),
                 OpenSSL::ASN1::BitString.new(numbers.to_der)
               ])
             else
               x = b64url(jwk["x"])
               y = b64url(jwk["y"])
               raise ArgumentError, "P-256 coordinates are 32 bytes" unless x.bytesize == 32 && y.bytesize == 32

               OpenSSL::ASN1::Sequence.new([
                 OpenSSL::ASN1::Sequence.new([OpenSSL::ASN1::ObjectId.new("id-ecPublicKey"), OpenSSL::ASN1::ObjectId.new("prime256v1")]),
                 OpenSSL::ASN1::BitString.new("\x04".b + x + y)
               ])
             end
      OpenSSL::PKey.read(spki.to_der)
    rescue ArgumentError, OpenSSL::PKey::PKeyError, OpenSSL::ASN1::ASN1Error, OpenSSL::BNError
      raise SsoError, "OIDC ID token signing key is malformed"
    end

    # Verify an ID token's signature against the JWKS, then its claims (ADR-0114).
    def verify_id_token(token, nonce = nil)
      parts = token.is_a?(String) ? token.split(".", -1) : []
      raise SsoError, "OIDC ID token is malformed" unless parts.length == 3

      begin
        header = Tina4.parse_json(self.class.b64url(parts[0]))
        claims = Tina4.parse_json(self.class.b64url(parts[1]))
        signature = self.class.b64url(parts[2])
      rescue JSON::ParserError, ArgumentError
        raise SsoError, "OIDC ID token is malformed"
      end
      raise SsoError, "OIDC ID token is malformed" unless header.is_a?(Hash) && claims.is_a?(Hash)

      alg = header["alg"]
      raise SsoError, "OIDC ID token algorithm is not allowed" unless alg.is_a?(String) && JWKS_ALGORITHMS.key?(alg)

      kid = header["kid"]
      raise SsoError, "OIDC ID token has no key id" unless kid.is_a?(String) && !kid.empty?

      key = self.class.public_key(signing_key(kid), alg)
      if alg == "ES256"
        signature = signature.bytesize == 64 ? OpenSSL::ASN1::Sequence.new([self.class.der_integer(signature[0, 32]), self.class.der_integer(signature[32, 32])]).to_der : ""
      end
      valid = begin
        !signature.empty? && key.verify("SHA256", signature, "#{parts[0]}.#{parts[1]}")
      rescue OpenSSL::PKey::PKeyError
        false
      end
      raise SsoError, "OIDC ID token signature is invalid" unless valid

      check_id_token_claims(claims, nonce)
      claims
    end

    def self.numeric?(value)
      value.is_a?(Integer) || value.is_a?(Float)
    end

    def check_id_token_claims(claims, nonce)
      raise SsoError, "OIDC ID token issuer mismatch" unless claims["iss"] == @issuer

      audience = claims["aud"]
      unless audience.is_a?(String) ? audience == @client_id : audience.is_a?(Array) && audience.include?(@client_id)
        raise SsoError, "OIDC ID token audience mismatch"
      end
      raise SsoError, "OIDC ID token authorized party mismatch" if claims.key?("azp") && claims["azp"] != @client_id

      now = Time.now.to_f
      raise SsoError, "OIDC ID token exp is missing or invalid" unless self.class.numeric?(claims["exp"])
      raise SsoError, "OIDC ID token has expired" if now >= claims["exp"] + @clock_skew

      if claims.key?("nbf")
        raise SsoError, "OIDC ID token nbf is invalid" unless self.class.numeric?(claims["nbf"])
        raise SsoError, "OIDC ID token is not yet valid" if now < claims["nbf"] - @clock_skew
      end
      raise SsoError, "OIDC ID token nonce mismatch" if nonce && !self.class.secure_equal(claims["nonce"], nonce)
    end

    # Merge UserInfo over verified ID-token claims, only for the same subject (OIDC Core 5.3.2).
    def with_userinfo(claims, access_token, metadata)
      return claims unless metadata["userinfo_endpoint"]

      info = request_json(metadata["userinfo_endpoint"], bearer: access_token)
      raise SsoError, "OIDC UserInfo subject does not match the ID token" unless info["sub"] == claims["sub"]

      claims.merge(info)
    end

    # jwks mode: verify a returned ID token (no nonce) for the same subject, else keep the identity.
    def refreshed_identity(stored, tokens, metadata)
      raise SsoError, "OIDC refresh response is incomplete" if tokens["access_token"].to_s.empty?
      return stored["identity"] if tokens["id_token"].to_s.empty?

      claims = verify_id_token(tokens["id_token"])
      raise SsoError, "OIDC refreshed ID token subject changed" unless normalize(claims)["subject"] == stored.dig("identity", "subject")

      normalize(with_userinfo(claims, tokens["access_token"], metadata))
    end

    def claim(claims, configured, fallback)
      (configured || fallback).split(".").reduce(claims) { |value, key| value.is_a?(Hash) ? value[key] : nil }
    end

    def normalize(claims)
      subject = claim(claims, @claim_map["subject"], "sub")
      identity_issuer = claim(claims, @claim_map["issuer"], "iss") || @issuer
      raise SsoError, "OIDC identity is missing a valid issuer or subject" if subject.to_s.empty? || identity_issuer != @issuer
      roles = Array(claim(claims, @claim_map["roles"], "realm_access.roles"))
      roles += Array(claims.dig("resource_access", @client_id, "roles"))
      groups = Array(claim(claims, @claim_map["groups"], "groups"))
      {
        "issuer" => identity_issuer, "subject" => subject,
        "username" => claim(claims, @claim_map["username"], "preferred_username"),
        "email" => claim(claims, @claim_map["email"], "email"),
        "name" => claim(claims, @claim_map["name"], "name"),
        "roles" => roles.map(&:to_s).uniq.sort, "groups" => groups.map(&:to_s).uniq.sort
      }
    end

    # The provider's code and state arrive in the QUERY STRING. They used to be
    # read from request.params, which carries ROUTE path params only
    # (REQ-PARAM-POLLUTION), so the built-in /auth/callback never saw them and
    # could not complete a sign-in. Parity with the Python master (sso.py reads
    # request.query). A bare Session has no query - pass +query+ explicitly.
    def self.query_of(request_or_session)
      query = request_or_session.respond_to?(:query) ? request_or_session.query : nil
      query.is_a?(Hash) ? query : {}
    end

    def callback(request_or_session, query = nil)
      current = session(request_or_session)
      values = query || self.class.query_of(request_or_session)
      pending = current&.get(PENDING_KEY)
      current&.delete(PENDING_KEY)
      unless pending.is_a?(Hash) && !values["code"].to_s.empty? && self.class.secure_equal(values["state"], pending["state"])
        raise SsoError, "OIDC callback state is invalid or already consumed"
      end
      raise SsoError, "OIDC callback state has expired" if Time.now.to_i - pending.fetch("created_at", 0).to_i > 600
      metadata = discover
      tokens = request_json(metadata["token_endpoint"], form: {
                              grant_type: "authorization_code", code: values["code"], redirect_uri: @redirect_uri,
                              client_id: @client_id, code_verifier: pending["verifier"]
                            }, basic: !@client_secret.to_s.empty?)
      raise SsoError, "OIDC token response is incomplete" if tokens["access_token"].to_s.empty? || tokens["id_token"].to_s.empty?
      if @verify == "jwks"
        claims = with_userinfo(verify_id_token(tokens["id_token"], pending["nonce"].to_s), tokens["access_token"], metadata)
      else
        claims = introspect(tokens["access_token"])
        unless self.class.secure_equal(self.class.jwt_payload(tokens["id_token"])["nonce"], pending["nonce"])
          raise SsoError, "OIDC ID token nonce mismatch"
        end
        claims.merge!(request_json(metadata["userinfo_endpoint"], bearer: tokens["access_token"])) if metadata["userinfo_endpoint"]
      end
      identity = normalize(claims)
      current.regenerate
      current.set(SESSION_KEY, {
                    "version" => 1, "identity" => identity, "access_token" => tokens["access_token"],
                    "refresh_token" => tokens["refresh_token"], "id_token" => tokens["id_token"],
                    "expires_at" => self.class.expires_at(tokens)
                  })
      { "identity" => identity, "return_to" => self.class.safe_return(pending["return_to"]) }
    end

    def identity(request_or_session)
      value = self.class.live_session_identity(session(request_or_session)&.get(SESSION_KEY))
      request_or_session.user = value if value && !request_or_session.is_a?(Tina4::Session)
      value
    end

    def refresh(request_or_session)
      current = session(request_or_session)
      stored = current&.get(SESSION_KEY)
      unless stored.is_a?(Hash) && !stored["refresh_token"].to_s.empty?
        current&.delete(SESSION_KEY)
        raise SsoError, "OIDC session cannot be refreshed"
      end
      metadata = discover
      tokens = request_json(metadata["token_endpoint"], form: {
                              grant_type: "refresh_token", refresh_token: stored["refresh_token"], client_id: @client_id
                            }, basic: !@client_secret.to_s.empty?)
      if @verify == "jwks"
        value = refreshed_identity(stored, tokens, metadata)
      else
        claims = introspect(tokens["access_token"])
        claims.merge!(request_json(metadata["userinfo_endpoint"], bearer: tokens["access_token"])) if metadata["userinfo_endpoint"]
        value = normalize(claims)
      end
      current.set(SESSION_KEY, stored.merge(
        "identity" => value, "access_token" => tokens["access_token"],
        "refresh_token" => tokens["refresh_token"] || stored["refresh_token"],
        "id_token" => tokens["id_token"] || stored["id_token"],
        "expires_at" => self.class.expires_at(tokens)
      ))
      value
    rescue StandardError
      current&.delete(SESSION_KEY)
      raise
    end

    def logout(request_or_session, return_to = "/")
      current = session(request_or_session)
      stored = current&.get(SESSION_KEY)
      current&.destroy
      endpoint = discover["end_session_endpoint"]
      target = @post_logout_redirect_uri || self.class.safe_return(return_to)
      return target unless endpoint
      params = { post_logout_redirect_uri: target, client_id: @client_id }
      params[:id_token_hint] = stored["id_token"] if stored.is_a?(Hash) && stored["id_token"]
      "#{endpoint}?#{URI.encode_www_form(params)}"
    end

    def self.mount_configured
      return false if @mounted || !configured?
      owned = [["GET", "/auth/login"], ["GET", "/auth/callback"], ["POST", "/auth/logout"]]
      collisions = Tina4::Router.routes.select { |route| owned.include?([route.method, route.path]) }
      unless collisions.empty?
        raise SsoError, "SSO route collision: #{collisions.map { |route| "#{route.method} #{route.path}" }.join(', ')}"
      end
      sso = from_issuer
      Tina4::Router.get("/auth/login") do |request, response|
        response.redirect(sso.login(request, query_of(request)["return_to"] || "/"))
      end
      Tina4::Router.get("/auth/callback") do |request, response|
        begin
          response.redirect(sso.callback(request)["return_to"])
        rescue SsoError => e
          response.json({ error: "SSO_CALLBACK_FAILED", message: e.message }, 400)
        end
      end
      Tina4::Router.post("/auth/logout") do |request, response|
        response.redirect(sso.logout(request, query_of(request)["return_to"] || "/"))
      end
      @mounted = true
      true
    end
  end

  SSO = Sso
end
