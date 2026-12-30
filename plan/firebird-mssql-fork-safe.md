# Task: Firebird and SQL Server connections are fork-safe (ADR-0074)

**Outcome:** a forked child never speaks on its parent's Firebird or SQL Server
session, though the `fb` gem and tiny_tds hide their socket.

## Scope
- [x] Read the ADR-0074 fork guard (`Database.after_fork_in_child`, `leave_inherited`) and the MySQL / PostgreSQL `leave_after_fork!`
- [x] Read the fb gem leak measurement (`.wip-fb-gem-upstream/fork_gc.rb`, `PR-DRAFT.md`)
- [x] `Tina4::InheritedSockets`: record the sockets a connect opened (before/after diff, peer = host:port), point them at /dev/null in the child, skip a reused descriptor; no-op without fork
- [x] Firebird driver: record in `open_connection` (reconnects re-record), `leave_after_fork!`, forget on `close`
- [x] Firebird driver: drop the cursor a failed `Connection#execute` leaks (`run_statement` / `drop_leaked_cursors`)
- [x] SQL Server driver: record around `TinyTds::Client.new`, `leave_after_fork!`, forget on `close`
- [x] CI: real Firebird 5.0.2 (client 4.0.6) and SQL Server 2022 numbers, base vs head vs mutations
- [x] Other frameworks: Python, PHP and Node checked (report only, see Bugs)

## Parity
| Fork guard for a driver that hides its socket | Python | PHP | Ruby | Node |
|---|---|---|---|---|
| Firebird | generic hold-forever, no socket guard | pid check + hold; SIGKILL request child | this PR | n/a (no fork of a live process) |
| SQL Server | generic hold-forever, no socket guard | pid check + hold; SIGKILL request child | this PR | n/a |

## Tests (written first, real - no mocks)
- [x] `spec/fork_hidden_socket_safety_spec.rb` Firebird pool 0 / default: 200 rounds of leaked statements + child GC + normal exit; the parent's queries all succeed on the session it opened, children exit 0 and hold no server socket (real Firebird 5.0.2, CI `firebird` job)
- [x] the same on SQL Server 2022 (CI `test` job, Ruby 3.2 and 4.0)
- [x] `Tina4::InheritedSockets`: records only this connection's socket; a child's writes never reach the server; a reused descriptor is left alone (real TCPServer)
- [x] Mutations: `leave_after_fork!` a no-op, record no fds, no cursor drop: each red on real Firebird; leave no-op / record nothing red on SQL Server; four helper mutations red (WSL Ruby 3.2.3)

## Bugs
- [x] Firebird: a forked child's GC and exit spoke on the parent's attachment (base: 600 silent reconnects in 200 rounds, or exit 134)
- [x] Firebird: a child freeing a leaked cursor on a /dev/null socket segfaulted at exit (fbclient 4.0.6) - fixed by dropping the cursor at once
- [x] SQL Server: the child held the parent's socket (200/200); no parent harm measured
- [ ] Not Ruby: PHP pool workers (`Server.php` `cleanup(); exit(0)`), `ServiceRunner` children and request children that die by fatal error or `exit()` can still close an inherited Firebird / SQL Server link (`FirebirdAdapter::__destruct`, `App::closeDatabase`) - for the PHP owner
- [ ] Not Ruby: Python holds inherited adapters forever but has no socket guard; what libfbclient / FreeTDS do at child exit is unmeasured there
- [ ] Upstream: the fb gem should drop the cursor when execute raises (`.wip-fb-gem-upstream/PR-DRAFT.md`); `drop_leaked_cursors` can go once a fixed release is the floor

## Commits
- d78a0f5  database: keep forked children off Firebird and SQL Server sessions
- 4262c19  ci: run the fork-safety cases on Firebird, with temporary evidence steps
- 90b5b93  spec: bound the fork GC probe and check the child holds no server socket
- bf92481  spec: let the fork GC probe vary leaks and the child's exit
- e13b481  firebird: drop the cursor a failed execute leaks
- (next)   ci: drop the temporary fork evidence steps

## Status: Complete
