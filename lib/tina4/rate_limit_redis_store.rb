# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.
require "socket"
require_relative "session_handlers/resp_client"

module Tina4
  # The shared provider over raw RESP (ADR-0049). See rate_limiter.rb.
  class RateLimiter
    # The shared provider's atomic consume. Byte-identical in the four
    # frameworks and in plan/v3/fixtures/rate_limit_contract.json
    # (algorithm.redis_script).
    REDIS_SCRIPT = [
      "local limit = tonumber(ARGV[1])",
      "local window = tonumber(ARGV[2])",
      "local t = redis.call('TIME')",
      "local now = tonumber(t[1]) + tonumber(t[2]) / 1000000",
      "local s = redis.call('HMGET', KEYS[1], 'tokens', 'updated')",
      "local tokens = tonumber(s[1])",
      "local updated = tonumber(s[2])",
      "if tokens == nil or updated == nil then tokens = limit; updated = now end",
      "local elapsed = now - updated",
      "if elapsed < 0 then elapsed = 0 end",
      "tokens = math.min(limit, tokens + elapsed * limit / window)",
      "local allowed = 0",
      "if tokens >= 1 then tokens = tokens - 1; allowed = 1 end",
      "local full_in = (limit - tokens) * window / limit",
      "local retry = 0",
      "if allowed == 0 then retry = math.max(1, math.ceil((1 - tokens) * window / limit)) end",
      "local ttl = math.ceil(full_in * 1000)",
      "if ttl > 0 then",
      "  redis.call('HSET', KEYS[1], 'tokens', string.format('%.17g', tokens), 'updated', string.format('%.17g', now))",
      "  redis.call('PEXPIRE', KEYS[1], ttl)",
      "else",
      "  redis.call('DEL', KEYS[1])",
      "end",
      "return {allowed, math.floor(tokens), math.ceil(now + full_in), retry}"
    ].join("\n").freeze

    # The shared provider: one atomic script over raw RESP on one kept
    # connection, no client library. AUTH and SELECT come from the URL.
    class RedisStore < Tina4::SessionHandlers::RespClient
      attr_reader :url

      def initialize(url, timeout: 2)
        super(host: url.host, port: url.port, password: url.password, db: url.db, timeout: timeout)
        @url = url
        @lock = Mutex.new
        @sock = nil
      end

      def scheme
        @url.scheme
      end

      def key(key)
        "#{@url.prefix}:#{key}"
      end

      def consume(key, limit, window, _mono_now = nil, _epoch_now = nil)
        reply = command("EVAL", REDIS_SCRIPT, "1", key(key), limit.to_i.to_s, window.to_f.to_s)
        unless reply.is_a?(Array) && reply.size == 4
          raise ProviderUnavailable, "unexpected reply from the provider"
        end

        allowed, remaining, reset, retry_after = reply.map(&:to_i)
        Decision.new(allowed == 1, limit.to_i, remaining, reset, retry_after)
      end

      def reset(key = nil)
        return false if key.nil?

        command("DEL", key(key)).to_i.positive?
      end

      def ping
        raise ProviderUnavailable, "the provider did not answer PING" unless command("PING") == "PONG"
      end

      def close
        @lock.synchronize { drop }
        nil
      end

      # One command on the kept connection, opened (AUTH, SELECT) on first use
      # and after any failure. Every failure is ProviderUnavailable.
      def command(*args)
        @lock.synchronize do
          connect if @sock.nil?
          write_command(@sock, *args)
          reply = read_reply(@sock)
          raise ProviderUnavailable, reply.message if reply.is_a?(Tina4::SessionHandlers::RespError)

          reply
        rescue ProviderUnavailable
          drop
          raise
        rescue IOError, SystemCallError, SocketError, Tina4::SessionHandlers::RespError => e
          drop
          raise ProviderUnavailable, e.message
        end
      end

      private

      def connect
        sock = Socket.tcp(@url.host, @url.port, connect_timeout: @timeout)
        sock.timeout = @timeout if sock.respond_to?(:timeout=)
        @sock = sock
        if @url.password
          auth = @url.username ? ["AUTH", @url.username, @url.password] : ["AUTH", @url.password]
          handshake(*auth)
        end
        handshake("SELECT", @url.db.to_s) if @url.db != 0
      end

      def handshake(*args)
        write_command(@sock, *args)
        reply = read_reply(@sock)
        raise ProviderUnavailable, "#{args.first} rejected: #{reply.message}" if reply.is_a?(Tina4::SessionHandlers::RespError)
      end

      def drop
        @sock&.close
      rescue IOError, SystemCallError
        nil
      ensure
        @sock = nil
      end
    end
  end
end
