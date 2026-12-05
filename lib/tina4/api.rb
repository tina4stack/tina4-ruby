# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "net/http"
require "openssl"
require "uri"
require "json"
require_relative "base64"
require "securerandom"
require_relative "parse_json"
require_relative "ssrf"

module Tina4
  # Statuses that warrant an automatic retry when max_retries > 0: rate-limit
  # (429) plus the transient server-side 5xx family. 4xx client errors (401,
  # 404, …) are NOT retried — a repeat won't succeed. Parity with the Python
  # master's _RETRY_STATUSES.
  API_RETRY_STATUSES = [429, 500, 502, 503, 504].freeze

  # Streaming download reads/writes this many bytes per chunk so a multi-megabyte
  # body never lands in memory in one piece. Parity with the Python master's
  # _DOWNLOAD_CHUNK_SIZE.
  API_DOWNLOAD_CHUNK_SIZE = 64 * 1024

  # Redirect codes we follow (301/302/303/307/308). Net::HTTP does NOT auto-follow,
  # so the client follows them itself in a bounded loop (see #network_call).
  API_REDIRECT_STATUSES = [301, 302, 303, 307, 308].freeze

  # Upper bound on redirect hops before we stop following and return the last
  # 3xx response. Matches urllib's default (Python master).
  API_MAX_REDIRECTS = 10

  # Headers dropped when a redirect crosses to a different origin — a bearer
  # token or a session cookie must never be handed to a host you didn't
  # authenticate to. Compared case-insensitively. Parity with the Python
  # master's _STRIP_ON_CROSS_ORIGIN.
  API_STRIP_ON_CROSS_ORIGIN = %w[authorization cookie].freeze

  # The only headers carried onto a different origin. A caller-set header can
  # hold a credential under any name (X-Api-Key, X-Auth-Token, ...), so a
  # denylist cannot contain it: the headers configured on the client (and any
  # per-call header, on a redirect) are bound to the origin they were meant for,
  # and only these content-negotiation headers cross. Compared case-insensitively.
  API_KEEP_ON_CROSS_ORIGIN = %w[user-agent accept accept-encoding accept-language
                                content-type content-length].freeze

  # A header field name must be an RFC 9110 token. Net::HTTP writes a name
  # verbatim, so a CR/LF in it would add a header line of the caller's choosing.
  API_HEADER_NAME = /\A[!\#$%&'*+.^_`|~0-9A-Za-z-]+\z/

  # CR and LF end a header line and NUL truncates it in many parsers: none may
  # appear in a header value. Checked here rather than left to Net::HTTP.
  API_HEADER_VALUE_FORBIDDEN = /[\r\n\0]/

  # The redirects that keep the method and body on the next hop.
  API_BODY_PRESERVING_REDIRECTS = [307, 308].freeze

  # A curated extension -> MIME map for guessing a multipart part's Content-Type
  # from its filename (Ruby core ships no mimetypes db, and pulling one in would
  # break the zero-dependency promise). tina4: a small built-in map covering the
  # common upload types; anything unlisted falls back to application/octet-stream.
  # Mirrors the guess-with-fallback the Python master gets from mimetypes.
  API_MIME_BY_EXTENSION = {
    "png" => "image/png", "jpg" => "image/jpeg", "jpeg" => "image/jpeg",
    "gif" => "image/gif", "webp" => "image/webp", "svg" => "image/svg+xml",
    "bmp" => "image/bmp", "ico" => "image/x-icon", "tif" => "image/tiff",
    "tiff" => "image/tiff",
    "pdf" => "application/pdf", "json" => "application/json",
    "xml" => "application/xml", "zip" => "application/zip",
    "gz" => "application/gzip", "tar" => "application/x-tar",
    "csv" => "text/csv", "txt" => "text/plain", "html" => "text/html",
    "htm" => "text/html", "css" => "text/css", "js" => "text/javascript",
    "md" => "text/markdown",
    "mp3" => "audio/mpeg", "wav" => "audio/wav", "ogg" => "audio/ogg",
    "mp4" => "video/mp4", "mov" => "video/quicktime", "webm" => "video/webm",
    "doc" => "application/msword",
    "docx" => "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    "xls" => "application/vnd.ms-excel",
    "xlsx" => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    "ppt" => "application/vnd.ms-powerpoint",
    "pptx" => "application/vnd.openxmlformats-officedocument.presentationml.presentation"
  }.freeze

  class API
    attr_reader :base_url, :headers

    # 3.13.1: added ergonomic kwargs (bearer_token, username, password,
    # verify_ssl) so callers no longer need three follow-up setter calls.
    # Cross-framework parity with the Python tina4_python.api.Api kwargs.
    #
    #     api = Tina4::API.new("https://api.example.com", bearer_token: "sk-abc")
    #     api = Tina4::API.new("https://api.example.com", username: "u", password: "p")
    #     api = Tina4::API.new("https://api.example.com", headers: {"X-Tenant" => "acme"})
    #     api = Tina4::API.new("https://self-signed.local", verify_ssl: false)
    #
    # Bearer wins over basic-auth when both are passed.
    #
    # 3.13.39: +max_retries / +retry_backoff enable opt-in automatic retry with
    # exponential backoff (default max_retries: 0 = off, non-breaking) on a
    # transport error (APIResponse#status == 0) or a retryable status
    # (429/5xx). A retried non-idempotent request (POST/PUT/PATCH/DELETE) may be
    # re-sent — retries are opt-in for exactly that reason. Parity with the
    # Python master.
    #
    # 3.13.69: +transport (an injectable seam) and +cookies (an opt-in per-client
    # cookie jar), both parity with the Python master.
    #
    # `transport` (default nil = the real Net::HTTP network path) is an injectable
    # seam so that APPLICATION developers can unit-test their own code without a
    # live server. When supplied it must respond to #call with the signature
    # `call(method, url, headers, body, timeout)` and return a Hash shaped like
    # `{http_code:/status:, body:, headers:, error:}` (string or symbol keys). It
    # fully REPLACES the network call. NOTE: Tina4's own suite must NEVER inject a
    # fake/canned transport — the no-mock rule stands, so framework tests always
    # exercise the real network path against a real local server. The seam exists
    # purely for application-developer testing.
    #
    # `cookies` (default false = off, zero behaviour change) turns on a
    # per-client, in-memory cookie jar: `Set-Cookie` headers on responses are
    # parsed (leading name=value only, last write wins) and the accumulated
    # `Cookie` header is sent on subsequent requests. Not persisted; scoped to
    # this instance.
    def initialize(base_url, headers: {}, timeout: 30,
                   bearer_token: nil, username: nil, password: nil,
                   verify_ssl: nil, max_retries: 0, retry_backoff: 0.5,
                   transport: nil, cookies: false, allow_hosts: nil)
      if !transport.nil? && !transport.respond_to?(:call)
        raise ArgumentError, "transport must respond to #call(method, url, headers, body, timeout)"
      end

      @base_url = base_url.chomp("/")
      # VERSION-DEC-03 (feature 130): every outbound request carries a
      # default `Tina4/<version>` User-Agent. `headers` (the caller's own,
      # from the constructor kwarg) is merged in LAST, so a caller-supplied
      # "User-Agent" always wins -- this is a default, never a clobber.
      @headers = {
        "User-Agent" => "Tina4/#{Tina4::VERSION}",
        "Content-Type" => "application/json",
        "Accept" => "application/json"
      }.merge(headers)
      @timeout = timeout
      @verify_ssl = verify_ssl
      @max_retries = [0, max_retries.to_i].max
      @retry_backoff = retry_backoff.to_f
      @transport = transport
      @cookies_enabled = cookies ? true : false
      @cookies = {}
      # SSRF guard (ADR-0084): explicit allow-list of hosts / host:port / CIDRs.
      @allow_hosts = allow_hosts || []

      # Bearer wins over basic-auth when both passed
      if bearer_token
        set_bearer_token(bearer_token)
      elsif username && password
        set_basic_auth(username, password)
      end
    end

    # Every verb refuses a header that could split the header block (see
    # check_header!) with the normal error result; nothing is sent.
    def get(path, params: {})
      uri = build_uri(path, params)
      request = Net::HTTP::Get.new(uri)
      apply_headers(request, {})
      execute(uri, request)
    rescue APIHeaderError => e
      error_response(e.message)
    end

    # POST/PUT/PATCH Content-Type precedence: an explicit `content_type:` wins;
    # when omitted (nil) the Content-Type configured in the client's headers
    # applies, and that is application/json unless the caller configured another.
    def post(path, body: nil, content_type: nil)
      send_with_body(Net::HTTP::Post, path, body, content_type)
    end

    def put(path, body: nil, content_type: nil)
      send_with_body(Net::HTTP::Put, path, body, content_type)
    end

    def patch(path, body: nil, content_type: nil)
      send_with_body(Net::HTTP::Patch, path, body, content_type)
    end

    def delete(path, body: nil)
      uri = build_uri(path)
      request = Net::HTTP::Delete.new(uri)
      request.body = body.is_a?(String) ? body : JSON.generate(body) if body
      apply_headers(request, {})
      execute(uri, request)
    rescue APIHeaderError => e
      error_response(e.message)
    end

    # POST a multipart/form-data body — a file plus optional text fields.
    #
    # BREAKING (3.13.69): reconciled to the canonical cross-framework shape.
    # `file_path` was a REQUIRED positional; it is now a keyword. Two ways to
    # supply the file, so a caller never needs a temp file:
    #
    #   - file_path: — a file on disk. filename: defaults to its basename.
    #   - file_bytes: + filename: — an in-memory payload (String bytes).
    #
    # field_name: is the form field the file is sent under (default "file").
    # extra_fields: (Hash) become additional text parts. headers: (Hash) are
    # extra per-call headers merged onto the request. The part's Content-Type is
    # guessed from the filename (falling back to application/octet-stream) — this
    # replaces the old hard-coded application/octet-stream. The client's default
    # headers (including any Authorization) are sent too, unlike the old upload().
    #
    # Returns an APIResponse. A missing file or no source given returns a clean
    # error response (status 0, error set) — it does NOT raise, and nothing is
    # sent over the wire.
    #
    #   api.upload("/avatars", file_path: "/tmp/me.png")
    #   api.upload("/avatars", file_bytes: raw, filename: "me.png",
    #              extra_fields: { "user_id" => "42" })
    def upload(path, file_path: nil, field_name: "file", extra_fields: {},
               headers: {}, file_bytes: nil, filename: nil)
      unless file_bytes.nil?
        content = file_bytes.is_a?(String) ? file_bytes : file_bytes.to_s
        upload_name = filename || "upload.bin"
      end

      if content.nil? && file_path
        return error_response("file not found: #{file_path}") unless File.file?(file_path)

        begin
          content = File.binread(file_path)
        rescue SystemCallError => e
          return error_response(e.message)
        end
        upload_name = filename || File.basename(file_path)
      end

      return error_response("upload requires file_path or file_bytes") if content.nil?

      part_content_type = guess_content_type(upload_name)
      boundary = "----Tina4Boundary#{SecureRandom.hex(16)}"
      body = build_multipart_body(boundary, field_name, upload_name, content,
                                  part_content_type, extra_fields)

      send_multipart(path, boundary, body, headers)
    end

    # Stream a GET response body to dest_path in chunks.
    #
    # The body is written to disk API_DOWNLOAD_CHUNK_SIZE bytes at a time instead
    # of being buffered whole in memory — safe for large payloads. Follows
    # redirects (with the same cross-origin auth/cookie strip as every verb) and
    # honours verify_ssl.
    #
    # Returns an APIResponse carrying `path` (and no body — it went to disk).
    # `path` is dest_path on success and nil on any error (missing dest, HTTP
    # error status, or a transport failure); the destination file is not written
    # on a pre-flight or HTTP-status error. status is 0 on a transport failure.
    def download(path, dest_path: nil, params: {})
      return error_response("download requires dest_path", path: nil) unless dest_path

      uri = build_uri(path, params)
      headers = configured_headers(uri).dup
      cookie = cookie_header
      headers["Cookie"] = cookie if jar_cookie_allowed? && cookie
      headers = origin_headers(uri, headers)

      begin
        headers.each { |key, value| check_header!(key, value) }
        return download_via_transport(uri, headers, dest_path) if @transport

        result = network_call("GET", uri, headers, nil, stream_to: dest_path)
        code = result[:status]
        if result[:path]
          APIResponse.new(status: code, body: nil, headers: result[:headers],
                          error: nil, path: result[:path])
        else
          APIResponse.new(status: code, body: nil, headers: result[:headers],
                          error: "download failed (HTTP #{code})", path: nil)
        end
      rescue StandardError => e
        APIResponse.new(status: 0, body: nil, headers: {}, error: e.message, path: nil)
      end
    end

    def set_basic_auth(username, password)
      @headers["Authorization"] = "Basic #{Tina4::Base64.strict_encode64("#{username}:#{password}")}"
      self
    end

    def set_bearer_token(token)
      @headers["Authorization"] = "Bearer #{token}"
      self
    end

    def add_headers(headers)
      @headers.merge!(headers)
      self
    end

    def send_request(method = "GET", path = "", body: nil, content_type: nil)
      case method.upcase
      when "GET"    then get(path)
      when "POST"   then post(path, body: body, content_type: content_type)
      when "PUT"    then put(path, body: body, content_type: content_type)
      when "PATCH"  then patch(path, body: body, content_type: content_type)
      when "DELETE" then delete(path, body: body)
      else get(path)
      end
    end

    # ── Streaming primitives (ADR-0060 / 3.13.113) ─────────────────────────────
    #
    # Three cooperating primitives, each layered on the one below:
    #   * stream_bytes  — raw response body chunks in the order the transport
    #                     delivers them (no buffering, no framing).
    #   * stream_lines  — one String per LF- or CRLF-terminated line, decoded as
    #                     UTF-8. A trailing line without a newline is yielded on
    #                     EOF. An incomplete UTF-8 sequence at a chunk boundary
    #                     is buffered across chunks.
    #   * stream_sse    — SSE-framed events {data:, event:, id:, retry:}. Blank
    #                     line separates events; ":" comment lines are dropped;
    #                     multi-line data: fields are joined with "\n"; the
    #                     OpenAI [DONE] sentinel arrives as the last event
    #                     (data == "[DONE]") and the iterator ends on the next
    #                     EOF (the caller decides how to treat it).
    #
    # Ruby idiom: pass a block, OR call without a block to get an Enumerator.
    # Every keyword arg (method:, body:, headers:, content_type:, timeout:,
    # connect_timeout:) is optional and matches the send_request defaults.
    # Aborting the iterator (break, StopIteration on Enumerator#next, GC) closes
    # the underlying socket cleanly — Net::HTTP's block form releases it on any
    # exit from the block.
    #
    # These are the SAME primitives Tina4::Ai.chat(stream: true) uses under the
    # hood (ADR-0060 rule 5). Application code that streams HTTP anywhere (LLMs,
    # log tails, event feeds, chunked downloads) reaches for these instead of
    # hand-rolling a Net::HTTP + line-buffer + SSE-frame reader per app.

    def stream_bytes(path, method: "GET", body: nil, headers: {},
                     content_type: nil, timeout: nil, connect_timeout: nil, &block)
      unless block_given?
        return Enumerator.new do |y|
          stream_bytes(path, method: method, body: body, headers: headers,
                       content_type: content_type, timeout: timeout,
                       connect_timeout: connect_timeout) { |chunk| y << chunk }
        end
      end
      open_stream(path, method, body, headers, content_type, timeout, connect_timeout, &block)
    end

    def stream_lines(path, method: "GET", body: nil, headers: {},
                     content_type: nil, timeout: nil, connect_timeout: nil, &block)
      unless block_given?
        return Enumerator.new do |y|
          stream_lines(path, method: method, body: body, headers: headers,
                       content_type: content_type, timeout: timeout,
                       connect_timeout: connect_timeout) { |line| y << line }
        end
      end
      buffer = String.new(encoding: Encoding::BINARY)
      stream_bytes(path, method: method, body: body, headers: headers,
                   content_type: content_type, timeout: timeout,
                   connect_timeout: connect_timeout) do |chunk|
        buffer << chunk.b
        while (index = buffer.index("\n".b))
          raw = buffer.byteslice(0, index)
          raw = raw.byteslice(0, raw.bytesize - 1) if raw.bytesize.positive? && raw.getbyte(raw.bytesize - 1) == 13
          buffer = buffer.byteslice(index + 1, buffer.bytesize - index - 1) || String.new(encoding: Encoding::BINARY)
          block.call(decode_utf8(raw))
        end
      end
      block.call(decode_utf8(buffer)) unless buffer.empty?
    end

    def stream_sse(path, method: "GET", body: nil, headers: {},
                   content_type: nil, timeout: nil, connect_timeout: nil, &block)
      unless block_given?
        return Enumerator.new do |y|
          stream_sse(path, method: method, body: body, headers: headers,
                     content_type: content_type, timeout: timeout,
                     connect_timeout: connect_timeout) { |event| y << event }
        end
      end
      data_parts = []
      event_name = nil
      event_id = nil
      retry_ms = nil
      dispatch = lambda do
        return if data_parts.empty? && event_name.nil? && event_id.nil? && retry_ms.nil?

        payload = { data: data_parts.join("\n") }
        payload[:event] = event_name if event_name
        payload[:id] = event_id if event_id
        payload[:retry] = retry_ms if retry_ms
        block.call(payload)
        data_parts = []
        event_name = nil
        event_id = nil
        retry_ms = nil
      end
      stream_lines(path, method: method, body: body, headers: headers,
                   content_type: content_type, timeout: timeout,
                   connect_timeout: connect_timeout) do |line|
        if line.empty?
          dispatch.call
        elsif line.start_with?(":")
          # comment — ignored per the SSE spec
        else
          field, sep, value = line.partition(":")
          field = line if sep.empty?
          value = "" if sep.empty?
          value = value[1..] if value.start_with?(" ")
          case field
          when "data"  then data_parts << value
          when "event" then event_name = value
          when "id"    then event_id = value
          when "retry"
            begin
              retry_ms = Integer(value)
            rescue ArgumentError, TypeError
              retry_ms = nil
            end
          end
        end
      end
      dispatch.call
    end

    private

    # Force UTF-8 on a raw line, tolerating a mid-multibyte tail (which
    # stream_lines already buffered across chunks — the trailing-EOF flush is
    # the only place an incomplete sequence can slip through, and we mark it
    # replaceable rather than crash the whole stream).
    def decode_utf8(bytes)
      string = bytes.dup.force_encoding(Encoding::UTF_8)
      string.valid_encoding? ? string : string.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
    end

    # Open a single streaming HTTP request and yield body chunks to the block.
    # Non-2xx responses raise APIStreamError (with the status code); a transport
    # failure (DNS, connection refused, mid-stream drop) also raises. Net::HTTP's
    # block form releases the socket when this method returns for any reason —
    # including a break/StopIteration propagated up from the caller.
    def open_stream(path, method, body, headers, content_type, timeout, connect_timeout)
      uri = build_uri(path)
      request_class = case method.to_s.upcase
                      when "GET"    then Net::HTTP::Get
                      when "POST"   then Net::HTTP::Post
                      when "PUT"    then Net::HTTP::Put
                      when "PATCH"  then Net::HTTP::Patch
                      when "DELETE" then Net::HTTP::Delete
                      when "HEAD"   then Net::HTTP::Head
                      else raise ArgumentError, "unsupported stream method: #{method}"
                      end
      # SSRF guard (ADR-0084): refuse a private/internal target before connect.
      begin
        Tina4::Ssrf.guard_url!(uri, @allow_hosts)
      rescue Tina4::SsrfError => e
        raise APIStreamError.new(e.message)
      end

      request = build_stream_request(request_class, uri, headers, body, content_type)

      # ADR-0060: connect_timeout (else TINA4_API_CONNECT_TIMEOUT, else 10s)
      # bounds establishment and raises Net::OpenTimeout; timeout (else
      # TINA4_API_TIMEOUT, else the client timeout) bounds the WHOLE stream and
      # raises APIStreamTimeoutError. Both are Timeout::Error. `timeout` used to
      # be only Net::HTTP's per-read idle timeout, so a server that kept
      # dripping data streamed forever.
      connect_bound = connect_timeout || stream_env_seconds("TINA4_API_CONNECT_TIMEOUT", 10.0)
      total_bound = timeout || stream_env_seconds("TINA4_API_TIMEOUT", @timeout)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + total_bound

      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.verify_mode = OpenSSL::SSL::VERIFY_NONE if @verify_ssl == false
      http.open_timeout = [connect_bound, total_bound].min
      http.read_timeout = total_bound
      http.write_timeout = total_bound if http.respond_to?(:write_timeout=)

      http.start do |conn|
        conn.request(request) do |response|
          status = response.code.to_i
          unless (200..299).cover?(status)
            response.read_body { |_chunk| } # drain the error body
            raise APIStreamError.new("stream returned HTTP #{status}", status)
          end
          store_cookies(response.get_fields("Set-Cookie"))
          response.read_body do |chunk|
            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            raise APIStreamTimeoutError, "stream exceeded its total timeout of #{total_bound}s" unless remaining.positive?

            # The next read may wait only for what is left of the deadline.
            # tina4: bounded per read, so a server dripping single bytes inside
            # one chunk header can overrun by one read at most.
            conn.read_timeout = remaining
            yield chunk
          end
        end
      end
    rescue Net::ReadTimeout, Net::WriteTimeout
      raise APIStreamTimeoutError, "stream exceeded its total timeout of #{total_bound}s"
    end

    # The Net::HTTP request for one stream: client headers, per-call headers,
    # the cookie jar and the body. A header that could split the header block
    # raises APIStreamError, the stream's error contract, before any connect.
    def build_stream_request(request_class, uri, headers, body, content_type)
      request = request_class.new(uri)
      apply_headers(request, headers || {})
      cookie = cookie_header
      request["Cookie"] = cookie if jar_cookie_allowed? && cookie
      if off_base_origin?(uri)
        request.delete("Authorization")
        request.delete("Cookie")
      end
      request.body = body.is_a?(String) ? body : JSON.generate(body) if body
      set_header(request, "Content-Type", content_type) if content_type
      request
    rescue APIHeaderError => e
      raise APIStreamError.new(e.message)
    end

    # A positive number of seconds from an env var; anything else falls back.
    def stream_env_seconds(name, fallback)
      seconds = Float(ENV[name].to_s.strip, exception: false)
      seconds&.positive? ? seconds : fallback
    end

    # An absolute http(s) URL is used as it is; anything else is a path joined
    # to the base URL with one "/" (the same join as the other three frameworks).
    def build_uri(path, params = {})
      path = path.to_s
      url = if path.start_with?("http://", "https://")
              path
            elsif path.empty?
              @base_url
            else
              "#{@base_url}/#{path.sub(%r{\A/+}, '')}"
            end
      uri = URI.parse(url)
      unless params.empty?
        query = URI.encode_www_form(params)
        uri.query = uri.query ? "#{uri.query}&#{query}" : query
      end
      uri
    end

    def origin_headers(uri, headers)
      off_base_origin?(uri) ? strip_cross_origin(headers) : headers
    end

    # Only a client WITH a base URL has an origin to hold its credentials to.
    # Without one, the URL each call names is the origin: the Authorization
    # header goes to it, like every other configured header. A redirect to
    # another origin still drops it.
    def off_base_origin?(uri)
      !@base_url.empty? && !same_origin?(uri, URI.parse(@base_url))
    end

    # The cookie jar belongs to the base origin, so a client without one never
    # sends jar cookies.
    def jar_cookie_allowed?
      @cookies_enabled && !@base_url.empty?
    end

    def apply_headers(request, extra_headers)
      configured_headers(request.uri).merge(extra_headers).each do |key, value|
        set_header(request, key, value)
      end
    end

    # POST/PUT/PATCH: JSON-encode a non-String body, apply the client headers, then
    # label it with an explicit content_type (which beats the configured one).
    def send_with_body(request_class, path, body, content_type)
      uri = build_uri(path)
      request = request_class.new(uri)
      request.body = body.is_a?(String) ? body : JSON.generate(body) if body
      apply_headers(request, {})
      set_header(request, "Content-Type", content_type) if body && content_type
      execute(uri, request)
    rescue APIHeaderError => e
      error_response(e.message)
    end

    # Send an assembled multipart body. The client default headers (auth, etc.)
    # go FIRST, then the multipart Content-Type so it wins over the default
    # application/json, then any per-call headers last (parity with the Python
    # master's order).
    def send_multipart(path, boundary, body, headers)
      uri = build_uri(path)
      request = Net::HTTP::Post.new(uri)
      request.body = body
      apply_headers(request, {})
      request["Content-Type"] = "multipart/form-data; boundary=#{boundary}"
      headers.each { |key, value| set_header(request, key, value) }
      execute(uri, request)
    rescue APIHeaderError => e
      error_response(e.message)
    end

    # Set one header on a Net::HTTP request once check_header! accepts it.
    def set_header(request, key, value)
      check_header!(key, value)
      request[key] = value
    end

    # Raise APIHeaderError unless the name is an RFC 9110 token and the value
    # (each element, for an Array) holds no CR, LF or NUL. The value is never
    # echoed: it may be a credential.
    def check_header!(key, value)
      name = key.to_s.b
      raise APIHeaderError, "refused header: invalid name #{name.inspect}" unless name.match?(API_HEADER_NAME)
      return unless Array(value).any? { |item| item.to_s.b.match?(API_HEADER_VALUE_FORBIDDEN) }

      raise APIHeaderError, "refused header #{name}: CR, LF and NUL are not allowed in a value"
    end

    # Headers configured on the client belong to its base origin, like the
    # token: a target on another origin gets only the cross-origin-safe ones. A
    # client with no base has no origin to bind them to, and sends them to the
    # URL each call names.
    def configured_headers(uri)
      return @headers if @base_url.empty? || uri.nil? || same_origin?(uri, URI.parse(@base_url))

      keep_cross_origin(@headers)
    end

    # Execute the request with opt-in retry/backoff. Returns an APIResponse.
    #
    # With @max_retries > 0, a transport error (APIResponse#status == 0, the
    # existing error sentinel) or a retryable status (429/5xx) is retried up to
    # @max_retries times with exponential backoff (@retry_backoff seconds base,
    # doubling each attempt); any other outcome (2xx, 3xx, other 4xx) returns at
    # once. Parity with the Python master's _request.
    def execute(uri, request)
      attempts = @max_retries + 1
      response = nil
      (0...attempts).each do |attempt|
        response = attempt_request(uri, request)
        code = response.status
        retryable = code.zero? || API_RETRY_STATUSES.include?(code)
        return response if !retryable || attempt == attempts - 1

        sleep(@retry_backoff * (2**attempt))
      end
      response
    end

    # A single HTTP attempt. Returns the standardized APIResponse. Dispatches to
    # the injected transport seam when one is set, else the real network path.
    def attempt_request(uri, request)
      method = request.method
      headers = {}
      request.each_header { |key, value| headers[key] = value }
      cookie = cookie_header
      headers["cookie"] = cookie if jar_cookie_allowed? && cookie
      headers = origin_headers(uri, headers)
      body = request.body

      if @transport
        transport_response(method, uri.to_s, headers, body)
      else
        result = network_call(method, uri, headers, body)
        APIResponse.new(status: result[:status], body: result[:body] || "",
                        headers: result[:headers], error: nil)
      end
    rescue StandardError => e
      APIResponse.new(status: 0, body: "", headers: {}, error: e.message)
    end

    # Perform a real HTTP round-trip via Net::HTTP, following redirects in a
    # bounded loop and carrying only API_KEEP_ON_CROSS_ORIGIN headers onto a cross-origin hop.
    # When stream_to is given, a 2xx body is streamed to that path in chunks
    # (never buffered whole) and no file is written on a non-2xx status.
    #
    # Returns { status:, headers:, body:, path: } (body nil when streamed; path
    # set only when a file was actually written). Raises on a transport failure
    # (caller turns that into a status-0 error response).
    def network_call(method, uri, headers, body, stream_to: nil)
      remaining = API_MAX_REDIRECTS
      current_method = method.to_s.upcase
      current_uri = uri.is_a?(URI) ? uri : URI.parse(uri.to_s)
      current_headers = headers.dup
      current_body = body

      loop do
        # SSRF guard (ADR-0084): re-validated per hop, so a redirect to a
        # private/internal address is refused even when the initial URL was
        # public. Raises SsrfError; attempt_request/download turn it into a
        # status-0 error response.
        Tina4::Ssrf.guard_url!(current_uri, @allow_hosts)

        http = Net::HTTP.new(current_uri.host, current_uri.port)
        http.use_ssl = current_uri.scheme == "https"
        # Only disable verification when EXPLICITLY false — nil/true keep the
        # secure default (OpenSSL::SSL::VERIFY_PEER).
        http.verify_mode = OpenSSL::SSL::VERIFY_NONE if @verify_ssl == false
        http.open_timeout = @timeout
        http.read_timeout = @timeout

        request = build_net_request(current_method, current_uri, current_headers, current_body)

        status = nil
        resp_headers = {}
        body_string = nil
        wrote_file = false
        next_uri = nil

        http.start do |conn|
          conn.request(request) do |response|
            status = response.code.to_i
            resp_headers = response.to_hash
            if remaining.positive? &&
               (next_uri = redirect_target(status, current_uri, response["location"], current_method, current_body))
              response.read_body { |_chunk| } # drain (and discard) the redirect body
            else
              store_cookies(response.get_fields("Set-Cookie"))
              if stream_to && (200..299).cover?(status)
                # Stream to disk in API_DOWNLOAD_CHUNK_SIZE blocks. Net::HTTP's
                # read_body block yields socket-buffer-sized chunks; we coalesce
                # them and flush at the 64 KB threshold so the whole body never
                # lands in memory at once (bounded to ~one chunk + 64 KB).
                File.open(stream_to, "wb") do |file|
                  buffer = String.new(encoding: Encoding::BINARY)
                  response.read_body do |chunk|
                    buffer << chunk
                    if buffer.bytesize >= API_DOWNLOAD_CHUNK_SIZE
                      file.write(buffer)
                      buffer.clear
                    end
                  end
                  file.write(buffer) unless buffer.empty?
                end
                wrote_file = true
              elsif stream_to
                response.read_body { |_chunk| } # error status on a download: drain, write nothing
              else
                body_string = String.new(encoding: Encoding::BINARY)
                response.read_body { |chunk| body_string << chunk }
              end
            end
          end
        end

        if next_uri
          current_headers = keep_cross_origin(current_headers) unless same_origin?(current_uri, next_uri)
          # 301/302/303 downgrade a non-GET/HEAD to GET and drop the body
          # (matches urllib); 307/308 preserve method + body.
          if [301, 302, 303].include?(status) && !%w[GET HEAD].include?(current_method)
            current_method = "GET"
            current_body = nil
          end
          current_uri = next_uri
          remaining -= 1
          next
        end

        return { status: status, headers: resp_headers, body: body_string,
                 path: (wrote_file ? stream_to : nil) }
      end
    end

    # Build a Net::HTTP request object for one hop from a method/uri/headers/body.
    def build_net_request(method, uri, headers, body)
      klass = case method
              when "GET"    then Net::HTTP::Get
              when "POST"   then Net::HTTP::Post
              when "PUT"    then Net::HTTP::Put
              when "PATCH"  then Net::HTTP::Patch
              when "DELETE" then Net::HTTP::Delete
              when "HEAD"   then Net::HTTP::Head
              else Net::HTTP::Get
              end
      request = klass.new(uri)
      headers.each do |key, value|
        set_header(request, key, value.is_a?(Array) ? value.first : value)
      end
      request.body = body if body && !%w[GET HEAD].include?(method)
      request
    end

    # The URI of the next hop, or nil when the response is not a redirect to
    # follow and goes back to the caller as it is. Two hops are never followed:
    # https -> http, which would send the request (and any credential the
    # caller set for the target) in cleartext, and a 307/308 that would resend
    # a request body to a different origin than the caller addressed.
    def redirect_target(status, current_uri, location, method, body)
      return nil unless API_REDIRECT_STATUSES.include?(status) && location

      target = URI.join(current_uri.to_s, location)
      return nil if current_uri.scheme.to_s.casecmp?("https") && target.scheme.to_s.casecmp?("http")
      return target unless API_BODY_PRESERVING_REDIRECTS.include?(status) && sends_body?(method, body)

      same_origin?(current_uri, target) ? target : nil
    end

    # True when a request with this method and body puts a body on the wire.
    def sends_body?(method, body)
      !body.nil? && !body.to_s.empty? && !%w[GET HEAD].include?(method)
    end

    # Invoke a user-injected transport and normalize its result into an
    # APIResponse. The transport fully replaces the network call.
    def transport_response(method, url, headers, body)
      result = @transport.call(method, url, headers, body, @timeout)
      result = {} unless result.is_a?(Hash)
      store_cookies(set_cookie_values(result_value(result, :headers)))
      APIResponse.new(
        status: (result_value(result, :http_code, :status) || 0).to_i,
        body: result_value(result, :body) || "",
        headers: result_value(result, :headers) || {},
        error: result_value(result, :error)
      )
    end

    # download() over the transport seam: the transport returns a buffered body,
    # so write it out (only on a 2xx) instead of streaming. Mirrors the Python
    # master's transport branch of download().
    def download_via_transport(uri, headers, dest_path)
      result = @transport.call("GET", uri.to_s, headers, nil, @timeout)
      result = {} unless result.is_a?(Hash)
      store_cookies(set_cookie_values(result_value(result, :headers)))
      code = (result_value(result, :http_code, :status) || 0).to_i
      error = result_value(result, :error)
      resp_headers = result_value(result, :headers) || {}

      if error.nil? && (200..299).cover?(code)
        data = result_value(result, :body).to_s
        begin
          File.binwrite(dest_path, data)
        rescue SystemCallError => e
          return APIResponse.new(status: code, body: nil, headers: resp_headers, error: e.message, path: nil)
        end
        APIResponse.new(status: code, body: nil, headers: resp_headers, error: nil, path: dest_path)
      else
        APIResponse.new(status: code, body: nil, headers: resp_headers,
                        error: error || "download failed (HTTP #{code})", path: nil)
      end
    rescue StandardError => e
      APIResponse.new(status: 0, body: nil, headers: {}, error: e.message, path: nil)
    end

    # Assemble a multipart/form-data body as raw bytes. Text fields come first,
    # then the file part, then the closing delimiter — byte-identical to the
    # Python master's _build_multipart_body so every framework produces the same
    # layout. Built as a BINARY string so raw file bytes concatenate cleanly.
    def build_multipart_body(boundary, field_name, filename, content, content_type, extra_fields)
      crlf = "\r\n"
      body = String.new(encoding: Encoding::BINARY)
      (extra_fields || {}).each do |key, value|
        body << "--#{boundary}#{crlf}".b
        body << %(Content-Disposition: form-data; name="#{key}"#{crlf}#{crlf}).b
        body << "#{value}#{crlf}".b
      end
      body << "--#{boundary}#{crlf}".b
      body << %(Content-Disposition: form-data; name="#{field_name}"; filename="#{filename}"#{crlf}).b
      body << "Content-Type: #{content_type}#{crlf}#{crlf}".b
      body << content.b
      body << crlf.b
      body << "--#{boundary}--#{crlf}".b
      body
    end

    # Guess a multipart part's Content-Type from a filename extension, falling
    # back to application/octet-stream (parity with the Python master).
    def guess_content_type(filename)
      ext = File.extname(filename.to_s).delete_prefix(".").downcase
      API_MIME_BY_EXTENSION[ext] || "application/octet-stream"
    end

    # True when two URLs share scheme + host + (effective) port.
    def same_origin?(uri_a, uri_b)
      a = uri_a.is_a?(URI) ? uri_a : URI.parse(uri_a.to_s)
      b = uri_b.is_a?(URI) ? uri_b : URI.parse(uri_b.to_s)
      defaults = { "http" => 80, "https" => 443 }
      port_a = a.port || defaults[a.scheme]
      port_b = b.port || defaults[b.scheme]
      a.scheme == b.scheme && a.host == b.host && port_a == port_b
    end

    def strip_cross_origin(headers)
      headers.reject { |key, _| API_STRIP_ON_CROSS_ORIGIN.include?(key.to_s.downcase) }
    end

    def keep_cross_origin(headers)
      headers.select { |key, _| API_KEEP_ON_CROSS_ORIGIN.include?(key.to_s.downcase) }
    end

    # Fetch a value from a Hash trying each key as both a symbol and a string.
    def result_value(result, *keys)
      keys.each do |key|
        return result[key] if result.key?(key)

        string_key = key.to_s
        return result[string_key] if result.key?(string_key)
      end
      nil
    end

    # ── cookie jar (opt-in, in-memory, per-client) ─────────────────────────
    # The accumulated Cookie request header, or nil when the jar is empty.
    def cookie_header
      return nil if @cookies.empty?

      @cookies.map { |name, value| "#{name}=#{value}" }.join("; ")
    end

    # Parse Set-Cookie response header values into the jar (when enabled). Only
    # the leading name=value pair of each Set-Cookie is kept (attributes like
    # Path/HttpOnly/Expires are ignored); a later value for the same name
    # overwrites an earlier one. Parity with the Python master's _store_cookies.
    def store_cookies(values)
      return unless @cookies_enabled

      Array(values).each do |raw|
        next if raw.nil? || raw.empty?

        first_pair = raw.split(";", 2).first.to_s.strip
        name, separator, value = first_pair.partition("=")
        next if separator.empty?

        name = name.strip
        @cookies[name] = value.strip unless name.empty?
      end
    end

    # Extract Set-Cookie values from a plain headers Hash (the transport seam
    # returns a Hash, not a Net::HTTPResponse). Values may be a String or Array.
    def set_cookie_values(headers)
      return [] unless headers.is_a?(Hash)

      values = []
      headers.each do |key, value|
        next unless key.to_s.downcase == "set-cookie"

        Array(value).each { |item| values << item }
      end
      values
    end

    def error_response(message, path: :__none__)
      if path == :__none__
        APIResponse.new(status: 0, body: "", headers: {}, error: message)
      else
        APIResponse.new(status: 0, body: nil, headers: {}, error: message, path: path)
      end
    end
  end

  # Raised when a streaming request (stream_bytes / stream_lines / stream_sse)
  # opens successfully but the HTTP status is not 2xx. The buffered `execute`
  # path folds an error status into an APIResponse; a streaming caller has no
  # response object to inspect, so the error is raised at the moment the status
  # is known -- before any bytes are yielded (the pre-stream error contract of
  # ADR-0060). Carries the status code for the caller to switch on.
  class APIStreamError < StandardError
    attr_reader :status

    def initialize(message, status = nil)
      super(message)
      @status = status
    end
  end

  # A stream_* call ran past its total timeout (timeout:, else
  # TINA4_API_TIMEOUT). A Timeout::Error, as Python's ApiTimeoutError is a
  # TimeoutError, and deliberately NOT an APIStreamError: callers such as
  # AiClient treat APIStreamError as an HTTP status failure.
  class APIStreamTimeoutError < Timeout::Error; end

  # A header name or value that could split the request's header block. The
  # verbs turn it into their normal error result (status 0, nothing sent) and
  # the stream_* calls into an APIStreamError; it never reaches a caller.
  class APIHeaderError < ArgumentError; end

  class APIResponse
    attr_reader :status, :body, :headers, :error, :path

    # `path` (default nil) is populated by API#download — the on-disk path the
    # streamed body was written to (nil on error). It is nil for every other verb.
    def initialize(status:, body:, headers:, error: nil, path: nil)
      @status = status
      @body = body
      @headers = headers
      @error = error
      @path = path
    end

    def success?
      @status >= 200 && @status < 300
    end

    def json
      @json ||= Tina4.parse_json(@body)
    rescue JSON::ParserError, TypeError
      {}
    end

    def to_s
      "APIResponse(status=#{@status})"
    end
  end
end
