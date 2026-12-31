# State summary

As of 2026-12-31. Written so a new reader can pick up cold. Read
[HANDOVER.md](HANDOVER.md) next.

## Project

The databases of the services of the platform, one folder per service. Core, with
users, courses, Runs, roles and permissions, came here from `commons` on 2026-12-23
(see HANDOVER). Content search is the other service here. The forum's
database is here too, and no service uses it yet.

v0.1.0 put the search tables in Core's database. Since 2026-12-22 search has a
database of its own (issue 2, pull request 3), and since 2026-12-23 a folder of
its own. Both are released since 1.0.0. How far apart the databases are hosted is open
(issue 4), and nothing here depends on it.

## What exists

| Area | Where | State |
|------|-------|-------|
| Architecture | `docs/architecture.md` | How the services are kept apart, what they get from Core, hosting |
| Core | `src/core/`, `docs/core/` | 34 migrations, 10 of them an exact copy from `commons`. Dump in `src/core/schema.sql`. Checks pass |
| Search migrations | `src/search/migrations/` | 6 files, `dbmate`. Dump in `src/search/schema.sql`. Checks pass |
| Search checks | `src/search/migrations/tests/` | Apply, roll back, re-apply, and the search checks |
| Search data model | `docs/search/data-model.md` | What comes from Core, diagram, tables, who finds what, searching, indexing |
| Forum | `src/forum/`, `docs/forum/` | 7 migrations, written again from the draft in `commons`. Dump in `src/forum/schema.sql`. Checks pass |
| Conduct | `docs/conduct*.md` | General, migrations |

## Search tables

| Table | Holds |
|-------|-------|
| `search_run` | A copy of each Run's access settings, as Core last gave them |
| `search_index` | One row per Run revision and embedding model, with its status |
| `search_item` | The items of that revision, with their manifest flags and start |
| `search_unit` | The text a model wrote from each part of an item, kept in S3 |
| `search_chunk` | Chunks with their vector and keyword column. This is what search reads |
| `search_passage` | The sentences of a chunk, each with its vector. Snippets come from here |

## Checks

Run on 2026-12-23:

- On PostgreSQL 18.0 with pgvector 0.8.6, and on 16.16 with pgvector 1.0.0,
  without Core: the 5 migrations applied, rolled back with nothing left, and
  re-applied. `OK: 5 migrations`.
- By hand, on both versions: Core, the forum and search as three databases on one
  server. All installed, and the checks of search and of the forum passed. The
  logins of Core and the forum could read no search table, and the search login
  could not read the Core and forum tables tried.
- The move into folders did not change the schema.
- By hand, on 18.0: a second version of the decision table, written separately from
  `commons`, against keyword search. For 6,000 random callers and 7,989 made-up
  Runs, no difference. It shares the assumption that a Run with no start is open.
- Faults put in on purpose: 14 that the checks used to miss, on rights, start times
  and Run statuses, are now caught.

- Core without its newest migration, on 18.7 and 16.16, as an owner that is not a superuser:
  `OK: 17 migrations`. The 41 checks of the `rbac`
  repository pass on it.
- By hand, on both versions: the four migrations `20261223150000` to
  `20261223150300` on a database with rows, and
  back again, which gives the earlier schema. The demo data of the API loads.
- By hand, on both versions: the API's migration tool applies them, and all tests of
  the API (`final-api` at `30a4759`) pass, the same as on its own setup. This was with
  its `access_check()` in a file of its own.

- Core with `access_check()`, on 18.0 only: `OK: 18 migrations`. Its checks compare
  who may act on three Runs with a table written by hand, as `commons_app` and as
  `commons_worker`. Fourteen faults put in on purpose are caught. One is leaving
  `pg_temp` out of the `search_path`: a caller with temporary tables named like the
  real ones then gets every permission.
- By hand, on 18.0: the 41 checks of `rbac` (`fix/rbac-checks-on-real-core`) pass on
  this Core, in a copy without its own `access_check` file. With that file it stops,
  because the functions exist already. The API was not tested on it.
- Core with `20261223200000`, on 18.7 and 16.16: `OK: 19 migrations`. Before it, the
  application could run code as the owner through `audit_event_ensure_partitions()`,
  and delete the audit log (tried). Five faults put in on purpose are caught. One is
  a new function that runs as the owner without `pg_temp` last in its `search_path`.
  Rolling it back gives the earlier schema. The API was not tested on it.
- Core with `20261225170000`, on 18.7 and 16: `OK: 20 migrations`, and the 41 checks
  of `rbac` pass on it. Nine faults put in on purpose are caught.
- By hand, on 18.7 with `rbac` applied: a copy of the API that calls
  `resolve_user_at_sign_in()` signs people in, and 20 first calls of one person at
  once make one User with one grant. The API calls it since then.
- Core with `20261225180000` to `20261225180200`, on 18.7 and 16: `OK: 23 migrations`,
  and the 41 checks of `rbac` pass on it. Twenty-one faults put in on purpose are caught.
- By hand, on 18.7 with `rbac` applied: of 40 people who enrol at once in a Run with 5
  seats, 5 get in. Someone who enrols while staff add them has one Enrolment and one
  grant. A copy of the API that calls the functions works, except where the policy of
  `rbac` below is in the way.
- Core with `20261225220000`, on 18.7 and 16: `OK: 24 migrations`, and the 41 checks of
  `rbac` pass on it. Eight faults put in on purpose are caught.
- By hand, on 18.7 with `rbac` applied: a copy of the API that calls
  `notify_run_learners()` suspends and restores a Run, and its learners get the Notices.
- Core with `20261226140000`, on 18.7 and 16: `OK: 25 migrations`, and the 41 checks of
  `rbac` (pull request 4) pass on it. Ten faults put in on purpose are caught.
- By hand, on 18.7 with `rbac` applied: a copy of the API that calls `complete_self()`
  completes a course with the last lesson. Of 10 calls at once, one completes it. The
  API itself does so since its pull request 5.
- By hand, on 18: Core with `rbac`, the API, the search service, the indexer and the UI
  together, with the sample lessons and the real language model. The same question gave
  each person only the lessons they may open, and nothing while the API was down.

- Core with `20261226233000`, on 18.7 and 16: `OK: 26 migrations`, and the 61 checks of
  `rbac` pass on it. Twelve faults put in on purpose are caught.
- By hand, on 18.7 with `rbac` applied: all tests of a copy of the API that calls these
  functions pass. Without them, six fail (api pull request 5).
- Core with `20261227010000`, on 18.2: `OK: 27 migrations`, and the 61 checks of `rbac`
  pass on it. Fourteen faults put in on purpose are caught.
- By hand, on 18.2 with `rbac` applied: 8 workers at once move 2000 Runs, each of them
  once. The worker of the API calls it since api pull request 13.
- Core with `20261227120000`, on 18.7 and 16.16: all checks pass, also the 86 checks of
  `rbac` on its branch for rbac issue 6, and all tests of the API with both applied.
- Core with `20261227130000`, on 18.7 and 16.16: the same checks and tests pass. By hand,
  workers, staff and learners at once: nobody with access is removed, and no deadlock.
- Core with `20261227140000`, on 18.2: `OK: 29 migrations`, and the 61 checks of `rbac`
  pass on it. Ten faults put in on purpose are caught. By hand, 8 workers at once refresh
  2000 Users, each of them once. Nothing calls `refresh_is_minor()` yet (api issue 12).

- The forum, on 18.2 only: `OK: 6 migrations`, as an owner that is not a superuser. 68
  faults put in on purpose are caught. 50 replies at once to one thread are all saved.
- By hand, on 18.2: a reply sent while a moderator locks the thread is refused, and four
  workers who take 2,000 messages at once each get different ones. For the speed on 60,000
  threads, see `docs/forum/data-model.md`.

- Search with `20261228235500`, on 18.7 and 16.16, as an owner that is not a superuser. Run by
  hand with `psql`, without `dbmate`: the 6 migrations applied, rolled back with nothing left,
  and re-applied. Rolling back the last one gives the earlier schema and rights. The search
  checks pass, and 29 faults put in on purpose are caught.
- By hand, on both versions, with 50,000 made-up chunks and 160,000 passages in 250 Runs, and
  a limit of 100: all Runs by vector took about 45 ms, one Run by vector about 7 ms, and a
  keyword found in a third of the chunks 60 to 85 ms. In 40 Runs, the search in one Run gave
  the same as a comparison with every chunk.
- Search with `20261230150000`, on 18.7 and 16.16, run in the same way: all 7 migrations
  applied, rolled back and re-applied, the checks pass, and 20 faults put in on purpose are
  caught, also those of issue 33. The tests of the search service pass on it.
- By hand, on the same 50,000 chunks and with a limit of 100: a caller who may read one Run
  of 250 now finds all 30 places there are to find, in 60 to 140 ms. Before, 13 of the 30
  given were right. A caller who may read 200 Runs still uses the HNSW index, in 50 to 65 ms.

What the search checks cover:

- Who finds what, by vector and by keyword: signed out, on-boarded, learner,
  author and takedown permissions, on Run, Course, Org and platform scope,
  against every row of the decision table that search can meet.
- A late answer from Core does not undo a newer one. A status that search does
  not know hides the Run. Permissions that cannot be read stop the search.
- `search_app` can read no table. The worker cannot edit an item or a chunk. A
  login of another service can read no search table and call no search function.
- The complete list of rights on the search tables and functions.
- A search in one Run finds what better chunks of other Runs would hide, with the same
  access rules. At most 3 chunks of an item. Snippets are the matching passage.

Run on 2026-12-22, on PostgreSQL 18.0, and not repeated since:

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

The migrations run as a database owner that is not a superuser, once a superuser
has created the `vector` extension.

Not tested: search on a machine of its own or on RDS, and speed and search quality on
real data.

## Audit

Findings of the migrations audit in `commons` that pull request 3 answers: M1
(own database), M2 (no direct access to the text), M3 (no copy of Core's
permission check), M8, M9, M10, M13 and M18. M4 in part: no Core table is read,
but the Run statuses and access values are still named here. M5 and M6 stay: the
permission names and the decision table are copied, see HANDOVER.md.

## Open

See HANDOVER.md, "Open decisions".
