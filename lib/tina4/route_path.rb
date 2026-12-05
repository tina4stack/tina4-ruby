# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


module Tina4
  # The request path a route is matched against, and the decoding of the
  # parameters it captures. Its own module so a path gate that runs BEFORE the
  # router (the /__dev_reload upgrade gate) tests the same path the router
  # matches. Same rule as tina4-php and tina4-python.
  module RoutePath
    # An escape that is decoded before matching: every %XX EXCEPT %2F (an
    # encoded "/" must stay inside its segment, so /f/a%2Fb can never reach
    # /f/{x}/{y}) and %25 (an encoded "%" must not start a new escape, so
    # %252F stays the text "%2F", never a slash).
    MATCH_DECODED_ESCAPE = /%(?!2[fF]|25)\h\h/
    # Any percent-escape: how a captured parameter is decoded.
    ANY_ESCAPE = /%\h\h/

    module_function

    # The path the router matches: backslashes read as "/", one leading "/",
    # no trailing "/", then .matchable. Only a LITERAL backslash becomes a
    # separator; an encoded one (%5C) is decoded after this and stays inside
    # its segment.
    def routing_path(path)
      normalized = path.to_s.gsub("\\", "/")
      normalized = "/#{normalized}" unless normalized.start_with?("/")
      normalized == "/" ? normalized : matchable(normalized.chomp("/"))
    end

    # +path+ is the path as it arrived, still percent-encoded (Rack
    # PATH_INFO). Every escape is decoded except %2F and %25, so a literal
    # route reads naturally ("/caf%C3%A9" reaches "/café", "/two%20words"
    # reaches "/two words") while an encoded slash never crosses a segment
    # boundary. "+" is a literal plus, never a space. Each captured parameter
    # is then decoded exactly once by .decode_param.
    def matchable(path)
      percent_decode(path, MATCH_DECODED_ESCAPE)
    end

    # Decode one captured path parameter, exactly once: every escape, "+"
    # kept as "+", returned as UTF-8 text. Rack delivers PATH_INFO as
    # ASCII-8BIT, and an ASCII-8BIT `{id}` binds to SQL as a BLOB, which
    # SQLite gives no numeric affinity.
    # Whether any capture of +match+, once decoded, has a ".." segment. Such a
    # match is refused (404), as in Python, PHP and Node: a parameter never
    # carries a step up the directory tree ("/files/..", "/files/%2e%2e",
    # "/files/a%2F..").
    def captures_parent_segment?(match)
      match.captures.any? { |group| group && decode_param(group).split("/").include?("..") }
    end

    def decode_param(value)
      return value unless value.is_a?(::String)

      percent_decode(value, ANY_ESCAPE)
    end

    # Replace every +escape+ match in +text+ by the byte it encodes and read
    # the bytes back as UTF-8, invalid sequences replaced (U+FFFD). Never
    # raises: a malformed escape ("%A", "%zz") stays as written.
    def percent_decode(text, escape)
      bytes = text.to_s.b
      bytes = bytes.gsub(escape) { |e| e[1, 2].hex.chr } if bytes.include?("%")
      bytes.force_encoding(Encoding::UTF_8).scrub
    end
  end
end
