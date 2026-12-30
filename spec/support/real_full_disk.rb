# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.


require "tmpdir"
require "fileutils"

# ── A genuinely FULL filesystem — no simulated write failures ─────────────────
#
# Replaces `allow(@file_logger).to receive(:<<).and_raise(IOError.new("disk
# full"))`. That stub proved Tina4::Log re-raises when something raises IOError
# from #<<; it could not prove anything about a real disk-full condition,
# because it bypassed the entire real write path.
#
# This mounts a REAL, tiny, disposable filesystem, fills it for real, and lets
# the real OS raise Errno::ENOSPC. Everything is torn down in an ensure block.
#
# Skips LOUDLY (naming the mechanism) when a ram disk cannot be created, rather
# than silently degrading to a stub.
module RealFullDisk
  # Yields a path on a REAL filesystem that has just enough room for the block's
  # setup, then can be filled to a genuine ENOSPC via the passed filler lambda.
  #
  #   with_real_tiny_filesystem do |dir, fill_it|
  #     Tina4::Log.configure(dir)   # opens the real log while space remains
  #     fill_it.call               # real ENOSPC territory from here on
  #     Tina4::Log.info("boom")
  #   end
  def with_real_tiny_filesystem(volume_name: "TINA4RAMTEST", blocks: 2048)
    return with_real_tiny_tmpfs(blocks: blocks) { |dir, fill| yield dir, fill } if linux?

    unless RUBY_PLATFORM.include?("darwin")
      skip "[needs:os=darwin-or-linux] real full-filesystem test needs a disposable ram disk; " \
           "neither the macOS hdiutil path nor the Linux tmpfs path applies " \
           "to #{RUBY_PLATFORM}"
    end

    dev = `hdiutil attach -nomount ram://#{blocks} 2>/dev/null`.strip
    if dev.empty?
      skip "[needs:ramdisk] could not attach a ram disk via `hdiutil attach -nomount ram://#{blocks}` — " \
           "cannot produce a real ENOSPC, and simulating one is not permitted"
    end

    mount_point = "/Volumes/#{volume_name}"
    erase = `diskutil eraseVolume HFS+ #{volume_name} #{dev} 2>&1`
    unless File.directory?(mount_point)
      `hdiutil detach #{dev} -force >/dev/null 2>&1`
      skip "[needs:ramdisk] could not format/mount the ram disk at #{mount_point}: #{erase.lines.last.to_s.strip}"
    end

    # Fills the REAL filesystem until the REAL kernel refuses another byte.
    filler = lambda do
      path = File.join(mount_point, "filler.bin")
      begin
        File.open(path, "wb") do |f|
          10_000.times { f.write("x" * 8192); f.flush }
        end
      rescue Errno::ENOSPC, Errno::EDQUOT, IOError
        # Expected: the filesystem is now genuinely full.
      end
    end

    yield mount_point, filler
  ensure
    if dev && !dev.empty?
      `diskutil unmount force #{dev} >/dev/null 2>&1`
      `hdiutil detach #{dev} -force >/dev/null 2>&1`
    end
  end

  def linux?
    RUBY_PLATFORM.include?("linux")
  end

  # The Linux half of the same idea: a size-capped tmpfs is a REAL filesystem
  # that the REAL kernel will refuse to write past, so ENOSPC is genuine and
  # nothing is simulated. This is what the old skip message told the reader to
  # do ("On Linux CI mount a size-capped tmpfs and pass its path instead") --
  # writing it means the two log-strict examples actually RUN on the Linux lab
  # and CI boxes where the full suite lives, instead of reporting green pending.
  #
  # Needs privilege to mount. When that is missing we still skip LOUDLY, naming
  # the mechanism -- never degrading to a stub.
  def with_real_tiny_tmpfs(blocks: 2048)
    kib = [(blocks * 512) / 1024, 256].max   # hdiutil counts 512-byte blocks
    mount_point = Dir.mktmpdir("tina4-tmpfs")
    # uid/gid/mode: a tmpfs mounted through sudo would otherwise belong to root,
    # and the unprivileged suite could not write to it at all.
    options = "size=#{kib}k,uid=#{Process.uid},gid=#{Process.gid},mode=0700"
    mount = ["mount", "-t", "tmpfs", "-o", options, "tmpfs", mount_point]
    # Root mounts directly. Anyone else tries passwordless sudo (`-n` never
    # prompts): the GitHub runner user has it, which is how CI runs these
    # examples instead of leaving them pending. `umount` below follows suit.
    use_sudo = !Process.uid.zero?
    mounted = if use_sudo
                system("sudo", "-n", *mount, out: File::NULL, err: File::NULL)
              else
                system(*mount, out: File::NULL, err: File::NULL)
              end

    unless mounted
      FileUtils.remove_entry(mount_point) rescue nil
      skip "[needs:cap-sys-admin] could not mount a size-capped tmpfs at #{mount_point} " \
           "(`mount -t tmpfs -o size=#{kib}k`, directly as root or through `sudo -n`) -- " \
           "needs root, CAP_SYS_ADMIN or passwordless sudo; " \
           "cannot produce a real ENOSPC, and simulating one is not permitted"
    end

    filler = lambda do
      path = File.join(mount_point, "filler.bin")
      begin
        File.open(path, "wb") do |f|
          10_000.times { f.write("x" * 8192); f.flush }
        end
      rescue Errno::ENOSPC, Errno::EDQUOT, IOError
        # Expected: the filesystem is now genuinely full.
      end
    end

    begin
      yield mount_point, filler
    ensure
      umount = ["umount", "-l", mount_point]
      umount.unshift("sudo", "-n") if use_sudo
      system(*umount, out: File::NULL, err: File::NULL)
      FileUtils.remove_entry(mount_point) rescue nil
    end
  end
end

RSpec.configure do |config|
  config.include RealFullDisk
end
