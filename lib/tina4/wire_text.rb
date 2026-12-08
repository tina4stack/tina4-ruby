# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

module Tina4
  # Text that arrived on the wire. Servers hand Rack env values over as
  # ASCII-8BIT (the built-in server and Puma's parser both read bytes), and a
  # binary String is bytes to the strict JSON writer (ADR-0050: base64). A
  # header, a cookie or a peer address is text, so Request gives it as UTF-8;
  # bytes that are not valid UTF-8 are read as ISO-8859-1, which RFC 9110
  # allows in a field value and which never fails.
  module WireText
    module_function

    def utf8(value)
      return value unless value.is_a?(String) && value.encoding != Encoding::UTF_8

      text = value.dup.force_encoding(Encoding::UTF_8)
      text.valid_encoding? ? text : value.dup.force_encoding(Encoding::ISO_8859_1).encode(Encoding::UTF_8)
    end
  end
end
