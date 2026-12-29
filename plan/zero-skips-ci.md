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
- [x] CI on PR #274: test (3.2 and 4.0) 10001 examples, 0 pending (NATS, tmpfs, hydration included);
      mongo 8 128, zero-dep 146, firebird 230, graph 33, oidc 1; all 0 pending

## Bugs
- [ ] Intermittent Ruby VM segfault in the firebird job (1 of 2 runs, run 52616046272): `[BUG] Segmentation fault`
      in String#[] (lib/tina4/database.rb:382) during orm_field_column_readback_spec's drop_tables,
      after the ormfields Firebird examples. fb 0.10.0 built against firebird-dev 4.0.6 (ubuntu-26.04).
      Not reproduced locally (fb built on FB3 headers; FB3 and FB5 clients; 5 seeded runs). Needs FB4
      headers locally to reproduce. The step is now bounded to 15 minutes so a crash fails fast.

## Commits
- cb121eb  ci: run every example somewhere and fail any leg left pending
- 5aa225c  ci: bound the firebird job's spec step to 15 minutes

## Status: In Progress (one open bug, see Bugs)
