# Search

Search over the content of Runs, by meaning and by keyword, with the access
rules of the platform built in. It finds a page, a slide or a moment in a video.
Searching for Courses is something else, and is Core's (`POST /courses/search`).

| File | Content |
|------|---------|
| [data-model.md](data-model.md) | What comes from Core, the tables, who finds what, how to search and index |
| [migrations.md](migrations.md) | How the search database is built and checked |

The SQL is in [src/search/migrations/](../../src/search/migrations/), and the
dump is [src/search/schema.sql](../../src/search/schema.sql).

`commons` describes content search in
[services-split.md](https://github.com/coe-dsai-tilp/commons/blob/develop/docs/services-split.md),
section 11.
