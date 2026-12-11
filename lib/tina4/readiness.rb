# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require_relative "readiness_runner"

module Tina4
  # The readiness check registry (ADR-0046), answered on /__ready and /ready.
  #
  # A check is a zero-argument callable that returns exactly +true+ when the
  # dependency can serve. +false+, a raise, or any other value (a malformed
  # result) is an error. A check must be cheap and side-effect free, and should
  # bound its own blocking calls: the endpoint answers at the deadline either
  # way, but a thread stuck in a driver call stays stuck until the driver
  # returns.
  #
  #   Tina4::Readiness.register("payments") { PaymentsClient.ping }
  #   Tina4::Readiness.unregister("database")   # downgrade an optional dependency
  #
  # An opened Tina4::Database registers the framework "database" check.
  # Removing a framework check with unregister downgrades that dependency for
  # good: it is not registered again, so its outage no longer withdraws traffic.
  module Readiness
    NAME = /\A[a-z][a-z0-9_-]*\z/
    FRAMEWORK = "framework"
    APPLICATION = "application"

    Check = Struct.new(:callable, :owner)

    @checks = {}
    @downgraded = {}
    @inflight = {}
    @mutex = Mutex.new

    class << self
      # Register an application check. A duplicate or invalid name raises
      # ArgumentError; a check is never silently replaced.
      def register(name, callable = nil, &block)
        add(name, callable || block, APPLICATION)
        nil
      end

      # Register a framework-owned check once, unless the application
      # downgraded it with unregister. Used by the framework's own adapters.
      def register_framework(name, callable = nil, &block)
        @mutex.synchronize do
          return false if @checks.key?(name) || @downgraded.key?(name)
        end
        add(name, callable || block, FRAMEWORK)
        true
      rescue ArgumentError
        false # registered concurrently; the first one stands
      end

      # Remove a check. Returns whether one was removed. Removing a framework
      # check downgrades that dependency: it is never registered again.
      def unregister(name)
        @mutex.synchronize do
          entry = @checks.delete(name)
          @downgraded[name] = true if entry&.owner == FRAMEWORK
          !entry.nil?
        end
      end

      # [{name:, owner:}] sorted by name. Never the check itself.
      def list
        @mutex.synchronize do
          @checks.keys.sort.map { |name| { name: name, owner: @checks[name].owner } }
        end
      end

      # Remove every application check; framework checks stay.
      def clear_application_checks
        @mutex.synchronize { @checks.select! { |_name, entry| entry.owner == FRAMEWORK } }
        nil
      end

      # Forget everything, framework checks and downgrades included (specs).
      def reset!
        @mutex.synchronize do
          @checks = {}
          @downgraded = {}
        end
        nil
      end

      private

      def add(name, callable, owner)
        unless name.is_a?(String) && name.match?(NAME)
          raise ArgumentError,
                "readiness check name #{name.inspect} is not valid: use lowercase letters, " \
                "digits, '_' and '-', starting with a letter"
        end
        raise ArgumentError, "readiness check #{name.inspect} must be callable" unless callable.respond_to?(:call)

        @mutex.synchronize do
          raise ArgumentError, "readiness check #{name.inspect} is already registered" if @checks.key?(name)

          @checks[name] = Check.new(callable, owner)
        end
      end

    end
  end
end
