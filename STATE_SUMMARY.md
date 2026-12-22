# State summary

As of 2026-12-22. Written so a new reader can pick up cold. Read
[HANDOVER.md](HANDOVER.md) next.

## Project

Search over the content of Runs, as a service with its own database. Core, in
`commons`, owns users, courses, Runs, content, roles and permissions. This
repository holds the search tables and the functions that search with Core's
access rules.

v0.1.0 needed Core in the same database. Since 2026-12-22 it does not, so that a
crash in one service does not affect the others (issue 2).

## What exists

| Area | Where | State |
|------|-------|-------|
| Migrations | `src/migrations/` | 5 files, `dbmate`. Dump in `src/schema.sql`. Checks pass |
| Checks | `src/migrations/tests/` | Apply, roll back, re-apply, and the search checks |
| Data model | `docs/data-model.md` | What comes from Core, diagram, tables, who finds what, searching, indexing |
| Conduct | `docs/conduct*.md` | General, migrations |

## Tables

| Table | Holds |
|-------|-------|
| `search_run` | A copy of each Run's access settings, as Core last gave them |
| `search_index` | One row per Run revision and embedding model, with its status |
| `search_item` | The items of that revision, with their manifest flags and start |
| `search_unit` | The text a model wrote from each part of an item, kept in S3 |
| `search_chunk` | Chunks with their vector and keyword column. This is what search reads |

## Checks, last run 2026-12-22

- On PostgreSQL 18.0 with pgvector 0.8, without Core: the 5 migrations applied,
  rolled back with nothing left, and re-applied. `OK: 5 migrations`.
- Who finds what, by vector and by keyword: signed out, on-boarded, learner,
  author and takedown permissions, on Run, Course, Org and platform scope,
  against every row of the decision table that search can meet.
- A late answer from Core does not undo a newer one. A status that search does
  not know hides the Run. Permissions that cannot be read stop the search.
- `search_app` can read no table. The worker cannot edit an item or a chunk.
- Breaking a rule makes the checks fail: tried for hidden items, suspended Runs,
  Course scope, start times, late answers, function privileges and the order of
  results.
- Against v0.1.0 on the real Core schema, with 150 made-up Users, 400 Runs and
  random roles, scopes and dates: both versions let every User, and someone
  signed out, read exactly the same items.
- By hand, on 20,000 made-up chunks in 500 Runs: vector search took 20 to 110 ms
  and keyword search under 10 ms. Keyword search used its index. At that size
  the planner chose an exact scan for vectors. Made to use the HNSW index, on
  8,000 chunks of which a caller could read 160, it gave the same 100 results in
  the same order.
- All of this runs as a database owner that is not a superuser, once a superuser
  has created the `vector` extension.
- Not tested: speed and search quality on real data, and anything with Core. The
  search service and the indexing worker do not exist yet.

## Audit

Findings of the migrations audit in `commons` that this change answers: M1
(own database), M2 (no direct access to the text), M3 (no copy of Core's
permission check), M8, M9, M10, M13 and M18. M4 in part: no Core table is read,
but the Run statuses and access values are still named here. M5 and M6 stay: the
permission names and the decision table are copied, see HANDOVER.md.

## Open

See HANDOVER.md, "Open decisions".
