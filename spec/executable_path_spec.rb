# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "spec_helper"
require "open3"
require "tina4/executable_path"

# Tina4::ExecutablePath.find replaces a shell probe, `which x > /dev/null 2>&1`,
# that the AI installer used to detect mdview and pip. cmd.exe has neither
# `which` nor /dev/null, so on Windows the probe was always false: the menu never
# showed tina4-ai as installed and "install tina4-ai tools" never found pip.
# Real executables on a real PATH; the menu runs in a real child Ruby.
RSpec.describe Tina4::ExecutablePath do
  # A real executable named *name* in *dir*: a .cmd batch file on Windows (found
  # through PATHEXT), a chmod-755 shell script elsewhere.
  def make_executable(dir, name)
    if Gem.win_platform?
      path = File.join(dir, "#{name}.cmd")
      File.write(path, "@echo off\r\n")
    else
      path = File.join(dir, name)
      File.write(path, "#!/bin/sh\nexit 0\n")
      File.chmod(0o755, path)
    end
    path
  end

  let(:bin) { SpecTmpdir.create("tina4-exe-path") }

  it "finds an executable on PATH (through PATHEXT on Windows)" do
    made = make_executable(bin, "tina4probe")
    found = described_class.find("tina4probe", path: bin)
    expect(found).not_to be_nil
    expect(File.expand_path(found).downcase).to eq(File.expand_path(made).downcase)
  end

  it "returns nil when nothing on PATH matches" do
    expect(described_class.find("tina4probe-absent", path: bin)).to be_nil
  end

  it "skips a directory that carries the command's name" do
    FileUtils.mkdir_p(File.join(bin, "tina4dir"))
    FileUtils.mkdir_p(File.join(bin, "tina4dir.cmd"))
    expect(described_class.find("tina4dir", path: bin)).to be_nil
  end

  describe "the AI installer menu's tina4-ai marker" do
    def menu_line(path)
      env = { "PATH" => path, "TINA4_NO_BROWSER" => "true" }
      out, _status = Open3.capture2e(env, RbConfig.ruby, "-I", REPO_LIB, "-e",
                                     "require 'tina4/ai'; Tina4::AI.show_menu(ARGV[0])", bin,
                                     stdin_data: "")
      out.lines.find { |line| line.include?("Install tina4-ai tools") }.to_s
    end

    it "marks tina4-ai installed when mdview is on PATH" do
      make_executable(bin, "mdview")
      expect(menu_line([bin, File.dirname(RbConfig.ruby)].join(File::PATH_SEPARATOR))).to include("[installed]")
    end

    it "does not mark it when mdview is absent" do
      expect(menu_line([bin, File.dirname(RbConfig.ruby)].join(File::PATH_SEPARATOR))).not_to include("[installed]")
    end
  end
end
