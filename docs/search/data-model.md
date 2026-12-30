# Data model

Search over the content of Runs. Search is a service with its own database (see
[architecture.md](../architecture.md)). Core
([core/](../core/README.md)) owns users, courses, Runs, content, roles and
permissions. [commons](https://github.com/coe-dsai-tilp/commons) is the authority. Where the two
disagree, follow `commons`. Items marked _(assumed)_ need confirmation.

The columns themselves are in the migrations in `src/search/migrations/`.

## The idea

A Run's content is a bundle in S3, one revision after another (Core,
`run.revisions`). For each revision, an indexing worker reads the items, has a
model write a text description of each part of an item, cuts that text into
chunks, and turns each chunk into a vector. A search matches the chunks and
points to the item and the place in it: a page, a slide or a time in a video.

```
Run revision -> item -> searchable units -> chunks with vectors -> result
```

Search is a derived index. It never decides who sees what on its own. It
follows Core: the Run's status, its access mode and audience, the item's flags
and start, and the caller's permissions.

The old design is kept: searchable units, chunks, a vector and a keyword column
per chunk, the HNSW and GIN indexes, model tracking and anchors. What it
duplicated of Core (users, content items, versions, moderation and audit) is
gone.

## What comes from Core

Search reads no table of Core and has no foreign key to one.

| From Core | How | Kept |
|-----------|-----|------|
| The caller's permissions | The service asks Core on each request, and sets `search.grants` for one transaction | Never |
| Each Run's status, access and current revision | The worker asks Core regularly, and stores the answer with `search_run_put()` | In `search_run` |
| The items of a revision | The worker reads the revision's manifest | In `search_item` |

The worker asks Core, so Core never waits for search. Whether Core also tells
search about changes is open. The copy
in `search_run` and the Core call that fills it are not in `commons` yet, see
[HANDOVER.md](../../HANDOVER.md).

## Terms

| Term | Meaning | Table |
|------|---------|-------|
| Run copy | The access settings of a Run, as Core last gave them | `search_run` |
| Index | The search data of one Run revision, made with one embedding model | `search_index` |
| Item | One item of that revision, with its manifest flags | `search_item` |
| Searchable unit (SU) | Text a model wrote from one part of an item | `search_unit` |
| Anchor | The place in the item that a unit or chunk came from, as JSON | `anchor` columns |
| Chunk | A piece of a unit, small enough to embed, with its vector. Also called a VSU | `search_chunk` |
| Passage | One sentence of a chunk, or a piece of a long one, with its own vector. Shown as the snippet | `search_passage` |
| Summary | One chunk that stands for a whole item, for broad queries | `search_chunk` |

Examples of an anchor: `{"page_start": 12, "page_end": 13}`, `{"slide": 4}`,
`{"sheet": "Grades", "range": "A1:F40"}`, `{"t_start": 870, "t_end": 960}`.

## Diagram

Every table also has `meta` and `created_at`. `search_run`, `search_index` and
`search_unit` have `updated_at`.

```mermaid
erDiagram
    search_run ||--o{ search_index : "indexed as"
    search_run ||--o{ search_item : "has, per revision"
    search_item ||--o{ search_unit : "is split into"
    search_index ||--o{ search_chunk : holds
    search_item ||--o{ search_chunk : "is found by"
    search_unit |o--o{ search_chunk : "is cut into"
    search_chunk ||--o{ search_passage : "has sentences"

    search_run {
        uuid run_id PK "Core's id"
        uuid course_id "Core's id"
        uuid org_id "Core's id"
        text status
        text access_mode
        text access_audience
        timestamptz starts_at
        int current_rev
        timestamptz checked_at
    }
    search_index {
        uuid id PK
        uuid run_id FK
        int rev_no
        text embedding_model_id
        text embedding_model_version
        regconfig ts_config
        text status
        jsonb problem
        timestamptz started_at
        timestamptz finished_at
    }
    search_item {
        uuid id PK
        uuid run_id FK
        int rev_no
        text item_id "Core's id"
        text title
        text kind
        bool teaser
        bool preview
        bool hidden
        timestamptz starts_at
    }
    search_unit {
        uuid id PK
        uuid search_item_id FK
        int unit_no
        text modality
        jsonb anchor
        text s3_key
        jsonb generated_by
    }
    search_chunk {
        uuid id PK
        uuid search_index_id FK
        uuid run_id FK
        int rev_no FK
        uuid search_item_id FK
        uuid search_unit_id FK
        int chunk_no
        text chunk_kind
        jsonb anchor
        text context
        text chunk_text
        regconfig ts_config FK
        tsvector tsv
        vector embedding
    }
    search_passage {
        uuid id PK
        uuid search_chunk_id FK
        int passage_no
        text passage_text
        vector embedding
    }
```

A chunk also points to its item directly, so that a summary, which has no unit,
still has one. The keys include the Run and revision, so an index, an item and
a unit of different revisions can never be mixed in one chunk.

## Tables

All tables follow the conventions of `commons`: `uuid` ids, singular names,
`meta` with a GIN index, `created_at`, and `updated_at` with its trigger unless
the rows never change.

### search_run

- One row per Run, with the settings that decide who may read it. No
  permissions and no personal data.
- Written only through `search_run_put()`. `checked_at` is when the worker asked
  Core, and an answer to an earlier question than the one stored is ignored.
- `status`, `access_mode` and `access_audience` have no `CHECK`. If Core adds a
  status that search does not know, the Run is hidden.

### search_index

- One row per Run revision and embedding model. Two models can index the same
  revision side by side, which is how a model is swapped: index with the new
  one, compare, then delete the old index.
- `status` is `queued`, `processing`, `succeeded` or `failed`, like a Core Job.
  Only `succeeded` indexes are searched. `finished_at` is set exactly when the
  status is final, and `problem` says why it failed.
- `rev_no` is a revision of the Run. Only Core knows which exist, so the worker
  takes it from Core and the database does not check it.
- `ts_config` is the text search configuration of the Run's language
  (`run.meta.language` in Core).

### search_item

- One row per item of a revision. `item_id` is Core's stable id (`ccc-rrr-ii`),
  which the worker takes from the revision's `item_ids`.
- `teaser`, `preview` and `hidden` are the item's flags in the manifest.
  `starts_at` comes from the revision's schedule. Null means the item starts
  with the Run. A revision never changes, so these are copied once, and a
  trigger refuses any change. To correct an item, delete it and index it again.
- `kind` is the item's kind in the manifest, for example `video`.

### search_unit

- The text is a Markdown file at `s3_key`, in the uploads or content bucket
  _(assumed)_.
- `modality` is the kind of source: `text`, `pdf`, `slides`, `sheet`, `image`
  or `video` _(list assumed)_.
- `generated_by` records the model and the prompt version, so that old units
  can be found and written again.

### search_chunk

- `chunk_kind` is `chunk`, with a unit, or `summary`, without one.
- `context` is the text put before the chunk when it was embedded, for example
  the course and lecture. Kept so that embedding again gives the same vector.
- `ts_config` is the same as in its index, and a foreign key checks that. `tsv`
  is filled by the database from it.
- `embedding` has 1024 dimensions, the size of the embedding model. A model
  with another size needs a migration.
- A chunk is never changed. Indexing again writes a new index with new chunks.

| Index | Used for |
|-------|----------|
| `search_chunk_embedding_idx` | Vector search, by cosine distance (HNSW) |
| `search_chunk_tsv_idx` | Keyword search (GIN) |
| `search_chunk_item_idx` | Deleting an item |

A search in one Run reads its chunks through the unique key that starts with
`search_index_id`.

### search_passage

- The sentences of a chunk, in order, from `passage_no` 0. A sentence of more
  than 200 characters is cut into pieces. A summary has none.
- `embedding` is made by the same model as the chunk's, from the passage alone.
- Passages are used for snippets only. They do not change what is found or its
  order.
- The vectors have no index, because only the passages of one chunk are compared
  at a time.
- A passage is never changed. It takes about 6 KB, nearly all of it the vector,
  so with 8 passages per chunk this is the largest table.
- An index made before this table came (`20261228235500`) has no passages. Its
  snippets are the start of the chunk. To get snippets that show the match, make
  the index again.

### Deletes

The search tables are derived data, so the data model says they are erased with
their parent: deleting an index deletes its chunks, deleting an item deletes its
units and chunks, and deleting a chunk deletes its passages. A `search_run` row
cannot be deleted while search data points to it.

## Who finds what

Search returns an item only to someone who may read it, by the decision table
in `commons` `docs/api.md`, flow 3. The functions are in
`src/search/migrations/20261222180400_search_access.sql`.

- Only the current revision of a Run is searched.
- A `draft`, `submitted` or `suspended` Run is found only by holders of
  `run.write`, `run.approve` or `run.takedown` on it.
- Holders of `run.write` or `run.approve` find every item, hidden or not
  started too, so authors can check their work.
- Otherwise a `hidden` item is never found, and a `teaser` item is found by
  anyone.
- A learner (`content.read_enrolled`) finds items that have started.
- An `open` Run with audience `all` is found by anyone, and so are the
  `preview` items of a `preview` Run with audience `all`.
- With audience `run_auditor`, the User needs `content.read` (open) or
  `preview.read` (preview items), and the item must have started.
- Someone signed out holds no permissions, and finds public items only.

Permissions are checked on the Run, its Course, its Org and the platform, as in
Core.

## Searching

Two functions, both with the access filter built in. Neither returns the full
text: a snippet is at most 200 characters. The API's role, `search_app`, can call
these two and cannot read any table. That guards against a forgotten filter. It
does not guard against a service that sets false permissions, because the
database trusts `search.grants`.

```sql
BEGIN;
-- What Core said this caller may do. Leave it out for someone signed out.
SELECT set_config('search.grants', $1, true);

-- By meaning. $2 is the query's vector, made by the model named.
SELECT * FROM search_by_vector($2::vector, 'model-id', 'model-version', 20);

-- By keyword, for exact terms such as names, codes and formulas.
SELECT * FROM search_by_keyword('learning rate', 'model-id', 'model-version', 20);

-- In one Run only. Both functions take its id last.
SELECT * FROM search_by_keyword('learning rate', 'model-id', 'model-version', 20, $3);
COMMIT;
```

`search.grants` is a JSON array, in the form the forum uses:

```json
[{"permission": "content.read", "scope_type": "run", "scope_id": "..."}]
```

Core nests the scope, as `"scope": {"type": ..., "id": ...}`, so the service
puts it in this form first. Set it with `true`, for the transaction only.
Otherwise a pooled connection would keep one caller's permissions for the next.

Each function returns the chunk, the Run and its revision, the item id, the
anchor and a snippet, best first. Equal results come in the same order, except when
the HNSW index is used (see below): there, equal chunks can come in another order when
the limit changes. The application merges the two lists, for example by reciprocal rank
fusion, and groups the results by item.

- **At most 3 chunks of one item**, the best ones, so that a long lesson does not
  fill the list. The limit counts what is left, and is never more than 300.
- **One Run.** Without the last argument, all Runs are searched. With it, only that
  Run, and the access rules still apply. Every chunk of the Run is compared, so the
  answer is exact.
- **All Runs, by vector.** If the caller may read at most 10,000 chunks, all of them are
  compared, and the answer is exact. Otherwise the function first takes 10 times the
  limit from the HNSW index, and then keeps 3 per item. If one item has more good chunks
  than that, fewer items are found. The index scans iteratively (pgvector 0.8), but it
  stops after 20,000 chunks. So with very many chunks, a caller who may read more than
  10,000 of them can still get fewer results than there are.
- **By keyword**, the query is read in each language in use, and matches a chunk only
  in its own. The answer is exact.
- **The snippet** is one passage of the chunk. By vector it is the passage nearest to
  the query. By keyword it is the one with the most different words of the query, or
  the first of equal ones. A chunk without passages gives its first 200 characters.

### What the search service must do

The database cannot do these. They are for the service, in the `search` repository.

1. Ask Core for the caller's permissions on every request:
   `GET /users/me/permissions` with `content.read_enrolled`, `content.read`,
   `preview.read`, `run.write`, `run.approve` and `run.takedown`. Never keep the
   answer. Refuse a suspended User, as Core does.
2. Before answering, check the Runs found with Core, and drop any whose access or
   revision has changed. The copy narrows the search. Core has the last word.
3. Wait only briefly for Core. If it does not answer, return an error and no
   results, not even public ones. The copy may be old: a Run suspended just before
   would still be found.

Someone signed out has no permissions to ask for. The service skips step 1 for them,
searches without permissions, and still does step 2.

## Indexing

Done by a worker, outside this repository:

1. Store the Run's settings with `search_run_put()`, and keep them fresh.
2. Insert a `search_index` row, `queued`, for the Run revision, the model and
   the language.
3. Insert `search_item` rows from the revision's manifest.
4. Write each unit to S3 and insert `search_unit` rows.
5. Insert the chunks with their vectors, in the index's language. Insert the passages
   of each chunk that is not a summary, with their vectors.
6. Set the index to `succeeded`, with `finished_at`. Search sees it from then.

When a Run gets a new current revision, it has no results until that revision is
indexed.

Old revisions are kept but found by nobody, because only the current revision is
searched. Deleting their index rows removes their chunks.
