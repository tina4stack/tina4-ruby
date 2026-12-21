# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "securerandom"
require "json"
require "digest"
require_relative "wire_text"

module Tina4
  class Session
    DEFAULT_OPTIONS = {
      secret: nil,
      max_age: 3600,
      handler: :file,
      handler_options: {},
      # Opt-in, and OFF for every direct caller. See the construction guard in
      # #initialize: only the live REQUEST PATH degrades when the storage
      # handler cannot be built; boot, the CLI, a spec and app code that call
      # Session.new themselves still get the loud raise they rely on.
      degrade_on_backend_failure: false
    }.freeze

    attr_reader :id, :data

    # A session id is OPAQUE — an unguessable lookup token and nothing else. It
    # is never a filename, a path, a SQL fragment or a Redis key fragment, so the
    # only characters it may contain are the ones every backend treats as inert.
    #
    # The alphabet is the RFC 4648 base64url set, which is exactly what all four
    # frameworks already mint: Ruby SecureRandom.hex(32), Python
    # secrets.token_urlsafe(32), PHP/Node hex(16). Validation is therefore
    # non-breaking for every id the family has ever issued, while rejecting the
    # "." and "/" that turn a cookie into a path traversal.
    #
    # The constraint is the ALPHABET, not the length. There is deliberately NO
    # entropy floor: unguessability comes from the framework MINTING the id
    # (SecureRandom.hex(32)), never from inspecting one an app passed on purpose,
    # so a floor would close no attack while breaking trusted callers that manage
    # their own short programmatic ids (start("my-session-id")). An
    # attacker-supplied id is stopped by strict mode (see #adopt_or_mint), not by
    # its length. The 128-character ceiling just bounds what can be pushed
    # through a backend key.
    #
    # \A and \z, NEVER ^ and $: Ruby's ^/$ match LINE boundaries, so a "^...$"
    # anchor would accept "legitimate_looking_id\n../../etc/passwd".
    SESSION_ID_PATTERN = /\A[A-Za-z0-9_-]{1,128}\z/

    # True when session_id is a well-formed opaque session identifier.
    #
    # Callers pass UNTRUSTED input here (the session cookie is attacker-chosen),
    # so anything that is not a String of the opaque alphabet is rejected.
    def self.valid_session_id?(session_id)
      session_id.is_a?(String) && SESSION_ID_PATTERN.match?(session_id)
    end

    # The session cookie name — the SINGLE source of truth shared by the WRITE
    # side (#cookie_header) and the READ side (#extract_session_id AND RackApp's
    # incoming-cookie parse), so a cookie written under a renamed name is read
    # back on the next request. Keeping the default literal in ONE place means it
    # can never drift between the emit and parse paths. Parity with Python's
    # module-level session_cookie_name() (tina4_python/session/__init__.py).
    #
    #   TINA4_SESSION_NAME   Cookie name (default: tina4_session)
    #
    # A value that is not an HTTP token (an "=", ";", space, line break or any
    # other separator) could never be read back, so it is ignored: the error is
    # logged once and "tina4_session" is used instead (ADR-0068's cookie rule).
    COOKIE_NAME_PATTERN = /\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/
    @logged_cookie_names = {}

    def self.cookie_name
      name = ENV["TINA4_SESSION_NAME"]
      return "tina4_session" if name.nil? || name.empty?
      return name if COOKIE_NAME_PATTERN.match?(name)

      unless @logged_cookie_names.key?(name)
        @logged_cookie_names[name] = true
        Tina4::Log.error(
          "Cookie name must be a valid HTTP token [#{JSON.generate(name, ascii_only: true)}]: "           "TINA4_SESSION_NAME is ignored and the session cookie is named tina4_session"
        )
      end
      "tina4_session"
    end

    DEFAULT_TTL = 3600

    # Saves of one session id inside this process take one of these locks, so
    # two requests (threads) that finish together merge one after the other
    # instead of both merging into the same old record. Striped, so the set never
    # grows with the number of sessions. Saves from different processes are not
    # covered: see #save.
    SAVE_LOCKS = Array.new(64) { Mutex.new }.freeze

    @ttl_warned = {}

    # The session lifetime in seconds, from TINA4_SESSION_TTL. The one reader of
    # the setting, so the stored deadline and the cookie never disagree:
    #
    # * unset or blank: 3600;
    # * a whole number of zero or more: that many seconds. 0 means the session
    #   never expires: the record keeps no deadline and the cookie carries no
    #   Max-Age, so the browser keeps it until it closes;
    # * anything else (-1, abc, 1e3, 12.5): 3600, with one warning naming the
    #   setting. A negative lifetime handed the browser a cookie it deletes at
    #   once, and text failed every request.
    def self.configured_ttl
      raw = ENV["TINA4_SESSION_TTL"]
      return DEFAULT_TTL if raw.nil? || raw.strip.empty?
      return raw.strip.to_i if raw.strip.match?(/\A\d+\z/)

      unless @ttl_warned[raw]
        @ttl_warned[raw] = true
        begin
          Tina4::Log.warning("TINA4_SESSION_TTL=#{raw.inspect} is not a whole number of seconds (0 or more); using #{DEFAULT_TTL}")
        rescue StandardError
          warn("TINA4_SESSION_TTL=#{raw.inspect} is not a whole number of seconds (0 or more); using #{DEFAULT_TTL}")
        end
      end
      DEFAULT_TTL
    end

    def initialize(env, options = {})
      @options = DEFAULT_OPTIONS.merge(options)
      # TINA4_SESSION_NAME — resolved by the ONE shared resolver (Session.cookie_name)
      # that BOTH the write path (#cookie_header) and the read paths
      # (#extract_session_id + RackApp incoming-cookie parse) go through, so a
      # renamed cookie is emitted and read back under the same name. An explicit
      # :cookie_name option still wins (same precedence as :handler below).
      @options[:cookie_name] = self.class.cookie_name unless options.key?(:cookie_name)
      # No guessable built-in secret. The session never signs with this value
      # (IDs are SecureRandom.hex(32)), so we resolve it from TINA4_SECRET only
      # — nil when unset. This honours the framework's blank-secret discipline
      # (Auth.ensure_dev_secret never uses a guessable default); Python/Node
      # sessions carry no secret field at all.
      @options[:secret] ||= ENV["TINA4_SECRET"]
      # TINA4_SESSION_TTL — cookie Max-Age (parity with Python's Session._ttl,
      # which reads the same var). Only consulted when the caller did NOT pass
      # an explicit :max_age (an explicit option always wins). Keeps the cookie
      # honouring TINA4_SESSION_TTL now that rack_app routes the Set-Cookie
      # through #cookie_header instead of hand-writing it (issue #31).
      @options[:max_age] = self.class.configured_ttl unless options.key?(:max_age)
      # The BACKEND lifetime, resolved once and forwarded to handler#write on
      # every save (parity with Python's Session._ttl, which flows the same way).
      # #save used to call safe_write(@id, @data) with NO ttl, so the cookie said
      # Max-Age=900 while the stored record lived for the handler's own default -
      # a silent disagreement between what the browser was told and what the
      # store actually did. One resolver, both directions.
      @ttl = (options[:ttl] || self.class.configured_ttl).to_i
      # TINA4_SESSION_BACKEND — selects the storage handler unless the caller
      # explicitly passed :handler (same precedence as :cookie_name above; an
      # explicit option always wins over the environment). Without this the
      # shipped redis/valkey/mongo/database handlers are unreachable by config.
      # Parity with Python's Session._resolve_handler.
      @options[:handler] = env_session_backend || @options[:handler] unless options.key?(:handler)
      # Backend-failure policy strict flag (parity with Python's
      # TINA4_SESSION_STRICT). When truthy, read/write/destroy/gc failures
      # RE-RAISE instead of logging + degrading.
      @strict = Tina4::Env.is_truthy(ENV["TINA4_SESSION_STRICT"])
      # Whether THIS request reached us over https, decided PROXY-AWARE from the
      # Rack env at construction (x-forwarded-proto first hop, else rack scheme /
      # HTTPS). #cookie_header ORs this into the Secure flag so a cookie set on an
      # https request is Secure even when TINA4_SESSION_SECURE is unset — a
      # session cookie for an encrypted request must never be sent in the clear.
      # Uses the SAME detector as Request#url so the two never disagree (issue #31).
      @request_secure = Tina4::Request.secure_scheme?(env || {})
      # LOG LOUD, THEN DEGRADE (ADR-0021) - for handler CONSTRUCTION too.
      #
      # The read/write/destroy/gc policy further down has always been right, but
      # it sat BELOW this line: create_handler ran bare. A handler whose
      # constructor touches the network - the database backend opens its
      # connection and issues DDL in #initialize - raised straight out of
      # Session.new, out of Request#session, and into RackApp's 500 handler, so
      # an unreachable backend took the whole REQUEST down instead of degrading
      # it, and TINA4_SESSION_STRICT was INERT because the non-strict path
      # already produced the identical 500.
      #
      # WHO DEGRADES, AND WHO STILL RAISES. Only the caller that opts in, which
      # is the live request path (Request#session, RackApp.enforce_route_auth).
      # Every other caller keeps the loud raise, deliberately: an unknown
      # TINA4_SESSION_BACKEND is a CONFIGURATION error, not an outage, and the
      # owner decision of 2026-07-31 (session_backend_validation_spec.rb, all
      # four frameworks) is that it must fail fast where a human can fix it
      # rather than serve on the wrong storage. This is the same split the
      # Python master makes: its Session raises, and core/server.py's request
      # path is what logs and degrades.
      #
      # A DEGRADED SESSION IS AN IN-MEMORY-ONLY SESSION: no handler, so nothing
      # is read from or written to any store. The route still receives a working
      # Session object - Ruby cannot hand back Python's `request.session = None`
      # without turning every `session[...]` into a NoMethodError, which would
      # 500 the very request this is saving - so reads yield an empty session
      # and #save returns false, which is exactly the contract. The failure is
      # logged ONCE, here, where it happened; see #degraded? for why not again.
      @handler = nil
      begin
        @handler = create_handler
      rescue StandardError => e
        raise unless @options[:degrade_on_backend_failure]

        log_backend_error("handler construction", e)
        raise if @strict
      end
      # The cookie is the live server's session-id source and is fully
      # attacker-controlled, so it goes through the same strict-mode funnel as
      # an explicit #start.
      adopt_or_mint(extract_session_id(env))
    end

    def [](key)
      @data[key.to_s]
    end

    def []=(key, value)
      @data[key.to_s] = value
      @modified = true
    end

    def delete(key)
      @data.delete(key.to_s)
      @modified = true
    end

    def clear
      @data = {}
      @modified = true
      @cleared = true
    end

    def to_hash
      @data.dup
    end

    # Persist this request's session. On a backend failure the error is logged
    # and false is returned — the @modified (dirty) flag is RETAINED so a later
    # save can retry. Returns true on a successful (or no-op) write.
    #
    # A cleared id (@id nil, e.g. after #destroy) is a no-op: there is nothing
    # to persist, and a write would re-create the just-destroyed record.
    #
    # Another request may have changed or ended this session since this one
    # loaded it: a logout, a #regenerate, a set that took a privilege away.
    # Writing back the whole snapshot loaded at the start undid all of those, so
    # a request in flight across a logout logged the user straight back in. The
    # save therefore re-reads the stored record and writes only what THIS
    # request changed onto it, and never re-creates a record another request
    # removed: it ends the session for this request instead, so no cookie goes
    # out for it.
    #
    # SLIDING EXPIRY (ADR-0087): a started session the store already holds is
    # re-written on EVERY save, even when this request changed nothing. That
    # write re-stamps the backend deadline to now + TINA4_SESSION_TTL, so expiry
    # is measured from the last request that TOUCHED the session, not from its
    # last change — a user actively reading pages stays logged in. The re-write
    # is the SAME re-read, merged record the concurrent-save contract computes,
    # so sliding never clobbers a concurrent change. PHP is the reference. The
    # guards above take precedence over the slide: no id → nothing to slide;
    # a record another request ended → forget + end, never re-created; a failed
    # read → deadline untouched, dirty kept for a retry; TINA4_SESSION_TTL=0 →
    # the slide re-stamps a zero (immortal) deadline (ADR-0027).
    #
    # The slide is scoped to @stored — an id the STORE actually holds (adopted,
    # not freshly minted). ADR-0087's own guard: "a request with no session (no
    # id issued, OR THE ID WAS NEVER ADOPTED) writes nothing — there is no
    # deadline to move." A brand-new, unmodified session (minted id, @stored
    # false) therefore still no-ops, exactly as before; a modified session of
    # any kind still writes.
    #
    # Two requests of this session finishing together in this process take turns
    # (SAVE_LOCKS), so each merges into the record the other just wrote and both
    # changes are kept. Across processes the saves can still overlap: each writes
    # a whole record (the file store renames a finished file into place), so the
    # record is never left broken, but the later save can drop what the earlier
    # one changed (last writer wins). A logout is the exception: a stored session
    # is written only while the store still holds it (the handler's #update), so
    # no save brings one back.
    def save
      return true if @id.nil? || fresh?
      # The id came from the cookie through a failed read: the store has not
      # confirmed it, so nothing is written under it (the modified flag is kept).
      return false if @unconfirmed

      SAVE_LOCKS[Digest::SHA256.hexdigest(@id)[0, 8].to_i(16) % SAVE_LOCKS.size].synchronize { save_merged }
    end

    # Whether the store holds this session: it was resumed, or a save has written
    # it. Only such a session is given a cookie: a cookie for a session whose
    # write failed would name nothing, and would replace the one the browser
    # already holds.
    # Whether the cookie's id was kept through a failed store read. Such a
    # session is never written and never given a cookie (not even an expiring
    # one) for the rest of the request.
    def unconfirmed?
      @unconfirmed == true
    end

    def stored?
      !@id.nil? && @stored == true
    end

    # Another request ended this session: forget it and write nothing.
    private def end_session
      forget
      @ended = true
      true
    end

    private def save_merged
      record = @data
      resumed = @stored
      if resumed
        current, failed = current_record
        # Whether the record still exists is unknown, so nothing is written;
        # the dirty flag is kept for a later retry.
        return false if failed

        return end_session if current.nil?

        record = merged(current) unless @cleared
      end
      written = resumed ? safe_update(@id, record, @ttl) : safe_write(@id, record, @ttl)
      return end_session if written == :gone

      if written
        @modified = false
        # An empty record is no session (#start never adopts one), so the next
        # save writes whole rather than take this request's own empty write for
        # a logout.
        @stored = !record.empty?
        @cleared = false
        @loaded = fingerprints(@data)
        true
      else
        false # dirty flag retained for retry
      end
    end

    # Whether this session is only an id: nothing has stored it and it holds no
    # data. Such a session has no record and needs no cookie, so #save writes
    # nothing for it and the dispatcher sends no cookie for it. It stops being
    # fresh when something is stored in it. Calls that mark a session changed
    # without leaving anything in it (deleting a key it never had, #clear,
    # #regenerate on an empty session) leave it fresh: a record with no data is
    # not a session.
    def fresh?
      !@stored && @data.empty?
    end

    # Destroy the current session. ENDS the session: the stored record is
    # removed and the id is CLEARED (@id = nil), so a later set()+save() with no
    # new #start has no id to persist under and cannot RESURRECT the just-
    # destroyed record. Mirrors the Python master (nulls _session_id) and Node
    # (nulls sessionId). A fresh session needs a new #start, which mints a new id.
    def destroy
      safe_destroy(@id) if @id
      forget
      @destroyed = true
    end

    # Whether #destroy ran in this request. Only then does the response tell the
    # browser to drop the cookie; a session #save found ended by another request
    # is forgotten with no cookie at all (ADR-0087).
    def destroyed?
      @destroyed == true
    end

    # Get a session value with optional default.
    #
    # The default is returned for an ABSENT key, never for a stored FALSE. This
    # was `@data[key.to_s] || default`, which handed back the caller's default
    # for any falsy stored value — so a feature flag stored as false read back
    # as the caller's `true` default. Python (`dict.get`), PHP (`??`) and Node
    # (`??`) all return the stored false, so Ruby was the 1-of-4 outlier.
    #
    # Deliberately the `nil?` form and NOT `@data.key?(k) ? @data[k] : default`:
    # both fix the false case, but the key? form would ALSO flip a stored nil
    # from the default to nil. Ruby currently agrees with PHP and Node there
    # (stored nil -> default) and only Python disagrees (stored None -> None),
    # so changing it is a cross-framework decision, not a side effect of this
    # fix. This form is exactly PHP's `??` and Node's `??`. Same idiom as
    # #get_flash below.
    def get(key, default = nil)
      value = @data[key.to_s]
      value.nil? ? default : value
    end

    # Set a session value
    def set(key, value)
      @data[key.to_s] = value
      @modified = true
    end

    # Check if a key exists in the session
    def has?(key)
      @data.key?(key.to_s)
    end

    # Return all session data
    def all
      @data.reject { |key, _| %w[_tina4_sso _tina4_sso_pending].include?(key.to_s) }
    end

    # Flash data: set a value that is removed after next read.
    # Call with value to set, call without value to get (and remove).
    def flash(key, value = nil)
      flash_key = "_flash_#{key}"
      if value.nil?
        val = @data.delete(flash_key.to_s)
        @modified = true if val
        val
      else
        @data[flash_key.to_s] = value
        @modified = true
        value
      end
    end

    # Get flash data by key (alias for flash(key) without value)
    def get_flash(key, default = nil)
      result = flash(key)
      result.nil? ? default : result
    end

    # Regenerate the session ID while preserving data — returns the new ID.
    # Call this right after login or any privilege change to defend against
    # session fixation (a pre-auth session ID must not survive into the
    # authenticated session). Destroys the old backend record (best-effort)
    # and persists under the new ID.
    #
    # What is carried is the session as it is stored now with this request's
    # own changes applied, the same merge #save does. If another request ended
    # the session after this one loaded it (a logout, or a regenerate of its
    # own), it stays ended: nothing is carried, no id is minted and nil is
    # returned, so no cookie goes out to replace the one that request sent.
    def regenerate
      return nil if @ended

      old_id = @id
      if old_id && @stored
        current, failed = current_record
        unless failed
          if current.nil?
            forget
            @ended = true
            return nil
          end
          @data.replace(merged(current)) unless @cleared
        end
      end
      @id = SecureRandom.hex(32)
      # An id kept through a failed read names a record this request never saw:
      # it is left alone rather than destroyed with nothing carried.
      safe_destroy(old_id) unless @unconfirmed
      @unconfirmed = false
      @modified = true
      # Nothing is stored under the new id yet, so the save writes it whole.
      @stored = false
      save
      @id
    end

    # Start or resume a session. Returns the session ID string.
    #
    # session_id is UNTRUSTED, so it goes through #adopt_or_mint: it is resumed
    # only when it is a well-formed opaque id AND one the backend already holds a
    # session under (strict mode). Otherwise a genuinely NEW session is started
    # under a fresh SecureRandom.hex(32). A session already in flight keeps both
    # its id and its data.
    def start(session_id = nil)
      adopt_or_mint(session_id)
    end

    # Returns the current session ID string.
    def get_session_id
      @id
    end

    # Reads raw session data for a given session ID from backend storage.
    # Returns the data hash, or {} on a backend failure (logged + degraded).
    def read(session_id)
      safe_read(session_id)
    end

    # Writes raw session data for a given session ID to backend storage.
    # Returns true on success, false on a backend failure (logged + degraded).
    def write(session_id, data, ttl = nil)
      safe_write(session_id, data, ttl)
    end

    # Garbage collection: remove expired sessions from the handler.
    # A backend failure is logged and swallowed (never crashes the request).
    def gc(max_lifetime = nil)
      return unless @handler.respond_to?(:gc)
      max_lifetime ||= @options[:max_age]
      @handler.gc(max_lifetime)
    rescue StandardError => e
      log_backend_error("gc", e)
      raise if @strict
      nil
    end

    def cookie_header(cookie_name = nil)
      max_age = @options[:max_age].to_i
      build_cookie(cookie_name, @id, max_age.positive? ? max_age : nil)
    end

    private def build_cookie(cookie_name, value, max_age)
      name = cookie_name || @options[:cookie_name]
      samesite = ENV["TINA4_SESSION_SAMESITE"] || "Lax"
      # HttpOnly defaults to true (existing behaviour); flip off only when explicitly false.
      httponly = !%w[false 0 no off].include?((ENV["TINA4_SESSION_HTTPONLY"] || "true").to_s.strip.downcase)
      # Secure is set when ANY of the unified-contract conditions hold (parity
      # with tina4-php#175/#179): TINA4_SESSION_SECURE is truthy, OR SameSite is
      # None (browsers reject a None cookie without Secure per RFC 6265bis), OR
      # the request itself is https (@request_secure: the connection's scheme, or
      # X-Forwarded-Proto from a proxy listed in TINA4_TRUSTED_PROXIES). Behind a
      # TLS proxy that is not listed, TINA4_SESSION_SECURE=true forces it on. A
      # plain HTTP request with the flag unset and SameSite != None stays
      # non-Secure.
      secure = %w[true 1 yes on].include?((ENV["TINA4_SESSION_SECURE"] || "false").to_s.strip.downcase) ||
               samesite.to_s.strip.casecmp("none").zero? ||
               @request_secure == true

      parts = ["#{name}=#{value}", "Path=/"]
      parts << "HttpOnly" if httponly
      parts << "Secure" if secure
      parts << "SameSite=#{samesite}"
      # A lifetime of 0 never expires: no Max-Age, so the browser keeps the
      # cookie until it closes. Max-Age=0 would delete it at once.
      parts << "Max-Age=#{max_age}" unless max_age.nil?
      parts.join("; ")
    end

    # A Set-Cookie value that tells the browser to drop the session cookie: an
    # empty value with Max-Age=0 and the same attributes it was set with. Sent on
    # the response of a request that ended the session its cookie named.
    def clear_cookie_header(cookie_name = nil)
      build_cookie(cookie_name, "", 0)
    end

    private

    # The session id carried on the incoming cookie, or nil. A pure parser —
    # every caller funnels through #adopt_or_mint, which is where the value is
    # judged.
    def extract_session_id(env)
      # Text, not the parser's bytes: the id is read back in responses.
      cookie_str = Tina4::WireText.utf8(env["HTTP_COOKIE"] || "")
      cookie_str.split(";").each do |pair|
        key, value = pair.strip.split("=", 2)
        return value if key == @options[:cookie_name]
      end
      nil
    end

    # Adopt session_id, or mint a fresh one — the SINGLE decision both entry
    # points (the constructor's cookie path and #start) go through, so neither
    # can drift from the rule or skip it.
    #
    # STRICT SESSION MODE (OWASP; PHP's session.use_strict_mode=1). session_id is
    # UNTRUSTED: it comes from the session cookie or a caller, both of which the
    # client controls. It is adopted ONLY when it is BOTH
    #   (a) a well-formed opaque id (see valid_session_id?), and
    #   (b) an id the backend already holds a session under.
    # Anything else — malformed, or well-formed but never issued — is DISCARDED
    # and a fresh SecureRandom.hex(32) minted. Adopting either one is session
    # fixation: an attacker plants a cookie, the victim logs in under it, and the
    # attacker already holds the authenticated session id. A malformed id also
    # used to steer a filesystem path.
    #
    # Sets @id/@data/@modified and returns the resolved id.
    def adopt_or_mint(session_id)
      session_id = nil unless self.class.valid_session_id?(session_id)
      @read_failed = false
      data = session_id.nil? ? nil : existing_session_data(session_id)
      # An id kept through a failed read is not confirmed by the store: nothing
      # is written under it for the rest of this request and no cookie goes out.
      # A save would otherwise store an id the client chose, or write a
      # near-empty record over the user's real one.
      @unconfirmed = @read_failed
      if data.nil?
        session_id = SecureRandom.hex(32)
        data = {}
      end
      @id = session_id
      @data = data
      @modified = false
      # @stored: this request is working on a record the store holds, so a save
      # must never re-create it once it has gone. An empty record does not
      # count: it is no session.
      @stored = !data.empty?
      # @loaded: one fingerprint per key of what this request last saw stored;
      # #save compares the live data against it to find what THIS request
      # changed. @cleared: #clear ran since the last save, so the save replaces
      # the stored record instead of merging into it.
      @loaded = @stored ? fingerprints(@data) : {}
      @cleared = false
      # @ended: this request found its session ended by another request (the
      # record it loaded is gone). It stays ended for the rest of the request:
      # #regenerate mints nothing either.
      @ended = false
      @id
    end

    # Forget the session in memory: no data, no id, nothing left to save. What
    # #destroy does after removing the record, and what #save does when it
    # finds another request already removed it.
    def forget
      @id = nil
      @data = {}
      @modified = false
      @stored = false
      @cleared = false
      @loaded = {}
    end

    # The record as stored right now, as [data, failed]. nil and empty both mean
    # "no session", exactly as in #existing_session_data.
    def current_record
      return [nil, true] if degraded?

      data = @handler.read(@id)
      [data.nil? || (data.respond_to?(:empty?) && data.empty?) ? nil : data, false]
    rescue StandardError => e
      log_backend_error("read", e)
      raise if @strict
      [nil, true]
    end

    # The stored record with only this request's own changes applied to it: the
    # keys it set or changed since it last loaded or saved, minus the keys it
    # removed. Every other key keeps the value the store holds now.
    def merged(current)
      record = current.dup
      @data.each do |key, value|
        now = fingerprint(value)
        record[key] = value if now.nil? || @loaded[key] != now
      end
      @loaded.each_key { |key| record.delete(key) unless @data.key?(key) }
      record
    end

    def fingerprints(data)
      data.each_with_object({}) { |(key, value), prints| prints[key] = fingerprint(value) }
    end

    # The stored form of a value, for telling whether a request changed it.
    # nil when it cannot be serialised: that always counts as changed, because
    # writing a value again is harmless and missing a change is not.
    def fingerprint(value)
      JSON.generate(value)
    rescue StandardError
      nil
    end

    # The stored data for session_id when the backend HOLDS a session under it,
    # else nil — strict mode's signal to mint a fresh id rather than adopt one
    # the client chose.
    #
    # nil AND empty both count as "no session": the handlers disagree (file,
    # redis, valkey, mongo and database return nil for a missing session, while
    # memcached returns {}), and strict mode must not silently no-op on one
    # backend. An empty STORED session cannot arise anyway — #save is a no-op
    # until something is actually written.
    #
    # A backend FAILURE is deliberately NOT "no session": it logs and returns {},
    # so the id is still adopted. Reading an outage as "unknown" would rotate
    # every id and log the entire userbase out on a single Redis blip — the
    # opposite of the log-loud + degrade policy below (ADR-0021 s6). The id is
    # then unconfirmed (@unconfirmed, see #adopt_or_mint).
    def existing_session_data(session_id)
      return nil if degraded?

      data = @handler.read(session_id)
      data.nil? || (data.respond_to?(:empty?) && data.empty?) ? nil : data
    rescue StandardError => e
      log_backend_error("read", e)
      raise if @strict
      @read_failed = true
      {}
    end

    # ── Backend-failure policy (parity with Python's Session boundary) ──
    #
    # Centralised here, NOT in each handler, so every backend (file, redis,
    # valkey, mongo, database) shares one policy. The rule:
    #   read   failure → log + return {} (empty session, never a 500)
    #   write  failure → log + return false (caller retains dirty for retry)
    #   destroy failure → log + swallow (return false)
    #   gc     failure → log + swallow (see #gc)
    # A genuinely-empty but HEALTHY backend (handler returns nil/{} WITHOUT
    # raising) is NOT a failure and logs nothing. TINA4_SESSION_STRICT=true
    # re-raises instead of degrading.

    # True when handler construction failed and this session is in-memory only
    # (see #initialize). Every store operation below short-circuits to its
    # degraded answer WITHOUT logging: the outage was already logged once, at
    # the point it actually happened, and re-logging the same fact on every
    # read/write would multiply one dead backend into a line per operation and
    # bury it - the same blindness this whole policy exists to cure.
    def degraded?
      @handler.nil?
    end

    def safe_read(session_id)
      return {} if degraded?

      existing = @handler.read(session_id)
      existing || {}
    rescue StandardError => e
      log_backend_error("read", e)
      raise if @strict
      {}
    end

    def safe_write(session_id, data, ttl = nil)
      return false if degraded?

      if ttl
        @handler.write(session_id, data, ttl)
      else
        @handler.write(session_id, data)
      end
      true
    rescue StandardError => e
      log_backend_error("write", e)
      raise if @strict
      false
    end

    # Write a session the store already holds. :gone when another request ended
    # it, false when the backend failed. A custom handler without #update is
    # written to as before.
    def safe_update(session_id, data, ttl)
      return safe_write(session_id, data, ttl) if degraded? || !@handler.respond_to?(:update)

      @handler.update(session_id, data, ttl || 0) ? true : :gone
    rescue StandardError => e
      log_backend_error("write", e)
      raise if @strict
      false
    end

    def safe_destroy(session_id)
      return false if degraded?

      @handler.destroy(session_id)
      true
    rescue StandardError => e
      log_backend_error("destroy", e)
      raise if @strict
      false
    end

    # Single source of the backend-failure log line. Names the operation and
    # the concrete handler class so ops can see WHICH backend failed. When
    # CONSTRUCTION is what failed there is no handler yet, so it falls back to
    # the CONFIGURED backend name - which is the thing the operator has to fix
    # ("redsi", "database"), and strictly more useful than "NilClass".
    def log_backend_error(operation, error)
      handler_class = @handler ? @handler.class.name : @options[:handler].to_s
      Tina4::Log.error("Session #{operation} failed (#{handler_class}): #{error.message}")
    rescue StandardError
      warn("Session #{operation} failed: #{error.message}")
    end

    # Every accepted backend name, aliases included. Byte-identical membership in
    # all four frameworks. Written once here so the case below and the error
    # message can never disagree.
    VALID_BACKENDS = %w[
      file filesystem
      redis
      valkey
      mongodb mongo
      memcached memcache
      database db
    ].freeze

    # Canonical name of each backend, for the error message. Listing every alias
    # would make it longer without making it clearer.
    CANONICAL_BACKENDS = %w[file redis valkey mongodb memcached database].freeze

    # Reject a backend name that is not a known backend.
    #
    # Never sees a blank name: create_handler normalises blank to "file" first,
    # in one place. Blank must NOT be an error - an env var set to "" is a SET
    # variable, so rejecting it would break every deployment that clears the var
    # to fall back to the default.
    def validate_backend!(name)
      return if VALID_BACKENDS.include?(name)

      raise ArgumentError,
            "Unknown session backend \"#{name}\". " \
            "Valid backends: #{CANONICAL_BACKENDS.join(', ')}. " \
            "Leave TINA4_SESSION_BACKEND unset for the file default."
    end

    # The configured TINA4_SESSION_BACKEND name, or nil when unset/blank (so the
    # caller keeps the DEFAULT_OPTIONS handler). The value is normalised at
    # dispatch in #create_handler, not here.
    def env_session_backend
      value = ENV["TINA4_SESSION_BACKEND"]
      value && !value.strip.empty? ? value : nil
    end

    # Build the storage handler for the resolved backend name.
    #
    # The accepted names - and the aliases - mirror Python's
    # Session._resolve_handler exactly: file|filesystem, redis, valkey,
    # mongodb|mongo, memcached|memcache, database|db. The name is normalised
    # (downcase + strip) so "Redis" / " mongodb " from a .env line resolve.
    #
    # An UNKNOWN value RAISES. It used to fall back to the file handler
    # silently, and the comment here described that as correct parity with
    # Python - it was, and both were wrong. A typo in TINA4_SESSION_BACKEND
    # ("redsi") produced a running app writing sessions to local disk while the
    # operator believed they were in Redis: nothing logged, nothing failed, and
    # the symptom surfaced later as users being logged out whenever a request
    # landed on another instance.
    def create_handler
      name = @options[:handler].to_s.downcase.strip
      name = "file" if name.empty?
      validate_backend!(name)
      case name.to_sym
      when :file, :filesystem
        Tina4::SessionHandlers::FileHandler.new(@options[:handler_options])
      when :redis
        Tina4::SessionHandlers::RedisHandler.new(@options[:handler_options])
      when :mongo, :mongodb
        Tina4::SessionHandlers::MongoHandler.new(@options[:handler_options])
      when :valkey
        Tina4::SessionHandlers::ValkeyHandler.new(@options[:handler_options])
      when :memcached, :memcache
        Tina4::SessionHandlers::MemcachedHandler.new(@options[:handler_options])
      when :database, :db
        # Parity with Python: the database backend "uses whatever DB is
        # connected", so reuse the single ORM resolver (named binding → global
        # Tina4.bind_database → TINA4_DATABASE_URL auto-discovery) rather than
        # opening a second, divergent connection. An explicit
        # handler_options[:db] still wins; a nil here leaves the handler's own
        # env-derived default untouched.
        Tina4::SessionHandlers::DatabaseHandler.new(
          { db: Tina4::ORM.db }.merge(@options[:handler_options] || {})
        )
      else
        # Unreachable for a user's typo - validate_backend! already rejected it.
        # Only a name that IS in VALID_BACKENDS but has no branch above can land
        # here, which is a bug in this method rather than a configuration error,
        # so it must not be swallowed into a file handler either.
        raise ArgumentError,
              "Session backend #{name.inspect} is listed in VALID_BACKENDS but " \
              "has no handler branch. This is a framework bug, not a " \
              "configuration error."
      end
    end
  end

  class LazySession
    def initialize(env, options = {})
      @env = env
      @options = options
      @session = nil
    end

    def [](key)
      ensure_loaded
      @session[key]
    end

    def []=(key, value)
      ensure_loaded
      @session[key] = value
    end

    def delete(key)
      ensure_loaded
      @session.delete(key)
    end

    def clear
      ensure_loaded
      @session.clear
    end

    def save
      @session&.save
    end

    def destroy
      @session&.destroy
    end

    def get(key, default = nil)
      ensure_loaded
      @session.get(key, default)
    end

    def set(key, value)
      ensure_loaded
      @session.set(key, value)
    end

    def has?(key)
      ensure_loaded
      @session.has?(key)
    end

    def all
      ensure_loaded
      @session.all
    end

    def flash(key, value = nil)
      ensure_loaded
      @session.flash(key, value)
    end

    def regenerate
      ensure_loaded
      @session.regenerate
    end

    def gc(max_lifetime = nil)
      ensure_loaded
      @session.gc(max_lifetime)
    end

    def start(session_id = nil)
      ensure_loaded
      @session.start(session_id)
    end

    def get_session_id
      ensure_loaded
      @session.get_session_id
    end

    def read(session_id)
      ensure_loaded
      @session.read(session_id)
    end

    def write(session_id, data, ttl = nil)
      ensure_loaded
      @session.write(session_id, data, ttl)
    end

    def cookie_header(cookie_name = nil)
      ensure_loaded
      @session.cookie_header(cookie_name)
    end

    def to_hash
      ensure_loaded
      @session.to_hash
    end

    private

    def ensure_loaded
      @session ||= Session.new(@env, @options)
    end
  end
end
