# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "spec_helper"
require "open3"
require "tina4/dev_admin"

# The dev-admin helpers that run git and bundler used backtick strings:
# `cd <dir> && git ... 2>/dev/null` and a Shellwords-joined `bundle add`.
# A backtick runs cmd.exe on Windows, which has no /dev/null (every git call
# failed, so the file browser showed no branch and no status) and does not
# honour POSIX quoting (a request-supplied gem name reached cmd.exe unquoted).
# They now run argument vectors with chdir:, no shell. Real git, real bundler,
# a real throwaway project; nothing is simulated.
RSpec.describe "dev-admin runs git and bundler without a shell" do
  let(:project) { SpecTmpdir.create("tina4-devadmin-argv") }

  def git(*args)
    out, status = Open3.capture2e("git", *args, chdir: project)
    raise "git #{args.join(' ')} failed: #{out}" unless status.success?

    out
  end

  it "reads the branch and the porcelain status of a real repository" do
    git("init", "-q", "-b", "tina4-argv-branch")
    File.write(File.join(project, "committed.txt"), "c")
    git("add", "committed.txt")
    git("-c", "user.name=Tina4 Spec", "-c", "user.email=spec@tina4.invalid", "commit", "-q", "-m", "init")
    File.write(File.join(project, "new.txt"), "x")

    info = Tina4::DevAdmin.send(:dev_git_info, project)

    expect(info[:branch]).to eq("tina4-argv-branch")
    expect(info[:status]).to eq("new.txt" => "??")
    expect(info[:git_root]).to eq(File.expand_path(project).tr("\\", "/"))
  end

  it "reports no repository outside one, without raising" do
    expect(Tina4::DevAdmin.send(:dev_git_info, project)).to eq(branch: "", git_root: nil, status: {})
  end

  it "hands a request-supplied gem name to bundler as data, never to a shell" do
    skip "[needs:bundler] bundle is not on PATH" unless Tina4::ExecutablePath.find("bundle")
    File.write(File.join(project, "Gemfile"), "source \"https://rubygems.org\"\n")
    markers = %w[m1 m2 m3]
    hostile = ["x&cd.>m1", "x|cd.>m2", "x;touch m3"]

    Dir.chdir(project) do
      hostile.each do |name|
        result = Tina4::DevAdmin.send(:deps_install, { "name" => name })
        expect(result[:ok]).to be(false), "bundler accepted #{name.inspect}: #{result.inspect}"
      end
    end

    created = markers.select { |marker| File.exist?(File.join(project, marker)) }
    expect(created).to eq([]), "a gem name ran as a command and created #{created.inspect}"
  end
end
