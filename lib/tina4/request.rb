# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "uri"
require "json"
require "ipaddr"
require "stringio"
require_relative "parse_json"
require_relative "form_parser"
require_relative "route_path"
require_relative "wire_text"

module Tina4
  # A Hash subclass that supports indifferent access (both string and symbol keys).
  # Used by Request#params so that params[:id] and params["id"] both work.
  class IndifferentHash < Hash
    def [](key)
      super(convert_key(key))
    end

    def []=(key, value)
      super(convert_key(key), value)
    end

    def fetch(key, *args, &block)
      super(convert_key(key), *args, &block)
    end

    def key?(key)
      super(convert_key(key))
    end
    alias has_key? key?
    alias include? key?

    def delete(key, &block)
      super(convert_key(key), &block)
    end

    private

    def convert_key(key)
      key.is_a?(Symbol) ? key.to_s : key
    end
  end

  # Per-file upload hash: indifferent access plus a lazily-materialised
  # `content` field. The raw bytes are read from the tempfile only on first
  # access to `content` (then rewound, so :tempfile streaming still works),
  # so :tempfile-only handlers never buffer large uploads in memory.
  class FileUpload < IndifferentHash
    def [](key)
      if key.to_s == "content" && !key?("content") && (tf = super("tempfile"))
        self["content"] = begin
          tf.rewind if tf.respond_to?(:rewind)
          data = tf.read
          tf.rewind if tf.respond_to?(:rewind)
          data
        rescue StandardError
          nil
        end
      end
      super(key)
    end
  end

  # Hash subclass for HTTP headers — string keys are case-insensitive.
  #
  # HTTP header field-names are case-insensitive per RFC 7230 §3.2. With
  # this class, request.headers["Content-Type"], .headers["content-type"],
  # and .headers["CONTENT-TYPE"] all return the same value. Keys are
  # stored lowercase internally.
  #
  # Cross-framework parity: same behaviour ships in tina4-python
  # (CaseInsensitiveDict), tina4-php (Tina4\Request), tina4-nodejs
  # (Tina4Request). tina4-book#141 PY-10-03 — chapter 10 examples
  # documented headers["Content-Type"] for years; this makes them work.
  class CaseInsensitiveHash < Hash
    def [](key)
      super(normalize_key(key))
    end

    def []=(key, value)
      super(normalize_key(key), value)
    end

    def fetch(key, *args, &block)
      super(normalize_key(key), *args, &block)
    end

    def key?(key)
      super(normalize_key(key))
    end
    alias has_key? key?
    alias include?  key?
    alias member?   key?

    def delete(key, &block)
      super(normalize_key(key), &block)
    end

    def store(key, value)
      super(normalize_key(key), value)
    end

    def merge(other)
      result = dup
      other.each { |k, v| result[k] = v }
      result
    end

    def merge!(other)
      other.each { |k, v| self[k] = v }
      self
    end

    private

    def normalize_key(key)
      key.is_a?(String) ? key.downcase : key
    end
  end

  class Request
    # +path+ is the path as the router matches it: every percent-escape decoded
    # once except %2F and %25 (Tina4::RoutePath.matchable), so a middleware
    # that decides by path reads the same path the router matches. +raw_path+
    # is the path exactly as sent, still percent-encoded.
    attr_reader :env, :method, :path, :raw_path, :query_string, :content_type,
                :ip, :remote_ip
    # :route is the matched Route, attached by the dispatcher before post-match
    # middleware runs (DispatchPipeline#prepare_route_request). CsrfMiddleware
    # reads route.auth_required to honour a public write route (.no_auth).
    attr_accessor :user, :route

    # Default upload cap in bytes (10 MB). The live cap is max_upload_size, which
    # reads TINA4_MAX_UPLOAD_SIZE when it is used (ADR-0072). This constant used
    # to read the environment at require time, which raised on a bad value.
    TINA4_MAX_UPLOAD_SIZE = 10_485_760

    class PayloadTooLarge < StandardError; end

    # Effective upload cap in bytes. Read at CALL TIME (not frozen into the
    # constant at load) so the limit honours a TINA4_MAX_UPLOAD_SIZE set after
    # this file was required, and so a test can lower it. Falls back to the
    # constant default when the env var is unset/blank. A value that is not a
    # positive whole number warns once and uses the default (ADR-0068): to_i
    # used to turn "abc" into 0, which refused every request with a body.
    def self.max_upload_size
      raw = ENV["TINA4_MAX_UPLOAD_SIZE"].to_s.strip
      return TINA4_MAX_UPLOAD_SIZE if raw.empty?
      return raw.to_i if raw.match?(/\A\d+\z/) && raw.to_i.positive?

      @warned_upload_limits ||= {}
      unless @warned_upload_limits[raw]
        @warned_upload_limits[raw] = true
        Tina4::Log.warning("TINA4_MAX_UPLOAD_SIZE=#{raw} is not a usable limit - using #{TINA4_MAX_UPLOAD_SIZE}")
      end
      TINA4_MAX_UPLOAD_SIZE
    end

    GLOBAL_LIMIT_NAME = "TINA4_MAX_UPLOAD_SIZE"
    ROUTE_LIMIT_NAME = "the route's max_body_size"

    # [cap, name] for a request's body (ADR-0121): the max_body_size of the
    # route the dispatcher will reach for +method+ + +path+ (Rack PATH_INFO,
    # the path it routes on), else TINA4_MAX_UPLOAD_SIZE. The name is what the
    # 413 says refused it.
    def self.body_limit_for(method, path)
      route_limit = Tina4::Router.body_limit(method, path || "/")
      route_limit.nil? ? [max_upload_size, GLOBAL_LIMIT_NAME] : [route_limit, ROUTE_LIMIT_NAME]
    end

    # Read an IO in bounded chunks, raising PayloadTooLarge the MOMENT the
    # running total exceeds the upload cap, so an over-limit body is refused as
    # it arrives instead of after the whole thing is buffered. Rewinds the input
    # before and after so a later reader (the form parser, form-token extraction)
    # sees the same stream. Parity with the Python/Node per-chunk body readers.
    # +limit+ 0 means no body at all (a route's max_body_size may be 0).
    def self.read_stream_capped(input, limit = nil, limit_name = GLOBAL_LIMIT_NAME)
      return "" unless input

      limit = max_upload_size if limit.nil?
      input.rewind if input.respond_to?(:rewind)
      buffer = +""
      while (chunk = input.read(65_536))
        buffer << chunk
        if buffer.bytesize > limit
          raise PayloadTooLarge,
                "Request body (#{buffer.bytesize}+ bytes) exceeds #{limit_name} (#{limit} bytes)"
        end
      end
      input.rewind if input.respond_to?(:rewind)
      buffer
    end

    # Persist an uploaded file's content inside target_dir under a SAFE name.
    #
    # The client-supplied filename is untrusted. Directory components are
    # stripped (so "../../evil" or "/etc/passwd" becomes "evil"/"passwd"), a NUL
    # byte or an unusable name ("", ".", "..") is refused, and the resolved path
    # is confined to target_dir (realpath containment) so an upload can never
    # write outside it. Returns the absolute path written; raises ArgumentError
    # on an unsafe name.
    def self.save_upload(file, target_dir, filename: nil)
      raw = (filename || file["filename"] || file[:filename] || "").to_s
      raise ArgumentError, "upload filename contains a null byte" if raw.include?("\u0000")

      # Reduce to a single path segment, handling BOTH separators so a Windows
      # "..\\..\\evil" cannot smuggle a directory part past a POSIX basename.
      base = raw.tr("\\", "/").split("/").last.to_s
      if base.empty? || base == "." || base == ".."
        raise ArgumentError, "upload filename is not a usable name: #{raw.inspect}"
      end

      require "fileutils"
      FileUtils.mkdir_p(target_dir)
      dest = File.join(target_dir, base)
      # Defence in depth: the resolved parent of the destination must be exactly
      # the resolved target dir.
      real_dir = File.realpath(target_dir)
      real_parent = File.realpath(File.dirname(dest))
      unless real_parent == real_dir
        raise ArgumentError, "refusing to write outside #{target_dir.inspect}: #{raw.inspect}"
      end

      content = file["content"] || file[:content] || ""
      write_upload(dest, content)
      dest
    end

    # Never write THROUGH a link already at target/base: a symlink (even a
    # dangling one) leads out of target_dir, and a hard link shares its bytes
    # with a file elsewhere. Such an entry is removed so the upload gets a file
    # of its own; a plain file is rewritten in place and keeps its mode.
    def self.write_upload(dest, content)
      File.unlink(dest) if File.symlink?(dest)
      flags = File::WRONLY | File::CREAT | File::BINARY | (defined?(File::NOFOLLOW) ? File::NOFOLLOW : 0)
      # 0o600: a newly created upload is owner-only, never group/other readable
      # or writable (CWE-732). The mode applies only when CREAT makes the file;
      # a plain file rewritten in place keeps its own mode, per the note above.
      io = File.open(dest, flags, 0o600)
      if io.stat.nlink > 1
        io.close
        File.unlink(dest)
        io = File.open(dest, flags | File::EXCL, 0o600)
      end
      begin
        io.truncate(0)
        io.write(content)
      ensure
        io.close
      end
    end
    private_class_method :write_upload

    def initialize(env, path_params = {})
      @env = env
      @method = env["REQUEST_METHOD"]
      @raw_path = env["PATH_INFO"] || "/"
      # Decoded once, from the path as sent, by the same function the router
      # matches with - never decoded a second time.
      @path = Tina4::RoutePath.matchable(@raw_path)
      @query_string = env["QUERY_STRING"] || ""
      @content_type = env["CONTENT_TYPE"] || ""
      @path_params = path_params

      # Check upload size limit (DECLARED Content-Length) against the route's
      # own max_body_size, else TINA4_MAX_UPLOAD_SIZE (ADR-0121). The running
      # per-chunk counter in read_stream_capped catches the chunked /
      # under-declared case this check cannot see. Under a Rack server that
      # reads the body before the app (Puma) this runs on what it received, and
      # that server's own limit still applies first (ADR-0121 s4).
      content_length = (env["CONTENT_LENGTH"] || 0).to_i
      if content_length.positive?
        upload_limit, limit_name = body_limit
        if content_length > upload_limit
          raise PayloadTooLarge,
            "Request body (#{content_length} bytes) exceeds #{limit_name} (#{upload_limit} bytes)"
        end
      end

      # Raw socket peer — NEVER honours X-Forwarded-For, so it can be trusted
      # for security decisions. Resolved BEFORE @ip: the peer decides whether
      # the forwarding headers may be believed at all.
      @remote_ip = Tina4::WireText.utf8((env["REMOTE_ADDR"] || "").to_s)
      @ip = Tina4::WireText.utf8(extract_client_ip)

      # Lazy-initialized fields (nil = not yet computed)
      @headers = nil
      @cookies = nil
      @session = nil
      @body_raw = nil
      @params = nil
      @files = nil
      @json_body = nil
      @query_hash = nil
      @body_parsed = nil
      # #body's own memoised RESULT can legitimately be nil (the no-body
      # sentinel, REQ-BODY-DIVERGE 3.13.99), so "nil = not yet computed" (the
      # convention above) cannot also mean "computed, and nil" for this one
      # field — a dedicated flag distinguishes them.
      @body_parsed_computed = false
    end

    # Is this request HTTPS from the CLIENT's point of view?
    #
    # TLS is normally terminated at a proxy (nginx, HAProxy, ALB, Cloudflare,
    # most container deploys) that then forwards plain HTTP to the app, so
    # rack.url_scheme is "http" on exactly the deployments that ARE encrypted.
    # x-forwarded-proto carries the scheme the client actually used, and a
    # chain of proxies appends each hop ("https, http") — the FIRST is the
    # client-facing one. Falls back to the native rack scheme, then the CGI
    # HTTPS var.
    #
    # This is the single source of truth for BOTH the URL scheme (#url) and the
    # session-cookie Secure flag (Session#cookie_header). They used to decide it
    # independently and could disagree — url() said https while the cookie
    # concluded plain HTTP and dropped Secure (ruby#31, parity with PHP
    # Request::isSecureScheme / tina4-php#175).
    #
    # @param env [Hash] the Rack environment.
    # @return [Boolean] true when the client's scheme is https.
    def self.secure_scheme?(env)
      forwarded = (env["HTTP_X_FORWARDED_PROTO"] || "").to_s
      if Tina4.trusted_proxy?(env["REMOTE_ADDR"].to_s) && !forwarded.strip.empty?
        return forwarded.split(",").first.to_s.strip.casecmp("https").zero?
      end
      scheme = (env["rack.url_scheme"] || "").to_s
      return true if scheme.casecmp("https").zero?
      https = (env["HTTPS"] || "").to_s
      !https.empty? && https.casecmp("off") != 0
    end

    # Full absolute URL — scheme://host[:port]/path[?query].
    # Honours X-Forwarded-Proto / X-Forwarded-Host so apps behind a proxy
    # still see the URL the client used. Matches Python/PHP/Node parity.
    def url
      scheme = self.class.secure_scheme?(env) ? "https" : "http"
      # X-Forwarded-Host is honoured ONLY when the raw socket peer is a trusted
      # proxy (TINA4_TRUSTED_PROXIES) — the same gate already applied to
      # X-Forwarded-For. An untrusted client can otherwise forge the host and
      # control the absolute request.url (password-reset links, cache keys,
      # open-redirect base). Parity with Python/PHP/Node.
      forwarded_host = Tina4.trusted_proxy?(@remote_ip) ? env["HTTP_X_FORWARDED_HOST"] : nil
      # A Host header is used as sent: "Host: example.test" means the default
      # port for the scheme, so the port this process listens on (often behind
      # a proxy) is never added to it - the same as Python, PHP and Node. Only
      # a request with no Host header falls back to SERVER_NAME:SERVER_PORT.
      header_host = forwarded_host || env["HTTP_HOST"]
      url_str = "#{scheme}://#{header_host || server_authority}"
      # Built from the path as sent: a URL keeps its percent-encoding.
      url_str += @raw_path
      url_str += "?#{@query_string}" unless @query_string.empty?
      url_str
    end

    # SERVER_NAME, with SERVER_PORT unless it is the scheme's default: the
    # authority Request#url uses when the request sent no Host header.
    def server_authority
      host = env["SERVER_NAME"] || "localhost"
      port = env["SERVER_PORT"].to_s
      return host if port.empty? || host.include?(":") || %w[80 443].include?(port)

      "#{host}:#{port}"
    end

    # Lazy accessors
    def headers
      @headers ||= extract_headers
    end

    def cookies
      @cookies ||= parse_cookies
    end

    # The session for THIS request.
    #
    # degrade_on_backend_failure: this is the live request path, so a storage
    # handler that cannot be built (an unreachable database, a refused backend
    # name) is LOGGED and then degraded to an in-memory-only session rather than
    # unwinding into RackApp's 500 handler and taking the request down with it
    # (ADR-0021). TINA4_SESSION_STRICT still re-raises. Direct Session.new
    # callers keep the loud raise - see the guard in Session#initialize.
    def session
      @session ||= Tina4::Session.new(@env, degrade_on_backend_failure: true)
    end

    # Parsed body (JSON -> Hash, form-urlencoded -> Hash, multipart ->
    # fields Hash, else the current fallback). This matches Python's
    # `request.body`, PHP's, and Node's: `body` is the PARSED payload, not
    # the raw bytes. For the raw string use `body_raw`.
    #
    # No-body is now a real `nil` result (REQ-BODY-DIVERGE, 3.13.99), so this
    # can no longer memoise with `||=` (nil/false never "stick" — every call
    # would re-run parse_body). @body_parsed_computed distinguishes "never
    # computed" from "computed and the answer was nil".
    def body
      return @body_parsed if @body_parsed_computed
      @body_parsed_computed = true
      @body_parsed = parse_body
    end

    # Raw body string — the bytes exactly as the client sent them.
    # (This is what `body` used to return before the cross-framework
    # parity flip; SOAP/GraphQL and any consumer that needs the raw text
    # reads this.)
    def body_raw
      @body_raw ||= read_body
    end

    # Backwards-compatible alias of `body` — both return the parsed payload.
    alias body_parsed body

    # Parsed query string as hash
    def query
      @query_hash ||= parse_query_to_hash(@query_string)
    end

    def files
      @files ||= extract_files
    end

    # Route params ONLY — never query or body (REQ-PARAM-POLLUTION, 3.13.99,
    # a param-pollution/security fix). A route `/{id}` hit with `?id=other`
    # yields `params["id"]` == the route value; the client value is only ever
    # in `query`. Supports both string and symbol key access (indifferent
    # access — matches Route#match_path, which captures path-param names as
    # SYMBOLS, so `params[:id]` and `params["id"]` both resolve). Renamed
    # from `path_params` to unify the route-param accessor NAME with
    # Python/PHP/Node (REQ-ROUTE-PARAM-NAME); the old MERGED `params`
    # (query + body + path_params, via #build_params) is deleted outright —
    # no back-compat alias (nothing in the ledger asked for one).
    #
    # The request is built BEFORE route matching, so pre-match middleware has
    # something to read and mutate. Path params are only known once a route
    # has matched, so they are set here and the memoised #params is dropped -
    # without that reset a pre-match middleware that touched #params would
    # freeze a param-less copy for the handler.
    def params=(value)
      @path_params = value || {}
      @params = nil
    end

    def params
      @params ||= begin
        result = IndifferentHash.new
        @path_params.each { |k, v| result[k] = v }
        result
      end
    end

    # Look up a value by key: the matched ROUTE param first, then the query
    # string. A read convenience only — `params` and `query` stay separate
    # collections (REQ-PARAM-POLLUTION); a route value always wins over a
    # client-supplied query value of the same name. Mirrors PHP's/Node's
    # `param()`. Accepts a symbol or string key (indifferent, like `params`).
    def param(key, default = nil)
      value = params[key]
      return value unless value.nil?
      query[key.to_s] || default
    end

    def [](key)
      param(key)
    end

    def header(name)
      # Headers are stored in a CaseInsensitiveHash keyed by lowercase-
      # dashed names ("content-type", "x-api-key"). The hash normalises the
      # lookup CASE automatically; this only translates the DASH convention.
      # No underscore->dash remap any more (REQ-HEADER-DASH-DIVERGE,
      # 3.13.99): case-fold only, matching the PHP/Node reference — a caller
      # passing "content_type" no longer matches "Content-Type".
      headers[name.to_s]
    end

    def json_body
      @json_body ||= begin
        Tina4.parse_json(body_raw)
      rescue JSON::ParserError, TypeError
        {}
      end
    end

    def bearer_token
      auth = header("authorization") || ""
      auth.sub(/\ABearer\s+/i, "") if auth =~ /\ABearer\s+/i
    end

    private

    # Resolve the client IP, honouring forwarding headers ONLY behind a trusted
    # proxy. X-Forwarded-For is set by whoever sends it, so an unfiltered read
    # lets any client choose its own rate-limit bucket - and choose SOMEONE
    # ELSE'S. See ADR-0019.
    #
    # Within the chain the RIGHTMOST entry that is not itself a trusted proxy
    # wins. Taking the leftmost would be no safer than trusting the header
    # outright: a client can prepend its own hop, and the proxy appends rather
    # than replaces. This is the algorithm Rack uses (Rack::Request#ip).
    def extract_client_ip
      peer = @remote_ip.to_s
      return peer.empty? ? "127.0.0.1" : peer unless Tina4.trusted_proxy?(peer)

      forwarded = @env["HTTP_X_FORWARDED_FOR"]
      if forwarded && !forwarded.empty?
        hops = forwarded.split(",").map(&:strip).reject(&:empty?)
        client = hops.reverse.find { |hop| !Tina4.trusted_proxy?(hop) }
        # Every hop is itself a trusted proxy - the peer is the best we have.
        return client || peer
      end

      real_ip = @env["HTTP_X_REAL_IP"].to_s.strip
      real_ip.empty? ? peer : real_ip
    end

    def extract_headers
      h = CaseInsensitiveHash.new
      @env.each do |key, value|
        if key.start_with?("HTTP_")
          # Rack normalises "Content-Type" to "HTTP_CONTENT_TYPE" — we
          # store as "content-type" (lowercase, dashed) so both
          # headers["Content-Type"] and the legacy headers["content_type"]
          # via the `header()` helper resolve to the same value. The
          # CaseInsensitiveHash handles the case-insensitive part.
          h[key[5..-1].tr("_", "-").downcase] = Tina4::WireText.utf8(value)
        end
      end
      # CONTENT_TYPE / CONTENT_LENGTH live at the top level of the Rack
      # env (no HTTP_ prefix per the Rack spec) — surface them too so
      # request.headers["Content-Type"] works for POST bodies.
      h["content-type"] = Tina4::WireText.utf8(@env["CONTENT_TYPE"]) if @env["CONTENT_TYPE"] && !@env["CONTENT_TYPE"].empty?
      h["content-length"] = Tina4::WireText.utf8(@env["CONTENT_LENGTH"].to_s) if @env["CONTENT_LENGTH"] && !@env["CONTENT_LENGTH"].to_s.empty?
      h
    end

    def parse_cookies
      cookie_str = Tina4::WireText.utf8(@env["HTTP_COOKIE"])
      return {} unless cookie_str && !cookie_str.empty?

      result = {}
      cookie_str.split(";").each do |pair|
        key, value = pair.strip.split("=", 2)
        result[key] = value if key
      end
      result
    end

    # [cap, name] for this request's body: the route's max_body_size, else
    # TINA4_MAX_UPLOAD_SIZE. Looked up once per request.
    def body_limit
      @body_limit ||= Tina4::Request.body_limit_for(@method, @raw_path)
    end

    # Through the capped reader, so a body the declared length did not give
    # away (chunked under a Rack server that leaves CONTENT_LENGTH unset) still
    # stops at the cap instead of being read whole. The bytes keep the
    # encoding a plain input.read gave them (chunked reads come back
    # ASCII-8BIT).
    def read_body
      input = @env["rack.input"]
      return "" unless input

      data = Tina4::Request.read_stream_capped(input, *body_limit)
      encoding = input.respond_to?(:external_encoding) ? input.external_encoding : nil
      data.force_encoding(encoding || Encoding.default_external)
    end

    # The parsed multipart body, memoised: { fields:, files:, error: } from
    # Tina4::FormParser, or nil when there is no raw body to parse.
    #
    # A live server hands the app the raw `rack.input` stream and parses nothing,
    # so Tina4 parses it here. The body is read through read_stream_capped, so the
    # running upload cap refuses an over-limit body as it arrives - OUTSIDE any
    # rescue on purpose: PayloadTooLarge must reach the 413 handler.
    def multipart_parsed
      return @multipart_parsed if defined?(@multipart_parsed)

      body = Tina4::Request.read_stream_capped(@env["rack.input"], *body_limit)
      @multipart_parsed =
        if body.nil? || body.empty?
          nil
        else
          parsed = Tina4::FormParser.parse_multipart(body, @content_type)
          if parsed[:error] && defined?(Tina4::Log)
            Tina4::Log.warning("multipart parse failed: #{parsed[:error].message}")
          end
          parsed
        end
    end

    # The request's form hash: fields plus file entries under the standard
    # `rack.request.form_hash` env key, the same key (and shape) Rack::Request#POST
    # used to fill, so middleware reading it keeps working. A spec or middleware
    # that INJECTS the key short-circuits the parse entirely.
    def multipart_form_hash
      existing = @env["rack.request.form_hash"] rescue nil
      return existing if existing

      parsed = multipart_parsed
      return nil unless parsed

      form = parsed[:fields].dup
      parsed[:files].each do |name, list|
        # Rack left an empty file field (filename="") out of the form hash.
        kept = list.reject { |descriptor| descriptor[:filename].empty? }
        form[name] = kept.length == 1 ? kept.first : kept unless kept.empty?
      end
      @env["rack.request.form_hash"] = form
    end

    def parse_body
      # No-body sentinel (REQ-BODY-DIVERGE, 3.13.99): checked FIRST, before any
      # content-type-specific parsing, so a request with no body is nil —
      # Ruby's own "nothing" value, matching Python's None/PHP's null/Node's
      # undefined (each language's native absence-value; was {} here, the odd
      # one out).
      return nil if body_raw.nil? || body_raw.empty?

      if @content_type.include?("application/json")
        # Malformed JSON -> the RAW STRING (REQ-BODY-DIVERGE, 3.13.99 — pinned
        # to the Python/PHP/Node majority; was {} here via #json_body, which
        # swallows the distinction between "invalid" and "absent"). Deliberately
        # NOT delegating to #json_body: that method keeps its own documented
        # always-a-Hash, {}-on-failure contract for direct callers.
        begin
          Tina4.parse_json(body_raw)
        rescue JSON::ParserError, TypeError
          body_raw
        end
      elsif @content_type.include?("application/x-www-form-urlencoded")
        parse_form_body(body_raw)
      elsif @content_type.include?("multipart/form-data")
        # Form fields from the parsed multipart body (Tina4::FormParser).
        # Files are handled separately by extract_files.
        result = {}
        form_hash = multipart_form_hash
        if form_hash
          form_hash.each do |key, value|
            # Skip file entries (handled by extract_files) - a single descriptor
            # or a list of them (repeated field name).
            next if value.is_a?(Hash) && value[:tempfile]
            next if value.is_a?(Array) && value.any? { |v| v.is_a?(Hash) && v[:tempfile] }
            result[key] = value
          end
        end
        result
      else
        {}
      end
    end

    def parse_query_to_hash(qs)
      result = {}
      return result if qs.nil? || qs.empty?
      qs.split("&").each do |pair|
        key, value = pair.split("=", 2)
        result[URI.decode_www_form_component(key.to_s)] = URI.decode_www_form_component(value.to_s)
      end
      result
    end

    # An urlencoded body, nested the way a multipart form is
    # (`tags[]=a&tags[]=b` -> {"tags" => ["a", "b"]}), so a form arrives in one
    # shape however it was encoded. A field whose name conflicts with an earlier
    # one (`a=1&a[b]=2`) keeps its flat key. The query string stays flat:
    # AutoCrud reads `filter[...]` keys from it.
    def parse_form_body(body)
      pairs = body.split("&").map do |pair|
        key, value = pair.split("=", 2)
        [URI.decode_www_form_component(key.to_s), URI.decode_www_form_component(value.to_s)]
      end
      Tina4::FormParser.nest(pairs, lenient: true)
    end

    def extract_files
      result = {}
      return result unless @content_type.include?("multipart/form-data")

      # LIVE path: the parser keeps a REPEATED file field name as a LIST (Rack's
      # POST collapsed a repeated non-bracket name to last-wins - the multi-file
      # data loss). Falls through to an injected rack.request.form_hash when
      # there is no raw body to parse.
      injected = @env["rack.request.form_hash"] unless multipart_parsed
      if multipart_parsed
        multipart_parsed[:files].each do |key, list|
          files = list.map { |value| build_file_upload(value) }.compact
          result[key] = files.length == 1 ? files.first : files unless files.empty?
        end
      elsif injected
        injected.each do |key, value|
          if value.is_a?(Array)
            files = value.map { |v| build_file_upload(v) }.compact
            result[key] = files.length == 1 ? files.first : files unless files.empty?
          else
            file = build_file_upload(value)
            result[key] = file if file
          end
        end
      end
      result
    end

    # Build an indifferent-access per-file hash from a raw descriptor value
    # ({filename:, type:, tempfile:, [content], [size]}). file["content"],
    # file[:content], file["filename"] etc. all work; `content` (raw bytes,
    # never base64) is materialised lazily from the tempfile on first access
    # (see FileUpload) unless the scan already supplied it.
    def build_file_upload(value)
      return nil unless value.is_a?(Hash) && value[:tempfile]

      file = FileUpload.new
      file[:filename] = value[:filename]
      file[:type]     = value[:type]
      file[:tempfile] = value[:tempfile]
      file[:size]     = value[:size] || (value[:tempfile].size rescue 0)
      file["content"] = value[:content] if value.key?(:content) && !value[:content].nil?
      file
    end
  end
end
