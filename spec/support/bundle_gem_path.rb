# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# The gem path of the suite's bundle, for a child process that runs OUTSIDE
# the bundle (Bundler.with_unbundled_env) but still needs the gems the bundle
# installed - a driver such as pg, or puma for an app's own bundle.
#
# Read it from here, never from Gem.path inside an unbundled block. RubyGems
# computes Gem.path once and MEMOISES it, from whatever GEM_HOME / GEM_PATH
# the environment holds at the first read. Under `bundle exec` with a
# `path` setting (CI: vendor/bundle) the bundled environment names that path,
# but with_unbundled_env swaps the original environment back in. So when the
# FIRST Gem.path read of the process happens inside an unbundled block, the
# vendor path is missing - and stays missing for every later read, bundled or
# not. Ruby 3.2 (RubyGems 3.4) reaches that first read in a spec, so the
# children could not load pg or resolve puma; Ruby 4.0 had already read it.
#
# Loaded by spec_helper before any spec runs, so the value is the bundle's.
module BundleGemPath
  VALUE = Gem.path.join(File::PATH_SEPARATOR).freeze

  def self.value = VALUE
end
