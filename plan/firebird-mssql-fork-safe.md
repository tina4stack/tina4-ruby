# Task: Firebird and SQL Server connections are fork-safe (ADR-0074)

**Outcome:** a forked child never speaks on its parent's Firebird or SQL Server
session, though the `fb` gem and tiny_tds hide their socket.

## Scope
- [x] Read the ADR-0074 fork guard (`Database.after_fork_in_child`, `leave_inherited`) and the MySQL / PostgreSQL `leave_after_fork!`
- [x] Read the fb gem leak measurement (`.wip-fb-gem-upstream/fork_gc.rb`, `PR-DRAFT.md`)
- [x] `Tina4::InheritedSockets`: record the sockets a connect opened (before/after diff, peer = host:port), point them at /dev/null in the child, skip a reused descriptor; no-op without fork
- [x] Firebird driver: record in `open_connection` (reconnects re-record), `leave_after_fork!`, forget on `close`
- [x] SQL Server driver: the same around `TinyTds::Client.new`
- [ ] CI: real Firebird 5 and SQL Server 2022 numbers, base vs head vs mutations
- [ ] Other frameworks: note how Python, PHP and Node handle fork for Firebird / SQL Server

## Parity
| Fork guard for a driver that hides its socket | Python | PHP | Ruby | Node |
|---|---|---|---|---|
| Firebird | see report | see report | this PR | see report |
| SQL Server | see report | see report | this PR | see report |

## Tests (written first, real - no mocks)
- [ ] `spec/fork_hidden_socket_safety_spec.rb` Firebird pool 0 / default: 200 rounds of leaked statements + child GC + normal exit, the parent's queries all succeed on the session it opened (real Firebird 5, CI `firebird` job)
- [ ] the same on SQL Server (real SQL Server 2022, CI `test` job)
- [x] `Tina4::InheritedSockets`: records only this connection's socket; a child's writes never reach the server; a reused descriptor is left alone (real TCPServer; four mutations each red, WSL Ruby 3.2.3)

## Bugs
- [ ] Firebird: a forked child's GC and exit spoke on the parent's attachment
- [ ] SQL Server: the same gap (no `leave_after_fork!`)

## Commits

## Status: In Progress
