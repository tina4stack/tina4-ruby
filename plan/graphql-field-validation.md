# Task: GraphQL field validation (spec 5.3.1, 5.3.3) in Ruby

**Outcome:** Ruby refuses a field its type does not declare and an object-typed field with no
selection set, before any resolver runs, with the graphql-js wording Python #448, PHP #509 and
Node #325 use. `{ items { hidden_hash } }` over a `SELECT *` resolver no longer sends the column.

## Scope
- [x] Read Python #448, PHP #509, Node #325 diffs and tests
- [x] Tests first in `spec/graphql_selection_projection_spec.rb` (the twin of the other three's
      selection-projection tests), red at base
- [x] `GraphQLExecutor#validate_operation` + helpers in `lib/tina4/graphql.rb`, run before any resolver
- [x] Type-field resolvers (`Tina4::GraphQL.resolve("Type", "field")`) count as declared: the
      instance's resolver map is shared with the executor
- [x] `execute` complexity check pulled into `complexity_rejection` so `execute` gets no more complex
      (Metrics regression gate)
- [x] CHANGELOG `## Unreleased` / Security, flagged as a deliberate break
- [x] CLAUDE.md GraphQL security line

## Parity
| Rule | Python | PHP | Ruby | Node |
|------|--------|-----|------|------|
| 5.3.1 undeclared field refused | ✅ #448 | ✅ #509 | ✅ this PR | ✅ #325 |
| 5.3.3 object field needs a selection | ✅ #448 | ✅ #509 | ✅ this PR | ✅ #325 |
| undeclared type not checked, unknown root null | ✅ | ✅ | ✅ | ✅ |

## Tests (written first, real: SQLite file, ORM, RackApp through TestClient)
- [x] undeclared field refused: plain, fragment spread, inline fragment, alias, `[T!]!` wrapper
- [x] object field without a selection set refused (`[T]`, `T`, `[T!]!`)
- [x] scalars and `__typename` still answered
- [x] undeclared type and unknown root field left alone
- [x] a registered type resolver declares the field; one on another type does not
- [x] HTTP: `{ viaFetch }`, `{ viaFind }`, `{ viaFetch { name hidden_hash } }` carry errors and no `h-alpha`

## Bugs
- [x] `{ viaFetch { hidden_hash } }` sent the hash (the gap #273 left)

## Commits
- 577d600  graphql: refuse fields the type does not declare (PR #283; CI run 52689443431 green: 10,287 examples, 0 failures, +6 on v3)

## Status: Complete
