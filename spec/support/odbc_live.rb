# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# The live ODBC specs drive the ruby-odbc gem. On 64-bit Windows (Ruby 3.3
# x64-mingw-ucrt, ruby-odbc 0.999993, measured 2026-12-04) the gem builds and
# connects, but binding ANY parameter to a prepared statement segfaults the
# Ruby process ([BUG] Segmentation fault in ODBC::Statement#execute), with the
# Microsoft "ODBC Driver 18 for SQL Server" as with any other. A segfault takes
# the whole rspec run down, so on Windows these specs skip with a
# machine-readable platform tag; the Linux CI job (unixODBC + psqlODBC) runs
# them.
module OdbcLive
  WINDOWS_SKIP = "[needs:posix-odbc] ruby-odbc segfaults binding statement parameters on 64-bit " \
                 "Windows; the Linux CI job runs the live ODBC specs"

  module_function

  # The platform skip reason, or nil where the live ODBC specs can run.
  def platform_skip_reason
    Gem.win_platform? ? WINDOWS_SKIP : nil
  end
end
