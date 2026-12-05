# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# Close every Tina4::Database whose SQLite file lives under a directory before
# that directory is removed. Windows cannot delete a file that is still open
# (Errno::EACCES), so a spec that opens throwaway connections inside a
# Dir.mktmpdir block fails at the block's cleanup there. Calling
# SqliteHandles.close_under(dir) in the block's ensure closes exactly the
# connections into that directory (real connections, really closed), and
# nothing else.
module SqliteHandles
  module_function

  def close_under(dir)
    root = File.expand_path(dir).tr("\\", "/").downcase
    ObjectSpace.each_object(Tina4::Database) do |db|
      url = db.instance_variable_get(:@connection_string).to_s.tr("\\", "/").downcase
      next unless url.start_with?("sqlite") && url.include?(root)

      begin
        db.close
      rescue StandardError
        nil # already closed
      end
    end
    close_contexts_under(root)
  end

  # Tina4::Context holds its own SQLite index (.tina4/context.db); a shared
  # one stays open in the process-wide map until it is cleared.
  def close_contexts_under(root)
    return unless defined?(Tina4::Context)

    ObjectSpace.each_object(Tina4::Context) do |context|
      path = context.instance_variable_get(:@path).to_s.tr("\\", "/").downcase
      next unless path.include?(root)

      begin
        context.close
      rescue StandardError
        nil
      end
    end
    shared = Tina4::Context.instance_variable_get(:@shared_contexts)
    shared&.delete_if { |key, _| key.to_s.tr("\\", "/").downcase.include?(root) }
  end
end

# On Windows, every Dir.mktmpdir BLOCK closes the SQLite connections into its
# directory before the directory is removed. Hundreds of specs open
# throwaway SQLite files inside a mktmpdir block; on POSIX an open file can be
# unlinked, on Windows the removal raises Errno::EACCES and fails the example
# for a reason that has nothing to do with what it tests. Test-harness only
# (stdlib Dir, never the framework), and a no-op elsewhere.
module SqliteHandles
  module MktmpdirCloses
    def mktmpdir(*args, **kwargs, &block)
      return super unless block

      super do |dir|
        block.call(dir)
      ensure
        SqliteHandles.close_under(dir)
      end
    end
  end
end
Dir.singleton_class.prepend(SqliteHandles::MktmpdirCloses) if Gem.win_platform?
