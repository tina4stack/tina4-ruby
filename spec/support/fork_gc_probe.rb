# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# A parent whose driver hides its socket (fb, tiny_tds) leaks statements, then
# forks children that collect garbage and exit normally (ADR-0074). Run by
# spec/fork_hidden_socket_safety_spec.rb in its own process, so each child
# exits the way a real pre-fork worker does: GC, at_exit hooks, finalizers.
#
# Every round: five failing statements (the fb gem leaks the cursor of each,
# with a live statement), a child that runs a full GC and exits, and three
# parent queries while the child runs. Prints one JSON line:
#   {"rounds":N,"errors":N,"first_errors":{...},"sessions":[...],"bad_exits":N}
# "sessions" are the server session ids the parent saw, first and last: a
# parent whose session was dropped and silently reconnected shows two.
#
#   ruby spec/support/fork_gc_probe.rb <lib dir> <url> <pool|default> <rounds> <engine>
lib, url, pool_arg, rounds_arg, engine = ARGV
$LOAD_PATH.unshift(lib)
require "tina4"
require "json"

SQL = {
  "firebird" => { session: "SELECT CURRENT_CONNECTION AS sid FROM RDB$DATABASE",
                  read: "SELECT RDB$RELATION_NAME AS name FROM RDB$RELATIONS" },
  "mssql" => { session: "SELECT @@SPID AS sid",
               read: "SELECT name FROM sys.objects" }
}.fetch(engine)

pool = pool_arg == "default" ? nil : Integer(pool_arg)
rounds = Integer(rounds_arg)
credentials = %w[username password].to_h do |part|
  value = ENV["TINA4_TEST_#{engine.upcase}_#{part.upcase}"].to_s
  [part.to_sym, value.empty? ? nil : value]
end
db = Tina4::Database.new(url, pool: pool, **credentials)
session = -> { db.fetch_one(SQL[:session]).values.first.to_s }
first_session = session.call

errors = Hash.new(0)
bad_exits = 0
rounds.times do |round|
  5.times do |i|
    db.execute("DROP TRIGGER t4fork_no_such_trigger_#{round}_#{i}")
  rescue StandardError
    nil # the statement failed, as intended: its cursor is now garbage
  end
  pid = fork do
    GC.start(full_mark: true, immediate_sweep: true)
    exit 0 # a real exit: at_exit hooks and finalizers run
  end
  begin
    3.times { db.fetch(SQL[:read], [], limit: 5) }
  rescue StandardError => e
    errors["#{e.class}: #{e.message.lines.first.to_s.strip}"[0, 200]] += 1
  end
  _, status = Process.wait2(pid)
  bad_exits += 1 unless status.success?
end

last_session = begin
  session.call
rescue StandardError => e
  "#{e.class}: #{e.message.lines.first.to_s.strip}"
end
begin
  db.close
rescue StandardError
  nil
end
puts JSON.generate(rounds: rounds, errors: errors.values.sum, first_errors: errors.first(3).to_h,
                   sessions: [first_session, last_session].uniq, bad_exits: bad_exits)
