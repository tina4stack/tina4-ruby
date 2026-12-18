# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "time"
require "digest"

module Tina4
  # Multi-backend response cache for GET requests.
  #
  # Public surface (parity with Python tina4_python.cache):
  #   - Tina4::ResponseCache — middleware class
  #   - Tina4.cache_stats     — module function returning cache stats
  #   - Tina4.clear_cache     — module function flushing all cached entries
  #   - Tina4.cache_get / cache_set / cache_delete — module-level KV API
  #
  # The internal lookup/store of GET responses is performed by the middleware
  # hooks (before_cache, after_cache) and is NOT exposed publicly. Use the
  # middleware by attaching ResponseCache to your route, not by calling
  # the (private) internal_lookup / internal_store directly.
  #
  # Backends are selected via the TINA4_CACHE_BACKEND env var and built by the
  # unified factory (Tina4::CacheBackends.create_backend):
  #   memory    — in-process LRU cache (default, zero deps)
  #   file      — JSON files in data/cache/
  #   redis     — Redis (redis gem or raw RESP over TCP)
  #   valkey    — Valkey (Redis wire protocol; reports "valkey")
  #   memcached — Memcached (zero-dep text protocol over TCP)
  #   mongodb   — MongoDB TTL collection (requires the mongo gem)
  #   database  — tina4_cache table in any Tina4-supported database
  #
  # A configured network/driver backend that is unreachable degrades to the
  # file backend (a real working cache), never a silent no-op.
  #
  # Environment:
  #   TINA4_CACHE_BACKEND      — memory|file|redis|valkey|memcached|mongodb|database
  #   TINA4_CACHE_URL           — connection URL (redis/valkey/memcached/mongo) OR
  #                               SQL URL for database (falls back to TINA4_DATABASE_URL)
  #   TINA4_CACHE_TTL           — default TTL in seconds  (default: 60)
  #   TINA4_CACHE_MAX_ENTRIES   — maximum cache entries   (default: 1000)
  #   TINA4_CACHE_DIR           — file backend directory  (default: data/cache)
  #   TINA4_CACHE_USERNAME / TINA4_CACHE_PASSWORD — credentials when not in the URL
  #
  class ResponseCache
    # vary / vary_values carry the RFC 9111 s4.1 bookkeeping: the field names
    # the origin nominated, and the values they had on the request that caused
    # this response to be stored.
    CacheEntry = Struct.new(:body, :content_type, :status_code, :expires_at, :vary, :vary_values)

    # @param ttl [Integer] default TTL in seconds (0 = disabled)
    # @param max_entries [Integer] maximum cache entries
    # @param status_codes [Array<Integer>] only cache these status codes
    # @param backend [String, nil] cache backend: memory|redis|file
    # @param cache_url [String, nil] Redis URL
    # @param cache_dir [String, nil] File cache directory
    def initialize(ttl: nil, max_entries: nil, status_codes: [200],
                   backend: nil, cache_url: nil, cache_dir: nil)
      @ttl = ttl || (ENV["TINA4_CACHE_TTL"] ? ENV["TINA4_CACHE_TTL"].to_i : 60)
      @max_entries = max_entries || (ENV["TINA4_CACHE_MAX_ENTRIES"] ? ENV["TINA4_CACHE_MAX_ENTRIES"].to_i : 1000)
      @status_codes = status_codes
      @backend_name = backend || ENV.fetch("TINA4_CACHE_BACKEND", "memory").downcase.strip
      @cache_url = cache_url || ENV.fetch("TINA4_CACHE_URL", "redis://localhost:6379")
      @cache_dir = cache_dir || ENV.fetch("TINA4_CACHE_DIR", "data/cache")
      @store = {}
      @mutex = Mutex.new
      @hits = 0
      @misses = 0

      # Initialize backend
      init_backend
    end

    # Check if caching is enabled.
    #
    # @return [Boolean]
    def enabled?
      @ttl > 0
    end

    # ── Middleware hooks ────────────────────────────────────────────

    # Middleware hook — checks for a cached entry before the route handler runs.
    # If a cached entry exists for this GET request, short-circuits by replacing
    # the response. Otherwise tags the request so after_cache can capture the
    # response.
    def before_cache(request, response)
      return [request, response] unless enabled?

      method = (request.respond_to?(:method) ? request.method : "GET").to_s.upcase
      return [request, response] unless method == "GET"

      url = request.respond_to?(:url) ? request.url : (request.respond_to?(:path) ? request.path : "/")
      hit = internal_lookup(method, url, request)
      if hit
        if response.respond_to?(:call)
          new_response = response.call(hit.body, hit.status_code, hit.content_type)
          set_cache_headers(new_response, "HIT", remaining_ttl(hit.expires_at).round)
          # Returning the Response OBJECT is what short-circuits. Returning the
          # [request, response] pair only REBINDS and continues, so the handler
          # ran anyway and the cache never saved a single call -- while still
          # stamping X-Cache: HIT, which made the header a lie.
          return new_response
        end
      end

      # Tag for after_cache
      if request.respond_to?(:[]=)
        request[:_cache_method] = method
        request[:_cache_url] = url
      else
        request.instance_variable_set(:@_cache_method, method)
        request.instance_variable_set(:@_cache_url, url)
      end
      [request, response]
    end

    # Middleware hook — captures the response body and stores it after the
    # route handler runs. Returns nil: an after hook that keeps the response
    # returns nothing (ADR-0045 after table); the response is changed in place.
    def after_cache(request, response)
      return nil unless enabled?

      # Read the tags using the SAME mechanism before_cache wrote them with.
      # before_cache keys the write on respond_to?(:[]=), so read the same way:
      # a Tina4::Request responds to #[] (read-only param lookup) but NOT #[]=,
      # so the tags live on instance variables, not the param hash.
      if request.respond_to?(:[]=)
        method = request[:_cache_method]
        url = request[:_cache_url]
      else
        method = request.instance_variable_get(:@_cache_method)
        url = request.instance_variable_get(:@_cache_url)
      end
      return nil if method.nil? || url.nil?

      # This response came OUT of the cache; re-storing it would also overwrite
      # its X-Cache: HIT header with MISS.
      return nil if header_value(response, "X-Cache") == "HIT"

      status, content_type, body = response_parts(response)
      stored_ttl = internal_store(method, url, status.to_i, content_type.to_s, body, request: request, response: response)
      # X-Cache: MISS only when the response was stored, with the lifetime it
      # was stored for (the TTL cut to the response's own freshness lifetime).
      # A response the cache did not store carries neither header (ADR-0020,
      # x-cache-ttl-reports-the-entry-lifetime: Python's rule, four-way).
      set_cache_headers(response, "MISS", stored_ttl) if stored_ttl
      nil
    end

    # ── Class-level hooks, so `middleware: [Tina4::ResponseCache]` works ──

    class << self
      # A cached route's middleware list with exactly ONE response cache on it,
      # for Route#cache and Route#middleware. With no cache listed (the class, an
      # instance, or a "ResponseCache[:ttl]" spec) the spec is appended:
      # "ResponseCache" uses TINA4_CACHE_TTL (default 60). With one or more
      # listed, one is kept in the first one's place and the rest are dropped:
      # a declared +ttl+ makes it "ResponseCache:<ttl>"; without one, a listed
      # cache with its own TTL beats the bare "ResponseCache" a declaration added.
      def attach_to(middleware, ttl = nil)
        spec = ttl.nil? ? "ResponseCache" : "ResponseCache:#{Integer(ttl)}"
        listed = middleware.each_index.select { |i| middleware_entry?(middleware[i]) }
        return middleware.dup + [spec] if listed.empty?

        kept = ttl ? spec : middleware[listed.find { |i| middleware[i] != "ResponseCache" } || listed.first]
        middleware.each_with_index.filter_map do |mw, i|
          next mw unless listed.include?(i)

          kept if i == listed.first
        end
      end

      # Whether a route middleware entry is the response cache.
      def middleware_entry?(middleware)
        return middleware.partition(":").first == "ResponseCache" if middleware.is_a?(::String)

        middleware == self || middleware.is_a?(self)
      end

      # Middleware.discover_methods walks klass.singleton_class and calls
      # klass.send(name, ...) -- it finds CLASS methods only. before_cache and
      # after_cache are INSTANCE methods, so attaching the class discovered no
      # hooks at all and the cache was a SILENT no-op: no warning, no header,
      # no caching. These two delegate to the module-level singleton (the same
      # instance Tina4.cache_get uses), which reads TTL and backend from ENV.
      #
      # @param request [Object]
      # @param response [Object]
      # @return [Tina4::Response, Array] the Response on a HIT (short-circuit),
      #   otherwise the [request, response] pair
      def before_response_cache(request, response)
        Tina4.cache_instance.before_cache(request, response)
      end

      # @param request [Object]
      # @param response [Object]
      # Stores the response through the shared instance and returns nil: an
      # after hook that keeps the response returns nil (ADR-0045 after table; a
      # returned pair would be kept too, with a warning in the log).
      #
      # @return [nil]
      def after_response_cache(request, response)
        Tina4.cache_instance.after_cache(request, response)
        nil
      end
    end

    # ── Direct Cache API (same across all 4 languages) ──────────

    # Get a value from the cache by key.
    #
    # @param key [String]
    # @return [Object, nil]
    def cache_get(key)
      full_key = "direct:#{key}"
      raw = backend_get(full_key)

      if raw.nil?
        @mutex.synchronize { @misses += 1 }
        return nil
      end

      if raw.is_a?(Hash)
        expires_at = raw["expires_at"] || raw[:expires_at] || 0
        if expires_at > 0 && Time.now.to_f > expires_at
          backend_delete(full_key)
          @mutex.synchronize { @misses += 1 }
          return nil
        end
        @mutex.synchronize { @hits += 1 }
        raw["value"] || raw[:value]
      else
        @mutex.synchronize { @hits += 1 }
        raw
      end
    end

    # Store a value in the cache with optional TTL.
    #
    # @param key [String]
    # @param value [Object]
    # @param ttl [Integer] TTL in seconds (0 uses default)
    def cache_set(key, value, ttl: 0)
      effective_ttl = ttl > 0 ? ttl : @ttl
      effective_ttl = 60 if effective_ttl <= 0 # fallback for direct API
      full_key = "direct:#{key}"
      entry = {
        "value" => value,
        "expires_at" => Time.now.to_f + effective_ttl
      }
      backend_set(full_key, entry, effective_ttl)
    end

    # Delete a key from the cache.
    #
    # @param key [String]
    # @return [Boolean]
    def cache_delete(key)
      backend_delete("direct:#{key}")
    end

    # Get cache statistics.
    #
    # @return [Hash] with :hits, :misses, :size, :backend, :keys
    def cache_stats
      if memory_backend?
        @mutex.synchronize do
          now = Time.now.to_f
          @store.reject! { |_k, v| v.is_a?(CacheEntry) && now > v.expires_at }
          { hits: @hits, misses: @misses, size: @store.size, backend: @backend_name, keys: @store.keys.dup }
        end
      else
        st = @backend.stats
        { hits: @hits, misses: @misses, size: st[:size], backend: @backend_name, keys: [] }
      end
    end

    # Clear all cached responses.
    def clear_cache
      if memory_backend?
        @mutex.synchronize do
          @hits = 0
          @misses = 0
          @store.clear
        end
      else
        @mutex.synchronize do
          @hits = 0
          @misses = 0
        end
        @backend.clear
      end
    end

    # Remove expired entries.
    #
    # @return [Integer] number of entries removed
    def sweep
      if memory_backend?
        @mutex.synchronize do
          now = Time.now.to_f
          keys_to_remove = @store.select { |_k, v| v.is_a?(CacheEntry) && now > v.expires_at }.keys
          keys_to_remove += @store.select { |_k, v| v.is_a?(Hash) && (v["expires_at"] || 0) > 0 && now > (v["expires_at"] || 0) }.keys
          keys_to_remove.each { |k| @store.delete(k) }
          keys_to_remove.size
        end
      else
        # Every backend answers sweep now - the base class returns 0 for the
        # providers that expire server-side, and memory/file/database return a
        # real count. The respond_to?(:sweep) guard that used to be here could
        # not tell "not supported" from "evicted nothing".
        @backend.sweep
      end
    end

    # Current TTL setting.
    attr_reader :ttl

    # Maximum entries setting.
    attr_reader :max_entries

    # Active backend name.
    def backend_name
      @backend_name
    end

    # @internal Test seam — exercises the same path the middleware uses.
    # Public for parity tests only; do not use in application code.
    def _internal_lookup(method, url)
      internal_lookup(method, url)
    end

    # @internal Test seam — exercises the same path the middleware uses.
    # Public for parity tests only; do not use in application code.
    def _internal_store(method, url, status_code, content_type, body, ttl: nil)
      internal_store(method, url, status_code, content_type, body, ttl: ttl)
    end

    private

    # Build a cache key from method and URL.
    def cache_key(method, url)
      "#{method}:#{url}"
    end

    # The key a response to this request is stored under: the URL key for an
    # anonymous request; for one with credentials, the URL key plus a hash of
    # those credentials (see #credential_hash), so the entry can only be found
    # again by a request carrying the same ones.
    def stored_key(method, url, request)
      credential = credential_hash(request)
      return cache_key(method, url) if credential.nil?

      "#{cache_key(method, url)}#credential=#{credential}"
    end

    # A hash of the credentials a request carries, or nil for an anonymous one.
    #
    # ADR-0020 rule 1 (amended 2026-12-05): a stored response to a request that
    # carried credentials is only ever served to that same credential. The
    # credentials are the Authorization header (a Bearer token or the API key)
    # and a session that holds an authenticated identity: a live SSO identity
    # or a login token, the same two session slots the auth gate reads. Only
    # this SHA-256 digest enters the cache key, never the raw value. A cookie
    # whose session holds neither is anonymous, and its responses keep the old
    # rules.
    def credential_hash(request)
      return nil if request.nil?

      parts = []
      authorization = header_value(request, "Authorization")
      parts << "authorization\0#{authorization}" unless authorization.nil?
      session = signed_in_session(request)
      parts << "session\0#{session.id}" unless session.nil?
      return nil if parts.empty?

      Digest::SHA256.hexdigest("tina4-response-cache\0" + parts.join("\0"))
    end

    # The request's session when it holds a signed-in identity, else nil. The
    # session is read only when the request already opened it or sent a
    # cookie, so an anonymous request without one never opens a session here.
    def signed_in_session(request)
      session = request.instance_variable_get(:@session) if request.instance_variable_defined?(:@session)
      if session.nil? && !header_value(request, "Cookie").nil? && request.respond_to?(:session)
        session = request.session
      end
      return nil unless session.respond_to?(:get) && session.respond_to?(:id)
      return nil unless present?(session.get("_tina4_sso")) || present?(session.get("token"))
      return nil if session.id.to_s.empty?

      session
    end

    def present?(value)
      !(value.nil? || value == false || value == "")
    end

    # The status, content type and body after_cache stores, read off whatever
    # response object the pipeline hands it.
    def response_parts(response)
      status = if response.respond_to?(:status_code) then response.status_code
               elsif response.respond_to?(:status) then response.status
               else 200
               end
      content_type = response.respond_to?(:content_type) ? response.content_type : "application/json"
      body = response.respond_to?(:body) ? response.body.to_s : response.to_s
      [status, content_type, body]
    end

    # Stamp X-Cache / X-Cache-TTL on a response. `state` is "HIT" or "MISS";
    # `ttl` is the seconds left, rounded (HIT), or the lifetime the entry was
    # stored for (MISS, sent only when the response was stored).
    # Parity with Python/PHP/Node ResponseCache, which set the same two
    # headers (no Cache-Control). No-op for responses that don't carry a
    # mutable headers hash (e.g. test doubles).
    def set_cache_headers(response, state, ttl)
      return unless response.respond_to?(:headers) && response.headers.is_a?(Hash)

      response.headers["X-Cache"] = state
      response.headers["X-Cache-TTL"] = ttl.to_i.to_s
    end

    # Remaining whole seconds until `expires_at` (a monotonic-ish Time.now.to_f
    # epoch), floored at 0 so an entry on the cusp of expiry never reports a
    # negative TTL.
    def remaining_ttl(expires_at)
      remaining = (expires_at || 0) - Time.now.to_f
      remaining.positive? ? remaining : 0
    end

    # Internal: retrieve a cached response. Used by middleware hooks only.
    def internal_lookup(method, url, request = nil)
      return nil unless enabled?
      return nil unless method == "GET"

      # A caller with credentials reads its own entry first. An entry stored
      # for an anonymous request is public by construction and is still served
      # to it (ADR-0020 rule 1); an entry stored for one credential is never
      # served to anyone else, because no other caller can build its key.
      keys = [cache_key(method, url)]
      keys.unshift(stored_key(method, url, request)) unless credential_hash(request).nil?
      keys.each do |key|
        found = usable_entry(key, request)
        if found
          @mutex.synchronize { @hits += 1 }
          return found
        end
      end
      @mutex.synchronize { @misses += 1 }
      nil
    end

    # The entry under `key` when it is fresh and its Vary matches, else nil.
    # An expired entry is deleted on the way.
    def usable_entry(key, request)
      entry = backend_get(key)
      return nil if entry.nil?

      # For memory backend, entry is a CacheEntry; for others, reconstruct
      if entry.is_a?(CacheEntry)
        if Time.now.to_f > entry.expires_at || !vary_matches?(entry, request)
          backend_delete(key) if Time.now.to_f > entry.expires_at
          return nil
        end
        entry
      elsif entry.is_a?(Hash)
        expires_at = entry["expires_at"] || entry[:expires_at] || 0
        rebuilt = CacheEntry.new(
          entry["body"] || entry[:body],
          entry["content_type"] || entry[:content_type],
          entry["status_code"] || entry[:status_code],
          expires_at,
          entry["vary"] || entry[:vary] || [],
          entry["vary_values"] || entry[:vary_values] || {}
        )
        if Time.now.to_f > expires_at || !vary_matches?(rebuilt, request)
          backend_delete(key) if Time.now.to_f > expires_at
          return nil
        end
        rebuilt
      end
    end

    # Internal: store a response in the cache. Used by middleware hooks only.
    # Returns the TTL the entry was stored for, or nil when it was not stored.
    def internal_store(method, url, status_code, content_type, body, ttl: nil, request: nil, response: nil)
      return unless enabled?
      return unless method == "GET"
      return unless @status_codes.include?(status_code)
      return unless may_store?(request, response)

      effective_ttl = ttl || @ttl
      lifetime = freshness_lifetime(response)
      unless lifetime.nil?
        return if lifetime <= 0

        effective_ttl = [effective_ttl, lifetime].min
      end
      key = stored_key(method, url, request)
      expires_at = Time.now.to_f + effective_ttl
      vary = vary_fields(response)
      vary_values = vary.each_with_object({}) { |f, h| h[f] = header_value(request, f) }

      entry_data = {
        "body" => body,
        "content_type" => content_type,
        "status_code" => status_code,
        "expires_at" => expires_at,
        "vary" => vary,
        "vary_values" => vary_values
      }

      case @backend_name
      when "memory"
        @mutex.synchronize do
          if @store.size >= @max_entries && !@store.key?(key)
            oldest_key = @store.keys.first
            @store.delete(oldest_key)
          end
          @store[key] = CacheEntry.new(body, content_type, status_code, expires_at, vary, vary_values)
        end
      else
        backend_set(key, entry_data, effective_ttl)
      end
      effective_ttl
    end

    # ── RFC 9111 conformance (shared-cache rules) ──────────────

    # Response directives that let a SHARED cache store a response to a request
    # carrying Authorization (RFC 9111 s3.5).
    SHARED_CACHE_DIRECTIVES = %w[public s-maxage must-revalidate].freeze

    # The response's own freshness lifetime in seconds, for a SHARED cache.
    #
    # RFC 9111 s4.2.1: s-maxage first, then max-age, then Expires. nil when the
    # response states none, which leaves the configured TTL to decide. A value
    # that cannot be read counts as already stale (0): s4.2.1 asks a cache to
    # treat invalid freshness information as stale, and s5.3 says an Expires
    # that is not a valid date ("0" above all) is in the past.
    #
    # This cache can neither revalidate nor serve a stale response (s4.2.4), so
    # an entry never outlives this lifetime, and a response that is stale on
    # arrival (max-age=0, s-maxage=0, Expires: 0) is not stored at all,
    # whatever public or must-revalidate says.
    #
    # @param response [Object, nil]
    # @return [Integer, nil]
    def freshness_lifetime(response)
      directives = {}
      header_value(response, "Cache-Control").to_s.split(",").each do |token|
        name, value = token.split("=", 2)
        name = name.to_s.strip.downcase
        directives[name] = value.to_s.strip.delete('"') unless name.empty? || directives.key?(name)
      end
      %w[s-maxage max-age].each do |name|
        next unless directives.key?(name)

        return directives[name].match?(/\A[0-9]+\z/) ? directives[name].to_i : 0
      end
      expires = header_value(response, "Expires")
      return nil if expires.nil?

      begin
        [(Time.httpdate(expires.strip) - Time.now).to_i, 0].max
      rescue ArgumentError
        0
      end
    end

    # Case-insensitive header lookup on a request or response.
    #
    # @param carrier [Object, nil]
    # @param name [String]
    # @return [String, nil]
    def header_value(carrier, name)
      return nil if carrier.nil?
      return nil unless carrier.respond_to?(:headers)

      headers = carrier.headers
      return nil unless headers.respond_to?(:each)

      target = name.downcase
      headers.each do |key, value|
        return value.to_s if key.to_s.downcase == target
      end
      nil
    end

    # The lower-cased field names in a response's Vary header.
    #
    # @param response [Object, nil]
    # @return [Array<String>]
    def vary_fields(response)
      raw = header_value(response, "Vary")
      return [] if raw.nil? || raw.strip.empty?

      raw.split(",").map { |f| f.strip.downcase }.reject(&:empty?)
    end

    # The Cache-Control directive NAMES on a request or response, lowercased.
    #
    # Parsed as comma-separated tokens with any `=value` stripped, rather than by
    # substring search, so `no-cache="Set-Cookie"` is recognised as `no-cache`
    # and a directive name never matches as a fragment of a longer one.
    #
    # @param carrier [Object, nil]
    # @return [Array<String>]
    def cache_control_tokens(carrier)
      raw = header_value(carrier, "Cache-Control").to_s
      raw.split(",").map { |token| token.split("=", 2).first.to_s.strip.downcase }.reject(&:empty?)
    end

    # Does the response carry a directive that lets a SHARED cache store it?
    # (public / s-maxage / must-revalidate — RFC 9111 s3.5.)
    #
    # @param response [Object, nil]
    # @return [Boolean]
    def shared_cache_allowed?(response)
      !(cache_control_tokens(response) & SHARED_CACHE_DIRECTIVES).empty?
    end

    # May a SHARED cache store this response? (RFC 9111 s3, s4.1)
    #
    # s3 -- "if the cache is shared: the Authorization header field is not
    # present in the request ... or a response directive is present that
    # explicitly allows shared caching". The key is method + URL only, so
    # without this one authenticated caller's body is replayed to the next.
    #
    # s4.1 -- a stored response whose Vary contains "*" "always fails to
    # match", so storing one is pointless.
    #
    # The same s3 reasoning covers two cases the Authorization check alone does
    # not:
    #
    #   - `no-store` forbids storage in any cache and `private` forbids it in a
    #     shared one (`no-cache` too, without revalidation) -- so a handler can
    #     keep a response out of this cache with the standard header.
    #   - A caller identified by a session Cookie is as specific as one carrying
    #     Authorization, and Tina4's own session mechanism IS a cookie. Because
    #     the key is method + URL, storing such a response replays one signed-in
    #     user's page to whoever asks for that URL next; a response that installs
    #     a session (Set-Cookie, or a session about to add one) is per-user by
    #     construction for the same reason.
    #
    # Both cookie cases stay cacheable when the response opts in explicitly with
    # a shared-cache directive, which is how a genuinely public page served to
    # cookie-bearing browsers keeps its hit rate.
    #
    # @param request [Object, nil]
    # @param response [Object, nil]
    # @return [Boolean]
    def may_store?(request, response)
      return false if vary_fields(response).include?("*")
      # A page carrying a form token bound to the visitor's CSRF cookie is never
      # stored, whatever its headers say: every later visitor would be handed
      # the first visitor's token and get 403 (ADR-0119 s6).
      return false if Tina4::CsrfCookie.in_use?
      return false unless (cache_control_tokens(response) & %w[no-store private no-cache]).empty?
      return shared_cache_allowed?(response) unless header_value(request, "Authorization").nil?
      return shared_cache_allowed?(response) unless header_value(request, "Cookie").nil?
      return shared_cache_allowed?(response) unless header_value(response, "Set-Cookie").nil?
      # The session cookie is added after this check, so a response that is
      # about to install one carries no Set-Cookie yet: a request that came
      # without a cookie and leaves its session holding data (a form token
      # bound to it marks it) is that case. Read the session only if the
      # request already opened one; asking for it would open one.
      session = request.instance_variable_get(:@session) if request.instance_variable_defined?(:@session)
      return shared_cache_allowed?(response) if session.respond_to?(:fresh?) && !session.fresh?

      true
    end

    # Do the nominated request headers match the ones recorded on the entry?
    #
    # RFC 9111 s4.1 -- the cache MUST NOT use a stored response unless every
    # request header field nominated by its Vary value matches. An absent field
    # only matches an absent field.
    #
    # @param entry [CacheEntry]
    # @param request [Object, nil]
    # @return [Boolean]
    def vary_matches?(entry, request)
      vary = entry.respond_to?(:vary) ? (entry.vary || []) : []
      return true if vary.empty?

      recorded = entry.vary_values || {}
      vary.all? { |field| header_value(request, field) == (recorded[field] || recorded[field.to_sym]) }
    end

    # ── Backend initialization ─────────────────────────────────

    # Build the storage backend. Memory keeps an in-process LRU store on the
    # ResponseCache itself (for direct CacheEntry access + per-instance stats);
    # every other backend delegates to a Tina4::CacheBackends object, which
    # also handles graceful file-fallback when a network backend is
    # unreachable. @backend_name is reconciled to the ACTUAL backend so a
    # degraded redis correctly reports "file".
    def init_backend
      if @backend_name == "memory"
        @backend = nil
        return
      end

      @backend = Tina4::CacheBackends.create_backend(
        backend: @backend_name,
        url: @cache_url,
        max_entries: @max_entries,
        cache_dir: @cache_dir
      )
      # Reconcile reported name with reality (e.g. redis → file on fallback).
      @backend_name = @backend.name
    end

    def memory_backend?
      @backend.nil?
    end

    # ── Backend operations ─────────────────────────────────────
    #
    # The middleware stores response entries as a Hash (entry_data) and the
    # direct KV API stores its own wrapper Hash. Both round-trip through the
    # unified backend's get/set/delete; for memory we keep the in-process
    # store with LRU eviction (parity with the previous behaviour and the
    # response-cache CacheEntry path).

    def backend_get(key)
      if memory_backend?
        @mutex.synchronize { @store[key] }
      else
        @backend.get(key)
      end
    end

    def backend_set(key, entry, ttl)
      if memory_backend?
        @mutex.synchronize do
          if @store.size >= @max_entries && !@store.key?(key)
            oldest_key = @store.keys.first
            @store.delete(oldest_key)
          end
          @store[key] = entry
        end
      else
        @backend.set(key, entry, ttl)
      end
    end

    def backend_delete(key)
      if memory_backend?
        @mutex.synchronize { !@store.delete(key).nil? }
      else
        @backend.delete(key)
      end
    end
  end

  # ── Module-level convenience (singleton, parity with Python) ───

  @default_cache = nil

  class << self
    # Lazy module-level singleton for cache_stats / clear_cache.
    def cache_instance
      @default_cache ||= ResponseCache.new(ttl: ENV["TINA4_CACHE_TTL"] ? ENV["TINA4_CACHE_TTL"].to_i : 60)
    end

    # Module-level KV API (parity with Python tina4_python.cache).
    def cache_get(key)
      cache_instance.cache_get(key)
    end

    def cache_set(key, value, ttl: 0)
      cache_instance.cache_set(key, value, ttl: ttl)
    end

    def cache_delete(key)
      cache_instance.cache_delete(key)
    end

    # Module-level cache stats (parity with Python tina4_python.cache.cache_stats()).
    def cache_stats
      cache_instance.cache_stats
    end

    # Module-level cache clear (parity with Python tina4_python.cache.clear_cache()).
    def clear_cache
      cache_instance.clear_cache
    end

    # Backward-compat alias for cache_clear (deprecated — use clear_cache).
    def cache_clear
      cache_instance.clear_cache
    end
  end
end
