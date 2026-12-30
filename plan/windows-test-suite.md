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
- [ ] Host prerequisites the maintainer must approve (blocking the Windows green): Windows Developer Mode (symlinks), MariaDB
      Connector/C (mysql2), Firebird client (fb), the codeql CLI (`tina4 codeql`)
- [ ] Full suite against the lab services with `TINA4_REQUIRE_SERVICES=1` - NOT green yet, blocked on host
      prerequisites (below). Measured at 4cc4745 (code = HEAD 0f51660 minus a behaviour-neutral refactor),
      Windows 11 / Ruby 3.3.10 / lab: 9485 examples, 131 failures, 149 pending, 57m58s. Failures: 52 mysql2
      absent, 46 fb absent, 29 symlink EACCES (Developer Mode off), 2 session-engines (mysql), 2 timing under
      8 parallel suites (docs search 52.7ms vs 50ms budget - 30ms isolated; pg pool 0.61s vs 0.6s - passes
      isolated). Gate violations: only the MySQL/Firebird skips (driver absent).
- [x] With the Firebird 5.0.4 and MariaDB 11.8.10 client libraries (below), run9 at 226e925, Windows 11 /
      Ruby 3.3.10 / lab, `TINA4_REQUIRE_SERVICES=1`, HOME isolated: **9642 examples, 29 failures, 102
      pending, 64m01s**. All 29 failures are `File.symlink` EACCES (Developer Mode off). All 102 pending carry
      excused platform tags; the require-services gate reported no violation. Every MySQL and Firebird
      spec ran against the lab.
- [x] Linux CI at 0f51660: 9508 examples, 0 failures, 109 pending (ruby 3.x and 4.0); all 14 checks pass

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
| Windows Ruby 3.3: IO#write(a, "") sends nothing | MQTT ping / keepalive | framework fix (7e5e3f5) |
| Windows Ruby 3.3: close does not wake getbyte on a non-blocking socket | WS disconnect hangs | framework fix (2a29eb1) |
| net-http 0.4.1 blocking connect on Windows | 0.2s connect bound fires at ~2s | ceiling 3.0s on Windows |
| no PTY on Windows | logger tty half | `[needs:posix-pty]` |
| memcached clock in the Docker VM drifts (-118s) | absolute exptime to the second | framework fix (2026-12-30): the expiry is stamped on memcached's own clock, so the spec runs with no skip |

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
- [x] Out-of-range listen port bound modulo 65536 on Windows (be7f548)
- [x] MQTT bodiless packets (PINGREQ) never sent on Windows: IO#write(a, "") sends nothing (7e5e3f5)
- [x] Bolt handshake offered 4.4 only; Memgraph 2.21 refuses it (e788f24, not Windows-specific)
- [x] WebSocket close hung on Windows (reader in getbyte on a non-blocking socket) (2a29eb1)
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
- be7f548  fix: refuse a listen port above 65535 instead of binding it modulo 65536
- 1a87da3  test: on Windows every Dir.mktmpdir block closes its SQLite connections first
- 7279b02  test: queue invariants tag their Kafka leg [needs:posix-rdkafka] on Windows
- 170b292  test: Firebird watchdog without fork; symlink guard checks the committed mode
- 3e09dca  test: memcached absolute-exptime checks measure the server clock first; docker argv
- 071f5e0  Merge origin/v3 into fix/windows-test-suite
- eb356e5  test: stream connect-timeout ceiling allows Windows' blocking connect
- 7e5e3f5  fix: MQTT PINGREQ and other bodiless packets reach the broker on Windows
- 84d8f06  test: logger ANSI contract runs its non-tty half on Windows, tags the PTY half
- e788f24  fix: Bolt handshake offers 4.4, 4.3, 4.1 and 4.0, so Memgraph 2.21 connects
- 909ab17  test: the dual-port wire spec picks a base port whose AI port is legal
- 1f4bb0f  test: Windows recording launcher for the browser spec; close Context indexes too
- 2a29eb1  fix: closing a WebSocket connection no longer hangs on Windows
- ced7308  test: Windows portability (absolute paths, git lookup, CRLF, POSIX-mode tags)
- 4cc4745  plan: windows-test-suite - run7 classification and the new fixes
- 8c988ea  build: review the x64-mingw-ucrt lock entries in the licence inventory
- 0f51660  refactor: Windows frame wait in its own method (metrics gate)

## Machine changes made by this work (C:/Ruby33-x64, shared Ruby install)
Gems W-ruby installed (bundle install with the :databases, :odbc and :nats groups), from the
bundle logs and the specification timestamps (2026-12-04):
- redis 5.4.1 (22:45:54)
- concurrent-ruby 1.3.8 (22:45:54, nats-pure dependency)
- nats-pure 2.6.0 (22:45:56)
- tiny_tds 3.4.0 x64-mingw-ucrt (22:45:57)
- ruby-odbc 0.999993 (23:20:07, native extension built locally)

To remove: `gem uninstall redis -v 5.4.1; gem uninstall nats-pure -v 2.6.0; gem uninstall concurrent-ruby -v 1.3.8;
gem uninstall tiny_tds -v 3.4.0 --platform x64-mingw-ucrt; gem uninstall ruby-odbc -v 0.999993` (check that no
other project's bundle uses them first).

Left behind, not registered as installed gems:
- `gems/mysql2-0.5.7/` and `extensions/x64-mingw-ucrt/3.3.0/mysql2-0.5.7/` (22:46): the unpacked source and
  build logs from the failed mysql2 native build (no libmysqlclient). No gemspec, so `gem list` does not
  show it. Safe to delete both directories. (`cache/mysql2-0.5.7.gem` predates this work: 2026-03-13.)
- rdkafka 0.29.2: installed once against a locally built librdkafka, then `gem uninstall`ed (removed).
  The rdkafka 0.29.0 / 0.31.0 directories there predate this work.

### Database client libraries (owner-approved 2026-12-05; downloaded by the coordinator, unpacked here only)
| Library | Source | Size / sha256 (verified against the published digest) | Unpacked to |
|---|---|---|---|
| Firebird 5.0.4.1812 client | GitHub FirebirdSQL/firebird release v5.0.4, `Firebird-5.0.4.1812-0-windows-x64.zip` | 25,206,603 B / `01e844fce4d5f53272a76205dbc3a1ba4b782ab8e8eadcd808cdbccd9ce13b72` (= release asset digest) | `scratchpad/winsuite/W-ruby/firebird-client/` (whole zip; only `fbclient.dll` + `include/` are used; nothing run, no service, no registry) |
| MariaDB 11.8.10 client (libmariadb) | `mariadb-11.8.10-winx64.zip` (MariaDB Server zip, downloads.mariadb.org) | 99,027,722 B / `05d04b46763ea3dc9111bfc82dc061e0a158c682a73d31ba34b13f2653c88d17` (= MariaDB REST API checksum) | `scratchpad/winsuite/W-ruby/mariadb-client/mariadb-11.8.10-winx64/`: only `lib/libmariadb.dll`, `lib/libmariadb.lib`, the 6 client auth plugins in `lib/plugin/`, `include/mysql/*`; `lib/mysqlclient.lib` is a copy of `libmariadb.lib` so mysql2's `have_library('mysqlclient')` links against it |

Gems built against them (into C:/Ruby33-x64, like the other dev gems): `fb 0.10.0`, `mysql2 0.5.7`
(this replaces the earlier failed mysql2 build directories). Build flags live only in the worktree's
`.bundle/config` (`build.fb`, `build.mysql2`). At run time the libraries are found through
`RUBY_DLL_PATH` (RubyInstaller's DLL search path) set in W-ruby's own env.sh, never the system PATH.
No MSI, no installer, no service, no system PATH or registry change. RubyInstaller tried an automatic
`pacman` install of libmariadbclient during the first mysql2 build; it failed on the stale keyring
(signature errors) and installed nothing.

Other:
- RubyInstaller's MSYS2 ran its first-time setup when W-ruby ran a read-only `pacman -Ss` (it created
  the local pacman keyring under C:/Ruby33-x64/msys64/etc/pacman.d/gnupg and the MSYS2 home skeleton).
  No packages were installed; the keyring refresh `pacman` asked for was not done.
- tina4-ruby/.bundle/config in the worktree only: `without: kafka`, `with: databases:odbc:nats`.
- One stray command, not part of any suite run: `ruby -e 'p system("start", "about:blank-not-run")'`,
  run 2026-12-05 to check whether Ruby's `system("start", url)` works on Windows. Ruby runs the cmd.exe
  builtin `start` through `cmd.exe /c start about:blank-not-run`, which hands the string to the Windows
  shell's open action; it returned true. It writes no file. Checked afterwards: no window titled with it,
  no browser or dialog window opened since 00:30, no Application-log event naming it.

## Status: In Review (code complete; Windows green blocked on the host prerequisites above)
