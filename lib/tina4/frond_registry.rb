# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

module Tina4
  # ---------------------------------------------------------------------------
  # Global Frond template engine registry
  # ---------------------------------------------------------------------------
  @_global_frond = nil
  @_framework_frond = nil

  # Return the global Frond engine, creating a default if needed.
  def self.get_frond
    @_global_frond ||= Tina4::Frond.new(template_dir: "src/templates")
  end

  # Return the singleton Frond engine for built-in framework templates.
  def self.get_framework_frond
    framework_dir = ::File.join(::File.dirname(__FILE__), "templates")
    if @_framework_frond.nil? && ::File.directory?(framework_dir)
      @_framework_frond = Tina4::Frond.new(template_dir: framework_dir)
    end
    # Sync custom filters/globals from the user engine
    if @_framework_frond
      user_engine = get_frond
      # Instance filters only: class filters reach every engine already.
      user_engine.instance_variable_get(:@local_filters).each { |name, fn| @_framework_frond.add_filter(name, &fn) }
      @_framework_frond.instance_variable_get(:@globals).merge!(user_engine.instance_variable_get(:@globals))
    end
    @_framework_frond
  end

  # Register a pre-configured Frond engine for response.render().
  def self.set_frond(engine)
    @_global_frond = engine
  end
end
