# State summary

As of 2026-12-21. Written so a new reader can pick up cold. Read
[HANDOVER.md](HANDOVER.md) next.

## Project

The PostgreSQL schema for uploaded content and its search: items, versions,
searchable units, the vector index and audit events. It is separate from the
Core schema in `commons`, and how the two fit together is not decided.

## What exists

| Area | Where | State |
|------|-------|-------|
| Migrations | `src/migrations/` | 2 files, `dbmate`. Dump in `src/schema.sql`. Checks pass |
| Checks | `src/migrations/tests/` | Apply, roll back all, re-apply, constraint checks |
| Data model | `docs/data-model.md` | Terms, diagram, tables, lifecycle, example queries |
| Conduct | `docs/conduct*.md` | General, migrations |

## Tables

| Table | Holds |
|-------|-------|
| `users` | The people who own content or act on it, by sign-in subject |
| `content_items` | One row per upload: title, status, visibility, protection tier, lock reason |
| `content_versions` | Each uploaded version, with its S3 key and checksum |
| `searchable_units` | Parts of a version, such as a page, with the place they came from |
| `vsus` | Text chunks with their embedding and keyword column. This is what search reads |
| `audit_events` | Who did what to which object, and why |

Files stay in S3. The database holds only their keys. Details are in
[docs/data-model.md](docs/data-model.md).

## Checks, last run 2026-12-21

- Migrations: apply, roll back all, re-apply, constraint checks.
  `OK: 2 migrations`, on PostgreSQL 18.0 with pgvector.
- Not tested: load, search quality, and running next to the Core schema.

## Open

See HANDOVER.md, "Open decisions".
