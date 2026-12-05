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
require_relative "sso_jwks"

module Tina4
  class SsoError < StandardError; end

  # The provider's discovery document could not be fetched (network, HTTP or a
  # body that is not a JSON object). Not a configuration error: the SSO routes
  # answer 503 SSO_PROVIDER_UNAVAILABLE and the fetch is retried later.
  class SsoProviderUnavailable < SsoError; end

  # Provider-neutral, configuration-first OpenID Connect SSO.
  class Sso
    PENDING_KEY = "_tina4_sso_pending"
    SESSION_KEY = "_tina4_sso"
    # Ceilings for the two time settings: a larger leeway would switch the ID
    # token's expiry check off, and keys trusted longer than a day would keep a
    # key the provider removed working long after it was withdrawn.
    MAX_CLOCK_SKEW = 300
    MAX_JWKS_MAX_AGE = 86_400
    # After a failed discovery fetch the next one waits this long.
    DISCOVERY_RETRY_SECONDS = 60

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
                :verify, :post_logout_redirect_uri, :claim_map, :clock_skew, :jwks_max_age
    @mounted = false

    # A whole number of seconds from 0 to the ceiling: option, else env, else default.
    # TINA4_SSO_CLOCK_SKEW (default 60, at most 300) is the leeway on ID-token exp/iat/nbf;
    # TINA4_SSO_JWKS_MAX_AGE (default 3600, at most 86400) is how long fetched signing
    # keys are trusted. Text must be plain ASCII digits.
    def self.parse_seconds(options, key, name, default, ceiling)
      raw = options.key?(key) ? options[key] : (ENV[name] || default)
      # ASCII digits only, nothing around them: " 60" fails (ADR-0114 addendum).
      raw = raw.match?(/\A[0-9]+\z/) ? raw.to_i : nil if raw.is_a?(String)
      unless raw.is_a?(Integer) && raw.between?(0, ceiling)
        raise SsoError, "#{name} must be a whole number of seconds from 0 to #{ceiling}"
      end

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
      @clock_skew = self.class.parse_seconds(options, :clock_skew, "TINA4_SSO_CLOCK_SKEW", 60, MAX_CLOCK_SKEW)
      @jwks_max_age = self.class.parse_seconds(options, :jwks_max_age, "TINA4_SSO_JWKS_MAX_AGE", 3600, MAX_JWKS_MAX_AGE)
      @metadata = {}
      @discovery_failure = nil # [monotonic time, error] of the last failed discovery
      @jwks_verifier = nil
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
    rescue JSON::ParserError, IOError, SystemCallError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError => e
      raise SsoError, "OIDC provider request failed", cause: e
    end

    # The provider's validated discovery document, fetched on first use and cached.
    # A fetch that fails raises SsoProviderUnavailable; a document that is wrong
    # (another issuer, a missing or insecure endpoint) raises SsoError. Either way
    # the next fetch waits DISCOVERY_RETRY_SECONDS (force skips the wait).
    def discover(force = false)
      return @metadata.dup unless @metadata.empty? || force
      failure = @discovery_failure
      if failure && !force && monotonic - failure[0] < DISCOVERY_RETRY_SECONDS
        raise failure[1].class, failure[1].message
      end
      begin
        result = discover_document
      rescue SsoError => e
        @discovery_failure = [monotonic, e]
        raise
      end
      @discovery_failure = nil
      @metadata = result
      result.dup
    end

    # Forget a failed discovery, so the next use fetches at once.
    def clear_discovery_failure
      @discovery_failure = nil
    end

    private def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    private def discover_document
      begin
        result = request_json("#{@issuer}/.well-known/openid-configuration")
      rescue SsoError => e
        raise SsoProviderUnavailable, "OIDC provider is unavailable", cause: e
      end
      raise SsoError, "OIDC discovery issuer does not exactly match configuration" unless result["issuer"] == @issuer
      required = %w[authorization_endpoint token_endpoint]
      required << (@verify == "introspection" ? "introspection_endpoint" : "jwks_uri")
      required.each do |key|
        raise SsoError, "OIDC discovery is missing #{key}" if result[key].to_s.empty?
        self.class.secure_url!(result[key], key)
      end
      result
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

    # The ID token's verified claims, in both modes (ADR-0114, Tina4::JwksVerifier):
    # iss, aud/azp, exp, iat, sub and (at sign-in) the nonce. jwks mode also checks
    # the signature against the provider's JWKS; introspection mode leaves the
    # signature to TLS, as the token comes straight from the token endpoint
    # (OIDC Core 3.1.3.7).
    def verify_id_token(token, nonce = nil, signature: true)
      @jwks_verifier ||= JwksVerifier.new(@issuer, @client_id, @clock_skew, -> { request_json(discover["jwks_uri"]) }, @jwks_max_age)
      @jwks_verifier.verify(token, nonce, signature: signature)
    end

    # Merge UserInfo over verified claims, only for the same subject (OIDC Core 5.3.2).
    # Both modes: the subject is the ID token's (jwks) or the introspected one; an
    # introspection response without a sub (RFC 7662 makes it optional) takes UserInfo's.
    def with_userinfo(claims, access_token, metadata)
      return claims unless metadata["userinfo_endpoint"]

      info = request_json(metadata["userinfo_endpoint"], bearer: access_token)
      if !claims["sub"].nil? && info["sub"] != claims["sub"]
        raise SsoError, "OIDC UserInfo subject does not match the verified token"
      end

      claims.merge(info)
    end

    # The introspected identity must be the ID token's subject (OIDC Core 3.1.3.7).
    # An introspection answer without a sub (RFC 7662 makes it optional) takes the
    # ID token's, so UserInfo is then checked against the verified subject.
    def self.introspected_subject(claims, id_claims)
      return claims.merge("sub" => id_claims["sub"]) if claims["sub"].nil?
      raise SsoError, "OIDC ID token subject does not match the introspected token" unless claims["sub"] == id_claims["sub"]

      claims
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
      # Compare first, consume after: a callback with a wrong state is refused and
      # leaves the sign-in in progress alone; only the matching one uses it up.
      unless pending.is_a?(Hash) && !values["code"].to_s.empty? && self.class.secure_equal(values["state"], pending["state"])
        raise SsoError, "OIDC callback state is invalid or already consumed"
      end
      current.delete(PENDING_KEY)
      raise SsoError, "OIDC callback state has expired" if Time.now.to_i - pending.fetch("created_at", 0).to_i > 600
      metadata = discover
      tokens = request_json(metadata["token_endpoint"], form: {
                              grant_type: "authorization_code", code: values["code"], redirect_uri: @redirect_uri,
                              client_id: @client_id, code_verifier: pending["verifier"]
                            }, basic: !@client_secret.to_s.empty?)
      raise SsoError, "OIDC token response is incomplete" if tokens["access_token"].to_s.empty? || tokens["id_token"].to_s.empty?
      claims = verify_id_token(tokens["id_token"], pending["nonce"].to_s, signature: @verify == "jwks")
      claims = self.class.introspected_subject(introspect(tokens["access_token"]), claims) if @verify == "introspection"
      claims = with_userinfo(claims, tokens["access_token"], metadata)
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
        unless tokens["id_token"].to_s.empty?
          claims = self.class.introspected_subject(claims, verify_id_token(tokens["id_token"], signature: false))
        end
        value = normalize(with_userinfo(claims, tokens["access_token"], metadata))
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

    # The local path on this application's origin, which is the redirect URI's.
    def absolute_return(path)
      uri = URI.parse(@redirect_uri)
      port = uri.port == uri.default_port ? "" : ":#{uri.port}"
      "#{uri.scheme}://#{uri.host}#{port}#{path}"
    end

    # End the local session, whatever state the SSO identity is in, then hand off.
    # The session (and the provider tokens in it) is destroyed first and always.
    # The provider is told an ABSOLUTE return address: TINA4_SSO_POST_LOGOUT_REDIRECT_URI
    # when set, else the safe local path on the redirect URI's origin.
    def logout(request_or_session, return_to = "/")
      current = session(request_or_session)
      stored = current&.get(SESSION_KEY)
      current&.destroy
      local = self.class.safe_return(return_to)
      endpoint = begin
        discover["end_session_endpoint"]
      rescue SsoError
        nil
      end
      return @post_logout_redirect_uri || local unless endpoint

      target = @post_logout_redirect_uri || absolute_return(local)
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
      # Configuration errors fail here. Discovery is tried once: a wrong document
      # stops the start-up, but a provider that cannot be reached only logs a
      # warning - the application serves, ordinary routes never need the
      # provider, and the SSO routes fetch discovery when they are first used.
      sso = new
      begin
        sso.discover
      rescue SsoProviderUnavailable
        sso.clear_discovery_failure
        Tina4::Log.warning("SSO: the identity provider could not be reached at start-up; serving anyway, "                            "and the SSO routes will fetch its discovery document when first used")
      end
      unavailable = lambda do |response|
        response.error("SSO_PROVIDER_UNAVAILABLE", "The identity provider could not be reached", 503)
      end
      Tina4::Router.get("/auth/login") do |request, response|
        begin
          response.redirect(sso.login(request, query_of(request)["return_to"] || "/"))
        rescue SsoProviderUnavailable
          unavailable.call(response)
        end
      end
      Tina4::Router.get("/auth/callback") do |request, response|
        begin
          response.redirect(sso.callback(request)["return_to"])
        rescue SsoProviderUnavailable
          unavailable.call(response)
        rescue SsoError => e
          response.json({ error: "SSO_CALLBACK_FAILED", message: e.message }, 400)
        end
      end
      # Public on purpose: signing out must work once the provider's token lifetime
      # has passed, which is exactly when the gate stops counting the identity.
      Tina4::Router.post("/auth/logout") do |request, response|
        response.redirect(sso.logout(request, query_of(request)["return_to"] || "/"))
      end.no_auth
      @mounted = true
      true
    end
  end

  SSO = Sso
end
