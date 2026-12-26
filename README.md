# pgdb

The databases of the MOOC platform of
[coe-dsai-tilp](https://github.com/coe-dsai-tilp), one folder per service.

The design is in [commons](https://github.com/coe-dsai-tilp/commons), which is the
authority. Where the two disagree, follow `commons`.

| Service | State | Read |
|---------|-------|------|
| Core | Users, courses, Runs, roles and permissions. Brought here from `commons`, which still has a copy | [docs/core/](docs/core/README.md) |
| Content search | Built and checked here. The service and the indexer that use it are in [search](https://github.com/coe-dsai-tilp/search) | [docs/search/](docs/search/README.md) |
| Forum | A draft, in `commons` (`src/forum/`, `docs/forum/`). Its migrations come here later | [commons](https://github.com/coe-dsai-tilp/commons/tree/develop/docs/forum) |

This repository holds schemas only. There is no application code here.

## Where to look

| To learn | Read |
|----------|------|
| How the services are kept apart, and what each gets from Core | [docs/architecture.md](docs/architecture.md) |
| What exists now and what was tested | [STATE_SUMMARY.md](STATE_SUMMARY.md) |
| What changed in each version | [CHANGELOG.md](CHANGELOG.md) |
| What is pending or undecided | [HANDOVER.md](HANDOVER.md) |
| How to work here: branches, commits, reviews | [docs/conduct.md](docs/conduct.md) |
| How to write and run a migration | [docs/conduct-migrations.md](docs/conduct-migrations.md) |

## Quick start

This sets up the search database. For Core, see
[docs/core/](docs/core/README.md). You need:

- PostgreSQL 16 or later (tested on 16.16 and 18.0), with `psql` and `pg_dump`
  on `PATH`.
- [pgvector](https://github.com/pgvector/pgvector) 0.8 or later.
- [dbmate](https://github.com/amacneil/dbmate).

```sh
git clone https://github.com/coe-dsai-tilp/pgdb.git
cd pgdb

export DATABASE_URL="postgres://USER:PASSWORD@localhost:5432/search_dev?sslmode=disable"
export DBMATE_MIGRATIONS_DIR=src/search/migrations

dbmate --no-dump-schema up
psql "$DATABASE_URL" -c '\dt search_*'
```

You should see five tables: `search_run`, `search_index`, `search_item`,
`search_unit` and `search_chunk`. The database user must own the database and be
allowed to create roles. On an ordinary server only a superuser can create the
`vector` extension, so for any other user an administrator runs
`CREATE EXTENSION vector` first.

**Do not run a migration file with `psql -f`.** Each file holds both the up and
the down part, so it would make the tables and drop them again. Always use
dbmate.

To check a change without touching any database of yours:

```sh
src/search/migrations/tests/run.sh
```

## Layout

```
docs/                            architecture and conduct, for every service
docs/<service>/                  data model and notes of one service
src/<service>/migrations/        one file per change, in dbmate format
src/<service>/migrations/tests/  run.sh and the checks
src/<service>/schema.sql         dump of the whole database, by dbmate
```

This is the layout `commons` uses for the forum.

## Licence

See [LICENSE.md](LICENSE.md).
