# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "json"

module Tina4
  module Health
    START_TIME = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    # The path used when TINA4_HEALTH_PATH is unset. Identical in all four
    # frameworks; the under-prefix keeps it clear of an application route that
    # happens to be called /health.
    DEFAULT_PATH = "/__health"

    # Always registered as well, whatever the configured path, so a probe
    # written before TINA4_HEALTH_PATH existed keeps working. Setting the env
    # var adds a path, it never takes one away.
    LEGACY_PATH = "/health"

    class << self
      # Return the configured health endpoint path.
      # TINA4_HEALTH_PATH overrides the default, kept consistent across all 4 frameworks.
      def path
        configured = ENV["TINA4_HEALTH_PATH"]
        return DEFAULT_PATH if configured.nil? || configured.empty?
        configured.start_with?("/") ? configured : "/#{configured}"
      end

      def register!
        # Unconditional, and idempotent for free: Router.add REPLACES a repeated
        # (method, path) in place rather than appending, so calling this twice
        # cannot duplicate and a Router.clear! is self-healing on the next call.
        #
        # There used to be a guard here -- `return if find_route("/health",
        # "GET")` -- whose arguments were swapped: the signature is
        # find_route(METHOD, PATH). It usually matched nothing and did nothing,
        # but an ANY route matches any path, so an app with an ordinary
        # catch-all made the guard fire and health was never registered at all.
        # A probe then received the application's catch-all response instead of
        # the health payload. Correcting the order would not have fixed it,
        # because find_route("GET", path) matches that catch-all too; asking the
        # router "does something answer here" can never distinguish "health is
        # registered" from "something else happens to match".
        #
        # The legacy "/health" is always registered alongside the configured
        # path so an existing probe keeps working when TINA4_HEALTH_PATH is set.
        Tina4::Router.add("GET", path, method(:handle))
        Tina4::Router.add("GET", LEGACY_PATH, method(:handle)) unless path == LEGACY_PATH
      end


      def handle(_request, response)
        response.json(status)
      end

      # tina4: ADR-0078 - the exact release version is a debug-only diagnostic.
      # In production it only helps match the instance to known vulnerabilities;
      # a liveness probe reads the status code, and the image publish gate reads
      # Tina4::VERSION directly. Debug is the one dev-mode gate every other dev
      # surface reads (ErrorOverlay.is_debug_mode), evaluated per request.
      def status
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        body = {
          status: "ok",
          uptime: (now - START_TIME).round(2),
          framework: "tina4-ruby"
        }
        body[:version] = Tina4::VERSION if Tina4::ErrorOverlay.is_debug_mode
        body
      end
    end
  end
end
