# Task: Port ADR-0050 response types to tina4-ruby

Outcome: one request-local buffered Response, strict JSON shared with ORM#to_json,
explicit representation helpers, no markup sniffing, streamed file delivery and
bodyless 204/205/304 on the built-in server and Puma. Driven by the shared fixture
`plan/v3/fixtures/response_types_contract.json` (10 invariants, 63 cases), ADR-0050
with the owner's 2026-12-08 amendments, and feature packet `030-response-types.md`.

## Scope
- [x] Vendor the fixture as `spec/fixtures/response_types_contract.json`
- [x] `spec/response_types_contract_spec.rb`: every case by id and name; wire cases on a real
      child server (built-in and Puma via config.ru) over loopback; ORM cases on real SQLite;
      file cases on a real temp filesystem; RT-F07 a real 64 MiB file, slow reader, real peak RSS
- [x] Watched red first (67 of 88 failing before the implementation)
- [x] `Tina4::ResponseJson` strict normaliser + `ResponseSerializationError` with bounded `$.path`
- [x] `Tina4::ResponseJsonValues`: Time/DateTime/Date/BigDecimal spellings, protocol lookup
- [x] ORM#to_json and DatabaseResult#to_json through the same normaliser
- [x] Response rewritten: validated status, explicit helpers, no sniff, nil keeps the response
      (204 only when untouched), redirect contract, append-semantics add_header
- [x] `file(path, status:, content_type:, download:, filename:, root:)` streams via FileBody
- [x] Bodyless 204/205/304 stage in the dispatch pipeline; EmptyBody so Puma states no length
- [x] Built-in server: no Content-Length on 304, no per-chunk copies when streaming a file
- [x] Removed `csv()` and `add_cors_headers()`; internal callers checked (none in lib/)
- [x] Framework callers switched: Frond live-block route uses html/text
- [x] Metrics gate green: response.rb under 500 lines (Frond registry moved out),
      response_body.rb / response_json_values.rb splits keep every new file clean
- [x] CHANGELOG, CLAUDE.md, llms.txt with migration lines
- [x] Stale specs updated, each listed in the PR with its reason
- [x] Mutation proof for every invariant (17 witnesses, the WireText regression and 2 relay mutations: 20 of 20 red, files restored byte for byte)
- [x] Full suite at HEAD vs origin/v3 baseline, isolated HOME/USERPROFILE (no new failure or pending of ours; see PR)

## Parity
Python leads; this is the Ruby port. Ruby-specific mappings (reported, not bent):
- RT-T01 naive datetime: Ruby has no naive type; a local-clock Time is written with no offset.
- RT-T06 UUID: Ruby has no UUID type; a UUID is a String and passes unchanged.
- RT-T07 decimal scale: BigDecimal keeps no scale, so `BigDecimal("12.50")` is "12.5".
- RT-F03 FIFO: Windows has no filesystem FIFO; on Windows the case reruns RT-F01 (directory).
- RT-F05 symlink: Windows file symlinks need a privilege; a directory junction stands in.

## Bugs found on the way
- [x] `field_types.rb`: `table_name` on an anonymous ORM class raised NoMethodError
- [x] Windows `File::NONBLOCK` is 1 (O_WRONLY): never added to the open flags there
- [x] Puma wrote `Content-Length: 0` on 205/304 from an Array body
- [x] `ORM#to_json` refused the `JSON::State` argument: a model nested in `JSON.generate` raised ArgumentError (pre-existing on v3; regression in spec/orm_spec.rb)

## Bugs found by the full suite
- [x] Request headers/cookies/remote_ip arrived ASCII-8BIT, so strict JSON sent them as base64: Tina4::WireText makes them UTF-8 (regression on both servers in the contract spec, proven by mutation)
- [x] call(bytes) ignored a Content-Type set with header() (ADR-0072)
- [x] Static serving had been switched to the ADR-0050 table; restored its own (file() is not a static helper)
- [x] Feedback relay (`/__feedback/api/turn`) parsed the agent's reply and re-sent it as JSON: now forwards status, Content-Type and bytes untouched (contract-spec regression on both servers, proven by 2 mutations). Swept lib/tina4: no other parse-then-resend relay (version check, gem search and the plan AI step build their own payloads)

## Commits
- response: buffer one response with strict JSON and explicit types (ADR-0050)
- response: update specs that pinned the sniff, csv and to_rack send
- response: keep request text as text and a declared type on bytes
- response: keep middleware.rb line endings and the static-table note true
- response: forward the feedback relay body untouched

## Status
Contract spec 92/92 on both servers; mutation 20/20 red; full suite compared with the origin/v3 baseline; metrics gate green.
