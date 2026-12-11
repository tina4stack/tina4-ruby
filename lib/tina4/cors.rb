# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "json"
require "uri"

module Tina4
  # A TINA4_CORS_* setting holds a value that cannot work (ADR-0048). Raised by
  # Tina4.initialize! with a message naming the setting, so the server never
  # starts with it; '*' with credentials names both settings.
  class CorsConfigError < StandardError; end

  # CORS policy — reads config from env, computes the response headers.
  #
  # ONE POLICY, RESOLVED AT STARTUP (ADR-0048). Tina4.initialize! calls load!
  # after .env is loaded: the six TINA4_CORS_* settings are validated then and a
  # value that cannot work raises CorsConfigError. Every request uses that one
  # policy; changing the environment afterwards changes nothing. An allowed
  # actual response carries Access-Control-Expose-Headers
  # (TINA4_CORS_EXPOSE_HEADERS, default X-Request-ID); a preflight and a
  # refusal carry none.
  #
  # DENY BY DEFAULT (ADR-0018). With TINA4_CORS_ORIGINS unset, NO
  # Access-Control-Allow-Origin is emitted and the browser's own CORS check
  # blocks the cross-origin request. "*" still works, it just has to be asked
  # for. Breaking change from the old permissive default.
  #
  # CREDENTIALS AND THE WILDCARD ARE MUTUALLY EXCLUSIVE. The Fetch Standard's
  # CORS check treats "*" as a literal (not a wildcard) once the request's
  # credentials mode is "include", so Access-Control-Allow-Origin: * together
  # with Access-Control-Allow-Credentials: true is rejected by every browser.
  # Ruby emitted exactly that pair before 2026-07-31 (measured through the real
  # Rack app): the credentials header was written unconditionally from config,
  # with no wildcard guard, while Python, PHP and Node all guarded it.
  # The resolved policy refuses the pair at startup.
  #
  # VARY: ORIGIN whenever the ACAO value is COMPUTED from the request's Origin,
  # i.e. whenever an allow-list is configured, on a MISS as well as a match.
  # RFC 9110 s12.5.5: a Vary field name list tells cache recipients they "MUST
  # NOT use this response to satisfy a later request unless the later request
  # has the same values for the listed header fields as the original request".
  # A constant "*" genuinely does not vary and gets no Vary, which would only
  # fragment a CDN's cache per-origin for a response identical to everyone.
  # Access-Control-Allow-Methods / -Allow-Headers are static configured lists
  # here, never derived from the request's Access-Control-Request-* headers, so
  # those field names do NOT belong in Vary.
  module CorsMiddleware
    class << self
      # The policy every request uses: the one load! resolved at startup, or -
      # for an app that never ran Tina4.initialize! - resolved on first use.
      def config
        @config ||= resolve_policy
      end

      # Resolve and validate the policy now (Tina4.initialize!, after .env).
      # Raises CorsConfigError naming the setting when a value cannot work.
      def load!
        @config = resolve_policy
      end

      def reset!
        @config = nil
        @warned = nil
      end

      # The reasons warned about so far in this process - bounded by
      # construction, never an origin (ADR-0048). Node's corsWarningReasons(),
      # PHP's CorsMiddleware::warnedReasons().
      def warned_reasons
        (@warned || {}).keys.map(&:to_s)
      end

      # The configured origins, split and emptied of blanks.
      def allowed_origins
        config[:origins].split(",").map(&:strip).reject(&:empty?)
      end

      # Whether an operator has actually declared a CORS policy.
      def configured?
        !allowed_origins.empty?
      end

      # The CORS policy headers for a request environment.
      #
      # This is the ONE place the policy is computed. preflight_response and
      # apply_headers both call it, so the preflight path and the normal
      # response path can never drift apart the way two implementations do.
      def policy_headers(env = {}, preflight: false)
        allowed = allowed_origins
        request_origin = env["HTTP_ORIGIN"]

        # A same-origin request (browsers send Origin on every same-origin
        # POST/PUT/PATCH/DELETE) is not a CORS request: it is never warned
        # about. That ONLY silences the warning - it grants no CORS access.
        cross_origin = present?(request_origin) && !same_origin?(env)

        if allowed.empty?
          warn_once(:unconfigured, request_origin) if cross_origin
          return {}
        end

        headers = {}
        wildcard = allowed.include?("*")
        # An allow-list decision reads the request Origin, so the response
        # varies by it — on a MISS too, or a shared cache can serve this
        # no-ACAO response to an origin that should have been allowed.
        headers["vary"] = "Origin" unless wildcard

        origin = resolve_origin(env)
        if origin.nil?
          warn_once(:denied, request_origin) if cross_origin
          return headers
        end

        headers["access-control-allow-origin"]  = origin
        headers["access-control-allow-methods"] = config[:methods]
        headers["access-control-allow-headers"] = config[:headers]
        headers["access-control-max-age"]       = config[:max_age]
        # What browser code may read off the ACTUAL response (ADR-0048).
        unless preflight || config[:expose_headers].to_s.empty?
          headers["access-control-expose-headers"] = config[:expose_headers]
        end

        if credentials?
          if origin == "*"
            warn_once(:wildcard_credentials, nil)
          else
            headers["access-control-allow-credentials"] = "true"
          end
        end

        headers
      end

      # Handle a CORS preflight request, returns a Rack response array.
      #
      # `allow` is the resource's REAL method set, and it is emitted as the
      # `Allow` header alongside the CORS headers. RFC 9110 s9.3.7 says a
      # successful OPTIONS response SHOULD carry Allow, and a preflight is an
      # OPTIONS response - dropping it means a bare OPTIONS and a preflight to
      # the same path answer two different questions.
      #
      # This is CONFORMANCE, not a deviation. The frameworks' own OPTIONS
      # handlers already do it - Django's View.options() sets Allow from
      # _allowed_methods(), Express's router auto-answers OPTIONS with Allow.
      # The add-on CORS libraries (cors npm, django-cors-headers, rack-cors,
      # stack-cors, ASP.NET CORS) omit it, but that is a LAYERING artifact:
      # each sits ahead of the framework, so short-circuiting the preflight
      # also skips the framework's OPTIONS handler and the header it would
      # have produced. Tina4 owns both paths, so it costs one header to answer
      # both questions at once. See ADR-0013.
      #
      # Note Allow and Access-Control-Allow-Methods are NOT the same thing and
      # are not interchangeable: Allow is what the resource supports, ACAM is
      # what the CORS policy permits cross-origin. A policy allowing DELETE on
      # a GET-only route is still a 405.
      #
      # The status is 204 whether the origin was allowed or denied — the
      # browser does the blocking, and inventing a 403 here would be a second
      # behaviour change for no gain.
      def preflight_response(env = {}, allow: nil)
        headers = policy_headers(env, preflight: true)
        # An unknown path yields "" - the same shape the bare-OPTIONS branch
        # uses - so a client can tell "nothing here" from "not told".
        headers["allow"] = Array(allow).join(", ") unless allow.nil?
        [204, headers, [""]]
      end

      # Apply CORS headers to a response headers hash, merging Vary rather than
      # clobbering a value another layer already set.
      def apply_headers(response_headers, env = {})
        policy_headers(env, preflight: preflight_request?(env)).each do |name, value|
          response_headers[name] = if name == "vary"
                                     merge_vary(response_headers["vary"], value)
                                   else
                                     value
                                   end
        end
        response_headers
      end

      # Whether the request is answered as a preflight - the same test the
      # dispatch pipeline's preflight fast path uses.
      def preflight_request?(env)
        env["REQUEST_METHOD"] == "OPTIONS" &&
          !!(env["HTTP_ORIGIN"] || env["HTTP_ACCESS_CONTROL_REQUEST_METHOD"])
      end

      # Check if a given origin is allowed by the configured policy.
      def origin_allowed?(origin)
        allowed = allowed_origins
        return false if allowed.empty?
        return true if allowed.include?("*")

        allowed.include?(origin)
      end

      def credentials?
        %w[true 1 yes on].include?(config[:credentials].to_s.downcase)
      end

      # Whether the request's Origin is the request's OWN origin
      # (tina4-python #139). Own origin = scheme://host[:port], the scheme
      # proxy-aware (Request.secure_scheme?, X-Forwarded-Proto first hop) and
      # the host from X-Forwarded-Host, else Host. Both forwarded headers count
      # only from a proxy listed in TINA4_TRUSTED_PROXIES. Both sides are normalised:
      # lower-cased, default ports (http:80, https:443) dropped.
      def same_origin?(env)
        origin = normalize_origin(env["HTTP_ORIGIN"])
        return false if origin.nil?

        scheme = Tina4::Request.secure_scheme?(env) ? "https" : "http"
        forwarded_host = Tina4.trusted_proxy?(env["REMOTE_ADDR"].to_s) ? env["HTTP_X_FORWARDED_HOST"] : nil
        host = (forwarded_host || env["HTTP_HOST"]).to_s.split(",").first.to_s.strip
        return false if host.empty?

        origin == normalize_origin("#{scheme}://#{host}")
      end

      private

      TRUE_VALUES = %w[true 1 yes on].freeze
      FALSE_VALUES = %w[false 0 no off].freeze
      MAX_AGE_LIMIT = 9_007_199_254_740_991 # the largest integer every runtime holds exactly
      TOKEN = /\A[!#$%&'*+.^_`|~0-9A-Za-z-]+\z/

      # Read and validate the six TINA4_CORS_* settings into one frozen policy.
      #
      # An unset key, or one that is empty, takes its default. A list takes a
      # comma-separated string or a JSON array of strings; an empty entry is an
      # error, never dropped. Origins are stored as scheme://host[:port].
      def resolve_policy(source = ENV)
        raw = ->(key) { (value = source[key]).nil? || value.strip.empty? ? nil : value }

        origins = []
        if (value = raw.call("TINA4_CORS_ORIGINS"))
          setting_list("TINA4_CORS_ORIGINS", value).each do |entry|
            origin = configured_origin(entry)
            if origin.nil?
              raise CorsConfigError, "TINA4_CORS_ORIGINS entry '#{entry}' is not an origin: write it as " \
                                     "scheme://host[:port] (http or https, no path, query or wildcard host), " \
                                     "or null, or '*' on its own."
            end
            origins << origin unless origins.include?(origin)
          end
          if origins.include?("*") && origins.length > 1
            raise CorsConfigError, "TINA4_CORS_ORIGINS='#{value}' is not valid: '*' allows every origin and must " \
                                   "be the only entry. List the origins, or use '*' alone."
          end
        end

        tokens = lambda do |key, default, what|
          value = raw.call(key)
          return default if value.nil?

          unique = []
          setting_list(key, value).each do |item|
            if !TOKEN.match?(item) || (key == "TINA4_CORS_EXPOSE_HEADERS" && item == "*")
              raise CorsConfigError, "#{key} entry '#{item}' is not #{what}."
            end
            unique << item unless unique.any? { |seen| seen.casecmp?(item) }
          end
          unique.join(", ")
        end

        methods = tokens.call("TINA4_CORS_METHODS", "GET, POST, PUT, PATCH, DELETE, OPTIONS", "an HTTP method name")
        headers = tokens.call("TINA4_CORS_HEADERS", "Content-Type,Authorization,X-Request-ID", "a header name")
        expose = tokens.call("TINA4_CORS_EXPOSE_HEADERS", "X-Request-ID", "a header name ('*' is not accepted here)")

        credentials = false
        if (value = raw.call("TINA4_CORS_CREDENTIALS"))
          flag = value.strip.downcase
          unless TRUE_VALUES.include?(flag) || FALSE_VALUES.include?(flag)
            raise CorsConfigError, "TINA4_CORS_CREDENTIALS='#{value}' is not valid: set it to true or false."
          end

          credentials = TRUE_VALUES.include?(flag)
        end

        max_age = 86_400
        if (value = raw.call("TINA4_CORS_MAX_AGE"))
          digits = value.strip
          unless digits.match?(/\A[0-9]+\z/) && digits.to_i <= MAX_AGE_LIMIT
            raise CorsConfigError, "TINA4_CORS_MAX_AGE='#{value}' is not valid: set it to a whole number of " \
                                   "seconds, 0 or more."
          end

          max_age = digits.to_i
        end

        if credentials && origins == ["*"]
          raise CorsConfigError, "TINA4_CORS_ORIGINS='*' with TINA4_CORS_CREDENTIALS=true cannot work: the Fetch " \
                                 "Standard refuses Access-Control-Allow-Origin: * on a credentialed request. List " \
                                 "the exact origins instead, e.g. TINA4_CORS_ORIGINS=https://app.example.com, or " \
                                 "set TINA4_CORS_CREDENTIALS=false."
        end

        {
          # Default is EMPTY, not "*" — deny by default (ADR-0018).
          origins: origins.join(","),
          methods: methods,
          headers: headers,
          expose_headers: expose,
          max_age: max_age.to_s,
          credentials: credentials.to_s
        }.freeze
      end

      # A list setting: a JSON array of strings, or a comma-separated string.
      def setting_list(key, value)
        text = value.strip
        items = if text.start_with?("[")
                  parsed = begin
                    JSON.parse(text)
                  rescue JSON::ParserError
                    nil
                  end
                  unless parsed.is_a?(Array) && parsed.all? { |item| item.is_a?(String) }
                    raise CorsConfigError, "#{key}='#{value}' is not valid: a list in [...] must be a JSON array of strings."
                  end

                  parsed
                else
                  text.split(",", -1)
                end
        items = items.map(&:strip)
        if items.include?("")
          raise CorsConfigError, "#{key}='#{value}' is not valid: it has an empty entry. Remove the extra comma."
        end

        items
      end

      # scheme://host[:port] for a configured origin, "*" or "null", or nil when it is not one.
      def configured_origin(entry)
        return entry if ["*", "null"].include?(entry)
        return nil if entry.match?(/[*?#@\s]/)

        uri = URI.parse(entry)
        scheme = uri.scheme.to_s.downcase
        return nil unless %w[http https].include?(scheme) && uri.host && !uri.host.empty?
        return nil unless ["", "/"].include?(uri.path.to_s) && uri.query.nil? && uri.fragment.nil? && uri.userinfo.nil?

        host = uri.host.downcase
        port = uri.port
        port.nil? || port == DEFAULT_PORTS[scheme] ? "#{scheme}://#{host}" : "#{scheme}://#{host}:#{port}"
      rescue URI::Error
        nil
      end

      # Resolve the origin to send, or nil for none.
      #
      # Reads the Origin header ONLY. The Referer used to be a fallback, which
      # was wrong twice over: a Referer is a full URL, not an origin, and the
      # CORS protocol is defined entirely in terms of the Origin header. A
      # plain same-site navigation carries a Referer and no Origin, and used to
      # get CORS headers stamped on it for no reason.
      def resolve_origin(env)
        allowed = allowed_origins
        return nil if allowed.empty?
        return "*" if allowed.include?("*")

        request_origin = env["HTTP_ORIGIN"]
        return nil unless present?(request_origin)

        clean = request_origin.chomp("/")
        allowed.include?(clean) ? clean : nil
      end

      def present?(value)
        !value.nil? && !value.to_s.empty?
      end

      DEFAULT_PORTS = { "http" => 80, "https" => 443 }.freeze

      # "scheme://host[:port]" lower-cased with a default port dropped, or nil
      # for anything that is not an http(s) origin (e.g. "null").
      def normalize_origin(value)
        match = value.to_s.strip.chomp("/").match(%r{\A(https?)://([^/:\s]+|\[[^\]]+\])(?::(\d+))?\z}i)
        return nil unless match

        scheme = match[1].downcase
        host = match[2].downcase
        port = match[3]&.to_i
        port.nil? || port == DEFAULT_PORTS[scheme] ? "#{scheme}://#{host}" : "#{scheme}://#{host}:#{port}"
      end

      def merge_vary(current, field_name)
        parts = current.to_s.split(",").map(&:strip).reject(&:empty?)
        return parts.join(", ") if parts.any? { |p| p.casecmp?(field_name) }

        (parts + [field_name]).join(", ")
      end

      # Log an actionable warning at most once per REASON per process.
      #
      # A rejected cross-origin request is otherwise invisible: the browser
      # reports a generic CORS failure and the server log says nothing, so the
      # operator has to read the framework source to find the env var to set.
      #
      # BOUNDED (ADR-0048): keyed by reason only, never by origin. Keying
      # :denied by "denied:<origin>" gave every attacker-chosen Origin header its
      # own @warned entry (never freed) and its own log line - an unbounded
      # ledger and an unbounded log. The message still names the origin that
      # triggered it, the first time per reason.
      def warn_once(reason, request_origin)
        @warned ||= {}
        return if @warned[reason]

        @warned[reason] = true
        Tina4::Log.warning(warning_message(reason, request_origin))
      rescue StandardError
        nil # logging must never break a request
      end

      def warning_message(reason, request_origin)
        case reason
        # Neither message ever suggests the wildcard: allowing every website to
        # silence one warning is the wrong fix. Each names the ONE origin to add.
        when :unconfigured
          "CORS: cross-origin request from #{request_origin}, but no CORS policy is configured, " \
            "so the browser will block this response. If that origin should be allowed, " \
            "add it: TINA4_CORS_ORIGINS=#{request_origin}"
        when :denied
          "CORS: origin #{request_origin} is not in TINA4_CORS_ORIGINS (#{config[:origins]}) " \
            "- the browser will block this response. If it should be allowed, add it: " \
            "TINA4_CORS_ORIGINS=#{config[:origins]},#{request_origin}"
        else
          "CORS: TINA4_CORS_CREDENTIALS is true but TINA4_CORS_ORIGINS is '*'. The Fetch Standard " \
            "forbids Access-Control-Allow-Origin: * with credentials, so credentials are NOT being " \
            "sent. Credentialed CORS requires an explicit origin list, e.g. " \
            "TINA4_CORS_ORIGINS=https://app.example.com."
        end
      end
    end
  end
end
