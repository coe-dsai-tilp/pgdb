# Conduct: database migrations

Rules for changing the database schema. Companion to [conduct.md](conduct.md).
They follow `docs/conduct-migrations.md` in `commons`, cut down to what applies
here.

## Tool

- [dbmate](https://github.com/amacneil/dbmate). One binary, plain SQL.
- Migrations live in `src/migrations/`. The schema dump is `src/schema.sql`.
- PostgreSQL 16 or later _(assumed)_, with pgvector 0.5 or later for the HNSW
  index.
- The role that runs the migrations must be allowed to create the `vector`
  extension.
- The connection comes from `DATABASE_URL`. Never commit it.

```sh
export DBMATE_MIGRATIONS_DIR=src/migrations
export DBMATE_SCHEMA_FILE=src/schema.sql

dbmate new add_visibility_check   # new file
dbmate up                         # apply pending, then dump the schema
dbmate status
dbmate rollback                   # development only
```

## Files

- Name: `YYYYMMDDHHMMSS_short_name.sql`, as `dbmate new` makes it.
- One concern per file.
- Every file has `-- migrate:up` and `-- migrate:down`.
- A migration that has reached `develop` and run anywhere shared is never
  edited. Write a new one.
- Commit `src/schema.sql` with the migration, so review sees the result.
- Update [data-model.md](data-model.md) in the same change.

## Up and down in one file

dbmate runs only the part it needs: `dbmate up` runs `-- migrate:up`, and
`dbmate rollback` runs `-- migrate:down`. Some other tools use two files,
`name.up.sql` and `name.down.sql`. We do not.

**Never run a migration file with `psql -f` or paste a whole one into a database
tool.** To them the two markers are only comments. They run both parts, which
makes the tables and then drops them, with any data in them.

## Locks and transactions

- dbmate runs each migration in one transaction. Keep it that way.
- Start every up and down block with `SET LOCAL lock_timeout = '5s';`. `LOCAL`
  stops it leaking to the next migration on the same connection.
- `CREATE INDEX CONCURRENTLY` cannot run in a transaction. Give it a file of its
  own, with `-- migrate:up transaction:false`, and one statement. This is only
  needed on tables that already hold data.

## Compatibility: expand, then contract

Migrations run while the old application version is still serving. So every
migration must work with the previous version.

1. **Expand.** Add tables, nullable columns or columns with a default.
2. Deploy code that writes both shapes, then backfill.
3. **Contract.** In a later release, drop what no code reads.

Never rename or retype a column in place.

## Schema conventions

- Table and column names are `snake_case`.
- Enums are `text` with a `CHECK` constraint, so adding a value is an ordinary
  migration.
- Always `timestamptz`.
- The initial schema differs from `commons` in some conventions. The list is in
  [HANDOVER.md](../HANDOVER.md).

## Checking a change

```sh
src/migrations/tests/run.sh
```

It starts a throwaway PostgreSQL, applies every migration, rolls all of them
back, applies them again, and runs the constraint checks. It needs `initdb`,
`pg_ctl`, `psql`, `pg_dump` and `dbmate` on `PATH`, and pgvector installed.

To refresh the schema dump in the same run:

```sh
SCHEMA_FILE=$PWD/src/schema.sql src/migrations/tests/run.sh
```
