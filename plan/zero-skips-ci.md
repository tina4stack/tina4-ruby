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
- [x] Intermittent Ruby VM segfault in the firebird job (1 of 3 full runs, run 52616046272): `[BUG]
      Segmentation fault` in String#[] (lib/tina4/database.rb:382). Cause: the fb gem leaks a cursor (live
      statement) for every Connection#execute that raises; the spec watchdog FORKED a Ruby child per
      example, and a GC in that child frees the inherited cursors with isc_dsql_free_statement over the
      parent's attachment socket. Shown on CI (branch diag/fb-segv, diag/fork_gc.rb): child GC -> the
      parent's next 199/200 queries fail on the Firebird 3 client, and the Ruby VM segfaults on the
      Firebird 4 client at the same instruction offset (RIP ...93d7) as the CI crash; no child GC -> 0
      errors. Fix here: the watchdog spawns (fork + exec) its child. After the fix: 30/30 full Firebird
      runs clean on CI (3 shards x 10 random seeds), plus the PR's own firebird job.
- [ ] Upstream (fb gem): drop the cursor when execute/query raises. Patch + measurements drafted in
      D:/projects/php/tina4/.wip-fb-gem-upstream/ (not posted): patched fb, child GC -> 0 errors (2x200
      rounds, both clients).
- [ ] Framework: a Tina4 app on a pre-fork server (Puma preload) has the same exposure (FirebirdDriver has
      no leave_after_fork!, and the leaked cursors are not reachable). Raised as a separate task.

## Commits
- cb121eb  ci: run every example somewhere and fail any leg left pending
- 5aa225c  ci: bound the firebird job's spec step to 15 minutes
- eb80f1d  plan: record the zero-skips CI results
- a6ae9b1  spec: spawn the Firebird watchdog instead of forking it

## Status: Complete for this PR (the upstream patch and the framework fork-safety follow-up are open, see Bugs)
