# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

require "json"
require "fileutils"
require "digest"
require "securerandom"

module Tina4
  module SessionHandlers
    class FileHandler
      # TINA4_SESSION_PATH selects the session directory, with the SAME
      # precedence the other three frameworks use: an explicit option wins, then
      # the environment, then "data/sessions".
      #
      # Ruby read NO env var here and hard-defaulted to <cwd>/sessions, so it
      # drifted on BOTH halves of ADR-0024: the documented variable did nothing
      # (example/.env.example has advertised "TINA4_SESSION_PATH=data/sessions"
      # the whole time), and the default location differed from Python
      # (session/__init__.py FileSessionHandler), PHP (Session.php:128) and Node
      # (session.ts:184) - all three of which resolve
      # `path || TINA4_SESSION_PATH || "data/sessions"`. Pointing the file
      # backend at a mounted volume worked in three frameworks and was silently
      # ignored in the fourth, which is the exact "one env var and nothing else"
      # promise ADR-0024 makes.
      #
      # The default stays RELATIVE, exactly as the other three leave it, so all
      # four resolve the same path against the same working directory.
      def initialize(options = {})
        @dir = options[:dir] || ENV["TINA4_SESSION_PATH"] || File.join("data", "sessions")
        # TINA4_SESSION_TTL is the ONE session-lifetime variable, and it must
        # reach EVERY backend (ADR-0024). This used to be a hard-coded 86400,
        # so an operator setting a 15-minute session got 24 hours here and got
        # it right only on memcached - the one handler that read the variable.
        # 3600 is the default in Python (the master), PHP and Node.
        @ttl = (options[:ttl] || Tina4::Session.configured_ttl).to_i
        FileUtils.mkdir_p(@dir)
      end

      def read(session_id)
        path = session_path(session_id)
        return nil if !File.exist?(path) || File.exist?(ended_marker(path))

        stored = JSON.parse(retrying { File.read(path) })
        if expired?(stored, path)
          File.delete(path)
          return nil
        end

        unwrap(stored)
      rescue JSON::ParserError
        nil
      end

      # Write session data.
      #
      # The ttl is consumed HERE, at write time, and baked into an ABSOLUTE
      # deadline stored beside the payload, so nothing at read time needs to know
      # what the ttl was. That is what makes a per-call ttl durable: a reader with
      # a different ttl can no longer judge someone else's record.
      #
      # A ttl of 0 (or negative) means NEVER EXPIRES, matching the Python master,
      # Node, and every mainstream implementation measured. It previously fell
      # through to the mtime comparison, where `mtime + 0 < Time.now` made ttl: 0
      # mean "expire immediately" - the opposite meaning, and the only backend in
      # any of the four frameworks that read it that way.
      #
      # @param session_id [String] the session id
      # @param data [Hash] the payload to store
      # @param ttl [Integer] per-call lifetime in seconds; 0 uses the handler default
      def write(session_id, data, ttl = 0)
        path = session_path(session_id)
        remove_file(ended_marker(path))
        store(path, data, ttl)
      end

      # Write a record only if it is still there: false when another request
      # logged out or regenerated, so this write does not bring the session back.
      #
      # #destroy leaves its marker BEFORE it removes the record. So a rename that
      # landed after the removal always finds the marker here, and one that landed
      # before it was removed with the record.
      def update(session_id, data, ttl = 0)
        path = session_path(session_id)
        marker = ended_marker(path)
        return false if File.exist?(marker) || !File.exist?(path)

        store(path, data, ttl)
        return true unless File.exist?(marker)

        remove_file(path)
        false
      end

      def destroy(session_id)
        path = session_path(session_id)
        return unless File.exist?(path)

        begin
          File.write(ended_marker(path), "")
        ensure
          remove_file(path)
        end
      end

      def cleanup
        sweep
      end

      # Garbage-collect expired sessions. Matches the Python interface.
      # @param max_age [Integer] accepted for interface parity; expiry is absolute
      #   and already baked into the stored deadline, so it is used only for legacy
      #   records that carry no deadline of their own.
      def gc(max_age = nil)
        sweep(max_age)
      end

      private

      # On Windows a record cannot be opened while a save renames its
      # replacement into place, and the rename is refused while the record is
      # open. Either is tried again this many times, 10 ms apart, before the
      # error is reported. POSIX has neither window.
      WINDOWS_RETRIES = Gem.win_platform? ? 99 : 0

      # How long #gc leaves the marker of an ended session on disk: it only has
      # to outlast a save that was already writing.
      ENDED_MARKER_SECONDS = 3600

      # The marker #destroy leaves beside a record. A save that was already
      # renaming its file into place finds it and takes the record away again.
      def ended_marker(path)
        File.join(File.dirname(path), "ended_#{File.basename(path)}")
      end

      def remove_file(path)
        retrying { File.delete(path) }
      rescue Errno::ENOENT
        nil # already gone
      end

      def retrying
        attempts = 0
        begin
          yield
        rescue Errno::EACCES
          attempts += 1
          raise if attempts > WINDOWS_RETRIES

          sleep 0.01
          retry
        end
      end

      # Write a record to +path+ whole or not at all: to a temporary file beside it,
      # then renamed over it. A request reading the session while another saves
      # it sees the old record or the new one, never a half-written file, which
      # read as no session at all and ended the session for that request. A
      # record the operator made read-only is still refused, as the in-place
      # write refused it: the rename alone would replace it.
      def store(path, data, ttl)
        retrying { File.open(path, "r+").close } if File.exist?(path)
        effective_ttl = ttl.to_i.positive? ? ttl.to_i : @ttl
        expires_at = effective_ttl.positive? ? Time.now.to_f + effective_ttl : 0.0
        tmp = "#{path}.#{SecureRandom.hex(6)}.tmp"
        File.write(tmp, JSON.generate({ "_data" => data, "_expires" => expires_at }))
        begin
          retrying { File.rename(tmp, path) }
        ensure
          File.delete(tmp) if File.exist?(tmp)
        end
      end

      # Delete every genuinely-expired record. An absent or zero deadline means
      # never expires, so such a record is never a sweep candidate.
      def sweep(max_age = nil)
        return unless Dir.exist?(@dir)

        Dir.glob(File.join(@dir, "{,ended_}sess_*")).each do |file|
          if File.basename(file).start_with?("ended_")
            File.delete(file) if Time.now - File.mtime(file) > ENDED_MARKER_SECONDS
            next
          end
          stored = begin
            JSON.parse(File.read(file))
          rescue JSON::ParserError
            nil
          end
          File.delete(file) if stored && expired?(stored, file, max_age)
        rescue StandardError
          # Corrupt or locked file - skip
        end
      end

      # Decide whether a stored record has expired.
      #
      # THE CONTRACT: an ABSENT or ZERO deadline means "never expires". It is
      # guarded OUT of the comparison, never fed INTO it. Verified against real
      # mainstream implementations - PHP's native files handler, express-session,
      # Django, Laravel, connect-redis and connect-mongo - none of which deletes a
      # record carrying no expiry.
      #
      # A LEGACY record (a bare payload written before the envelope existed) has no
      # deadline of its own, so it keeps the original mtime comparison. Without
      # that fallback every already-stored session would become immortal on
      # upgrade, which trades data loss for a security bug.
      def expired?(stored, path, max_age = nil)
        if stored.is_a?(Hash) && stored.key?("_expires")
          expires_at = stored["_expires"].to_f
          return expires_at.positive? && expires_at < Time.now.to_f
        end

        lifetime = (max_age || @ttl).to_i
        lifetime.positive? && File.mtime(path) + lifetime < Time.now
      end

      # Return the caller's payload. A legacy bare payload is returned as-is, so a
      # record written by an older version still reads correctly.
      def unwrap(stored)
        return stored["_data"] if stored.is_a?(Hash) && stored.key?("_expires")

        stored
      end

      # SHA-256 of the id. A session id can therefore never become a path
      # component, AND two distinct ids can never collide.
      #
      # The previous gsub(/[^a-zA-Z0-9_-]/, "") was traversal-safe but LOSSY: it
      # collapsed "a/b" and "ab" onto the same sess_ab.json, so two different
      # sessions shared one record and one user's data surfaced under another
      # user's id. Parity with the Python master's FileSessionHandler._file
      # (hashlib.sha256(session_id.encode()).hexdigest()).
      #
      # The sess_ prefix is kept deliberately so #cleanup and #gc keep matching
      # with their Dir.glob("sess_*").
      def session_path(session_id)
        File.join(@dir, "sess_#{Digest::SHA256.hexdigest(session_id.to_s)}.json")
      end
    end
  end
end
