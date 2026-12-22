# Handover

For the next person. Read [STATE_SUMMARY.md](STATE_SUMMARY.md) first, then
`docs/data-model.md`, `docs/conduct.md` and `docs/conduct-migrations.md`.

## Rules (keep them)

- **No trailers in commits.** Check with
  `git log -1 --format=%B | grep -c -i "co-authored"` (expect 0).
- Use git flow. Work on `feature/<name>`, and open a pull request into
  `develop`.
- `commons` is the authority. Point to it rather than copy it. Two things are
  copied, because search cannot ask Core for them in the middle of a query: the
  Run settings (`search_run`), and the decision table of `docs/api.md`, flow 3
  (`search_readable_items()`). When that table, a permission name or a Run
  status changes in `commons`, change it here too.
- Core and search never share a database. Do not read a Core table, and do not
  add a foreign key to one.
- A change that Core needs is asked of `commons`, and listed below until it is
  made.
- Never edit a migration that has run anywhere shared. Add a new one.
- Doc style: plain, short sentences. No emojis. No em dashes. Mark a new default
  as `_(assumed)_`. Do not claim a decision that was not made.

## Needed from commons

Content search is part of the platform, but the `commons` documents do not
describe it yet. They design catalogue search only (`POST /courses/search`).

Each of these belongs in `commons`, not here.

- That search is a service with its own database server. Infra decision D2 puts
  Core and the forum on one server.
- The copy of Run settings in `search_run`. `docs/api-internal.md` says nothing
  from Core is cached beyond one request. The copy holds no permissions, but it
  needs to be allowed there.
- A Core call that gives the status, access, start, current revision, Course and
  Org of several Runs at once. `GET /internal/runs/{run}/scope` gives only ids
  and names.
- Search as a caller of Core, with its own service credential.
- The network paths from search to Core, to its database and to S3.
- A way to hide one item at once, without a new revision. Today an item is
  hidden by a new revision that marks it `hidden`, or the whole Run is
  suspended.

## Needed from the API

- Its migration tool also applies the migrations of this repository to Core's
  database, when it finds them in `database/pgdb`. That has to go. The first
  migration here fails there, because Core already has `set_updated_at()`.

## Pending in src/

- A function to delete the indexes of old revisions. Today they are kept, and
  only the current revision is searched.
- Search speed on real data, and whether the HNSW index is used then.
- The list of `modality` values and the bucket of the unit files are assumed.

## Open decisions

1. Who builds the search service and the indexing worker. This repository holds
   only the database. What the service must do is in `docs/data-model.md`.
2. How old the copy of a Run may be before search stops using it.
   `search_run.checked_at` has the time of the last answer from Core.
3. The embedding model. The vector column is fixed at 1024 dimensions.
4. Whether old revisions should stay searchable for their learners.

## First steps

1. `git status`, then `git pull` on `develop`.
2. Run `src/migrations/tests/run.sh`.

## Background

- The old search design is kept: units, chunks, vectors, keyword search, the
  indexes, model tracking and anchors.
- The first version, of 2026-12-21, kept its own users, content items,
  versions, moderation and audit. Those duplicated Core and disagreed with it,
  so the same day they were replaced by a layer on Core, released as v0.1.0.
- On 2026-12-22 search got its own database. The migrations were written again,
  because those of v0.1.0 cannot run without Core. The API team ran them on a
  test database. As far as we know they ran nowhere else _(assumed)_. A database
  that has them must be made again. All versions are in the git history.
- The design document behind it is not in this repository.
