# Task: the full rspec suite runs green on Windows

**Outcome:** on Windows 11 (Ruby 3.3.10 x64-mingw-ucrt) `bundle exec rspec` runs the FULL suite to the
end with `TINA4_REQUIRE_SERVICES=1` against the lab services: zero failures, zero un-excused skips, no
hang - and the Linux CI job stays green. Every Windows-only limit left is a machine-readable
`[needs:posix-...]` skip that the Linux CI pass runs. Central tracker (services + the other three
frameworks): `tina4-documentation/plan/v3/windows-test-suites.md`.

## Scope
- [x] `bundle install` works on Windows: rdkafka moved from the gemspec to a skippable Gemfile `:kafka`
      group (`BUNDLE_WITHOUT=kafka`); lockfile gains the `x64-mingw-ucrt` platform
- [x] mysql2 moved out of `:databases` into its own optional `:mysql` group (it needs libmysqlclient,
      which RubyInstaller does not ship), so tiny_tds + redis install on Windows; CI `BUNDLE_WITH`
      becomes `databases:mysql:odbc`
- [x] "missing openapi3_parser" root-caused: unbundled `ruby -S rspec` picks the newest installed
      commonmarker (3.0.0), whose x64-mingw-ucrt binary does not load on Ruby 3.3 ("The specified procedure
      could not be found"); the bundle pins 2.10.0, which loads. Fixed by running under `bundle exec`
- [x] Suite HOME isolated: no spec may write the developer's real `~/.claude/skills`
- [x] `pgroup: true` spawns (28 sites): `ProcessGroup.spawn_options` (`new_pgroup` on Windows) and a
      tree kill (`taskkill /T /F` on Windows, `kill -pid` on POSIX) - `spec/support/process_group.rb`
- [x] Signal-driven specs: Windows cannot deliver TERM/INT to another process -> `[needs:posix-signals]`
- [x] Kafka specs: tagged skips, brokers from `TINA4_TEST_KAFKA_URL` (`spec/support/kafka_live.rb`)
- [x] S3 spec reads the new canonical `TINA4_TEST_S3_URL` (fixture + CI env updated)
- [x] ODBC specs: `[needs:posix-odbc]` on Windows (ruby-odbc segfaults binding parameters)
- [x] Service coordinates read from the canonical `TINA4_TEST_*` names, never a bare default port
      (`TestServices.endpoint`, 20+ spec files; per-framework db index from the `_URL`)
- [x] Framework bugs found on Windows fixed in the framework (and reported for the other three)
- [x] W-php parity list checked: KILL not TERM (done), bind-only probe (done), shell strings (done),
      PATHEXT which (done), bind beside a Windows listener (done), dev secret replace-while-open (N/A:
      Ruby rewrites the secret file in place under flock, it never replaces it)
- [x] W-python parity: the boot probe tests the server's own host (done)
- [ ] Host prerequisites the maintainer must approve: Windows Developer Mode (symlinks), MariaDB
      Connector/C (mysql2), Firebird client (fb), the codeql CLI (`tina4 codeql`)
- [ ] Full suite against the lab services with `TINA4_REQUIRE_SERVICES=1`

## Failure classes (by cause)
| Cause | Symptom | Fix |
|-------|---------|-----|
| rdkafka cannot compile librdkafka (mklove) on Windows; its FFI bindings assume a Unix libc | `bundle install` aborts, nothing runs | `:kafka` group + `[needs:posix-rdkafka]` |
| unbundled run picks commonmarker 3.0.0 (broken x64-mingw-ucrt binary) | openapi3_parser "missing" | run under `bundle exec` |
| `spawn(pgroup: true)` / `Process.kill(sig, -pid)` | ArgumentError / EINVAL in every server-spawning spec | `ProcessGroup` helper |
| Windows has no TERM/INT for another process | graceful-shutdown specs | `[needs:posix-signals]` |
| specs dial default ports / read non-canonical names | lab services unreachable (or a foreign listener answers) | `TestServices.endpoint` + canonical names |
| ruby-odbc 0.999993 segfaults on 64-bit Windows | rspec process dies | `[needs:posix-odbc]` |
| framework: netstat substring, TERM, getpgrp | port takeover broken on Windows | fixed (82c006a) |
| framework: `which x > /dev/null` | AI installer never finds mdview/pip | fixed (65d0208) |
| framework: backtick + `2>/dev/null` + Shellwords | dev-admin git/test/deps broken on Windows; gem name not passed as data | fixed (5df9c3c) |
| spec suite wrote the real `~/.claude/skills` | user's skills overwritten | fixed (73a61bd) |
| framework: boot probe listened then closed; Windows binds beside another listener | early clients dropped; server shares a held port | fixed (0d5ef12, 051767c) |
| SQLite file still open when a spec removes its temp dir | Errno::EACCES on Windows | close first (1e4b715, 368a9b5) |
| text-mode File.write stores CRLF on Windows | byte comparisons fail | binwrite (1e4b715) |
| no `ps`, no `fork` on Windows | Integer("") / NotImplementedError | tasklist, thread (1e4b715, 368a9b5) |
| a closed loopback port times out instead of refusing (Windows) | refusal assertions | accept ETIMEDOUT / `[needs:posix-fast-refusal]` |
| Developer Mode off: `File.symlink` EACCES | symlink-security specs fail | maintainer to enable Developer Mode |
| no libmysqlclient / fbclient on the host | mysql2 / fb absent, MySQL + Firebird specs fail | maintainer to approve the client installs |

## Parity
| Fix | Python | PHP | Ruby | Node |
|-----|--------|-----|------|------|
| suite HOME sandbox (skills installer writes Dir.home) | W-python | W-php | ✅ | W-node |
| port takeover: exact netstat local-port match | W-python (found it) | W-php | ✅ | ? |
| dev-admin shell-free git/bundler | ? | W-php (shell strings) | ✅ | ? |
| bind-only probe / no bind beside a listener | W-python (own host) | W-php | ✅ | ? |

## Tests (real, no mocks)
- [x] `spec/spec_home_isolation_spec.rb`: real installer, default targets; mutation (drop the HOME
      assignment) -> 2 failures and the skills land in the outer HOME
- [x] `spec/port_takeover_contract_spec.rb` now runs on Windows + neighbour-port regression; mutations:
      substring match -> 1 fails, TERM -> 1 fails, unguarded getpgrp -> 3 fail
- [x] `spec/executable_path_spec.rb`: mutation (shell probe back) -> the mdview example fails on Windows
- [x] `spec/dev_admin_shell_free_spec.rb`: mutation (previous dev_admin.rb) -> 2 fail on Windows
- [x] `spec/port_probe_spec.rb`: mutations (no listen guard -> 2 fail; no wildcard probe -> 2 fail)
- [x] `spec/serve_stale_holder_own_host_spec.rb`: mutation (0.0.0.0 probe) fails 3/3; current 14/15
      green - one unexplained failure, being watched
- [x] `spec/response_file_traversal_spec.rb`: containment mutation -> the declared-root example fails

## Bugs
- [x] A full rspec run wrote the release-tag skills over the developer's real `~/.claude/skills`
- [x] Port takeover on Windows: substring netstat match, TERM (EINVAL), getpgrp (NotImplementedError)
- [x] AI installer: `which x > /dev/null` never true on Windows
- [x] dev-admin: backtick shell strings broken on Windows; request-supplied gem name not passed as data

## Commits
- 73a61bd  test: give the suite its own HOME so no spec writes ~/.claude/skills
- 82c006a  fix: Windows port takeover - exact local-port match, KILL, no getpgrp
- 65d0208  fix: AI installer finds mdview and pip on Windows
- 5df9c3c  fix: dev-admin runs git and bundler as argument vectors, not shell strings
- 0d5ef12  fix: bind-only port probes, and no bind beside a Windows listener
- d5af1a0  build: bundle install works on Windows (rdkafka and mysql2 in their own groups)
- de938c1  test: portable process groups for server-spawning specs; tag signal-only cases
- 95c846c  test: live specs read the canonical TINA4_TEST_* coordinates
- 32bbf26  test: tag the live ODBC specs [needs:posix-odbc] on Windows
- 1e4b715  test: Windows portability in four specs (open SQLite files, CRLF, ps, /etc/passwd)
- 051767c  fix: the boot-time free-port probe tests the server's own host
- 368a9b5  test: more Windows portability (open SQLite files, no fork, closed ports, Kafka)

## Status: In Progress
