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
#   {"rounds":N,"errors":N,"first_errors":{...},"sessions":[...],"bad_exits":N,
#    "parent_server_sockets":N,"child_server_sockets":N}
# "sessions" are the server session ids the parent saw, first and last: a
# parent whose session was dropped and silently reconnected shows two.
# "child_server_sockets" counts, over every round, the sockets to the database
# server a child could still write on; the child opens none of its own, so
# each one is the parent's. "parent_server_sockets" is what the parent holds,
# so a zero in the child is not a probe that found nothing anywhere.
#
#   ruby spec/support/fork_gc_probe.rb <lib dir> <url> <pool|default> <rounds> <engine> [leaks] [exit|exit!]
# leaks: failing statements a round (default 5); exit!: the child skips at_exit
# hooks and finalizers (default exit, as a real worker does).
lib, url, pool_arg, rounds_arg, engine, leaks_arg, exit_arg = ARGV
leaks = Integer(leaks_arg || 5)
hard_exit = exit_arg == "exit!"
$LOAD_PATH.unshift(lib)
require "tina4"
require "json"
require "socket"
require "uri"

# The descriptors of this process's sockets connected to the server's port,
# found from the process's own descriptor list (not through Tina4's helper).
def server_socket_count(port)
  dir = %w[/proc/self/fd /dev/fd].find { |path| File.directory?(path) }
  Dir.children(dir).count do |name|
    fd = Integer(name, exception: false)
    next false if fd.nil?

    sock = Socket.for_fd(fd)
    sock.autoclose = false
    peer = sock.remote_address
    peer.ip? && peer.ip_port == port
  rescue StandardError
    false
  end
end

SQL = {
  "firebird" => { session: "SELECT CURRENT_CONNECTION AS sid FROM RDB$DATABASE",
                  read: "SELECT RDB$RELATION_NAME AS name FROM RDB$RELATIONS", port: 3050 },
  "mssql" => { session: "SELECT @@SPID AS sid",
               read: "SELECT name FROM sys.objects", port: 1433 }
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
port = (URI.parse(url).port rescue nil) || SQL[:port]
parent_server_sockets = server_socket_count(port)

errors = Hash.new(0)
bad_exits = 0
child_server_sockets = 0
rounds.times do |round|
  leaks.times do |i|
    db.execute("DROP TRIGGER t4fork_no_such_trigger_#{round}_#{i}")
  rescue StandardError
    nil # the statement failed, as intended: its cursor is now garbage
  end
  reader, writer = IO.pipe
  pid = fork do
    reader.close
    writer.write(server_socket_count(port).to_s)
    writer.close
    GC.start(full_mark: true, immediate_sweep: true)
    exit!(0) if hard_exit
    exit 0 # a real exit: at_exit hooks and finalizers run
  end
  writer.close
  begin
    3.times { db.fetch(SQL[:read], [], limit: 5) }
  rescue StandardError => e
    errors["#{e.class}: #{e.message.lines.first.to_s.strip}"[0, 200]] += 1
  end
  child_server_sockets += reader.read.to_i
  reader.close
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
                   sessions: [first_session, last_session].uniq, bad_exits: bad_exits,
                   parent_server_sockets: parent_server_sockets, child_server_sockets: child_server_sockets)
