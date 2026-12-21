# Conduct: database migrations

Rules for changing the database schema. Companion to [conduct.md](conduct.md).
They follow `docs/conduct-migrations.md` in `commons`, cut down to what applies
here.

## Tool

- [dbmate](https://github.com/amacneil/dbmate). One binary, plain SQL.
- Migrations live in `src/migrations/`. The schema dump is `src/schema.sql`.
- PostgreSQL 16 or later _(assumed)_, with pgvector 0.8 or later, for the HNSW
  index and its iterative scan.
- The role that runs the migrations must be allowed to create the `vector`
  extension.
- The connection comes from `DATABASE_URL`. Never commit it.
- These migrations build on Core, so Core's migrations from `commons` run
  first, in the same database. Name both folders, Core first. dbmate keeps one
  record of what has run for both.

```sh
export DBMATE_SCHEMA_FILE=src/schema.sql
core=../commons/src/migrations

dbmate -d src/migrations new add_search_thing   # new file
dbmate -d $core -d src/migrations up            # apply pending, then dump
dbmate -d $core -d src/migrations status
dbmate -d $core -d src/migrations rollback      # development only
```

## Files

- Name: `YYYYMMDDHHMMSS_short_name.sql`, as `dbmate new` makes it. The time
  must come after Core's latest migration.
- Tables and functions start with `search_`, so they never clash with Core.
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
- `created_at timestamptz NOT NULL DEFAULT now()`. Add `updated_at`, with Core's
  `set_updated_at()` trigger, unless the rows never change.
- Every table has `meta jsonb NOT NULL DEFAULT '{}'` with a GIN index, for minor
  matters. No secrets in it.
- Enums are `text` with a `CHECK` constraint, so adding a value is an ordinary
  migration.
- Always `timestamptz`. The database time zone is `Asia/Kolkata`, set by Core.
- Index every foreign key that is searched or joined on.
- Foreign keys do not cascade on delete, unless the data model says the child is
  erased with the parent.
- Rules the data model asks the database to enforce are constraints or triggers.
  Triggers raise with SQLSTATE `23514` and a stable message.
- Never add a column to a Core table or change one from here. Ask `commons`.

## Checking a change

```sh
src/migrations/tests/run.sh
```

It starts a throwaway PostgreSQL, applies Core from a clone of `commons` at a
fixed commit, then applies every migration here, rolls them back, applies them
again, and runs the checks. It needs `initdb`, `pg_ctl`, `psql`, `pg_dump`,
`git` and `dbmate` on `PATH`, pgvector installed, and `commons` cloned next to
this repository (or `COMMONS_DIR` set). `COMMONS_REF` picks another commit of
Core.

To check that search still works with the API, apply its migrations too:

```sh
EXTRA_MIGRATIONS=../api/db/migrations src/migrations/tests/run.sh
```

To refresh the schema dump in the same run:

```sh
SCHEMA_FILE=$PWD/src/schema.sql src/migrations/tests/run.sh
```
