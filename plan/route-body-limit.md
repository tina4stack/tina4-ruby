# Task: per-route request body limit (ADR-0121), Ruby port

**Outcome:** a Ruby route can set its own body cap with `.max_body_size(n)` or a `max_body_size:`
option, enforced by the built-in server from the request head (declared length before a byte is
read, chunked count while reading) and by the Rack path on what the host server received, with the
ADR-0121 413 wording, proven on the built-in server and Puma by the contract's 10 case names.

Central decision: `tina4-documentation/plan/v3/decisions/ADR-0121.md`; invariant `route-body-limit` in
`tina4-documentation/plan/v3/fixtures/http_hardening_contract.json`. Python origin: tina4-python#360.

## Scope
- [x] `Route#max_body_size(n)` (chain; no argument reads it), `Route.valid_body_limit` (ArgumentError at registration)
- [x] `max_body_size:` option on `Router.add/get/post/put/patch/delete/any/head/options`, a group's verbs,
      `Tina4.get/post/put/patch/delete/any/secure_*` (explicit `nil` refused via a sentinel default)
- [x] `Router.body_limit(method, path)` through `find_route` (the dispatcher's lookup)
- [x] Built-in server: route found from the head (`request_path` shared with the Rack env), declared
      length and chunked count use the route's cap, 413 names it
- [x] Rack path (Puma): `Request` declared-length check, `body_raw`, multipart and form-token reads use the
      route's cap; host limit documented (ADR-0121 s4)
- [x] CLAUDE.md / llms.txt: chain method, option, the before-auth-gate note (ADR-0121 s8)

## Parity
| Feature | Python | PHP | Ruby | Node |
|---------|--------|-----|------|------|
| route-body-limit | ✅ (#360) | owed | ✅ (this branch) | owed |

## Tests (real, no mocks): `spec/route_body_limit_spec.rb`
- [x] the 10 contract cases on the built-in server AND Puma (child processes, raw loopback sockets)
- [x] registration: every declaration form, invalid values refused
- [x] mutation-proven (see the PR)

## Bugs
- [x] `CLAUDE.md` listed `Router.find_route(path, method)`; the signature is `(method, path)`, fixed
- [x] `Request#body_raw` read `rack.input` whole with no cap (only the declared length was checked),
      now through the capped reader

## Commits
- (see PR)

## Status: In Progress
