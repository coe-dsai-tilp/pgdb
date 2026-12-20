# pgdb

The PostgreSQL schema for uploaded learning content and the search over it, for
the MOOC platform of [coe-dsai-tilp](https://github.com/coe-dsai-tilp).

It covers content items and their versions, the text that is searched, the
vector and keyword indexes, and the audit log. It does not cover courses,
enrolments or roles. Those are the Core schema, in
[commons](https://github.com/coe-dsai-tilp/commons). How the two fit together is
not decided yet, see [HANDOVER.md](HANDOVER.md).

This repository holds the schema only. There is no application code here.

## Where to look

| To learn | Read |
|----------|------|
| What the tables mean, with a diagram and example queries | [docs/data-model.md](docs/data-model.md) |
| What exists now and what was tested | [STATE_SUMMARY.md](STATE_SUMMARY.md) |
| What is pending or undecided | [HANDOVER.md](HANDOVER.md) |
| How to work here: branches, commits, reviews | [docs/conduct.md](docs/conduct.md) |
| How to write and run a migration | [docs/conduct-migrations.md](docs/conduct-migrations.md) |
| The full schema in one file | [src/schema.sql](src/schema.sql) |

## Quick start

You need:

- PostgreSQL 16 or later _(assumed, tested on 18.0)_, with `psql` and `pg_dump`
  on `PATH`.
- [pgvector](https://github.com/pgvector/pgvector) 0.5 or later.
- [dbmate](https://github.com/amacneil/dbmate).

```sh
git clone https://github.com/coe-dsai-tilp/pgdb.git
cd pgdb
git switch develop

export DATABASE_URL="postgres://USER:PASSWORD@localhost:5432/pgdb_dev?sslmode=disable"
export DBMATE_MIGRATIONS_DIR=src/migrations

dbmate --no-dump-schema up   # makes the database if needed, applies the migrations
psql "$DATABASE_URL" -c '\dt'
```

You should see six tables and `schema_migrations`, where dbmate records what has
run. The database user must be allowed to create the `vector` extension.

**Do not run a migration file with `psql -f`.** Each file holds both the up and
the down part, so it would make the tables and drop them again. Always use
dbmate.

To check a change without touching any database of yours:

```sh
src/migrations/tests/run.sh
```

## Layout

```
docs/                    data model and conduct
src/migrations/          one file per change, in dbmate format
src/migrations/tests/    run.sh and the constraint checks
src/schema.sql           dump of the whole schema, written by dbmate
```

## Licence

See [LICENSE.md](LICENSE.md).
