# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


module Tina4
  # tina4: ADR-0124 - a route's shape. Kept beside router.rb rather than in
  # it, so the route class stays inside the file-size gate.
  class Route
    # The default of #accepts, so the reader is told apart from a nil shape.
    NO_SHAPE = Object.new.freeze

    # Dual-mode, like #max_body_size. With a shape: read this route's body
    # against +shape+ (a Tina4::Shape class) before the handler runs, and
    # return self for chaining:
    #
    #   Router.post("/api/orders") { |request, response| ... }.accepts(OrderIn)
    #
    # Bad data is answered with the VALIDATION_FAILED 400 envelope, every
    # problem under "errors", and the handler isn't called; good data is
    # request.data, beside request.body which still holds what was sent. The
    # read runs after auth and the before-middleware, so a caller who can't
    # use the route never learns what it takes. With no argument: the route's
    # shape, or nil.
    def accepts(shape = NO_SHAPE)
      return @accepts if shape.equal?(NO_SHAPE)

      unless shape.is_a?(Class) && shape <= Tina4::Shape
        raise ArgumentError, "accepts takes a Tina4::Shape class, not #{shape.inspect}"
      end

      @accepts = shape
      self
    end
  end
end
