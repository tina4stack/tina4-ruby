# Task: make the built-in POST /graphql public, JSON only

**Outcome:** `Tina4::GraphQL#register_route` answers a POST with no bearer token (200), as
Python, PHP and Node.js do, and takes only a request whose media type before any `;` is exactly
`application/json` (trimmed, case-insensitive), answering 415 to anything else. The route keeps
CSRF: with `TINA4_CSRF` on, a browser POST still needs a form token. Owner ruling 2026-12-30.

## Scope
- [x] Find why Ruby answered 401: `auth: false` drops only the bearer handler; the write route's
      `auth_required` stays until `.no_auth`
- [x] Measure all four on real servers (`~/t4w/gqlpublic-matrix/matrix.sh` on the lab)
- [x] `.no_auth` on the POST route + strict media-type check (`Tina4::GraphQL.json_media_type?`)
- [x] Correct the `auth: false` comment above `Tina4.post`
- [x] CHANGELOG (Unreleased / Security), CLAUDE.md GraphQL line
- [x] `.claude/commands/tina4-graphql.md`: rewritten to the real API and the built-in route
- [x] `.secure` / `.no_auth` last call wins, including `.secure` chained onto the built-in route (already true in Ruby; pinned)
- [ ] Switch `spec/graphql_selection_projection_spec.rb` to POST once #283 merges (open at the time)

## Parity
| Answer (CSRF off) | Python | PHP | Ruby | Node |
|---|---|---|---|---|
| JSON POST, no token -> 200 | ✅ | ✅ | ✅ | ✅ |
| non-JSON media type -> 415 | ❌ (own route) | ❌ (substring check) | ✅ | ❌ (own route) |

Python, PHP and Node are being brought to the same table by their own workers.

## Tests (real RackApp, real session store, real CsrfMiddleware; no doubles)
- [x] POST query / mutation with no bearer token -> 200
- [x] same with a real session cookie -> 200
- [x] route registered with neither gate nor `.no_csrf`
- [x] `application/json; charset=utf-8`, `Application/JSON`, padded type -> 200
- [x] text/plain, form-urlencoded, multipart, JSON only as a parameter, `application/jsonx`, empty -> 415
- [x] `TINA4_CSRF=true`: no form token -> 403, bad form token -> 403, bearer -> 200
- [x] GET refuses a mutation, runs a query
- [x] mutation proof: drop `.no_auth` (14 red), substring check (3 red), `.no_csrf` (3 red),
      no strip (2 red), no downcase (2 red)
- [x] real server: `.no_auth.secure` -> 401 (200 with a token), `.secure.no_auth` -> 200, built-in route
      public, and `.secure` chained onto it -> 401; mutation: `.secure` a no-op (2 red), `.no_auth`
      not clearing after `.secure` (2 red)

## Bugs
- [x] POST /graphql answered 401 without a token (Ruby only)

## Commits
- 32eaadc  graphql: answer a POST with no token and take only application/json (PR #285)
- 3e8b183  merge origin/v3 (#278); CI green: main 10089/0/0 (3.2 and 4.0), firebird 231, graph 33, mongo 128, zero-dep 146

## Status: In Progress
