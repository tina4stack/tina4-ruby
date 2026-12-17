# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require_relative "swallowed_error_log"

module Tina4
  module CacheBackends
    # Abstract cache backend (parity with Python _CacheBackend).
    #
    # A backend is a key/value store with TTL semantics and stats. Values are
    # arbitrary JSON-serialisable objects; backends round-trip them through JSON
    # for the network/file/db tiers so a value stored by one process can be read
    # by another. The factory (Tina4::CacheBackends.create_backend) picks the
    # right implementation from env vars and falls back to the file backend when
    # a configured network/driver backend is unreachable.
    class BaseBackend
      # @param key [String]
      # @return [Object, nil] cached value or nil on miss/expiry
      def get(_key)
        raise NotImplementedError
      end

      # @param key [String]
      # @param value [Object]
      # @param ttl [Integer] seconds; <= 0 means no expiry
      def set(_key, _value, _ttl)
        raise NotImplementedError
      end

      # @param key [String]
      # @return [Boolean] true if the key existed
      def delete(_key)
        raise NotImplementedError
      end

      # Remove all entries owned by this cache.
      def clear
        raise NotImplementedError
      end

      # @return [Hash] { hits:, misses:, size:, backend: }
      def stats
        raise NotImplementedError
      end

      # @return [String] backend name reported in stats
      def name
        raise NotImplementedError
      end

      # Evict expired entries and return HOW MANY were evicted.
      #
      # The base answer is 0, and it is an honest one: redis, valkey, memcached
      # and mongodb expire entries SERVER-SIDE, so by the time a sweep runs
      # there is nothing left for this process to reclaim. Backends that hold
      # entries locally - memory, file, database - override this with a real
      # count.
      #
      # It lives on the BASE so sweep is answerable on every provider. It used
      # to exist only on the file backend, so sweep raised NoMethodError on the
      # other six and every caller grew a respond_to?(:sweep) guard - and a
      # guard cannot tell "not supported" from "evicted nothing", which are
      # opposite readings for whoever is watching the number.
      #
      # @return [Integer] number of entries evicted, never negative
      def sweep
        0
      end

      # Whether this backend is actually usable (driver present + service
      # reachable). Local backends are always available; network/driver backends
      # override this so the factory can fall back to the file backend.
      #
      # @return [Boolean]
      def available?
        true
      end

      # When available? is false because a required gem is not installed, the
      # sentence that names the gem and the install command; nil otherwise.
      #
      # @return [String, nil]
      def missing_driver_message
        nil
      end

      # Log a backend error this cache swallowed to stay fail-open.
      #
      # The cache never raises a backend failure to the caller - a failed get
      # is a miss, a failed set a no-op, a failed delete a false - but a silent
      # swallow hides a degrading backend. So the operation is logged by name
      # (get, set, delete, clear or stats) with the error, at most once per
      # operation per warn_interval seconds; the next warning says how many
      # were held back (SwallowedErrorLog, ADR-0024 amendment 2026-12-17). A
      # genuine miss raises nothing and never gets here.
      #
      # @param op [String] the operation whose error was swallowed
      # @param error [StandardError] the swallowed backend error
      # @return [void]
      def warn_swallowed(op, error)
        SwallowedErrorLog.for(self).warn(op, error)
      end

      # @return [Float] seconds between two swallowed-error warnings for one
      #   operation (default 60)
      def warn_interval
        SwallowedErrorLog.for(self).interval
      end

      # @param seconds [Numeric]
      def warn_interval=(seconds)
        SwallowedErrorLog.for(self).interval = seconds
      end
    end
  end
end
