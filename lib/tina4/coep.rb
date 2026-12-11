# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

module Tina4
  # TINA4_COEP: the opt-in Cross-Origin-Embedder-Policy header (ADR-0097).
  #
  # No default: unset or blank sends no header, so a default app embeds
  # cross-origin images, scripts and frames exactly as before. require-corp or
  # credentialless (with TINA4_COOP=same-origin) makes the page
  # crossOriginIsolated, which SharedArrayBuffer and WASM threads need;
  # unsafe-none is sent as written.
  #
  # Any other value sends NO header and logs one warning per distinct value. A
  # browser reads an unrecognised COEP as unsafe-none anyway, so sending it would
  # only make the response look isolated when it is not; refusing a boot or a
  # request over a header would be worse.
  module Coep
    # The values a browser recognises, matched exactly as the browser matches them.
    VALUES = %w[require-corp credentialless unsafe-none].freeze

    class << self
      # The value to send, or nil to send no Cross-Origin-Embedder-Policy.
      def resolve
        value = ENV["TINA4_COEP"].to_s.strip
        return nil if value.empty?
        return value if VALUES.include?(value)

        (@invalid_warned ||= {})[value] ||= warn_invalid(value)
        nil
      end

      private

      # One warning per distinct invalid value; logging never breaks a request.
      def warn_invalid(value)
        message = "TINA4_COEP=\"#{value}\" is not a Cross-Origin-Embedder-Policy value, so no " \
          "Cross-Origin-Embedder-Policy header is sent. Use require-corp, credentialless or unsafe-none."
        Tina4::Log.warning(message)
        true
      rescue StandardError
        warn(message)
        true
      end
    end
  end
end
