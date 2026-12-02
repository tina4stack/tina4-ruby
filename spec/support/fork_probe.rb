# frozen_string_literal: true
# Copyright (c) 2026 Code Infinity
# SPDX-License-Identifier: MPL-2.0
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# A parent that opens and uses a database, then forks (ADR-0074). Run by
# spec/fork_connection_safety_spec.rb in its own process, so the child exits
# the way a real pre-fork worker does (Kernel#exit, at_exit and finalizers),
# not inside RSpec. Prints one JSON line:
#   {"child":"ok"|"<error>","rows":[...],"parent_after":"ok"|"<error>"}
#
#   ruby spec/support/fork_probe.rb <lib dir> <url> <pool|default> <table>
lib, url, pool_arg, table = ARGV
$LOAD_PATH.unshift(lib)
require "tina4"
require "json"

pool = pool_arg == "default" ? nil : Integer(pool_arg)
db = Tina4::Database.new(url, pool: pool)
db.fetch_one("SELECT COUNT(*) AS n FROM #{table}") # the parent opens and USES it
db.start_transaction
db.execute("INSERT INTO #{table} (note) VALUES (?)", ["parent, rolled back"])

reader, writer = IO.pipe
pid = fork do
  reader.close
  outcome = begin
    db.execute("INSERT INTO #{table} (note) VALUES (?)", ["child, committed"])
    db.commit
    "ok"
  rescue StandardError => e
    "#{e.class}: #{e.message}"
  end
  writer.write(outcome[0, 500])
  writer.close
  GC.start
  exit 0 # a real exit: at_exit hooks and finalizers run
end
writer.close
child = reader.read.to_s
reader.close
Process.wait(pid)
db.rollback

parent_after = begin
  db.fetch_one("SELECT 1 AS one")
  "ok"
rescue StandardError => e
  "#{e.class}: #{e.message}"
end
witness = Tina4::Database.new(url, pool: 0)
rows = witness.fetch("SELECT note FROM #{table} ORDER BY id", [], limit: 100).records.map { |r| r[:note] }
witness.close
db.close
puts JSON.generate(child: child.empty? ? "no report" : child, rows: rows, parent_after: parent_after)
