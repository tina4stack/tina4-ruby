# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "spec_helper"

# Regression: a full rspec run rewrote the developer's REAL ~/.claude/skills,
# because spec/ai_spec.rb drives the real skills installer and its global target
# is Dir.home. spec/support/spec_home.rb now points HOME at the run's sandbox.
# These examples fail if that sandbox is removed: Dir.home is then the
# developer's home, and the installer writes into it.
#
# To mutation-test this safely, run it with an outer throwaway HOME
# (HOME=/some/tmp rspec spec/spec_home_isolation_spec.rb): SpecHome compares
# against whatever HOME the process started with.
RSpec.describe "Suite HOME isolation" do
  def skills_snapshot(home)
    dir = File.join(home, ".claude", "skills")
    Dir.glob(File.join(dir, "**", "*"), File::FNM_DOTMATCH)
       .select { |path| File.file?(path) }
       .to_h { |path| [path, File.mtime(path)] }
  end

  it "points HOME and USERPROFILE at the run's sandbox, never the starting HOME" do
    home = File.expand_path(Dir.home)
    expect(home).not_to eq(File.expand_path(SpecHome.original_home))
    expect(home).to start_with(File.expand_path(SpecTmpdir.root))
    expect(File.expand_path(ENV["USERPROFILE"])).to eq(home)
  end

  it "lands the AI installer's global skills in the sandbox and leaves the starting HOME untouched" do
    before = skills_snapshot(SpecHome.original_home)
    project = SpecTmpdir.create("tina4-home-isolation")
    previous_ref = ENV["TINA4_SKILLS_REF"]
    ENV["TINA4_SKILLS_REF"] = "3.13.59" # a tag known to carry the split skills

    installed = Tina4::AI.install_skills(project) # DEFAULT targets: project + Dir.home

    expect(installed).to include("tina4-maintainer")
    expect(File.exist?(File.join(Dir.home, ".claude", "skills", "tina4-maintainer", "SKILL.md"))).to be(true)
    expect(skills_snapshot(SpecHome.original_home)).to eq(before)
  ensure
    previous_ref.nil? ? ENV.delete("TINA4_SKILLS_REF") : ENV["TINA4_SKILLS_REF"] = previous_ref
  end
end
