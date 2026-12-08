# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require_relative "response_body"

module Tina4
  # File delivery for Response#file (ADR-0050, confinement per ADR-0012).
  #
  # The file is opened once and never read whole: the Rack body is a
  # FileBody that yields bounded chunks, so the transport streams it with the
  # client's own backpressure and closes the handle when it is done.
  module ResponseFile
    # The shared extension table (response_types_contract.json constants).
    MIME_TYPES = {
      ".html" => "text/html; charset=utf-8", ".htm" => "text/html; charset=utf-8",
      ".css" => "text/css; charset=utf-8",
      ".js" => "text/javascript; charset=utf-8", ".mjs" => "text/javascript; charset=utf-8",
      ".json" => "application/json", ".xml" => "application/xml; charset=utf-8",
      ".txt" => "text/plain; charset=utf-8", ".csv" => "text/csv; charset=utf-8",
      ".md" => "text/markdown; charset=utf-8",
      ".pdf" => "application/pdf", ".zip" => "application/zip",
      ".png" => "image/png", ".jpg" => "image/jpeg", ".jpeg" => "image/jpeg",
      ".gif" => "image/gif", ".webp" => "image/webp", ".svg" => "image/svg+xml",
      ".ico" => "image/x-icon", ".avif" => "image/avif",
      ".mp3" => "audio/mpeg", ".wav" => "audio/wav", ".ogg" => "audio/ogg",
      ".mp4" => "video/mp4", ".webm" => "video/webm",
      ".woff" => "font/woff", ".woff2" => "font/woff2", ".ttf" => "font/ttf", ".otf" => "font/otf",
      ".wasm" => "application/wasm"
    }.freeze

    # Static assets (Feature 41) keep their own table; Response::MIME_TYPES
    # names it. Not used by Response#file.
    STATIC_MIME_TYPES = {
      ".html" => "text/html", ".htm" => "text/html",
      ".css" => "text/css", ".js" => "application/javascript",
      ".json" => "application/json", ".xml" => "application/xml",
      ".txt" => "text/plain", ".csv" => "text/csv",
      ".png" => "image/png", ".jpg" => "image/jpeg",
      ".jpeg" => "image/jpeg", ".gif" => "image/gif",
      ".svg" => "image/svg+xml", ".ico" => "image/x-icon",
      ".webp" => "image/webp", ".pdf" => "application/pdf",
      ".zip" => "application/zip", ".woff" => "font/woff",
      ".woff2" => "font/woff2", ".ttf" => "font/ttf",
      ".eot" => "application/vnd.ms-fontobject",
      ".mp3" => "audio/mpeg", ".mp4" => "video/mp4",
      ".webm" => "video/webm"
    }.freeze

    OCTET_STREAM = "application/octet-stream"
    MEDIA_TYPE = %r{\A[A-Za-z0-9][A-Za-z0-9!#$&^_.+-]*/[A-Za-z0-9][A-Za-z0-9!#$&^_.+-]*(\s*;.*)?\z}
    CONTROL = /[\x00-\x1f\x7f]/
    # RFC 5987 attr-char: everything else in filename* is percent-encoded.
    ATTR_CHAR = /[A-Za-z0-9!#$&+\-.^_`|~]/
    # O_NONBLOCK so opening a FIFO returns at once instead of waiting for a
    # writer. Windows has no FIFO in the filesystem, and its File::NONBLOCK is
    # 1 - the O_WRONLY bit - so it is never added there.
    WINDOWS = RUBY_PLATFORM.match?(/mswin|mingw|cygwin/)
    OPEN_FLAGS = ::File::RDONLY | ::File::BINARY | (WINDOWS || !::File.const_defined?(:NONBLOCK) ? 0 : ::File::NONBLOCK)

    module_function

    def mime_type(path)
      MIME_TYPES[::File.extname(path.to_s).downcase] || OCTET_STREAM
    end

    def check_media_type!(content_type)
      Tina4::Response.check_header!("Content-Type", content_type)
      raise ArgumentError, "Invalid media type for content_type" unless content_type.to_s.match?(MEDIA_TYPE)

      content_type
    end

    # One basename: no separator and no control character (RT-F12).
    def check_filename!(filename)
      name = filename.to_s
      if name.empty? || name == "." || name == ".." || name.match?(%r{[/\\]}) || name.match?(CONTROL)
        raise ArgumentError, "filename must be one basename with no separator or control character"
      end

      name
    end

    # attachment; filename="<ASCII fallback>"[; filename*=UTF-8''<encoded>]
    # The fallback replaces each non-ASCII character with "_" so every port
    # produces the same bytes without a transliteration table.
    def disposition(name)
      fallback = name.each_char.map { |char| char.ascii_only? ? char : "_" }.join.gsub(/["\\]/) { |m| "\\#{m}" }
      value = %(attachment; filename="#{fallback}")
      return value if name.ascii_only?

      encoded = name.b.each_char.map { |byte| byte.match?(ATTR_CHAR) ? byte : format("%%%02X", byte.ord) }.join
      "#{value}; filename*=UTF-8''#{encoded}"
    end

    # Resolve `path` for reading. Returns [:forbidden], [:missing] or
    # [:ok, io, size]. A '..' segment is refused before anything opens; with a
    # root the resolved file, symlinks followed, must stay inside it; without
    # one an application path is served as given (ADR-0012).
    def open_regular(path, root)
      return [:forbidden] if path.to_s.split(%r{[\\/]}).include?("..")

      base = root && real_or_expanded(root)
      candidate = base.nil? || ::File.absolute_path?(path.to_s) ? path.to_s : ::File.join(base, path.to_s)
      resolved = real_or_nil(candidate)
      return [:forbidden] if resolved && base && !inside?(resolved, base)

      open_checked(resolved || candidate)
    end

    def open_checked(target)
      io = ::File.open(target, OPEN_FLAGS)
      stat = io.stat
      unless stat.file? && stat.readable?
        io.close
        return [:missing]
      end
      [:ok, io, stat.size]
    rescue SystemCallError, IOError
      [:missing]
    end

    def inside?(resolved, base)
      base == ::File::SEPARATOR || resolved == base || resolved.start_with?(base.chomp("/") + "/")
    end

    def real_or_nil(path)
      ::File.realpath(path)
    rescue SystemCallError
      nil
    end

    def real_or_expanded(path)
      real_or_nil(path) || ::File.expand_path(path)
    end
  end
end
