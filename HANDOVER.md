# Handover

For the next person. Read [STATE_SUMMARY.md](STATE_SUMMARY.md) first, then
`docs/data-model.md`, `docs/conduct.md` and `docs/conduct-migrations.md`.

## Rules (keep them)

- **No trailers in commits.** Check with
  `git log -1 --format=%B | grep -c -i "co-authored"` (expect 0).
- Use git flow. Work on `feature/<name>`, and open a pull request into
  `develop`.
- `commons` is the authority. Do not copy a Core table here. Point to it.
- Keep working with the API (`coe-dsai-tilp/api`). Run the checks with its
  migrations too (`EXTRA_MIGRATIONS`, see `docs/conduct-migrations.md`).
- Never change a Core table from here. A change Core needs is asked of
  `commons`, and listed below until it is made.
- Never edit a migration that has run anywhere shared. Add a new one.
- Doc style: plain, short sentences. No emojis. No em dashes. Mark a new default
  as `_(assumed)_`. Do not claim a decision that was not made.

## Needed from commons

Content search is part of the platform, but the `commons` documents do not
describe it yet. They design catalogue search only (`POST /courses/search`).

Each of these is a change to Core, so it belongs in `commons`, not here.

- `access_check()`. Until it exists, `search_has_permission()` does the same
  check. Replace it then, and keep the checks passing.
- A Job kind for indexing, for example `search.index`. The kinds are a `CHECK`
  in Core. Until then, `search_index.status` tracks the work.
- Audit actions for indexing, if indexing should be audited. The actions are a
  `CHECK` in Core.
- A way to hide one item at once, without a new revision. Today an item is
  hidden by a new revision that marks it `hidden`, or the whole Run is
  suspended.

## Pending in src/

- A function to delete the indexes of old revisions. Today they are kept, and
  only the current revision is searched.
- Search speed on real data. The access filter runs a permission check per Run.
  It is fine for hundreds of Runs, and may need a cache later.
- The list of `modality` values and the bucket of the unit files are assumed.

## Open decisions

1. Whether search shares the Core database, as built here, or gets its own, as
   the forum does. Its own would need Core's ids and permissions passed in.
2. The embedding model. The vector column is fixed at 1024 dimensions.
3. Whether old revisions should stay searchable for their learners.

## First steps

1. `git status`, then `git pull` on `develop`. Keep `commons` next to this
   repository, on `develop`.
2. Run `src/migrations/tests/run.sh`.
3. If Core has moved, run the checks with `COMMONS_REF=<commit>` and update the
   default in `run.sh` when they pass.

## Background

- The search design is Rabeeh's: units, chunks, vectors, keyword search, the
  indexes, model tracking and anchors.
- The first version, of 2026-12-21, kept its own users, content items,
  versions, moderation and audit. Those duplicated Core and disagreed with it,
  so the same day they were replaced by this layer on Core. Both versions are
  in the git history.
- The design document behind it is not in this repository.
