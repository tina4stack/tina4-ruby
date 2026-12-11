# Task: PostgreSQL binary parameters with NUL bytes (Ruby)

**Outcome:** binary bytes (an ASCII-8BIT String, or one not valid in its encoding)
bound through `execute` or an ORM save reach a binary column byte for byte, NULs
included, on every Ruby driver, and come back as the same ASCII-8BIT bytes. Text
still binds as text. Matches the Python master (`bytes` in, `bytes` out) and the
PHP fixes tina4-php#468 / #469.

## Scope
- [x] Reproduce on a real PostgreSQL: `ArgumentError: string contains null byte` from `exec_params`
- [x] One shared rule, `Tina4::DatabaseAdapter.binary_string?` (no helper existed; #236 adds only a spec)
- [x] PostgreSQL: send binary params as typed binary bytea (`{value:, type: 17, format: 1}`)
- [x] PostgreSQL reads: already raw ASCII-8BIT through the bytea result decoder (unchanged)
- [x] MSSQL: use the shared rule for the `0x` literal
- [x] MSSQL: `SET TEXTSIZE 2147483647` on connect (64 KiB VARBINARY(MAX) read back as 4096 bytes)
- [x] ORM `load(filter, params)`: drop the literal `LIMIT 1` (syntax error on Firebird and MSSQL; Python has none)
- [x] Read-check Firebird / MySQL / MSSQL with the same cases

## Parity
| Behaviour | Python | PHP | Ruby | Node |
|-----------|--------|-----|------|------|
| bytes with NUL -> Postgres bytea via bound param | ✅ psycopg2 | #469 | ✅ this PR | not checked here |
| bytea read -> raw bytes | ✅ | #469 | ✅ | not checked here |
| MSSQL 64 KiB VARBINARY(MAX) read whole | ✅ pymssql | not checked | ✅ this PR | not checked |

## Tests (written first, real - no mocks)
- [x] `spec/binary_param_nul_spec.rb`: PostgreSQL, MySQL, MSSQL, Firebird; 9-byte NUL-led, 64 KiB many NULs, ending in a space, ending in a newline; execute + fetch/fetch_one, ORM save + find_by_id/load; server-side byte length
- [x] invalid UTF-8 tagged UTF-8 binds as bytes (execute path)
- [x] bytes with no column context come back as bytes (`SELECT ? AS v`)
- [x] plain UTF-8 text still binds as text (`WHERE id = ?` with `"1"` against INTEGER)

## Bugs
- [x] Postgres text-only params: NUL bytes refused
- [x] MSSQL TEXTSIZE 4096: (MAX) values silently cut to 4096 bytes on read
- [x] ORM `load(filter)` appended `LIMIT 1`
- [ ] Firebird VARCHAR text comes back ASCII-8BIT from the fb gem (bytes intact, tag lost): separate task
- [ ] ORM `create_table` maps `blob` to `BLOB` on every engine (no such type on PostgreSQL / MSSQL); Python does the same: four-framework task
- [ ] Node `hasOne` / `belongsTo` append `LIMIT 1` (tina4-nodejs `baseModel.ts`): check on Firebird / MSSQL

## Commits
- 09aab51  database: bind binary Postgres params as bytea and read MSSQL (MAX) whole
- 40fc02f  spec: name the MySQL bare-select column binary (CI MySQL types a bare `SELECT ?` by the connection charset)
- PR: https://github.com/tina4stack/tina4-ruby/pull/237

## Verification
- Lab (Windows, Ruby 3.3.10; PostgreSQL 16, MSSQL 2022, Firebird 5.0.2): spec green; MySQL not loadable here (mysql2 native ext)
- CI at 40fc02f: 9836 examples, 0 failures, 120 pending (v3 ed8a720: 9789 / 0 / 109; +47 examples, +11 pending = this spec's Firebird cases, excused on CI which has no Firebird; they run green on the lab)
- Full local suite, seed 1111 (swagger_contract_spec excluded: openapi3_parser not installed here), v3 ed8a720 vs 40fc02f: 9778/119 F/129 P -> 9825/117 F/141 P. New pending = the 12 MySQL cases (mysql2 will not load on this host; green on CI). One new failure, dual_port_contract_spec[1:2], is port contention on the shared host: it fails on v3 too (1 in 5 isolated runs), a different dual-port example failed in the v3 full run, and it passed 4 of 6 isolated runs on the branch
- Mutation: 6 mutants, all killed (see PR body)

## Status: Complete (open bugs above are separate tasks)
