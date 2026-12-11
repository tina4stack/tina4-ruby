# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "json"

module Tina4
  # A TINA4_CORS_* setting holds a value that cannot work (ADR-0048). Raised by
  # Tina4.initialize! with a message naming the setting, so the server never
  # starts with it; '*' with credentials names both settings.
  class CorsConfigError < StandardError; end

  # The one CORS policy a server runs with (ADR-0048): the six TINA4_CORS_*
  # settings read and validated once, after .env is loaded.
  #
  # An unset key, or one that is empty, takes its default. A list takes a
  # comma-separated string or a JSON array of strings; an empty entry is an
  # error, never dropped. Origins are stored as scheme://host[:port].
  module CorsPolicy
    TRUE_VALUES = %w[true 1 yes on].freeze
    FALSE_VALUES = %w[false 0 no off].freeze
    MAX_AGE_LIMIT = 9_007_199_254_740_991 # the largest integer every runtime holds exactly
    TOKEN = /\A[!#$%&'*+.^_`|~0-9A-Za-z-]+\z/
    ORIGIN = %r{\A(https?)://([^/:?#@*\s\[\]]+|\[[^\]]+\])(?::([0-9]{1,5}))?/?\z}i
    DEFAULT_PORTS = { "http" => 80, "https" => 443 }.freeze

    module_function

    # Read and validate the six settings into one frozen config hash.
    # Raises CorsConfigError naming the setting when a value cannot work.
    def resolve(source = ENV)
      origins = origins(source)
      credentials = credentials(source)
      if credentials && origins == ["*"]
        raise CorsConfigError, "TINA4_CORS_ORIGINS='*' with TINA4_CORS_CREDENTIALS=true cannot work: the Fetch " \
                               "Standard refuses Access-Control-Allow-Origin: * on a credentialed request. List " \
                               "the exact origins instead, e.g. TINA4_CORS_ORIGINS=https://app.example.com, or " \
                               "set TINA4_CORS_CREDENTIALS=false."
      end

      {
        # Default is EMPTY, not "*" — deny by default (ADR-0018).
        origins: origins.join(","),
        methods: tokens(source, "TINA4_CORS_METHODS", "GET, POST, PUT, PATCH, DELETE, OPTIONS", "an HTTP method name"),
        headers: tokens(source, "TINA4_CORS_HEADERS", "Content-Type,Authorization,X-Request-ID", "a header name"),
        expose_headers: tokens(source, "TINA4_CORS_EXPOSE_HEADERS", "X-Request-ID",
                               "a header name ('*' is not accepted here)"),
        max_age: max_age(source).to_s,
        credentials: credentials.to_s
      }.freeze
    end

    # What browser code may read off the ACTUAL response; a preflight carries none.
    def expose(config, preflight)
      return {} if preflight || config[:expose_headers].to_s.empty?

      { "access-control-expose-headers" => config[:expose_headers] }
    end

    def raw(source, key)
      value = source[key]
      value.nil? || value.strip.empty? ? nil : value
    end

    def origins(source)
      value = raw(source, "TINA4_CORS_ORIGINS")
      return [] if value.nil?

      origins = setting_list("TINA4_CORS_ORIGINS", value).map { |entry| origin!(entry) }.uniq
      if origins.include?("*") && origins.length > 1
        raise CorsConfigError, "TINA4_CORS_ORIGINS='#{value}' is not valid: '*' allows every origin and must " \
                               "be the only entry. List the origins, or use '*' alone."
      end

      origins
    end

    def origin!(entry)
      origin = configured_origin(entry)
      return origin unless origin.nil?

      raise CorsConfigError, "TINA4_CORS_ORIGINS entry '#{entry}' is not an origin: write it as " \
                             "scheme://host[:port] (http or https, no path, query or wildcard host), " \
                             "or null, or '*' on its own."
    end

    # scheme://host[:port] for a configured origin, "*" or "null", or nil when it is not one.
    def configured_origin(entry)
      return entry if ["*", "null"].include?(entry)

      match = ORIGIN.match(entry)
      return nil unless match

      scheme = match[1].downcase
      port = match[3]&.to_i
      host = "#{scheme}://#{match[2].downcase}"
      port.nil? || port == DEFAULT_PORTS[scheme] ? host : "#{host}:#{port}"
    end

    def tokens(source, key, default, what)
      value = raw(source, key)
      return default if value.nil?

      setting_list(key, value).each do |item|
        if !TOKEN.match?(item) || (key == "TINA4_CORS_EXPOSE_HEADERS" && item == "*")
          raise CorsConfigError, "#{key} entry '#{item}' is not #{what}."
        end
      end.uniq(&:downcase).join(", ")
    end

    def credentials(source)
      value = raw(source, "TINA4_CORS_CREDENTIALS")
      return false if value.nil?

      flag = value.strip.downcase
      return TRUE_VALUES.include?(flag) if TRUE_VALUES.include?(flag) || FALSE_VALUES.include?(flag)

      raise CorsConfigError, "TINA4_CORS_CREDENTIALS='#{value}' is not valid: set it to true or false."
    end

    def max_age(source)
      value = raw(source, "TINA4_CORS_MAX_AGE")
      return 86_400 if value.nil?

      digits = value.strip
      return digits.to_i if digits.match?(/\A[0-9]+\z/) && digits.to_i <= MAX_AGE_LIMIT

      raise CorsConfigError, "TINA4_CORS_MAX_AGE='#{value}' is not valid: set it to a whole number of " \
                             "seconds, 0 or more."
    end

    # A list setting: a JSON array of strings, or a comma-separated string.
    def setting_list(key, value)
      text = value.strip
      items = text.start_with?("[") ? json_list(key, value) : text.split(",", -1)
      items = items.map(&:strip)
      return items unless items.include?("")

      raise CorsConfigError, "#{key}='#{value}' is not valid: it has an empty entry. Remove the extra comma."
    end

    def json_list(key, value)
      parsed = JSON.parse(value.strip)
      return parsed if parsed.is_a?(Array) && parsed.all? { |item| item.is_a?(String) }

      raise CorsConfigError, "#{key}='#{value}' is not valid: a list in [...] must be a JSON array of strings."
    rescue JSON::ParserError
      raise CorsConfigError, "#{key}='#{value}' is not valid: a list in [...] must be a JSON array of strings."
    end
  end
end
