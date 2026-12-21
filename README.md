# pgdb

Search over the content of the MOOC platform of
[coe-dsai-tilp](https://github.com/coe-dsai-tilp): vector and keyword search,
with the access rules of the platform built in.

It is a layer on the Core schema of
[commons](https://github.com/coe-dsai-tilp/commons), which owns users, courses,
Runs, content, roles and the audit log. This repository adds only the search
tables and functions, and needs Core in the same database. `commons` is the
authority. Where the two disagree, follow `commons`.

This repository holds the schema only. There is no application code here.

## Where to look

| To learn | Read |
|----------|------|
| What the tables mean, who finds what, how to search | [docs/data-model.md](docs/data-model.md) |
| What exists now and what was tested | [STATE_SUMMARY.md](STATE_SUMMARY.md) |
| What is pending or undecided | [HANDOVER.md](HANDOVER.md) |
| How to work here: branches, commits, reviews | [docs/conduct.md](docs/conduct.md) |
| How to write and run a migration | [docs/conduct-migrations.md](docs/conduct-migrations.md) |

## Quick start

You need:

- PostgreSQL 16 or later _(assumed, tested on 18.0)_, with `psql` and `pg_dump`
  on `PATH`.
- [pgvector](https://github.com/pgvector/pgvector) 0.8 or later.
- [dbmate](https://github.com/amacneil/dbmate).
- A clone of `commons` next to this one, on `develop`.

```sh
git clone https://github.com/coe-dsai-tilp/commons.git
git clone https://github.com/coe-dsai-tilp/pgdb.git
cd pgdb
git switch develop

export DATABASE_URL="postgres://USER:PASSWORD@localhost:5432/pgdb_dev?sslmode=disable"

# Core first, then search. One record of what has run serves both.
dbmate --no-dump-schema -d ../commons/src/migrations -d src/migrations up
psql "$DATABASE_URL" -c '\dt search_*'
```

You should see four tables: `search_index`, `search_item`, `search_unit` and
`search_chunk`. The database user must be allowed to create the `vector`
extension.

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
src/migrations/tests/    run.sh and the checks
src/schema.sql           dump of the whole database, Core included, by dbmate
```

## Licence

See [LICENSE.md](LICENSE.md).
