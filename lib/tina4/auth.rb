# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "openssl"
require_relative "base64"
require "json"
require "fileutils"
require "securerandom"
require_relative "parse_json"
require_relative "secret_file"

module Tina4
  module Auth
    KEYS_DIR = ".keys"

    # Single source of truth for the blank-secret warning, emitted identically
    # from both the CI/prod boot path (ensure_dev_secret) and the lazy
    # per-call resolver (hmac_secret). Actionable: names exactly what to set.
    BLANK_SECRET_WARNING =
      "Auth: TINA4_SECRET is not set — JWT signing is insecure. Set TINA4_SECRET " \
      "to a random value (e.g. `openssl rand -hex 32`) in your environment or " \
      ".env before serving traffic. " \
      "For LOCAL DEV, set TINA4_DEBUG=true and a per-machine secret is generated " \
      "automatically into .env.local (gitignored). Seeing this warning means the " \
      "run was NOT detected as dev - typically a container or CI without " \
      "TINA4_DEBUG set, or TINA4_ENV=production."

    # Supported JWT algorithms. HMAC only — the whole family ships in OpenSSL, so
    # this stays zero-gem. The header's "alg" is now always the one we actually
    # sign with: the digest is looked up here rather than hardcoded to SHA256.
    # Mirrors the Python master's _HMAC_ALGORITHMS (a name -> digest map); the
    # value is the digest CLASS and a fresh instance is made per signature, so
    # nothing about the digest state is shared between calls or threads.
    HMAC_ALGORITHMS = {
      "HS256" => OpenSSL::Digest::SHA256,
      "HS384" => OpenSSL::Digest::SHA384,
      "HS512" => OpenSSL::Digest::SHA512
    }.freeze

    # RS256 (RSA-SHA256) is the OPT-IN asymmetric algorithm, and Ruby needs NO gem
    # for it: OpenSSL is a stdlib DEFAULT GEM, so OpenSSL::PKey::RSA#sign/#verify
    # emit and check exactly the RFC 7515 signature the other frameworks do
    # (measured: a token minted here verifies under PHP openssl_verify AND Node
    # crypto.createVerify, and a tampered payload goes INVALID in both). The `jwt`
    # gem was declared only to wrap the base64url envelope this file already
    # builds for HMAC, so it was dropped.
    #
    # The contract requires a LOUD, ACTIONABLE failure wherever RS256 is
    # unavailable. In Ruby that branch is UNREACHABLE in practice: the
    # `require "openssl"` at the top of this file is what supplies OpenSSL::HMAC
    # for the HMAC path too, so an interpreter lacking it cannot load Tina4 at
    # all. The message therefore names the real remedy and deliberately does NOT
    # suggest installing a library — there is none to install.
    RS256_UNAVAILABLE_MESSAGE =
      "RS256 is unavailable: this Ruby has no OpenSSL::PKey::RSA. OpenSSL is a " \
      "Ruby stdlib DEFAULT GEM, so this interpreter was built without the openssl " \
      "extension — rebuild Ruby with OpenSSL support, or use a build that ships " \
      "it. Do NOT install a JWT gem: Tina4 signs and verifies RS256 with stdlib " \
      "OpenSSL and needs no third-party library. Tina4's standard algorithms are " \
      "HS256/HS384/HS512, which are stdlib OpenSSL too."

    # Seconds of clock skew tolerated on the "nbf" (not-before) claim. Without
    # this a token minted on one host and validated on another a second behind is
    # rejected for no real reason; RFC 7519 explicitly allows "a small leeway".
    JWT_LEEWAY_SECONDS = 60

    # The largest PBKDF2 iteration count a stored password hash may carry, and
    # that hash_password will write. 260000 is the default; the ceiling leaves
    # room for a stronger setting while keeping one check to a few seconds, so
    # a stored value can never make a sign-in run for minutes.
    MAX_PASSWORD_ITERATIONS = 5_000_000

    # Token purposes that are never an identity (ADR-0079 s1). Frond's
    # form_token signs a JWT with the same TINA4_SECRET as an auth token, marked
    # "type" => "form". A form token proves where a write came from, never who
    # the caller is, so every identity gate refuses these purposes. valid_token
    # itself stays purpose-neutral: CsrfMiddleware needs it for form tokens.
    NON_IDENTITY_TOKEN_TYPES = %w[form].freeze

    # Minimum HMAC key length in bytes (ADR-0079 s2): the HS256 output size,
    # RFC 7518 s3.2. A blank key is the shortest case - anyone can reproduce an
    # HMAC made with it.
    MIN_SECRET_BYTES = 32

    # Token lifetime in MINUTES when a caller passes none and no setting is
    # usable. See token_lifetime_minutes.
    DEFAULT_TOKEN_LIFETIME_MINUTES = 60

    # The HMAC signing key is blank or shorter than MIN_SECRET_BYTES. An
    # ArgumentError, Ruby's equivalent of Python's ValueError.
    class InsecureSecretError < ArgumentError; end

    class << self
      # Explicitly provision an RS256 key pair in <root_dir>/.keys (opt-in). The
      # framework never calls this on its own: a blank TINA4_SECRET used to mint
      # a key pair implicitly at boot (ADR-0079 s2).
      def setup(root_dir = Dir.pwd)
        @keys_dir = File.join(root_dir, KEYS_DIR)
        FileUtils.mkdir_p(@keys_dir)
        ensure_keys
      end

      # Point RS256 at <root_dir>/.keys WITHOUT creating anything. Boot uses
      # this, so an operator-provisioned key pair there keeps working.
      def keys_root=(root_dir)
        @keys_dir = File.join(root_dir, KEYS_DIR)
        @private_key = nil
        @public_key = nil
      end

      # The default token lifetime in MINUTES: TINA4_TOKEN_EXPIRES_IN, else the
      # older name TINA4_TOKEN_LIMIT, else 60. One rule for every helper that
      # mints a token (get_token, refresh_token and Frond's form tokens). A
      # setting that is not a positive whole number is reported once and the
      # default is used, so a typo can never make every token dead on arrival.
      def token_lifetime_minutes
        %w[TINA4_TOKEN_EXPIRES_IN TINA4_TOKEN_LIMIT].each do |name|
          raw = ENV[name]
          next if raw.nil? || raw.strip.empty?

          value = raw.strip
          return value.to_i if value.match?(/\A\d+\z/) && value.to_i.positive?

          @reported_bad_lifetimes ||= {}
          unless @reported_bad_lifetimes["#{name}=#{raw}"]
            @reported_bad_lifetimes["#{name}=#{raw}"] = true
            log_warning("Auth: #{name}=#{raw.inspect} is not a positive whole number of minutes; " \
                        "tokens use the default lifetime of #{DEFAULT_TOKEN_LIFETIME_MINUTES} minutes.")
          end
          return DEFAULT_TOKEN_LIFETIME_MINUTES
        end
        DEFAULT_TOKEN_LIFETIME_MINUTES
      end

      # A requested lifetime in minutes, or the configured default: nil or 0
      # means token_lifetime_minutes, and a negative lifetime falls back to it
      # too (reported once), so a token is never minted already expired by
      # accident.
      def effective_lifetime(minutes)
        return minutes if minutes.is_a?(Numeric) && minutes.positive?

        if minutes.is_a?(Numeric) && minutes.negative?
          @reported_bad_lifetimes ||= {}
          unless @reported_bad_lifetimes["expires_in=#{minutes}"]
            @reported_bad_lifetimes["expires_in=#{minutes}"] = true
            log_warning("Auth: a token lifetime of #{minutes} minutes is not positive; "                         "the configured default lifetime is used instead.")
          end
        end
        token_lifetime_minutes
      end

      # The token from an "Authorization: Bearer <token>" value, or nil. The
      # scheme name is matched without regard to case (RFC 9110 s11.1) and
      # blanks around the scheme and the token are ignored, so "bearer x",
      # "BEARER x" and "Bearer  x" all yield "x". Same helper as
      # bearer_token_from_header (Python), Auth::bearerFromHeader (PHP) and
      # bearerFromHeader (Node).
      def bearer_from_header(value)
        return nil unless value.is_a?(String)

        match = value.match(/\A\s*bearer\s+(\S(?:.*\S)?)\s*\z/im)
        match && match[1]
      end

      # True when a VERIFIED payload may stand for a caller's identity. A payload
      # whose "type" is a reserved non-identity purpose (a Frond form token) is
      # refused; application payloads are otherwise untouched.
      def identity_payload?(payload)
        payload.is_a?(Hash) && !NON_IDENTITY_TOKEN_TYPES.include?(payload["type"])
      end

      # The actionable error for a weak HMAC key, or nil when the key is usable.
      def insecure_secret_message(secret)
        length = secret.to_s.bytesize
        return nil if length >= MIN_SECRET_BYTES

        what = length.zero? ? "is not set" : "is #{length} bytes"
        "Auth: TINA4_SECRET #{what}; an HMAC JWT secret must be at least " \
          "#{MIN_SECRET_BYTES} bytes. Generate one with `openssl rand -hex 32` and set " \
          "TINA4_SECRET in your environment or .env."
      end

      # Refuse to boot with a secret that makes tokens forgeable (ADR-0079 s2).
      # Outside dev a blank TINA4_SECRET is refused; in any mode a set-but-short
      # one is refused. An operator-provisioned RS256 key pair in .keys/ stands
      # in for the secret. Raises InsecureSecretError with the actionable message.
      def require_boot_secret!
        return if rsa_keys_present?

        secret = ENV["TINA4_SECRET"].to_s
        return if secret.empty? && dev?

        message = insecure_secret_message(secret)
        raise InsecureSecretError, message if message
      end

      # Boot-time bootstrap (run once after env load, before auth is used).
      #
      # Mirrors the Python master's tina4_python.auth.ensure_dev_secret:
      #   - If TINA4_SECRET is already set → no-op (returns nil).
      #   - Else if NOT dev, OR CI, OR production → emit the actionable
      #     blank-secret warning and return nil. NEVER generates or persists a
      #     secret in CI or production. (Hard security constraint.)
      #   - Else (dev, not CI, not prod, blank secret) → mint a 32-byte
      #     (64 hex char) random secret, set it in the process env immediately,
      #     then APPEND it to <root_dir>/.env.local (gitignored, created if
      #     missing). On ANY write failure keep the in-memory secret and warn —
      #     never raise (boot must not crash).
      #
      # `root_dir` exists only so tests can target a temp dir without chdir;
      # production callers pass nothing (defaults to Dir.pwd).
      #
      # Returns the generated secret (String) when it mints one, else nil.
      def ensure_dev_secret(root_dir = Dir.pwd)
        existing = ENV["TINA4_SECRET"]
        return nil if existing && !existing.empty?

        unless dev? && !ci? && !production?
          warn_blank_secret
          return nil
        end

        new_secret = SecureRandom.hex(32) # 32 bytes -> 64 hex chars
        ENV["TINA4_SECRET"] = new_secret  # available for this run immediately

        begin
          local_path = File.join(root_dir, ".env.local")
          # If the file exists and does not end in a newline, prepend one so the
          # new key lands on its own line rather than gluing onto the last value.
          SecretFile.update(local_path) do |content|
            prefix = !content.empty? && !content.end_with?("\n") ? "\n" : ""
            content + "#{prefix}TINA4_SECRET=#{new_secret}\n"
          end
          log_info("Auth: generated a development secret, saved to .env.local (gitignored)")
        rescue StandardError => e
          # Keep the in-memory secret for this run; just warn. Never crash boot.
          log_warning("Auth: generated a development secret but could not write .env.local (#{e.message}); using it for this run only")
        end

        new_secret
      end

      # ── HS256 helpers (stdlib only, no gem) ──────────────────────

      # HMAC with TINA4_SECRET unless an RS256 key pair has been provisioned in
      # .keys/ (kept for existing deployments). A blank secret no longer falls
      # back to an implicitly generated key pair: it is refused (ADR-0079 s2).
      def use_hmac?
        !rsa_keys_present?
      end

      def rsa_keys_present?
        @keys_dir ||= File.join(Dir.pwd, KEYS_DIR)
        File.exist?(File.join(@keys_dir, "private.pem")) &&
          File.exist?(File.join(@keys_dir, "public.pem"))
      end

      # Lazy per-call secret resolver. When the secret is blank, emit the
      # actionable blank-secret warning (the same text the CI/prod bootstrap
      # path uses) before returning. Parity with Python's _resolve_secret.
      def hmac_secret
        secret = ENV["TINA4_SECRET"]
        warn_blank_secret if secret.nil? || secret.empty?
        secret
      end

      # Base64url-encode without padding (JWT spec)
      def base64url_encode(data)
        Tina4::Base64.urlsafe_encode64(data, padding: false)
      end

      # Base64url-decode (handles missing padding)
      def base64url_decode(str)
        # Add back padding
        remainder = str.length % 4
        str += "=" * ((4 - remainder) % 4) if remainder != 0
        Tina4::Base64.urlsafe_decode64(str)
      end

      # Pick the JWT algorithm: explicit argument, else TINA4_JWT_ALGORITHM, else
      # HS256. A blank value counts as unset (parity with Python, where an empty
      # env string is falsy and falls through).
      #
      # Raises ArgumentError naming the supported set when asked for one we cannot
      # sign — Ruby's idiomatic equivalent of the master's ValueError. The env var
      # was registered in the CLI's known_vars and then silently ignored here, so a
      # user could set HS512 and still get HS256 tokens.
      def resolve_algorithm(algorithm = nil)
        candidate = [algorithm, ENV["TINA4_JWT_ALGORITHM"]]
                    .find { |value| !value.nil? && !value.to_s.strip.empty? }
        chosen = (candidate || "HS256").to_s.strip
        unless HMAC_ALGORITHMS.key?(chosen)
          raise ArgumentError,
                "Unsupported JWT algorithm #{chosen.inspect}. Tina4 signs with " \
                "#{HMAC_ALGORITHMS.keys.sort.join(', ')} (HMAC only, zero-dependency). " \
                "Set TINA4_JWT_ALGORITHM to one of those."
        end
        chosen
      end

      # HMAC the signing input with the digest the algorithm actually names, so the
      # header's "alg" can never disagree with the bytes we produced.
      def hmac_signature(algorithm, secret, signing_input)
        weak = insecure_secret_message(secret)
        raise InsecureSecretError, weak if weak

        OpenSSL::HMAC.digest(HMAC_ALGORITHMS.fetch(algorithm).new, secret.to_s, signing_input)
      end

      # Write the base64url header.payload.signature envelope. The signature bytes
      # come from the block, so the HMAC and RS256 paths share ONE envelope writer
      # — and one place where "alg" is stamped from whatever actually signed.
      def encode_envelope(algorithm, claims)
        segments = [
          base64url_encode(JSON.generate({ "alg" => algorithm, "typ" => "JWT" })),
          base64url_encode(JSON.generate(claims))
        ]
        segments << base64url_encode(yield(segments.join(".")))
        segments.join(".")
      end

      # Read the envelope, PIN the header alg, check the signature via the block,
      # then apply the RFC 7519 claim rules. Returns the payload hash or nil.
      #
      # The algorithm is PINNED to our configured one rather than trusted from the
      # token: a header asking to be verified as anything else — "none", a
      # different HMAC, or RS256 while we are configured for HMAC — is rejected
      # before any signature work. Making RS256 opt-in must NOT open algorithm
      # substitution, so both paths share this one pin.
      def decode_envelope(token, algorithm)
        parts = token.to_s.split(".")
        return nil unless parts.length == 3
        return nil unless Tina4.parse_json(base64url_decode(parts[0]))["alg"] == algorithm
        return nil unless yield("#{parts[0]}.#{parts[1]}", base64url_decode(parts[2]))

        payload = Tina4.parse_json(base64url_decode(parts[1]))
        claims_hold?(payload) ? payload : nil
      rescue ArgumentError, JSON::ParserError, OpenSSL::OpenSSLError
        nil
      end

      # True when a VERIFIED payload is a JSON object whose exp/nbf claims hold.
      def claims_hold?(payload)
        # Only a JSON object is a token payload. A list, string or number has no
        # claims to check (and used to raise NoMethodError here, a 500 at the
        # route gate).
        return false unless payload.is_a?(Hash)

        now = Time.now.to_i

        # RFC 7519 s4.1.4: "The processing of the 'exp' claim requires that the
        # current date/time MUST be before the expiration date/time". now == exp
        # is therefore ALREADY expired, so the test is >=.
        #
        # key? — NOT a truthiness test on the value. A PRESENT but malformed exp
        # must never read as "no constraint": `payload["exp"] && ...` skipped the
        # check entirely for exp: null / exp: false, turning a broken token into
        # one that never expires.
        if payload.key?("exp")
          exp = numeric_date(payload["exp"])
          return false if exp.nil? || now >= exp
        end

        # "nbf" (not-before): a post-dated token is not valid yet. Tolerate
        # JWT_LEEWAY_SECONDS of clock skew so a token minted on a host a second
        # ahead is not rejected for nothing. Same malformed-is-rejected rule as
        # exp; NO nbf key at all stays unconstrained (non-breaking).
        if payload.key?("nbf")
          nbf = numeric_date(payload["nbf"])
          return false if nbf.nil? || now + JWT_LEEWAY_SECONDS < nbf
        end

        true
      end

      # Build a JWT with Ruby's OpenSSL::HMAC (no gem needed). The algorithm is the
      # explicit argument, else TINA4_JWT_ALGORITHM, else HS256 — and the header
      # advertises exactly the algorithm that signed.
      def hmac_encode(claims, secret, algorithm: nil)
        alg = resolve_algorithm(algorithm)
        encode_envelope(alg, claims) { |input| hmac_signature(alg, secret, input) }
      end

      # Decode and verify an HMAC-signed JWT. Returns the payload hash or nil.
      def hmac_decode(token, secret, algorithm: nil)
        # Resolved OUTSIDE decode_envelope's rescue: an unsupported algorithm is a
        # configuration error that must surface, not become a nil "invalid token".
        alg = resolve_algorithm(algorithm)

        # A blank or short key verifies tokens anyone can mint, so the token is
        # REJECTED (fail closed with a 401, never a 500) and the operator is
        # told why. ADR-0079 s2.
        weak = insecure_secret_message(secret)
        if weak
          log_warning(weak)
          return nil
        end

        decode_envelope(token, alg) do |input, signature|
          expected = hmac_signature(alg, secret, input)
          # Constant-time comparison to prevent timing attacks. Lengths must match
          # first — fixed_length_secure_compare RAISES on a length mismatch, which
          # a forged signature of the wrong digest size would trigger.
          expected.bytesize == signature.bytesize &&
            OpenSSL.fixed_length_secure_compare(expected, signature)
        end
      end

      # ── RS256: opt-in, stdlib OpenSSL, zero gems ─────────────────

      # Does this runtime provide RSA natively? Ruby ships OpenSSL as a stdlib
      # DEFAULT GEM, so this is true on every normal build — there is nothing to
      # install and nothing to opt into at the library level.
      def rs256_available?
        defined?(OpenSSL::PKey::RSA) ? true : false
      end

      # RSA-SHA256, with a FRESH digest instance per call so nothing about the
      # digest state is shared between calls or threads (same rule as HMAC).
      def rs256_encode(claims)
        require_rs256!
        encode_envelope("RS256", claims) { |input| private_key.sign(OpenSSL::Digest::SHA256.new, input) }
      end

      def rs256_decode(token)
        require_rs256!
        decode_envelope(token, "RS256") { |input, sig| public_key.verify(OpenSSL::Digest::SHA256.new, sig, input) }
      end

      # ── Token API (HMAC by default; RS256 when RSA keys are present) ──

      # Mint a signed JWT.
      #
      # `algorithm:` selects the HMAC algorithm (else TINA4_JWT_ALGORITHM, else
      # HS256); an unsupported one raises ArgumentError rather than quietly
      # downgrading. It applies to the HMAC path only — the opt-in RS256 path
      # (RSA keys present in .keys/) is unaffected.
      #
      # BREAKING (deliberate): no "nbf" claim is stamped. It duplicated "iat",
      # added no security, and created clock-skew rejections; RFC 7519 nbf is for
      # deliberately post-dated tokens, which stays fully supported when the caller
      # passes its own "nbf" in the payload. Python/PHP/Node never auto-stamped it,
      # so Ruby doing so was the parity break.
      # `expires_in:` is MINUTES; nil or 0 uses token_lifetime_minutes, and a
      # negative lifetime falls back to it too (reported once). Every token
      # carries exp.
      def get_token(payload, expires_in: nil, secret: nil, algorithm: nil)
        expires_in = effective_lifetime(expires_in)
        now = Time.now.to_i
        claims = payload.merge(
          "iat" => now,
          "exp" => now + (expires_in * 60).to_i
        )

        if secret
          hmac_encode(claims, secret, algorithm: algorithm)
        elsif use_hmac?
          hmac_encode(claims, hmac_secret, algorithm: algorithm)
        else
          rs256_encode(claims)
        end
      end

      # Verify a JWT signature + expiry.
      #
      # 3.13.0: return type changed from `Boolean` to `Hash | nil`. The
      # decoded payload is returned on success, nil on failure. Matches
      # Python's Auth.valid_token in 3.13.0.
      #
      # Legacy `if Tina4::Auth.valid_token(t)` patterns keep working
      # because a non-empty Hash is truthy and nil is falsy.
      def valid_token(token)
        if use_hmac?
          hmac_decode(token, hmac_secret) # returns Hash payload or nil
        else
          rs256_decode(token)
        end
      end

      # BREAKING (deliberate): the RS256 branch used to surface the jwt gem's own
      # wording ("Signature has expired", or a raw decode message). Both paths now
      # report the single HMAC-path wording, so the detail shape no longer depends
      # on which algorithm signed.
      def valid_token_detail(token)
        payload = valid_token(token)
        payload ? { valid: true, payload: payload } : { valid: false, error: "Invalid or expired token" }
      end

      def hash_password(password, salt = nil, iterations = 260000)
        unless iterations.is_a?(Integer) && iterations.between?(1, MAX_PASSWORD_ITERATIONS)
          raise ArgumentError, "iterations must be a whole number from 1 to #{MAX_PASSWORD_ITERATIONS}"
        end
        salt ||= SecureRandom.hex(16)
        dk = OpenSSL::KDF.pbkdf2_hmac(password, salt: salt, iterations: iterations, length: 32, hash: "sha256")
        "pbkdf2_sha256$#{iterations}$#{salt}$#{dk.unpack1('H*')}"
      end

      def check_password(password, hash)
        parts = hash.split('$')
        return false unless parts.length == 4 && parts[0] == 'pbkdf2_sha256'
        # A stored value that is not a well-formed hash is refused: the iteration
        # count must be plain digits and a whole number from 1 to
        # MAX_PASSWORD_ITERATIONS ("1000x".to_i was 1000, and a stored count had no
        # upper bound), checked before any hashing work.
        return false unless parts[1].match?(/\A\d+\z/) && parts[1].to_i.between?(1, MAX_PASSWORD_ITERATIONS)
        return false if parts[2].empty? || parts[3].empty?

        iterations = parts[1].to_i
        salt = parts[2]
        expected = parts[3]
        dk = OpenSSL::KDF.pbkdf2_hmac(password, salt: salt, iterations: iterations, length: 32, hash: "sha256")
        actual = dk.unpack1('H*')
        # Timing-safe comparison
        OpenSSL.fixed_length_secure_compare(actual, expected)
      rescue
        false
      end

      # True when a stored hash should be replaced at the next sign-in. After
      # check_password accepts a password, store hash_password(password) in place
      # of the old hash when this is true: the stored value is not in the
      # pbkdf2_sha256$iterations$salt$hash form, or it uses fewer iterations than
      # +iterations+ (the default 260000). A hash at or above the count is kept.
      def needs_rehash(hash, iterations = 260000)
        parts = hash.is_a?(String) ? hash.split("$", -1) : []
        return true unless parts.length == 4 && parts[0] == "pbkdf2_sha256"
        return true if parts[2].empty? || parts[3].empty? || !parts[1].match?(/\A\d+\z/)

        count = parts[1].to_i
        count < iterations || count > MAX_PASSWORD_ITERATIONS
      end


      def get_payload(token)
        parts = token.split(".")
        return nil unless parts.length == 3

        payload_json = base64url_decode(parts[1])
        Tina4.parse_json(payload_json)
      rescue ArgumentError, JSON::ParserError
        nil
      end

      # Validate and re-issue a token with the same claims.
      #
      # Only "iat"/"exp" are dropped (they are re-stamped). A caller-supplied "nbf"
      # is PRESERVED — matching the Python master, and keeping the promise made
      # when auto-nbf was removed: a deliberately post-dated claim is the issuer's,
      # and a refresh must not quietly erase it.
      def refresh_token(token, expires_in: nil)
        return nil unless valid_token(token)

        payload = get_payload(token)
        return nil unless payload
        payload = payload.reject { |k, _| %w[iat exp].include?(k) }
        get_token(payload, expires_in: expires_in)
      end

      # Extract and validate auth from request headers.
      #
      # `secret:` and `algorithm:` are real overrides. `algorithm:` used to be
      # accepted with a hardcoded "HS256" default and then dropped on the floor, so
      # an explicit argument silently lost to TINA4_JWT_ALGORITHM — the precedence
      # is now honoured here too (explicit > env > HS256).
      def authenticate_request(headers, secret: nil, algorithm: nil)
        auth_header = headers["HTTP_AUTHORIZATION"] || headers["Authorization"] || ""
        return nil unless auth_header =~ /\ABearer\s++(.+)\z/i

        token = Regexp.last_match(1)

        # The JWT is checked FIRST, then the API key — the order Python, PHP and
        # Node all use. Ruby checked the API key first, so the same request could
        # authenticate differently depending on the framework.
        #
        # A custom secret and/or algorithm validates against those directly rather
        # than this process's env-resolved defaults.
        payload = if secret || algorithm
                    hmac_decode(token, secret || hmac_secret, algorithm: algorithm)
                  else
                    valid_token(token)
                  end
        # A form token is not an identity (ADR-0079 s1).
        return identity_payload?(payload) ? payload : nil if payload

        # API_KEY bypass — timing-safe comparison via validate_api_key
        # (OpenSSL.fixed_length_secure_compare). Parity with Python's
        # authenticate_request (validate_api_key), PHP (hash_equals) and
        # Node (timingSafeEqual). Never use a plain `==` here — that leaks the
        # key length/prefix through comparison timing.
        #
        # "_auth" is the cross-framework key for a non-JWT auth result; PHP and
        # Node already used it, Python used "auth_type" and Ruby "api_key", so the
        # same successful auth read three different ways.
        return { "_auth" => "api_key" } if validate_api_key(token)

        nil
      end

      def validate_api_key(provided, expected: nil)
        expected ||= ENV["TINA4_API_KEY"]
        return false if expected.nil? || expected.empty?
        return false if provided.nil? || provided.empty?

        # Compare BYTES. A character-length check let "AAAé" through to
        # fixed_length_secure_compare against "AAAA" (same length in characters,
        # not in bytes), which raised - a 500 at the route gate.
        provided = provided.to_s.b
        expected = expected.to_s.b
        return false if provided.bytesize != expected.bytesize

        OpenSSL.fixed_length_secure_compare(provided, expected)
      end

      def auth_handler(&block)
        if block_given?
          @custom_handler = block
        else
          @custom_handler || method(:default_auth_handler)
        end
      end

      def bearer_auth
        lambda do |env|
          auth_header = env["HTTP_AUTHORIZATION"] || ""
          return false unless auth_header =~ /\ABearer\s++(.+)\z/i

          token = Regexp.last_match(1)

          # JWT first, then the API key — same order and same payload shape as
          # authenticate_request above (and as Python/PHP/Node). A form token is
          # not an identity (ADR-0079 s1).
          payload = valid_token(token)
          if payload
            return false unless identity_payload?(payload)

            env["tina4.auth"] = payload
            return true
          end

          # API_KEY bypass — timing-safe comparison via validate_api_key
          # (OpenSSL.fixed_length_secure_compare). Parity with Python's
          # authenticate_request (validate_api_key), PHP (hash_equals) and
          # Node (timingSafeEqual). Never use a plain `==` here — that leaks the
          # key length/prefix through comparison timing.
          if validate_api_key(token)
            env["tina4.auth"] = { "_auth" => "api_key" }
            return true
          end

          false
        end
      end

      # Default auth handler for secured routes (POST/PUT/PATCH/DELETE)
      # Used automatically unless auth: false is passed
      def default_secure_auth
        @default_secure_auth ||= bearer_auth
      end

      # Legacy aliases
      alias_method :create_token, :get_token
      alias_method :validate_token, :valid_token_detail

      def private_key
        @private_key ||= OpenSSL::PKey::RSA.new(File.read(private_key_path))
      end

      def public_key
        @public_key ||= OpenSSL::PKey::RSA.new(File.read(public_key_path))
      end

      private

      # The loud, actionable RS256 gate. NotImplementedError is deliberate: it is
      # Ruby's "not available on this platform" error AND it is NOT a
      # StandardError, so a caller's blanket `rescue => e` cannot swallow it into
      # a mysterious false. Unreachable on any Ruby that can load this file.
      def require_rs256!
        raise NotImplementedError, RS256_UNAVAILABLE_MESSAGE unless rs256_available?
      end

      # Coerce an RFC 7519 NumericDate claim to integer seconds, else nil.
      #
      # RFC 7519 s2 defines exp/nbf/iat as a NumericDate — a JSON numeric value.
      # A claim that is PRESENT but not a number is malformed, and a malformed
      # constraint must never read as "no constraint": treating a non-numeric exp
      # as absent turns a broken token into one that never expires. Every
      # non-numeric JSON type (null, true/false, String, Array, Hash) returns nil
      # so the caller rejects the token. Mirrors the Python master's
      # _numeric_date; Ruby needs no bool special-case because TrueClass is not
      # an Integer (in Python bool IS an int subclass, so exp: true would compare
      # as 1970).
      # A Float that is not finite (a JSON 1e400 reads as Infinity) is not a date
      # either: Infinity.to_i raised FloatDomainError and the gate answered 500.
      def numeric_date(value)
        return nil unless value.is_a?(Integer) || (value.is_a?(Float) && value.finite?)

        value.to_i
      end

      # ── Dev-secret bootstrap helpers (parity with Python master) ──

      # Dev when the framework debug flag is truthy (TINA4_DEBUG).
      def dev?
        Tina4::Env.is_truthy(ENV["TINA4_DEBUG"])
      end

      # CI when the de-facto CI env var is truthy.
      def ci?
        Tina4::Env.is_truthy(ENV["CI"])
      end

      # Production when TINA4_ENV (default "development") is "production".
      def production?
        (ENV["TINA4_ENV"] || "development").to_s.strip.downcase == "production"
      end

      # Emit the single actionable blank-secret warning. Same text from the
      # CI/prod bootstrap path and the lazy per-call resolver.
      def warn_blank_secret
        log_warning(BLANK_SECRET_WARNING)
      end

      def log_info(message)
        if defined?(Tina4::Log)
          Tina4::Log.info(message)
        else
          warn(message)
        end
      rescue StandardError
        warn(message)
      end

      def log_warning(message)
        if defined?(Tina4::Log)
          Tina4::Log.warning(message)
        else
          warn(message)
        end
      rescue StandardError
        warn(message)
      end

      def ensure_keys
        @keys_dir ||= File.join(Dir.pwd, KEYS_DIR)
        FileUtils.mkdir_p(@keys_dir)
        unless File.exist?(private_key_path) && File.exist?(public_key_path)
          generate_keys
        end
      end

      def generate_keys
        Tina4::Log.info("Generating RSA key pair for JWT authentication")
        key = OpenSSL::PKey::RSA.generate(2048)
        SecretFile.update(private_key_path) { key.to_pem }
        File.write(public_key_path, key.public_key.to_pem)
        @private_key = nil
        @public_key = nil
      end

      def private_key_path
        File.join(@keys_dir, "private.pem")
      end

      def public_key_path
        File.join(@keys_dir, "public.pem")
      end

      def default_auth_handler(env)
        auth_header = env["HTTP_AUTHORIZATION"] || ""
        return true if auth_header.empty?

        if auth_header =~ /\ABearer\s++(.+)\z/i
          valid_token(Regexp.last_match(1))
        else
          false
        end
      end
    end
  end
end
