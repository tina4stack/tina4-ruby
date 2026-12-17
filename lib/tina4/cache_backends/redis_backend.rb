# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "json"
require "socket"
require "uri"
require_relative "base_backend"

module Tina4
  module CacheBackends
    # Redis / Valkey backend (parity with Python _RedisBackend). Uses the
    # `redis` gem if it is installed, otherwise falls back to the raw RESP
    # protocol over a TCP socket — so it works with zero runtime dependencies.
    #
    # URL form: scheme://[user[:password]@]host[:port][/db]. Credentials may
    # also be supplied via TINA4_CACHE_USERNAME / TINA4_CACHE_PASSWORD (parity
    # with TINA4_DATABASE_USERNAME / TINA4_DATABASE_PASSWORD). Wrong credentials
    # cause available? to return false, so the factory falls back to file.
    class RedisBackend < BaseBackend
      PREFIX = "tina4:cache:"

      def initialize(url: "redis://localhost:6379", max_entries: 1000, name: "redis")
        @max_entries = max_entries
        @name = name
        @hits = 0
        @misses = 0
        @client = nil
        @use_raw = false

        parse_url(url)

        # Try the redis gem first.
        begin
          require "redis"
          kwargs = { host: @host, port: @port, db: @db, timeout: 5 }
          kwargs[:password] = @password if @password
          kwargs[:username] = @username if @username
          @client = Redis.new(**kwargs)
          @client.ping
          @available = true
        rescue LoadError, StandardError
          @client = nil
          @use_raw = true
          # No gem — usable only if the server answers (and authenticates).
          @available = probe
        end
      end

      def available?
        @available
      end

      def get(key)
        full_key = PREFIX + key
        raw = if @client
                begin
                  @client.get(full_key)
                rescue StandardError => e
                  warn_swallowed("get", e)
                  nil
                end
              elsif @use_raw
                resp_command("get", "GET", full_key)
              end

        if raw.nil?
          @misses += 1
          return nil
        end
        @hits += 1
        begin
          JSON.parse(raw)
        rescue JSON::ParserError, TypeError
          raw
        end
      end

      def set(key, value, ttl)
        full_key = PREFIX + key
        serialized = JSON.generate(value)
        if @client
          begin
            if ttl > 0
              @client.setex(full_key, ttl, serialized)
            else
              @client.set(full_key, serialized)
            end
          rescue StandardError => e
            warn_swallowed("set", e)
          end
        elsif @use_raw
          if ttl > 0
            resp_command("set", "SETEX", full_key, ttl.to_s, serialized)
          else
            resp_command("set", "SET", full_key, serialized)
          end
        end
      end

      def delete(key)
        full_key = PREFIX + key
        if @client
          begin
            @client.del(full_key) > 0
          rescue StandardError => e
            warn_swallowed("delete", e)
            false
          end
        elsif @use_raw
          resp_command("delete", "DEL", full_key) == "1"
        else
          false
        end
      end

      # Remove EVERY entry this cache can serve - on BOTH transports.
      #
      # The raw RESP path used to be an empty branch with a comment: "no easy
      # pattern delete, rely on TTL". That made clear() a no-op on the
      # ZERO-DEPENDENCY default install, so a write never invalidated the
      # persistent DB query cache and every instance kept serving pre-write rows
      # until the TTL ran out (ADR-0024 rule 4: the default provider counts
      # double).
      #
      # SCAN, not KEYS: clear() runs on every write in persistent DB-cache mode,
      # and KEYS is O(N) and blocks the whole server for its duration. Redis's
      # own documentation says to prefer SCAN in production.
      #
      # The scan is scoped to our prefix, so another application sharing the
      # server is untouched. FLUSHALL/FLUSHDB would take their data with it and
      # is never used here.
      def clear
        @hits = 0
        @misses = 0
        walk_prefixed_keys("clear") { |keys, sock| delete_batch(keys, sock) }
        nil
      end

      # Report OUR entries, counted with a scoped SCAN.
      #
      # size used to be a hardcoded 0 unless the `redis` GEM was loaded, so on
      # the ZERO-DEPENDENCY raw RESP transport - the default install - stats
      # reported 0 no matter how many entries were cached. Anything reading that
      # number (a dashboard, db.cache_stats, an operator checking whether a
      # clear worked) was reading a constant.
      def stats
        { hits: @hits, misses: @misses, size: walk_prefixed_keys("stats") { |_keys, _sock| nil }, backend: @name }
      end

      def name
        @name
      end

      private

      def parse_url(url)
        url = "redis://#{url}" unless url.include?("://")
        # Normalise valkey:// → redis:// so URI parses host/port/userinfo.
        normalised = url.sub(%r{^valkey://}, "redis://")
        uri = URI.parse(normalised)
        @host = uri.host || "localhost"
        @port = uri.port || 6379
        db_path = (uri.path || "").sub(%r{^/}, "")
        @db = db_path =~ /\A\d+\z/ ? db_path.to_i : 0
        url_user = uri.user && !uri.user.empty? ? URI.decode_www_form_component(uri.user) : nil
        url_pass = uri.password && !uri.password.empty? ? URI.decode_www_form_component(uri.password) : nil
        @username = url_user || (env_nonempty("TINA4_CACHE_USERNAME"))
        @password = url_pass || (env_nonempty("TINA4_CACHE_PASSWORD"))
      rescue URI::InvalidURIError
        @host = "localhost"
        @port = 6379
        @db = 0
        @username = env_nonempty("TINA4_CACHE_USERNAME")
        @password = env_nonempty("TINA4_CACHE_PASSWORD")
      end

      def env_nonempty(key)
        v = ENV[key]
        v && !v.empty? ? v : nil
      end

      # Real AUTH+PING handshake so wrong credentials also fall back to file.
      # It talks to the socket directly, not through resp_command: a probe that
      # fails is the factory's to report ("falling back to 'file'"), not a
      # swallowed operation, so it must not log "serving fail-open".
      def probe
        resp_exchange("PING") == "PONG"
      rescue StandardError
        false
      end

      # Encode one command as a RESP array of bulk strings.
      def resp_encode(*args)
        out = +"*#{args.size}\r\n"
        args.each do |arg|
          value = arg.to_s
          out << "$#{value.bytesize}\r\n#{value}\r\n"
        end
        out
      end

      # Read ONE complete RESP reply and return String | nil | Array.
      #
      # Reads through the socket's BUFFERED gets/read so a reply larger than one
      # socket read is assembled in full. The previous implementation did a
      # single recv(65536) and string-split the result, which silently truncated
      # any bulk value or multi-bulk reply bigger than that buffer - so a large
      # cached entry came back corrupt and a key scan came back short.
      # A RESP error reply (the "-" prefix, e.g. WRONGTYPE) still returns nil -
      # the caller stays fail-open - but its message is pushed onto the optional
      # +error_out+ array so the caller can log the swallowed backend error
      # instead of losing it silently. The callers that do not care (the
      # AUTH/SELECT handshake, the recursive multi-bulk read) omit it.
      def resp_read(sock, error_out = nil)
        line = sock.gets("\r\n")
        return nil if line.nil?

        prefix = line[0]
        body = line[1..].to_s.chomp
        case prefix
        when "+", ":" then body
        when "-"
          error_out << body if error_out
          nil
        when "$" then resp_read_bulk(sock, body.to_i)
        when "*" then resp_read_array(sock, body.to_i)
        else body
        end
      end

      # A bulk string: exactly `length` bytes, then the trailing CRLF.
      def resp_read_bulk(sock, length)
        return nil if length.negative?

        payload = sock.read(length + 2)
        return nil if payload.nil?

        payload[0, length].to_s.force_encoding(Encoding::UTF_8)
      end

      # A multi-bulk array: `count` complete replies, read recursively.
      def resp_read_array(sock, count)
        return nil if count.negative?

        Array.new(count) { resp_read(sock) }
      end

      # Open an authenticated RESP socket. The caller closes it.
      #
      # Kept separate from resp_command so a multi-step conversation (the SCAN
      # cursor loop in clear) runs over ONE connection instead of reconnecting
      # per command.
      def resp_session
        sock = TCPSocket.new(@host, @port)
        begin
          # SO_RCVTIMEO bounds the raw syscalls; IO#timeout (Ruby 3.2+) is the
          # one that bounds the BUFFERED gets/read this class uses, so a server
          # that accepts the connection and never replies cannot hang a request.
          sock.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVTIMEO, [5, 0].pack("l_2"))
          sock.timeout = 5 if sock.respond_to?(:timeout=)
          resp_authenticate(sock)
          # A rejected SELECT raises: carrying on would serve database 0.
          resp_call(sock, "SELECT", @db) if @db != 0
        rescue StandardError
          close_quietly(sock)
          raise
        end
        sock
      end

      def resp_authenticate(sock)
        return unless @password

        sock.write(@username ? resp_encode("AUTH", @username, @password) : resp_encode("AUTH", @password))
        raise IOError, "redis AUTH rejected" unless resp_read(sock) == "OK"
      end

      # Send one command on an open session and return its reply. A RESP error
      # reply ("-WRONGTYPE ...", "-NOPERM ...") raises with the server's text,
      # so a caller cannot mistake it for a nil and swallow it without a trace.
      def resp_call(sock, *args)
        sock.write(resp_encode(*args))
        error_out = []
        reply = resp_read(sock, error_out)
        raise IOError, error_out.first unless error_out.empty?

        reply
      end

      # One command over a fresh authenticated session. Raises on failure.
      def resp_exchange(*args)
        sock = resp_session
        resp_call(sock, *args)
      ensure
        close_quietly(sock)
      end

      # Run one cache operation over raw RESP, fail-open. +op+ is the operation
      # name the warning reports (get, set, delete), never the wire command.
      # Returns the decoded reply: a String for simple/bulk/integer replies, nil
      # for a nil reply or a failure, and an Array for a multi-bulk reply.
      def resp_command(op, *args)
        resp_exchange(*args)
      rescue StandardError => e
        warn_swallowed(op, e)
        nil
      end

      # Walk every key under our PREFIX, yielding each non-empty batch with the
      # open raw socket (nil on the gem transport). Returns how many keys were
      # seen, or 0 when the walk fails.
      #
      # ONE walk drives clear and stats, on BOTH transports, so the two can never
      # disagree about what this cache holds. A failure is swallowed here, once,
      # and reported under the operation that asked: clear or stats.
      #
      # SCAN, not KEYS: clear runs on every write in persistent DB-cache mode,
      # and KEYS is O(N) and blocks the whole server for its duration. Redis's
      # own documentation says to prefer SCAN.
      def walk_prefixed_keys(op, &on_batch)
        @client ? walk_with_client(&on_batch) : walk_with_raw_resp(&on_batch)
      rescue StandardError => e
        warn_swallowed(op, e)
        0
      end

      # The scoped walk over the `redis` gem client.
      def walk_with_client
        seen = 0
        cursor = "0"
        loop do
          cursor, keys = @client.scan(cursor, match: "#{PREFIX}*", count: 500)
          if keys && !keys.empty?
            seen += keys.size
            yield(keys, nil)
          end
          break if cursor.nil? || cursor.to_s == "0"
        end
        seen
      end

      # The same walk over raw RESP: the whole cursor loop runs over ONE
      # connection, so a DEL batch never reconnects. An error reply to SCAN or
      # DEL raises (resp_call) instead of ending the walk as if it were empty.
      def walk_with_raw_resp
        seen = 0
        sock = resp_session
        cursor = "0"
        loop do
          reply = resp_call(sock, "SCAN", cursor, "MATCH", "#{PREFIX}*", "COUNT", "500")
          break unless reply.is_a?(Array) && reply.size == 2

          cursor, keys = reply
          if keys.is_a?(Array) && !keys.empty?
            seen += keys.size
            yield(keys, sock)
          end
          break if cursor.nil? || cursor == "0"
        end
        seen
      ensure
        close_quietly(sock)
      end

      def delete_batch(keys, sock)
        sock ? resp_call(sock, "DEL", *keys) : @client.del(*keys)
      end

      def close_quietly(sock)
        sock&.close
      rescue StandardError
        nil
      end
    end
  end
end
