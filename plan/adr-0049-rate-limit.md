# Task: ADR-0049 rate limiting in tina4-ruby

**Outcome:** Ruby implements ADR-0049 (amended 2026-12-08, off by default) to the same contract as
tina4-python `3b9cea76`: `spec/fixtures/rate_limit_contract.json` v1 replays through the real
parser, resolver and store, and every wire/startup/provider case runs against a real server over
TCP and the lab's Redis/Valkey. Ships in 3.13.171. Central plan:
`tina4-documentation/plan/v3/features/035-rate-limiting.md`.

## Scope
- [x] Policy: TINA4_RATE_LIMIT (off/on/number), TINA4_RATE_WINDOW (decimal > 0), TINA4_RATE_LIMIT_URL
      (memory/redis/valkey), TINA4_TRUSTED_PROXIES validated at boot; errors name the setting, no password
- [x] Topology: limiting on + memory:// + WEB_CONCURRENCY > 1 stops the boot
- [x] One client-address resolver (`Tina4.client_ip`, used by `Request#ip`): malformed chain voids it,
      leftmost when all trusted, canonical output, `ip:unknown`
- [x] Token bucket (`RateLimiter.bucket_step`) + MemoryStore (O(1), swept once a window)
- [x] RedisStore over raw RESP (reuses `SessionHandlers::RespClient`), the fixture's Lua script, AUTH/SELECT
- [x] Coordinator: one per process; dispatcher stage, RateLimiterMiddleware, RateLimiter.new delegate;
      counted once per request; outage fails open, logs once a minute, `RateLimiter.degraded?`
- [x] Dispatch: `rate_limit` request stage before CORS preflight and route matching; probes + valid
      preflight bypass; canonical 429; `rate_limit_headers` always-stage writes the fields last
- [x] Docs: CLAUDE.md, three vendored skill copies, .env.example, CHANGELOG

## Parity
| Feature                    | Python | PHP | Ruby | Node |
|----------------------------|--------|-----|------|------|
| ADR-0049 contract (26 cases) | ✅ 3b9cea76 | (worker) | ✅ this PR | (worker) |

## Tests (written first, real - no mocks, positive + negative)
- [x] `spec/rate_limit_contract_spec.rb` - the 26 contract cases
- [x] existing suites moved to the new contract: rate_limiter_spec, rate_limiter_settings_spec,
      trusted_proxy_spec (skip-and-log -> refuse at boot / trust nothing at runtime)

## Bugs
- [x] Ruby's `redact` of a bare `redis://password@host` URL: covered (Python's regex leaves that form unredacted - flagged)

## Commits
- 1a06236  rate-limit: settle ADR-0049 - token bucket, opt-in, validated proxies, shared provider (PR #245)

## Evidence (Windows 11 native, Ruby 3.3.10, lab Redis/Valkey)
- Red first on origin/v3 61f3211: 26 examples, 21 failures (the 5 green there were already Ruby behaviour)
- Green: contract 26/0; 43 neighbouring files 668 examples, 0 failures, 0 pending (TINA4_REQUIRE_SERVICES=1)
- Mutation: 30 mutations across all 13 invariants, every one red (table in PR #245)

## Status: In Progress (CI on PR #245)
