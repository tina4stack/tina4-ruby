# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

module Tina4
  # Locate an executable on PATH: the stdlib-only equivalent of Python's
  # shutil.which (no gem, no shell). Honours PATHEXT on Windows, where a shell
  # probe such as `which x > /dev/null` cannot work (cmd.exe has neither).
  module ExecutablePath
    module_function

    # Full path of *cmd* on *path*, or nil.
    def find(cmd, path: ENV.fetch("PATH", ""), pathext: ENV["PATHEXT"])
      exts = pathext ? pathext.split(File::PATH_SEPARATOR) : [""]
      path.split(File::PATH_SEPARATOR).each do |dir|
        next if dir.empty?

        exts.each do |ext|
          candidate = File.join(dir, "#{cmd}#{ext}")
          return candidate if File.executable?(candidate) && !File.directory?(candidate)
        end
      end
      nil
    end
  end
end
