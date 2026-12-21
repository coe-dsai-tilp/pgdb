# State summary

As of 2026-12-21. Written so a new reader can pick up cold. Read
[HANDOVER.md](HANDOVER.md) next.

## Project

Search over the content of Runs, as a layer on the Core schema of `commons`.
Core owns users, courses, Runs, content, roles and audit. This repository adds
the search tables and the functions that search with Core's access rules.

## What exists

| Area | Where | State |
|------|-------|-------|
| Migrations | `src/migrations/` | 3 files, `dbmate`, applied after Core. Dump in `src/schema.sql`. Checks pass |
| Checks | `src/migrations/tests/` | Core, then apply, roll back, re-apply, and the search checks |
| Data model | `docs/data-model.md` | Terms, diagram, tables, who finds what, searching, indexing |
| Conduct | `docs/conduct*.md` | General, migrations |

## Tables

| Table | Holds |
|-------|-------|
| `search_index` | One row per Run revision and embedding model, with its status |
| `search_item` | The items of that revision, with their manifest flags and start |
| `search_unit` | The text a model wrote from each part of an item, kept in S3 |
| `search_chunk` | Chunks with their vector and keyword column. This is what search reads |

## Checks, last run 2026-12-21

- On PostgreSQL 18.0 with pgvector 0.8, on Core at `commons` `8ee6ee8`:
  Core applied, then the 3 migrations applied, rolled back and re-applied.
  `OK: 3 migrations on Core at 8ee6ee8`.
- Who finds what: anonymous, on-boarded, learner, author and suspended Users,
  against open, preview, closed, draft and suspended Runs, hidden, teaser,
  preview and not yet started items, and an old revision. Vector and keyword
  search, the model filter, the snippet cap, unfinished indexes and the
  constraints.
- Breaking the hidden-item rule or the suspended-User rule makes the checks
  fail, so they test what they claim.
- With the API (`coe-dsai-tilp/api` at `81bf883`), on 2026-12-21:
  - The API's own tool (`cmd/migrate`) applied Core, the API's migration and
    these 3 together, rolled these back and applied them again.
  - The API builds, and all its tests pass, the 4 database tests included,
    with and without these migrations.
  - On the API's demo data, searches made from Go with `pgx`, as the API
    would, returned for each User exactly the items Core's rules allow.
  - For every demo User and Run, the running API and search agree on whether
    the Run can be seen (44 of 44).
  - The checks here pass with `EXTRA_MIGRATIONS=../api/db/migrations`.
- Not tested: speed on real data, search quality, and the indexing worker,
  which does not exist yet.

## Open

See HANDOVER.md, "Open decisions".
