# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "json"
require "uri"
require_relative "response_json"
require_relative "response_file"
require_relative "frond_registry"

module Tina4
  # One request-local, buffered response builder (ADR-0050).
  #
  # Every helper validates first and then mutates this object and returns it;
  # none writes to the socket. The dispatcher commits it once, after the
  # middleware after-hooks, through #to_rack. Explicit helpers always win over
  # automatic selection, and set exactly their media type:
  #
  #   json      application/json (strict, see Tina4::ResponseJson)
  #   html      text/html; charset=utf-8          (a String only)
  #   text      text/plain; charset=utf-8         (a String only)
  #   xml       application/xml; charset=utf-8    (a String only)
  #   binary    the validated content_type, else application/octet-stream
  #   error     {"error":true,"code":...,"message":...,"status":...}
  #   redirect  301/302/303/307/308, one validated Location, no body
  #   file      a streamed regular file (Tina4::ResponseFile)
  #
  # An omitted status keeps the current one; a status is an Integer 200-599.
  class Response
    # Static-file types (Feature 41, served by RackApp), unchanged. Response#file
    # uses the ADR-0050 table, Tina4::ResponseFile::MIME_TYPES.
    MIME_TYPES = Tina4::ResponseFile::STATIC_MIME_TYPES

    JSON_CONTENT_TYPE = "application/json"
    HTML_CONTENT_TYPE = "text/html; charset=utf-8"
    TEXT_CONTENT_TYPE = "text/plain; charset=utf-8"
    XML_CONTENT_TYPE  = "application/xml; charset=utf-8"
    OCTET_STREAM = Tina4::ResponseFile::OCTET_STREAM

    REDIRECT_STATUSES = [301, 302, 303, 307, 308].freeze
    CONTROL = /[\x00-\x1f\x7f]/
    NON_ASCII = /[^\x00-\x7F]+/

    attr_accessor :status_code, :headers, :body, :cookies, :csp_nonce

    # ADR-0068: a header name must be an RFC 9110 token, and a header value,
    # redirect location or cookie attribute may never carry CR, LF or NUL (a
    # cookie attribute not ';' either). They are REFUSED where the developer
    # sets them - never stripped - so the stack trace points at the line that
    # built the value. The messages are identical in all four frameworks.
    HEADER_TOKEN = /\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/
    UNSAFE_HEADER_VALUE = /[\r\n\0]/
    UNSAFE_COOKIE_CONTENT = /[\r\n\0;]/

    def self.check_header!(name, value)
      unless name.to_s.match?(HEADER_TOKEN)
        raise ArgumentError, "Header name must be a valid HTTP token [#{JSON.generate(name.to_s)}]"
      end
      return value unless value.to_s.match?(UNSAFE_HEADER_VALUE)

      raise ArgumentError, "Invalid character in header content [#{JSON.generate(name.to_s)}]"
    end

    # A final status is an Integer from 200 to 599 (informational responses
    # are the transport's).
    def self.check_status!(code)
      return code if code.is_a?(Integer) && code.between?(200, 599)

      raise ArgumentError, "Response status must be an Integer from 200 to 599, got #{code.inspect[0, 40]}"
    end

    # One non-empty URI reference with no control character or surrounding
    # whitespace; non-ASCII is percent-encoded to one ASCII Location.
    def self.redirect_location!(url)
      raise ArgumentError, "Redirect location must be a String" unless url.is_a?(String)

      check_header!("Location", url)
      raise ArgumentError, "Redirect location must not be empty" if url.empty?
      raise ArgumentError, "Redirect location must not have surrounding whitespace" if url != url.strip
      raise ArgumentError, "Invalid character in redirect location" if url.match?(CONTROL)

      encoded = url.gsub(NON_ASCII) { |run| run.bytes.map { |byte| format("%%%02X", byte) }.join }
      URI::RFC3986_PARSER.parse(encoded)
      encoded
    rescue URI::InvalidURIError
      raise ArgumentError, "Invalid redirect location"
    end

    def initialize
      @status_code = 200
      @headers = { "content-type" => HTML_CONTENT_TYPE }
      @body = ""
      @cookies = nil  # Lazy -- most responses have no cookies
      @content_type_from_header = false
      @file = nil
      # Per-response CSP nonce (ADR-0088). RackApp#call mints one per request on
      # the thread-local, so every Response built during that request reads the
      # SAME value the security middleware names in the Content-Security-Policy
      # header and the framework's inline <style>/<script> stamp on themselves.
      @csp_nonce = Tina4::Csp.current_nonce
      @baseline = signature
    end

    # Chainable status setter; with no argument, the status reader.
    def status(code = nil)
      return @status_code if code.nil?

      @status_code = Response.check_status!(code)
      self
    end

    # Automatic selection (the callable form, and a handler's return value):
    #
    #   a Response          used unchanged
    #   nil                 the response as the handler left it
    #   a binary String     application/octet-stream
    #   any other String    text/plain (never sniffed as HTML)
    #   anything else       strict JSON: a map, list, model, result, boolean,
    #                       number, or a ResponseSerializationError
    #
    # With content_type the data is that representation: a String as given,
    # or JSON for a JSON media type. Structured data under any other media
    # type is a TypeError - the type must not lie about the body.
    def call(data = nil, status_code = nil, content_type = nil)
      return explicit(data, status_code, content_type) if content_type
      return data if data.is_a?(Tina4::Response)

      code = chosen_status(nil, status_code)
      if data.nil?
        @status_code = code if code
        return self
      end
      # A Content-Type set with header() is THE Content-Type (ADR-0072).
      declared = @content_type_from_header ? @headers["content-type"] : nil
      return binary(data, code, content_type: declared) if data.is_a?(String) && data.encoding == Encoding::BINARY

      body = data.is_a?(String) ? data : Tina4::ResponseJson.generate(data)
      represent(body, declared || default_type(data))
      @status_code = code if code
      self
    end

    # Automatic send: an alias for automatic selection, never a transport write.
    def send(data = nil, status_code: nil, content_type: nil)
      return self if data.nil? && status_code.nil? && content_type.nil?

      call(data, status_code, content_type)
    end

    def json(data, status_or_opts = nil, status: nil)
      code = chosen_status(status, status_or_opts)
      body = Tina4::ResponseJson.generate(data)
      finish(body, JSON_CONTENT_TYPE, code)
    end

    def html(content, status_or_opts = nil, status: nil)
      markup(:html, content, HTML_CONTENT_TYPE, chosen_status(status, status_or_opts))
    end

    def text(content, status_or_opts = nil, status: nil)
      markup(:text, content, TEXT_CONTENT_TYPE, chosen_status(status, status_or_opts))
    end

    def xml(content, status_or_opts = nil, status: nil)
      markup(:xml, content, XML_CONTENT_TYPE, chosen_status(status, status_or_opts))
    end

    # Bytes unchanged, under the validated type or application/octet-stream.
    def binary(bytes, status_or_opts = nil, status: nil, content_type: nil)
      raise TypeError, "binary() takes a String of bytes, not #{bytes.class}" unless bytes.is_a?(String)

      code = chosen_status(status, status_or_opts)
      type = content_type ? Tina4::ResponseFile.check_media_type!(content_type) : OCTET_STREAM
      finish(bytes, type, code)
    end

    # Standard error response envelope.
    #
    #   response.error("VALIDATION_FAILED", "Email is required", 400)
    def error(code, message, status_code = 400)
      status = Response.check_status!(status_code)
      body = Tina4::ResponseJson.generate({ error: true, code: code, message: message, status: status })
      finish(body, JSON_CONTENT_TYPE, status)
    end

    # Build a standard error envelope hash (class method).
    #
    #   response.json(Tina4::Response.error_response("NOT_FOUND", "Resource not found", 404), status: 404)
    def self.error_response(code, message, status = 400)
      { error: true, code: code, message: message, status: status }
    end

    # redirect(location, status = 302): no body, no Content-Type; unrelated
    # fields and cookies stay.
    def redirect(url, status_or_opts = nil, status: nil)
      code = status || (status_or_opts.is_a?(Hash) ? status_or_opts[:status] : status_or_opts) || 302
      raise ArgumentError, "Redirect status must be one of 301, 302, 303, 307, 308" unless REDIRECT_STATUSES.include?(code)

      location = Response.redirect_location!(url)
      release_representation
      remove_header("content-type")
      store_header("location", location)
      @body = ""
      @status_code = code
      self
    end

    # file(path, status: 200, content_type: nil, download: false, filename: nil, root: nil)
    #
    # A '..' segment is 403 before anything opens. With root the resolved file,
    # symlinks followed, must stay inside it or it is 403; without root a path
    # the application chose is served as given (ADR-0012). The opened target
    # must be a readable regular file, otherwise 404 "File not found". The file
    # streams in bounded chunks; Content-Length comes from the opened file.
    def file(path, status: 200, content_type: nil, download: false, filename: nil, root: nil)
      code = Response.check_status!(status)
      type = content_type && Tina4::ResponseFile.check_media_type!(content_type)
      name = Tina4::ResponseFile.check_filename!(filename) if filename
      outcome, io, size = Tina4::ResponseFile.open_regular(path, root)
      return finish(outcome == :forbidden ? "Forbidden" : "File not found", TEXT_CONTENT_TYPE,
                    outcome == :forbidden ? 403 : 404) unless outcome == :ok

      begin
        disposition = download && Tina4::ResponseFile.disposition(name || Tina4::ResponseFile.check_filename!(::File.basename(path.to_s)))
      rescue ArgumentError
        io.close
        raise
      end
      finish("", type || Tina4::ResponseFile.mime_type(path), code)
      store_header("content-disposition", disposition) if disposition
      @file = Tina4::ResponseFile::FileBody.new(io, size)
      self
    end

    # Render a Frond/Twig template file with data and return self. Tries
    # the user template directory first, falling back to the framework's
    # built-in templates. Sets the response body to the rendered HTML.
    def render(template_path, data = {}, status: nil, template_dir: nil)
      code = chosen_status(status, nil)
      engine = template_dir ? Tina4::Frond.new(template_dir: template_dir) : Tina4.get_frond
      finish(render_with(engine, Tina4.get_framework_frond, template_path, data), HTML_CONTENT_TYPE, code)
      @status_code = @render_status if @render_status
      self
    end

    # Chainable header setter. A header name is case-insensitive: setting one
    # under another casing replaces it, it never adds a second field.
    # Content-Type set here is kept by automatic selection (ADR-0072).
    def header(name, value = nil)
      return header_value(name) if value.nil?

      set_header(name, Response.check_header!(name, value))
      self
    end

    # Append a value: Set-Cookie gets another field, a singleton is replaced,
    # any other field is joined with ", " (RFC 9110 list syntax).
    def add_header(key, value)
      Response.check_header!(key, value)
      existing = header_value(key)
      if existing.nil? || key.to_s.casecmp?("set-cookie") || SINGLETONS.include?(key.to_s.downcase)
        set_header(key, value)
      else
        set_header(key, "#{existing}, #{value}")
      end
      self
    end

    SINGLETONS = %w[content-type content-length content-disposition location etag last-modified].freeze

    # Chainable cookie setter
    def cookie(name, value, opts = {})
      set_cookie(name, value, opts)
    end

    # The value is percent-encoded on the way out, so it can never carry CR,
    # LF, NUL or ';' to the wire and is not refused (ADR-0068 keeps encoding
    # where a framework already did). The name and every attribute are refused.
    def set_cookie(name, value, opts = {})
      label = JSON.generate(name.to_s)
      raise ArgumentError, "Cookie name must be a valid HTTP token [#{label}]" unless name.to_s.match?(HEADER_TOKEN)
      if [opts[:path], opts[:same_site], opts[:max_age]].any? { |attribute| attribute.to_s.match?(UNSAFE_COOKIE_CONTENT) }
        raise ArgumentError, "Invalid character in cookie content [#{label}]"
      end

      cookie_str = "#{name}=#{URI.encode_www_form_component(value)}"
      cookie_str += "; Path=#{opts[:path] || '/'}"
      cookie_str += "; HttpOnly" if opts.fetch(:http_only, true)
      cookie_str += "; Secure" if opts[:secure]
      cookie_str += "; SameSite=#{opts[:same_site] || 'Lax'}"
      cookie_str += "; Max-Age=#{opts[:max_age]}" if opts[:max_age]
      cookie_str += "; Expires=#{opts[:expires].httpdate}" if opts[:expires]
      (@cookies ||= []) << cookie_str
      self
    end

    def delete_cookie(name, path: "/")
      set_cookie(name, "", max_age: 0, path: path)
    end

    # Stream a response for Server-Sent Events (SSE) / chunked transfer.
    #
    # Two equivalent call styles (cross-framework parity — Python/PHP/Node
    # pass a generator positionally; Ruby additionally supports a block):
    #
    #   response.stream(Enumerator.new { |y| 10.times { |i| y << "data: #{i}\n\n" } })
    #   response.stream { |out| out << "data: hello\n\n" }
    #
    # @param generator [#each, #call, nil] Optional source of string chunks.
    # @param content_type [String] Content type (default: text/event-stream)
    # @yield [Enumerator::Yielder] Block receives a yielder to push chunks
    # @return [self]
    def stream(generator = nil, content_type: "text/event-stream", &block)
      Response.check_header!("Content-Type", content_type)
      release_representation
      store_content_type(content_type)
      @headers["cache-control"] = "no-cache"
      @headers["connection"] = "keep-alive"
      @headers["x-accel-buffering"] = "no"
      @_streaming = true
      @_stream_generator = generator
      @_stream_block = block
      self
    end

    # The dispatcher marks the moment the handler starts, so a handler that
    # returns nothing and touched nothing is told apart from one that built
    # its response and forgot to return it.
    def mark_handler_start!
      @baseline = signature
      self
    end

    def untouched?
      signature == @baseline
    end

    # Forget the field that describes the current body before an error page
    # replaces it (the framework's negotiated 500). Content-Type and
    # Content-Length follow the new body; Content-Disposition would save the
    # error page as the download. Every other field - a cookie, the request id,
    # security and CORS headers - stays, in all four frameworks.
    def drop_representation_fields!
      remove_header("content-disposition")
      self
    end

    # Take over another builder's whole state (a middleware hook that hands
    # back a different Response).
    def adopt!(other)
      other.instance_variables.each { |name| instance_variable_set(name, other.instance_variable_get(name)) }
      self
    end

    def to_rack
      final_headers = @headers.dup
      final_headers["set-cookie"] = @cookies.join("\n") if @cookies && !@cookies.empty?
      return [@status_code, final_headers, stream_body] if @_streaming

      if @file
        final_headers["content-length"] = @file.size.to_s
        return [@status_code, final_headers, @file]
      end

      [@status_code, final_headers, [@body.to_s]]
    end

    # Automatic selection of a handler's return value (see #call). nil sends
    # the response as the handler left it; only an untouched one becomes 204.
    def self.auto_detect(result, response)
      return result if result.is_a?(Tina4::Response)
      return response.call(result) unless result.nil?
      return response unless response.untouched?

      response.status_code = 204
      response
    end

    private

    def signature
      [@status_code, @headers.dup, @body.to_s.dup, @cookies&.dup, @_streaming, @file]
    end

    def chosen_status(keyword, positional)
      code = keyword || (positional.is_a?(Hash) ? positional[:status] || positional["status"] : positional)
      code.nil? ? nil : Response.check_status!(code)
    end

    def markup(helper, content, type, code)
      raise TypeError, "#{helper}() takes a String, not #{content.class}" unless content.is_a?(String)

      finish(content, type, code)
    end

    def explicit(data, status_code, content_type)
      Response.check_header!("Content-Type", content_type)
      code = chosen_status(nil, status_code)
      body = if data.is_a?(String) then data
             elsif content_type.to_s.match?(%r{[/+]json\b}i) then Tina4::ResponseJson.generate(data)
             else raise TypeError, "call() with content_type #{content_type} takes a String, not #{data.class}"
             end
      finish(body, content_type, code)
    end

    def default_type(data)
      data.is_a?(String) ? TEXT_CONTENT_TYPE : JSON_CONTENT_TYPE
    end

    # Set the representation, then the status. Callers validate first.
    def finish(body, content_type, code)
      represent(body, content_type)
      @status_code = code if code
      self
    end

    def represent(body, content_type)
      release_representation
      store_content_type(content_type)
      @body = body
    end

    def release_representation
      @file&.close
      @file = nil
      @_streaming = nil
    end

    def store_content_type(content_type)
      store_header("content-type", content_type)
    end

    # A field the framework sets itself: one lower-case key (Rack 3), any
    # other casing of the name removed.
    def store_header(name, value)
      remove_header(name)
      @headers[name] = value
    end

    def remove_header(name)
      @headers.delete_if { |key, _| key.to_s.casecmp?(name.to_s) }
    end

    def header_value(name)
      return @cookies&.join("\n") if name.to_s.casecmp?("set-cookie") && @cookies && !@cookies.empty?

      @headers.find { |key, _| key.to_s.casecmp?(name.to_s) }&.last
    end

    def set_header(name, value)
      if name.to_s.casecmp?("content-type")
        store_content_type(value)
        @content_type_from_header = true
      elsif name.to_s.casecmp?("set-cookie")
        (@cookies ||= []) << value.to_s
      else
        remove_header(name)
        @headers[name] = value
      end
    end

    def render_with(engine, fallback, template_path, data)
      @render_status = nil
      [engine, fallback].compact.each do |candidate|
        begin
          return candidate.render(template_path, data)
        rescue Errno::ENOENT
          next
        rescue StandardError => e
          @render_status = 500
          return "<pre>Template error: #{e.message}</pre>"
        end
      end
      @render_status = 404
      "<pre>Template not found: #{template_path}</pre>"
    end

    # A chunk of a streamed response could not be written: the client has gone.
    # The server's own error (Tina4::HttpServer::ClientGone, Errno::EPIPE,
    # Puma::ConnectionError, ...) is its #cause.
    class StreamClientGone < StandardError; end

    # What a stream source writes its chunks to. It passes each chunk to the
    # server and tells a failed write apart from the source failing: a write
    # that raises is the client leaving, whatever the server raised.
    class StreamSink
      def initialize(yielder)
        @yielder = yielder
      end

      def <<(chunk)
        @yielder << chunk
        self
      rescue StandardError
        raise StreamClientGone, "the client closed the stream"
      end

      def yield(*chunks)
        chunks.each { |chunk| self << chunk }
        self
      end
      alias call yield

      def to_proc
        method(:<<).to_proc
      end
    end

    # The Rack body of a streamed response. Neither way a stream can end early
    # crashes the worker: the chunks written before it are delivered and the
    # stream ends cleanly. A client that leaves (a closed tab) is normal and is
    # logged at DEBUG; a source that raises is an ERROR (tina4-python parity).
    def stream_body
      gen = @_stream_generator
      blk = @_stream_block
      Enumerator.new do |yielder|
        sink = StreamSink.new(yielder)
        begin
          if gen.respond_to?(:each)
            gen.each { |chunk| sink << chunk }
          elsif gen.respond_to?(:call)
            gen.call(sink)
          elsif gen
            sink << gen.to_s
          elsif blk
            blk.call(sink)
          end
        rescue StreamClientGone => e
          gone = e.cause || e
          Tina4::Log.debug("SSE/stream client disconnected: #{gone.class}: #{gone.message}") if defined?(Tina4::Log)
        rescue StandardError => e
          Tina4::Log.error("SSE/stream source error: #{e.class}: #{e.message}") if defined?(Tina4::Log)
        end
      end
    end
  end
end
