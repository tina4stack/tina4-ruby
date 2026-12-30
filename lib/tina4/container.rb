# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "monitor"

module Tina4
  # Lightweight dependency injection container.
  #
  #   Tina4::Container.register(:mailer) { MailService.new } # transient — new instance each get
  #   Tina4::Container.singleton(:db) { Database.new(ENV["TINA4_DATABASE_URL"]) } # singleton — memoised
  #   Tina4::Container.register(:cache, RedisCacheInstance)  # concrete instance (always same)
  #   Tina4::Container.get(:db)                              # => Database instance
  #
  # Thread-safe. A factory may resolve its own dependencies with get(); a
  # circular dependency overflows the stack (SystemStackError), as it does in
  # Python (RecursionError), PHP and Node.
  module Container
    # Re-entrant, so a factory that calls get() on the same thread does not
    # deadlock, while two threads asking for an unbuilt singleton at once still
    # build it exactly once (parity with the Python master's RLock). Without it
    # both threads ran the factory and each got its own "singleton".
    LOCK = Monitor.new

    class << self
      def registry
        LOCK.synchronize { @registry ||= {} }
      end

      # Register a service by name.
      # Pass a concrete instance directly, or a block for transient instantiation.
      # Blocks are called on every get() — use singleton() for memoised factories.
      def register(name, instance = nil, &factory)
        raise ArgumentError, "provide an instance or a block, not both" if instance && factory
        raise ArgumentError, "provide an instance or a block" unless instance || factory

        entry = if factory
          { factory: factory, singleton: false, instance: nil }
        else
          { factory: nil, singleton: false, instance: instance }
        end
        LOCK.synchronize { registry[name.to_sym] = entry }
      end

      # Register a singleton factory by name.
      # The block is called once on first resolve() and the result is memoised.
      def singleton(name, &factory)
        raise ArgumentError, "singleton requires a block" unless factory

        LOCK.synchronize { registry[name.to_sym] = { factory: factory, singleton: true, instance: nil } }
      end

      # Resolve a service by name.
      # Singletons and concrete instances return the same object each time.
      # Transient factories (register with block) return a new object each time.
      def get(name)
        LOCK.synchronize do
          entry = registry[name.to_sym]
          raise KeyError, "service not registered: #{name}" unless entry

          # Concrete instance (register with value)
          return entry[:instance] if entry[:instance] && entry[:factory].nil?

          if entry[:factory]
            if entry[:singleton]
              # Singleton — call once, memoize
              entry[:instance] ||= entry[:factory].call
              entry[:instance]
            else
              # Transient — call every time
              entry[:factory].call
            end
          else
            entry[:instance]
          end
        end
      end

      # Check if a service is registered.
      def has?(name)
        LOCK.synchronize { registry.key?(name.to_sym) }
      end

      # Remove all registrations (useful in tests).
      def reset
        LOCK.synchronize { @registry = {} }
      end
    end
  end
end
