# Conduct: database migrations

Rules for changing the schema of any service here. Companion to
[conduct.md](conduct.md). They follow `docs/conduct-migrations.md` in `commons`,
cut down to what applies here. What belongs to one service is in its own folder,
for example [search/migrations.md](search/migrations.md).

## Tool

- [dbmate](https://github.com/amacneil/dbmate). One binary, plain SQL.
- Migrations live in `src/<service>/migrations/`. The schema dump is
  `src/<service>/schema.sql`.
- PostgreSQL 16 or later _(assumed)_.
- The role that runs the migrations owns the database and may create roles.
- The connection comes from `DATABASE_URL`, one per service. Never commit it.
- Every service, Core included, has its own database. The migrations of one never
  run in the database of another.

For search:

```sh
export DBMATE_MIGRATIONS_DIR=src/search/migrations
export DBMATE_SCHEMA_FILE=src/search/schema.sql

dbmate new add_search_thing   # new file
dbmate up                     # apply pending, then dump the schema
dbmate status
dbmate rollback               # development only
```

## Files

- Name: `YYYYMMDDHHMMSS_short_name.sql`, as `dbmate new` makes it.
- One concern per file.
- Every file has `-- migrate:up` and `-- migrate:down`.
- A migration that has reached `develop` and run anywhere shared is never
  edited. Write a new one.
- Commit `schema.sql` with the migration, so review sees the result.
- Update the data model of the service in the same change.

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

The same as in `commons`. Where Core's older tables differ, see
[core/README.md](core/README.md).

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
- In the other services, Core's ids are plain `uuid` columns, with no foreign key
  to Core.
- A value that Core owns, such as a Run's status, has no `CHECK` in the other
  services. A value
  that a service does not know must hide the content, not stop the copy.

## Roles

- Core keeps the roles `commons_app` and `commons_worker`, see [core/README.md](core/README.md).
- `<service>_app` is for the API of the service, and `<service>_worker` for its
  worker. Each gets only what it needs.
- Both are `NOLOGIN` groups. Login users come from the infrastructure code.
- Roles belong to the whole server, not to one database. So their names start
  with the service, a migration creates them only if they are missing, and a
  rollback leaves them.

## Checking a change

Each service has a `tests/run.sh`, which works on a throwaway PostgreSQL:

```sh
src/search/migrations/tests/run.sh
```
