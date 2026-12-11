# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "openssl"
require "securerandom"

module Tina4
  # The signed CSRF cookie for visitors without a session (ADR-0119).
  #
  # When form_token() renders for a visitor with no session, the token is bound
  # to a random value the browser keeps in the `tina4_csrf` cookie instead of to
  # a stored session, so an anonymous form page writes nothing to the session
  # store.
  #
  # * The cookie is `<value>.<signature>`: the value is 32 random bytes, the
  #   signature an HMAC-SHA256 of it under TINA4_SECRET. A cookie the server did
  #   not sign is ignored, so a sibling subdomain cannot plant a value.
  # * The token carries a keyed hash of the value (the `csrf_cookie` claim),
  #   never the value itself.
  # * A response that sets the cookie or carries a cookie-bound token is sent
  #   with `Cache-Control: no-store` and the response cache never stores it.
  #
  # The format is pinned by csrf_contract.json (`csrf_cookie`), identical in the
  # four frameworks. The per-request state is thread-local, set and cleared by
  # RackApp#call around each dispatch, exactly like the CSP nonce.
  module CsrfCookie
    COOKIE_NAME = "tina4_csrf"
    BINDING_CLAIM = "csrf_cookie"

    SIGNATURE_LABEL = "tina4-csrf-cookie|"
    BINDING_LABEL = "tina4-csrf-binding|"
    VALUE_PATTERN = /\A[A-Za-z0-9_-]{43}\z/
    STATE_KEY = :tina4_csrf_cookie_state

    # What this request did with the cookie.
    State = Struct.new(:incoming, :value, :issue, :used)

    class << self
      # A fresh cookie value: 32 bytes from the secure random source.
      def new_value
        b64(SecureRandom.random_bytes(32))
      end

      # The cookie for `value`: "<value>.<signature>".
      def sign(value, secret)
        "#{value}.#{mac(secret, SIGNATURE_LABEL, value)}"
      end

      # The keyed hash of `value` a form token carries in its csrf_cookie claim.
      def binding(value, secret)
        mac(secret, BINDING_LABEL, value)
      end

      # The value inside a cookie whose signature verifies, else nil.
      def verified_value(cookie, secret)
        return nil if secret.to_s.empty? || !cookie.is_a?(String)

        value, dot, signature = cookie.partition(".")
        return nil if dot.empty? || !VALUE_PATTERN.match?(value)
        return nil unless secure_compare(signature, mac(secret, SIGNATURE_LABEL, value))

        value
      end

      # Whether a token's csrf_cookie claim matches a cookie the server signed.
      def binding_holds?(claim, cookie, secret)
        value = verified_value(cookie, secret)
        return false if value.nil? || !claim.is_a?(String)

        secure_compare(claim, binding(value, secret))
      end

      # Open the cookie state for one dispatched request.
      def begin_request(env)
        Thread.current[STATE_KEY] = State.new(incoming_cookie(env), nil, false, false)
      end

      def end_request
        Thread.current[STATE_KEY] = nil
      end

      # The cookie value this request's anonymous form token binds to, or nil
      # outside a request. A valid incoming cookie keeps its value, so a second
      # tab does not invalidate the first one's form; otherwise a new value is
      # minted and the response will set it.
      def bind_value(secret)
        state = Thread.current[STATE_KEY]
        return nil if state.nil?

        if state.value.nil?
          state.value = verified_value(state.incoming, secret)
          if state.value.nil?
            state.value = new_value
            state.issue = true
          end
        end
        state.used = true
        state.value
      end

      # Whether this request rendered a cookie-bound form token.
      def in_use?
        state = Thread.current[STATE_KEY]
        !state.nil? && state.used
      end

      # Mark a Rack response that carries a cookie-bound token as never
      # cacheable, and set the cookie when this request minted it. Returns the
      # new triple, or nil when the response carries no such token.
      def apply(env, response, secret)
        state = Thread.current[STATE_KEY]
        return nil if state.nil? || !state.used || !response.is_a?(Array)

        status, headers, body = response
        headers = headers.reject { |name, _| name.to_s.casecmp("cache-control").zero? }
        headers["cache-control"] = "no-store"
        add_cookie(headers, cookie_line(env, state.value, secret)) if state.issue
        [status, headers, body]
      end

      private

      def cookie_line(env, value, secret)
        attributes = ["#{COOKIE_NAME}=#{sign(value, secret)}", "Path=/", "HttpOnly", "SameSite=Lax"]
        attributes << "Secure" if Tina4::Request.secure_scheme?(env)
        attributes.join("; ")
      end

      def add_cookie(headers, line)
        existing = headers["set-cookie"]
        headers["set-cookie"] =
          case existing
          when nil, "" then line
          when Array then existing + [line]
          else "#{existing}\n#{line}"
          end
      end

      def incoming_cookie(env)
        prefix = "#{COOKIE_NAME}="
        (env["HTTP_COOKIE"] || "").to_s.split(";").map(&:strip)
                                       .find { |part| part.start_with?(prefix) }
                                       &.slice(prefix.length..)
      end

      def b64(data)
        [data].pack("m0").tr("+/", "-_").delete("=")
      end

      def mac(secret, label, value)
        b64(OpenSSL::HMAC.digest("SHA256", secret.to_s, label + value.to_s))
      end

      def secure_compare(left, right)
        return false unless left.bytesize == right.bytesize

        OpenSSL.fixed_length_secure_compare(left, right)
      end
    end
  end
end
