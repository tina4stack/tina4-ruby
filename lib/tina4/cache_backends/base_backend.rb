# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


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

      # Log a warning for a live backend error this cache swallowed to stay
      # fail-open.
      #
      # A cache operation that hides a backend/service error to keep serving
      # (get -> miss, set -> no-op, delete -> false, clear -> partial) must still
      # leave a trace, so a silently-degrading cache is VISIBLE in the logs
      # (idea 07 - the per-operation twin of the construction-time fallback
      # warning). Fail-open itself is unchanged; this only adds the line. A
      # genuine miss (no error) never reaches here. Never lets logging break the
      # cache path.
      #
      # @param op [String] the operation whose error was swallowed
      # @param error [StandardError] the swallowed backend error
      # @return [void]
      def warn_swallowed(op, error)
        return unless defined?(Tina4::Log)

        Tina4::Log.warning(
          "Cache #{op} failed; serving fail-open (backend error swallowed)",
          error: error.message
        )
      rescue StandardError
        # never let logging break the cache path
      end
    end
  end
end
