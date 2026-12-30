# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

module Tina4
  # Whole-value matching for a field's pattern (owner ruling, 2026-12-30).
  #
  # A pattern must match the whole value, from the first character to the
  # last, as Python's re.fullmatch does: "abc" refuses "xabc" and "abcx",
  # "a|b" takes only "a" or "b". Ruby's ^ and $ are LINE anchors, so
  # "^abc$" took "abc\nzzz" as well; \A and \z are the ends of the text.
  #
  # The pattern keeps its own options (i, m, x). Under x a newline ends the
  # source first, so a trailing # comment can't swallow the closing \z.
  module RegexMatch
    module_function

    # True when +pattern+ (a Regexp or a String) matches the whole of +value+.
    def whole?(pattern, value)
      regexp = pattern.is_a?(Regexp) ? pattern : Regexp.new(pattern)
      source = regexp.source
      source = "#{source}\n" unless (regexp.options & Regexp::EXTENDED).zero?
      Regexp.new("\\A(?:#{source})\\z", regexp.options).match?(value)
    end
  end
end
