# Task: zero pending in CI

**Outcome:** every CI leg reports 0 pending, every example runs in some job, and a
leg that leaves one pending (or runs nothing) fails.

## Scope
- [x] Read the pending list from CI (PR #270, job 162542317418): 97 pending in `test`
      (same in `test (ruby 4.0)`), 10 in `graph`
- [x] Firebird (90): `:firebird` derived metadata (spec/spec_helper.rb), main job
      `--tag ~firebird`, firebird job `--tag firebird` (230 examples; it ran a subset of
      seven files before)
- [x] NATS (4): nats service + `:nats` Gemfile group + TINA4_TEST_NATS_URL in the main job
- [x] OIDC (1): `:oidc` tag, new `oidc` job with Keycloak 26.0 + the lab realm
- [x] cap-sys-admin tmpfs (1): mount through `sudo -n` when not root (the runner has it)
- [x] Ultipa (10, graph job): `:ultipa_lab`, excluded in CI (licence forbids hosted CI)
- [x] Silent `describe ..., if:` drops: postgres_hydration_spec, firebird_url_spec
      "live connectivity" -> real tagged skips
- [x] `scripts/assert_no_pending.rb` on every leg

## Tests
- [x] firebird selection against Firebird 5.0.2 (WSL, tina4b-ruby32 container): 230 examples, 0 failures, 0 pending
- [x] NATS specs against nats:2.10-alpine: 4 examples, 0 pending
- [x] OIDC spec against Keycloak 26.0: 1 example, 0 pending
- [x] graph dry run: 33 run, 10 :ultipa_lab excluded
- [ ] CI run on the PR (the tmpfs example is proved only there)

## Bugs
- (none found by the newly enabled examples locally)

## Commits
- (filled in on push)

## Status: In Progress
