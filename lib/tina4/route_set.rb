# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

module Tina4
  # What Tina4.any returns: the five routes it registered (GET, POST, PUT, PATCH
  # and DELETE), chainable like the single Route the other verbs return. Each
  # modifier applies to every one of them, so Tina4.any("/x") { ... }.role("admin")
  # guards all five methods.
  class RouteSet
    # The Route modifiers that only ever set. A new one on Route belongs here
    # too: without it the chain raises AFTER the routes are registered.
    MODIFIERS = %i[secure no_auth no_csrf role can cache auth_required= cached=].freeze

    # The routes this set covers, in registration order.
    attr_reader :routes

    def initialize(routes)
      @routes = routes.dup.freeze
    end

    MODIFIERS.each do |modifier|
      define_method(modifier) do |*args|
        @routes.each { |route| route.public_send(modifier, *args) }
        self
      end
    end

    # Dual-mode, like Route#max_body_size: the limit with no argument, else sets
    # it on every route and returns self.
    def max_body_size(limit = Route::NO_BODY_LIMIT)
      return @routes.first.max_body_size if limit.equal?(Route::NO_BODY_LIMIT)

      @routes.each { |route| route.max_body_size(limit) }
      self
    end

    # Dual-mode, like Route#middleware: the list with no argument, else appends
    # to every route and returns self.
    def middleware(*middleware_classes)
      return @routes.first.middleware if middleware_classes.empty?

      @routes.each { |route| route.middleware(*middleware_classes) }
      self
    end
  end
end
