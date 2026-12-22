# Conduct: database migrations

Rules for changing the database schema. Companion to [conduct.md](conduct.md).
They follow `docs/conduct-migrations.md` in `commons`, cut down to what applies
here.

## Tool

- [dbmate](https://github.com/amacneil/dbmate). One binary, plain SQL.
- Migrations live in `src/migrations/`. The schema dump is `src/schema.sql`.
- PostgreSQL 16 or later _(assumed)_, with pgvector 0.8 or later, for the HNSW
  index and its iterative scan.
- The role that runs the migrations owns the database and may create roles. Only
  a superuser can create the `vector` extension. For any other role, an
  administrator creates it first, and the migration then leaves it as it is.
- The connection comes from `DATABASE_URL`. Never commit it.
- Search has its own database. Core's migrations never run in it, and these
  never run in Core's.

```sh
export DBMATE_MIGRATIONS_DIR=src/migrations
export DBMATE_SCHEMA_FILE=src/schema.sql

dbmate new add_search_thing   # new file
dbmate up                     # apply pending, then dump the schema
dbmate status
dbmate rollback               # development only
```

## Files

- Name: `YYYYMMDDHHMMSS_short_name.sql`, as `dbmate new` makes it.
- Tables and functions start with `search_`. The two shared trigger functions,
  `set_updated_at()` and `forbid_change()`, have the names used in `commons`.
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

The same as in `commons`.

- Table and column names are `snake_case`. Tables are singular.
- `id uuid PRIMARY KEY DEFAULT gen_random_uuid()`.
- `created_at timestamptz NOT NULL DEFAULT now()`. Add `updated_at`, with the
  `set_updated_at()` trigger, unless the rows never change.
- Every table has `meta jsonb NOT NULL DEFAULT '{}'` with a GIN index, for minor
  matters. No secrets in it.
- Enums are `text` with a `CHECK` constraint, so adding a value is an ordinary
  migration.
- Always `timestamptz`. The database time zone is `Asia/Kolkata`, set by the
  first migration.
- Index every foreign key that is searched or joined on.
- Foreign keys do not cascade on delete, unless the data model says the child is
  erased with the parent.
- Rules the data model asks the database to enforce are constraints or triggers.
  Triggers raise with SQLSTATE `23514` and a stable message.
- Core's ids are plain `uuid` columns, with no foreign key to Core.
- A value that Core owns, such as a Run's status, has no `CHECK` here. A value
  that search does not know must hide the Run, not stop the copy.

## Roles

- `search_app` is for the search API. It may only call `search_by_vector()` and
  `search_by_keyword()`.
- `search_worker` is for the indexing worker. Each migration grants it what it
  needs, table by table.
- Both are `NOLOGIN` groups. Login users come from the infrastructure code.
- A function that reads the tables for `search_app` is `SECURITY DEFINER`, with a
  fixed `search_path`. Every search function is revoked from `PUBLIC`.

## Checking a change

```sh
src/migrations/tests/run.sh
```

It starts a throwaway PostgreSQL, applies every migration, rolls them all back,
checks that no table or function is left, applies them again, and runs the
checks. It needs `initdb`, `pg_ctl`, `psql`, `pg_dump` and `dbmate` on `PATH`,
and pgvector installed. It does not need `commons`.

To refresh the schema dump in the same run:

```sh
SCHEMA_FILE=$PWD/src/schema.sql src/migrations/tests/run.sh
```
