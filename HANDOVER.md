# Handover

For the next person. Read [STATE_SUMMARY.md](STATE_SUMMARY.md) first, then
`docs/architecture.md`, `docs/conduct.md` and `docs/conduct-migrations.md`, then
the folder of the service, for example `docs/search/`.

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
- No service shares a database with Core or with another service. Do not read a
  Core table, and do not add a foreign key to one.
- A change to Core's schema is a new migration in `src/core/`. A change to Core's
  design or API is asked of `commons`, and listed below until it is made.
- Never edit a migration that has run anywhere shared. Add a new one.
- Doc style: plain, short sentences. No emojis. No em dashes. Mark a new default
  as `_(assumed)_`. Do not claim a decision that was not made.

## Moving Core here

Core's migrations are in `src/core/`, copied from `commons` at `71a7eb0`, with new
ones on top. Decided 2026-12-23: migrations have one source of truth, this
repository. Until all of this is done there are two copies.

1. **The API** has switched, on its `final-api` branch (api pull request 3,
   2026-12-23). It reads `src/core/migrations` of this repository, checked out next
   to it on `develop`.
2. **The API's five temporary migrations** (`db/migrations`) are made again here, as
   `20261223150000` to `20261223150300`, and the API has removed its files.
   `access_check()` is the one of the `rbac` repository (decided 2026-12-23, issues 6
   and 9), in `20261223190000`. It takes the scope chain as one `jsonb` array, and
   the API now calls it that way. It also refuses a User who is not active, and a
   platform grant always counts, even if the chain does not name the platform.
   A database that has the five temporary migrations must be made again: `up` stops
   on it, because `display_name` exists already (tried).
   Not taken over: the audit object types `job` and `notice`, which the API no longer
   writes and `docs/api.md` does not list.
3. **`rbac`** still has to switch to the Core of this repository, `src/core/migrations`
   on `develop` (rbac issue 1). On its own `develop`, its checks use a small copy of
   Core. To switch, it removes its `20261221000500_access_check.sql`, because the
   functions exist here. It also removes what else is here now: the grants and
   revokes of `EXECUTE` in `20261221000700`, and the role and its `USAGE` in
   `20261221000100`. Left in, a rollback of those files takes away the rights given
   here, and every permission check fails (tried).
   Its `tests/run.sh` has to read `src/core/migrations`, and must no longer expect a
   rollback to remove these functions. Its CI uses a small copy of Core
   (`tests/fixture/`), which does not have them, so it has to use this Core instead.
   Apply all of Core first, then `rbac`: its versions are older than
   `20261223190000`, and in one folder they would run before it and fail.
   Its other migrations are not here yet: the rights of `commons_worker` on tables,
   the row-level policies, the forum's roles and the rules for grants. Turn the
   policies on only when the API sets `commons.user_id` in every transaction. Without
   it `commons_app` sees no enrolments, for example.
4. **The infrastructure** builds an image with `src/migrations/` and
   `src/bootstrap/` of `commons`, and sets the folder in `infra/modules/maintenance`.
5. **`commons`** still has its copy. What happens to it is for the instructor to
   decide, once nothing uses it. Its `docs/api.md`, `docs/data-model.md` and
   `src/API/api.json` need `last_auth_time`, the Job kinds and the three settings.
   They also need the audit actions `org.create`, `revision.build`, `qb.build` and
   `notice.create`, and `notice.ref` and `notice.idempotency_key`. The data model has
   `notice.link`, which is not made here, because nothing uses it yet.

Also pending, in `rbac`: its policies on `role_grant` look only at the scope of the
grant itself. So a moderator of a Course cannot read the grants on its Runs, or give
`author` there (tried). They should also count a grant on the Course or the Org, as
`run_scope_has()` does.

Also pending: Notices for every User. `docs/api.md` gives them to the Job
`notice.fanout`, and there is no worker yet. With `rbac` on, the API cannot write them
itself. Those for the learners of a Run belong to that Job too. Until it is there,
`notify_run_learners()` writes them in the call, and `notify_consent_change()` those for
every User.

Also pending: a constraint that an erased User has no `last_auth_time`, once the
code that erases a User clears it.

## Needed from commons

`commons` describes content search since 2026-12-22 (`docs/services-split.md`,
section 11): an independent service with its own database, like the forum. It
lists as not decided how search gets content and changes from Core, and how it
knows what a caller may see. The answers here follow the forum draft
_(assumed)_.

Each of these belongs in `commons`, not here.

- The instructor's confirmation of the copy of Run settings in `search_run`. Issue
  2 stays open until then. `docs/api-internal.md` forbids a permission snapshot,
  and says nothing is cached beyond one request. The copy holds no permissions,
  and the forum draft also keeps names and ids from Core. But these settings help
  decide who finds what, so the copy needs to be allowed there.
- A Core call that gives the status, access, start, current revision, Course and
  Org of several Runs at once. `GET /internal/runs/{run}/scope` gives only ids
  and names.
- Search as a caller of Core, with its own service credential
  (`docs/api-internal.md`), and search in the infrastructure plan (`infra/`).
- The network paths from search to Core, to its database and to S3.
- A way to hide one item at once, without a new revision. Today an item is
  hidden by a new revision that marks it `hidden`, or the whole Run is
  suspended.

## Needed from the API

- Its migration tool looks for the migrations of this repository in
  `database/pgdb/src/migrations`, to apply them to Core's database. Since the move
  into folders it finds none there on `develop`, and skips them. `master` has the
  files of v0.1.0 there until the next release. Do not point the tool at
  `src/search/migrations`: those are for the search database only, and fail in
  Core's, which already has `set_updated_at()`. The step should be removed.

## Pending in src/search/

- Keep the old revision of a Run searchable until the new one is indexed, but hide
  what the new one hides. Rabeeh offered to do this. Today a Run has no results in
  between.
- A function to delete the indexes of old revisions. Today they are kept, and
  only the current revision is searched.
- Search speed on real data, and whether the HNSW index is used then.
- The list of `modality` values and the bucket of the unit files are assumed.

## Open decisions

1. Who builds the search service and the indexing worker. This repository holds
   only the database. What the service must do is in
   `docs/search/data-model.md`.
2. How old the copy of a Run may be before search stops using it.
   `search_run.checked_at` has the time of the last answer from Core.
3. The embedding model. The vector column is fixed at 1024 dimensions.
4. Whether old revisions should stay searchable for their learners.
5. How far apart the databases are hosted (issue 4). See `docs/architecture.md`,
   "Hosting". Decide before real data goes in.
6. The design of the forum's database, before its migrations come here from
   `commons`.
7. Whether Core also tells search about changes, with the regular check as a
   backup.

## First steps

1. `git status`, then `git pull` on `develop`.
2. Run `src/core/migrations/tests/run.sh` and `src/search/migrations/tests/run.sh`.

## Background on search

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
