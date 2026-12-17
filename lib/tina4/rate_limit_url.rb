# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "uri"

module Tina4
  # TINA4_RATE_LIMIT_URL (ADR-0049): memory:// for one process, or
  # redis|valkey://[[user]:password@]host[:port][/db][?prefix=name] to share one
  # quota between workers. Port 6379, db 0 and prefix "tina4:rl" by default;
  # the stored key is "<prefix>:<key>". A URL that cannot work raises
  # RateLimitConfigError naming the setting, and no message ever carries the
  # password.
  module RateLimitUrl
    DEFAULT = "memory://"
    DEFAULT_PREFIX = "tina4:rl"
    SHARED_SCHEMES = %w[redis valkey].freeze

    Parsed = Struct.new(:scheme, :host, :port, :db, :username, :password, :prefix, :raw, keyword_init: true)

    class << self
      # Parse the setting. Raises RateLimitConfigError.
      def parse(raw)
        text = raw.to_s.strip
        return memory if text.empty? || text == DEFAULT

        match = text.match(%r{\A(?<scheme>[A-Za-z][A-Za-z0-9+.\-]*)://(?<rest>.*)\z}m)
        invalid!(text, "it has no scheme") unless match
        scheme = match[:scheme].downcase
        invalid!(text, "#{scheme}:// is not a rate-limit provider") unless SHARED_SCHEMES.include?(scheme)

        shared(text, scheme, match[:rest])
      end

      # The URL with any password replaced by ***, safe for a log line. Both
      # forms are covered: user:password@ and the bare password@.
      def redact(raw)
        raw.to_s.sub(%r{\A([^:/?#]*://)([^@/?#]*)@}) do
          scheme, userinfo = Regexp.last_match(1), Regexp.last_match(2)
          user = userinfo.include?(":") ? "#{userinfo.split(':', 2).first}:" : ""
          "#{scheme}#{user}***@"
        end
      end

      private

      def memory
        Parsed.new(scheme: "memory", host: "", port: 0, db: 0, username: nil, password: nil,
                   prefix: DEFAULT_PREFIX, raw: DEFAULT)
      end

      def shared(text, scheme, rest)
        rest, _, query = rest.partition("?")
        authority, _, path = rest.partition("/")
        username, password, hostport = split_userinfo(authority)
        host, port = split_hostport(text, hostport)
        invalid!(text, "it has no host") if host.empty?

        Parsed.new(scheme: scheme, host: host, port: port_number(text, port), db: db_number(text, path),
                   username: username, password: password, prefix: prefix_from(query), raw: text)
      end

      def port_number(text, port)
        return 6379 if port.empty?
        return port.to_i if port.match?(/\A[0-9]+\z/) && port.to_i.between?(1, 65_535)

        invalid!(text, "the port #{port.inspect} is not a number from 1 to 65535")
      end

      def db_number(text, path)
        db = path.delete_prefix("/").delete_suffix("/")
        return 0 if db.empty?
        return db.to_i if db.match?(/\A[0-9]+\z/)

        invalid!(text, "the database #{db.inspect} is not a number")
      end

      def invalid!(text, reason)
        raise RateLimitConfigError,
              "TINA4_RATE_LIMIT_URL=#{redact(text).inspect} is not valid: #{scrub(reason, text)}. Use memory:// " \
              "for one process, or redis://[[user]:password@]host[:port][/db][?prefix=name] (valkey:// too)."
      end

      # A reason quoting part of the URL must not quote its password either.
      def scrub(reason, url)
        authority = url.to_s.sub(%r{\A[^:/?#]*://}, "").partition("/").first.partition("?").first
        _, password, = split_userinfo(authority)
        password.nil? || password.empty? ? reason : reason.to_s.gsub(password, "***")
      end

      # [username, password, host:port] from the authority. redis://secret@host
      # is the password form many clients accept.
      def split_userinfo(authority)
        at = authority.rindex("@")
        return [nil, nil, authority] unless at

        user, colon, secret = authority[0...at].partition(":")
        hostport = authority[(at + 1)..]
        return [nil, decode(user), hostport] if colon.empty?

        [user.empty? ? nil : decode(user), decode(secret), hostport]
      end

      def split_hostport(text, hostport)
        if hostport.start_with?("[")
          close = hostport.index("]")
          invalid!(text, "the host is malformed") unless close
          return [hostport[1...close], hostport[(close + 1)..].delete_prefix(":")]
        end
        return [hostport, ""] unless hostport.include?(":")

        host, _, port = hostport.rpartition(":")
        [host, port]
      end

      def prefix_from(query)
        return DEFAULT_PREFIX if query.nil? || query.empty?

        value = URI.decode_www_form(query).find { |name, _| name == "prefix" }&.last
        value.nil? || value.empty? ? DEFAULT_PREFIX : value
      rescue ArgumentError
        DEFAULT_PREFIX
      end

      def decode(text)
        URI.decode_www_form_component(text.to_s)
      rescue ArgumentError
        text.to_s
      end
    end
  end
end
