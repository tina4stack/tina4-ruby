# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

module Tina4
  # The Rack bodies Response hands to a server (ADR-0050): a FileBody streams
  # a file in bounded chunks, an EmptyBody carries a 204/205/304.
  module ResponseFile
    # A Rack body over an open file: bounded reads, closed after the send.
    class FileBody
      CHUNK = 65_536

      attr_reader :size

      def initialize(io, size)
        @io = io
        @size = size
      end

      # One buffer, refilled for every chunk: a consumer writes each chunk
      # before asking for the next (Rack's contract), so a 64 MiB file costs
      # one 64 KiB string, not a thousand of them waiting for the GC.
      def each
        buffer = String.new(capacity: CHUNK, encoding: Encoding::BINARY)
        yield buffer while @io.read(CHUNK, buffer)
      end

      def close
        @io.close unless @io.closed?
      end

      def closed?
        @io.closed?
      end
    end

    # The body of a 204/205/304. Not an Array on purpose: Puma derives a
    # Content-Length: 0 from an Array body even for 205 and 304, and those
    # responses state no length.
    class EmptyBody
      def each; end

      def close; end

      def to_s
        ""
      end
    end

    EMPTY_BODY = EmptyBody.new.freeze

    # Read a whole Rack body into one String, as a server would send it, and
    # close it. An Array is joined; a FileBody is read chunk by chunk. A stream
    # Enumerator is left unread: an SSE source may never end.
    def self.drain(body)
      return body.join if body.is_a?(Array)
      return body.to_s if body.is_a?(Enumerator) || !body.respond_to?(:each)

      bytes = +""
      body.each { |chunk| bytes << chunk.to_s }
      bytes
    ensure
      body.close if body.respond_to?(:close) && !body.is_a?(Array)
    end
  end
end
