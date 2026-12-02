# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "json"
require "openssl"
require_relative "base64"
require_relative "parse_json"

module Tina4
  # ID-token verification against the provider's JWKS (ADR-0114, TINA4_SSO_VERIFY=jwks).
  # Stdlib OpenSSL does the signature maths; this class only parses and checks, and
  # builds the SubjectPublicKeyInfo of a JWK with OpenSSL::ASN1.
  class JwksVerifier
    # Only these algorithms are accepted, each pinned to the key type (and curve)
    # that may verify it. none, HS* and everything else are refused before a key is used.
    ALGORITHMS = { "RS256" => ["RSA", nil], "ES256" => ["EC", "P-256"] }.freeze

    # At most one unknown-kid refetch per window (seconds): invented kids never
    # become a fetch per request.
    REFETCH_COOLDOWN = 60

    # +fetch_jwks+ is a callable returning the provider's JWKS document.
    def initialize(issuer, client_id, clock_skew, fetch_jwks)
      @issuer = issuer
      @client_id = client_id
      @clock_skew = clock_skew
      @fetch_jwks = fetch_jwks
      @keys = nil
      @refetched_at = nil
    end

    # The verified claims of an ID token, or SsoError. A nil nonce skips the nonce check.
    def verify(token, nonce = nil)
      parts, header, claims, signature = self.class.parse(token)
      alg, kid = self.class.algorithm(header)
      key = self.class.public_key(signing_key(kid), alg)
      self.class.check_signature(alg, key, "#{parts[0]}.#{parts[1]}", signature)
      check_claims(claims, nonce)
      claims
    end

    def self.b64url(part)
      Tina4::Base64.urlsafe_decode64(part.to_s.dup)
    end

    def self.parse(token)
      parts = token.is_a?(String) ? token.split(".", -1) : []
      raise SsoError, "OIDC ID token is malformed" unless parts.length == 3

      header = Tina4.parse_json(b64url(parts[0]))
      claims = Tina4.parse_json(b64url(parts[1]))
      raise SsoError, "OIDC ID token is malformed" unless header.is_a?(Hash) && claims.is_a?(Hash)

      [parts, header, claims, b64url(parts[2])]
    rescue JSON::ParserError, ArgumentError
      raise SsoError, "OIDC ID token is malformed"
    end

    def self.algorithm(header)
      alg = header["alg"]
      kid = header["kid"]
      raise SsoError, "OIDC ID token algorithm is not allowed" unless alg.is_a?(String) && ALGORITHMS.key?(alg)
      raise SsoError, "OIDC ID token has no key id" unless kid.is_a?(String) && !kid.empty?

      [alg, kid]
    end

    def self.der_integer(bytes)
      OpenSSL::ASN1::Integer.new(OpenSSL::BN.new(bytes, 2))
    end

    def self.sequence(*values)
      OpenSSL::ASN1::Sequence.new(values)
    end

    # Import a JWK the algorithm may use; the JWK's own use and alg must agree with it.
    def self.public_key(jwk, alg)
      kty, crv = ALGORITHMS[alg]
      raise SsoError, "OIDC ID token signing key does not match its algorithm" if jwk["kty"] != kty || (crv && jwk["crv"] != crv)
      if jwk.fetch("use", "sig") != "sig" || jwk.fetch("alg", alg) != alg
        raise SsoError, "OIDC ID token signing key does not match its algorithm"
      end

      OpenSSL::PKey.read((kty == "RSA" ? rsa_spki(jwk) : p256_spki(jwk)).to_der)
    rescue ArgumentError, OpenSSL::PKey::PKeyError, OpenSSL::ASN1::ASN1Error, OpenSSL::BNError
      raise SsoError, "OIDC ID token signing key is malformed"
    end

    def self.rsa_spki(jwk)
      numbers = sequence(der_integer(b64url(jwk["n"])), der_integer(b64url(jwk["e"])))
      sequence(sequence(OpenSSL::ASN1::ObjectId.new("rsaEncryption"), OpenSSL::ASN1::Null.new(nil)),
               OpenSSL::ASN1::BitString.new(numbers.to_der))
    end

    def self.p256_spki(jwk)
      x = b64url(jwk["x"])
      y = b64url(jwk["y"])
      raise ArgumentError, "P-256 coordinates are 32 bytes" unless x.bytesize == 32 && y.bytesize == 32

      sequence(sequence(OpenSSL::ASN1::ObjectId.new("id-ecPublicKey"), OpenSSL::ASN1::ObjectId.new("prime256v1")),
               OpenSSL::ASN1::BitString.new("\x04".b + x + y))
    end

    def self.check_signature(alg, key, signing_input, signature)
      if alg == "ES256"
        signature = signature.bytesize == 64 ? sequence(der_integer(signature[0, 32]), der_integer(signature[32, 32])).to_der : ""
      end
      valid = !signature.empty? && key.verify("SHA256", signature, signing_input)
      raise SsoError, "OIDC ID token signature is invalid" unless valid
    rescue OpenSSL::PKey::PKeyError
      raise SsoError, "OIDC ID token signature is invalid"
    end

    def self.numeric?(value)
      value.is_a?(Integer) || value.is_a?(Float)
    end

    private

    # Fetch the key set and REPLACE the cache, so a key the provider removed stops verifying.
    def load
      keys = @fetch_jwks.call["keys"]
      raise SsoError, "OIDC JWKS is malformed" unless keys.is_a?(Array)

      @keys = keys.each_with_object({}) { |key, cache| cache[key["kid"]] = key if key.is_a?(Hash) && key["kid"].is_a?(String) }
    end

    def signing_key(kid)
      load if @keys.nil?
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      if !@keys.key?(kid) && (@refetched_at.nil? || now - @refetched_at >= REFETCH_COOLDOWN)
        @refetched_at = now
        load
      end
      @keys.fetch(kid) { raise SsoError, "OIDC ID token signing key is unknown" }
    end

    def check_claims(claims, nonce)
      raise SsoError, "OIDC ID token issuer mismatch" unless claims["iss"] == @issuer

      check_audience(claims)
      check_times(claims)
      raise SsoError, "OIDC ID token nonce mismatch" if nonce && !Tina4::Sso.secure_equal(claims["nonce"], nonce)
    end

    def check_audience(claims)
      audience = claims["aud"]
      valid = audience.is_a?(String) ? audience == @client_id : audience.is_a?(Array) && audience.include?(@client_id)
      raise SsoError, "OIDC ID token audience mismatch" unless valid
      raise SsoError, "OIDC ID token authorized party mismatch" if claims.key?("azp") && claims["azp"] != @client_id
    end

    def check_times(claims)
      now = Time.now.to_f
      raise SsoError, "OIDC ID token exp is missing or invalid" unless self.class.numeric?(claims["exp"])
      raise SsoError, "OIDC ID token has expired" if now >= claims["exp"] + @clock_skew
      return unless claims.key?("nbf")
      raise SsoError, "OIDC ID token nbf is invalid" unless self.class.numeric?(claims["nbf"])
      raise SsoError, "OIDC ID token is not yet valid" if now < claims["nbf"] - @clock_skew
    end
  end
end
