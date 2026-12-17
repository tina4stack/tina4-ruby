# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "spec_helper"
require "open3"
require "rbconfig"

# spec/support/bundle_gem_path.rb: a child run outside the bundle must still
# load the gems the bundle installed. On Ruby 3.2 with the bundle in a `path`
# (CI's vendor/bundle), reading Gem.path for the first time inside
# Bundler.with_unbundled_env memoised the SYSTEM gem path, so the health and
# dotenv children could not load pg or resolve puma. No doubles: a fresh
# bundled ruby reads the path the way a spec does, then a real unbundled
# grandchild requires a real gem that only the bundle provides.
RSpec.describe "BundleGemPath" do
  it "lets an unbundled child load a bundle gem even when the first read is unbundled" do
    expect(defined?(Bundler)).to be_truthy, "the suite runs under bundle exec"
    program = <<~RUBY
      require_relative #{File.expand_path("support/bundle_gem_path", __dir__).inspect}
      require "open3"
      out, status = Bundler.with_unbundled_env do
        Open3.capture2e({ "GEM_PATH" => BundleGemPath.value }, #{RbConfig.ruby.inspect},
                        "-e", "require 'puma'; print Puma::Const::PUMA_VERSION")
      end
      print out
      exit(status.success? ? 0 : 1)
    RUBY
    # The child inherits this process's bundled environment (RUBYOPT
    # -rbundler/setup, BUNDLE_GEMFILE, GEM_HOME), so it is a fresh bundled
    # process whose Gem.path has not been read yet.
    out, status = Open3.capture2e(RbConfig.ruby, "-e", program)
    expect(status).to be_success, out
    expect(out).to eq(Gem.loaded_specs.fetch("puma") { Gem::Specification.find_by_name("puma") }.version.to_s)
  end
end
