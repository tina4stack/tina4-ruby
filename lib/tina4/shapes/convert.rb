# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "date"

module Tina4
  module Shapes
    # tina4: ADR-0124 - the one conversion table for outside data.
    #
    # What counts as a whole number, a number, a yes/no, a date and text. Every
    # rule here is a row of shapes_contract.json (feature 143), so the four
    # frameworks give the same answer for the same value. Each converter returns
    # [true, value] or [false, problem], where the problem is the message tail
    # after the field's path.
    #
    # Ruby's own parsers are never handed outside text before the table has
    # passed it: Integer() reads "0x1A", "0b11" and "1_000", Float() reads
    # "1e3" and "1_000.5", and Time.iso8601 reads a space for the T.
    module Convert
      # The largest whole number JavaScript holds exactly. Past it Node could
      # not give the same answer, so no framework accepts it.
      WHOLE_MAX = 9_007_199_254_740_991

      WHOLE_TEXT = /\A[+-]?[0-9]+\z/
      NUMBER_TEXT = /\A[+-]?[0-9]+(?:\.[0-9]+)?\z/
      DATE_TEXT = /\A([0-9]{4})-([0-9]{2})-([0-9]{2})
                   (?:T([0-9]{2}):([0-9]{2})(?::([0-9]{2})(?:\.([0-9]{1,9}))?)?
                   (Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])?)?\z/x

      WHOLE = "must be an integer"
      NUMBER = "must be a number"
      YESNO = "must be true or false"
      DATE = "must be a valid date"
      TEXT = "must be a string"

      module_function

      # A whole JSON number, or plain decimal digits with an optional sign.
      def to_whole(value)
        case value
        when String then whole_text(value)
        # A JSON 1.0 or 1e3 reaches JavaScript as an integer, so a Float is
        # judged by its value too.
        when Float then value.finite? && value == value.truncate ? in_range(value.to_i) : [false, WHOLE]
        when Integer then in_range(value)
        else [false, WHOLE]
        end
      end

      def whole_text(text)
        return [false, WHOLE] unless text.match?(WHOLE_TEXT)

        # Anything this long is out of range whichever way it points; never
        # build a bignum from thousands of digits to find that out.
        if text.delete_prefix("+").delete_prefix("-").sub(/\A0+/, "").length > 16
          return in_range(text.start_with?("-") ? -WHOLE_MAX - 1 : WHOLE_MAX + 1)
        end

        in_range(text.to_i)
      end

      def in_range(number)
        return [false, "must be at most #{WHOLE_MAX}"] if number > WHOLE_MAX
        return [false, "must be at least #{-WHOLE_MAX}"] if number < -WHOLE_MAX

        [true, number]
      end

      # Any finite JSON number, or plain decimal text.
      def to_number(value)
        number = case value
                 when String then value.match?(NUMBER_TEXT) ? value.to_f : Float::NAN
                 when Integer, Float then value.to_f
                 else Float::NAN
                 end
        number.finite? ? [true, number] : [false, NUMBER]
      end

      # true/false, 1/0, their text forms "true"/"false"/"1"/"0", and "on" -
      # the text a ticked HTML checkbox with no value sends (owner,
      # 2026-12-30). Nothing else: "off", "yes" and "ON" are refused.
      def to_yesno(value)
        case value
        when true, false then [true, value]
        when Integer, Float then [0, 1].include?(value) ? [true, value == 1] : [false, YESNO]
        when "true", "1", "on" then [true, true]
        when "false", "0" then [true, false]
        else [false, YESNO]
        end
      end

      # YYYY-MM-DD, optionally with a time and an offset; no offset means UTC.
      # The pattern fixes the form and the offset's range; the calendar is
      # checked here (30 February, hour 24, second 60, year 0), and so is a
      # moment the offset moves out of the years 0001 to 9999.
      def to_date(value)
        match = value.is_a?(String) ? DATE_TEXT.match(value) : nil
        return [false, DATE] if match.nil?

        year, month, day, hour, minute, second = match.captures.first(6).map { |part| part.to_i }
        return [false, DATE] if year < 1 || !Date.valid_date?(year, month, day)
        return [false, DATE] if hour > 23 || minute > 59 || second > 59

        micro = (match[7] || "0").ljust(6, "0")[0, 6].to_i
        moment = Time.utc(year, month, day, hour, minute, second, micro) - offset_seconds(match[8])
        return [false, DATE] unless moment.year.between?(1, 9999)

        [true, moment]
      end

      def offset_seconds(zone)
        return 0 if zone.nil? || zone == "Z"

        (zone.start_with?("-") ? -1 : 1) * ((zone[1, 2].to_i * 3600) + (zone[4, 2].to_i * 60))
      end

      # A JSON string, kept exactly as sent. A number is not text. Text whose
      # bytes are not UTF-8 is not text either: its length has no meaning in
      # characters and a pattern can't be matched against it.
      def to_text(value)
        return [false, TEXT] unless value.is_a?(String)
        return [true, value] if value.encoding == Encoding::UTF_8 && value.valid_encoding?

        utf8 = utf8_copy(value)
        utf8&.valid_encoding? ? [true, utf8] : [false, TEXT]
      end

      # Raw bytes (a form value, a socket read) are read as UTF-8; text in
      # another encoding is transcoded, or nil when it can't be.
      def utf8_copy(value)
        return value.dup.force_encoding(Encoding::UTF_8) if [Encoding::BINARY, Encoding::US_ASCII].include?(value.encoding)

        value.encode(Encoding::UTF_8)
      rescue EncodingError
        nil
      end
    end
  end
end
