# Task: Events keep registration order at equal priority

**Outcome:** listeners that share a priority run in the order they were registered, as tina4-python does.

## Scope
- [x] Reproduce: 40 listeners over 3 priorities came back shuffled within each priority (Ruby 3.3.10)
- [x] Insert each listener ahead of the first lower priority instead of `sort_by!` (on and once)
- [x] `emit_async` uses the stored order instead of re-sorting it
- [x] Check PHP and Node.js at equal priority

## Parity
| Behaviour | Python | PHP | Ruby | Node |
|-----------|--------|-----|------|------|
| ties keep registration order | ✅ stable `list.sort` | ✅ stable `usort` (PHP >= 8.2) | ✅ this fix | ✅ stable `Array#sort` (Node >= 22) |

## Tests (real, no doubles)
- [x] `keeps registration order at equal priority with many listeners (emit)` - red on old code, green on fix
- [x] `keeps registration order at equal priority with many listeners (emit_async)` - red on old code, green on fix
- [x] `keeps registration order at equal priority across on and once` - red on old code, green on fix
- [x] Mutation `<` to `<=` in `add_listener`: 5 failures (3 new specs plus 2 existing)

## Bugs
- [x] `sort_by!` isn't stable, so equal priorities lost registration order once an event had more than a handful of listeners

## Commits
- e75c924  events: keep registration order at equal priority

## Status: Complete
