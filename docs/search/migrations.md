# Search migrations

How the search database is built. It follows
[conduct-migrations.md](../conduct-migrations.md). This page lists only what
belongs to search.

## What is particular to search

| Point | Search |
|-------|--------|
| Names | Tables and functions start with `search_`. The two shared trigger functions, `set_updated_at()` and `forbid_change()`, have the names used in `commons` |
| Extension | pgvector 0.8 or later, for the HNSW index and its iterative scan |
| `search_app` | For the search API. It may only call `search_by_vector()` and `search_by_keyword()` |
| `search_worker` | For the indexing worker. Each migration grants it what it needs, table by table |
| Functions | One that reads the tables for `search_app` is `SECURITY DEFINER`, with a fixed `search_path`. Every search function is revoked from `PUBLIC` |

On an ordinary server only a superuser can create the `vector` extension. For
any other role, an administrator creates it first, and the migration then leaves
it as it is.

## The files

| File (in `src/search/migrations/`) | Content |
|------|---------|
| `20261222180000_baseline` | Time zone, the two roles, `set_updated_at()` and `forbid_change()` |
| `20261222180100_search_run` | `search_run`, the copy of each Run's settings, and `search_run_put()`, the only way to write it |
| `20261222180200_search_index` | `search_index` and `search_item` |
| `20261222180300_search_chunks` | pgvector, `search_unit`, `search_chunk` and their indexes |
| `20261222180400_search_access` | Who may read what, and the two search functions |
| `20261228235500_search_passages` | `search_passage`, and the two search functions again: one Run only, at most 3 chunks of an item, and snippets that show the match |
| `20261230150000_search_few_readable` | The two search functions again: a caller who may read at most 10,000 chunks finds all of them by vector, and the right snippet for a query such as `signal or -tree` |

## Checking a change

```sh
src/search/migrations/tests/run.sh
```

It starts a throwaway PostgreSQL, applies every migration, rolls them all back,
checks that no table or function is left, applies them again, and runs
`tests/search.sql`. It needs `initdb`, `pg_ctl`, `psql`, `pg_dump` and `dbmate`
on `PATH`, and pgvector installed. It does not need `commons`.

To refresh the schema dump in the same run:

```sh
SCHEMA_FILE=$PWD/src/search/schema.sql src/search/migrations/tests/run.sh
```
