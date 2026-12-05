# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# Portable "child in its own process group, killed as a whole" for the specs
# that spawn a real server.
#
# POSIX: `pgroup: true` makes the child a group leader, and a signal to -pid
# reaches it and everything it spawned. Windows has neither: `pgroup:` is an
# ArgumentError ("wrong exec option symbol") and a negative pid is EINVAL, so
# every server-spawning spec died before its first assertion. There the child
# gets `new_pgroup: true` (its own console process group, so a Ctrl+C aimed at
# the rspec console never reaches it), and the tree is ended with
# `taskkill /T /F`, which walks the child's descendants by parent PID.
#
# Windows cannot deliver TERM or INT to another process (Process.kill raises
# EINVAL for TERM; INT terminates without running the child's trap), so a
# teardown that asks for a graceful TERM gets the forced tree kill there. A
# spec that asserts on the graceful path itself is [needs:posix-signals].
module ProcessGroup
  # The skip reason for a spec whose ASSERTION is the graceful-signal path
  # (drain on TERM/INT, exit 0, close code 1001). Machine-readable for the
  # TINA4_REQUIRE_SERVICES gate; the Linux CI job is the pass that runs them.
  POSIX_SIGNALS = "[needs:posix-signals] Windows cannot deliver TERM/INT to another process " \
                  "(Process.kill raises EINVAL / terminates without the trap); the Linux CI job runs this"

  module_function

  # True where one process can send another a catchable TERM/INT.
  def signals_deliverable?
    !windows?
  end

  def windows?
    Gem.win_platform?
  end

  # Spawn options that give the child its own process group.
  def spawn_options
    windows? ? { new_pgroup: true } : { pgroup: true }
  end

  # Send *signal* to the child's whole group (POSIX), or end its whole process
  # tree (Windows). A child that is already gone is not an error.
  def signal(pid, signal = "KILL")
    if windows?
      system("taskkill", "/T", "/F", "/PID", pid.to_s, out: File::NULL, err: File::NULL)
    else
      Process.kill(signal, -pid)
    end
  rescue Errno::ESRCH, Errno::EPERM
    nil
  end

  # Kill the whole group / tree.
  def kill(pid)
    signal(pid, "KILL")
  end
end
