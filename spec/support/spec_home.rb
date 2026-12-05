# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "fileutils"

# A per-run HOME for the whole suite.
#
# Tina4::AI.install_skills writes the skills into the user's GLOBAL
# ~/.claude/skills (Dir.home) as well as the project. spec/ai_spec.rb drives the
# real installer (install_all, install_selected "1"), so every full run fetched
# the skills of THIS checkout's release tag and wrote them over the developer's
# real ~/.claude/skills - 38 files, replaced by an older version, on 2026-12-04.
# A test run must never touch the developer's home.
#
# So the suite points HOME (Dir.home reads it first, on every platform) and
# USERPROFILE (what Windows tools read) at a directory inside the run's own
# SpecTmpdir sandbox, BEFORE any spec runs. Children spawned by specs inherit
# it. The sandbox is reaped with the rest of the run's temp tree.
# Guarded by spec/spec_home_isolation_spec.rb.
module SpecHome
  @original_home = nil
  @home = nil

  class << self
    # The HOME the rspec process started with (the one that must stay untouched).
    attr_reader :original_home, :home

    def sandbox!(root)
      return @home if @home

      @original_home = Dir.home
      home = File.join(root, "home")
      FileUtils.mkdir_p(home)
      ENV["HOME"] = home
      ENV["USERPROFILE"] = home
      @home = home
    end
  end
end
