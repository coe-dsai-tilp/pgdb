# Data model

Search over the content of Runs. This repository adds a search layer to the Core
schema of [commons](https://github.com/coe-dsai-tilp/commons), which owns users,
courses, Runs, content, roles and the audit log. `commons` is the authority.
Where the two disagree, follow `commons`. Items marked _(assumed)_ need
confirmation.

The columns themselves are in the migrations in `src/migrations/`.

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

The design comes from Rabeeh's search schema: searchable units, chunks, a
vector and a keyword column per chunk, the HNSW and GIN indexes, model tracking
and anchors. What it duplicated of Core (users, content items, versions,
moderation and audit) is gone.

## Terms

| Term | Meaning | Table |
|------|---------|-------|
| Index | The search data of one Run revision, made with one embedding model | `search_index` |
| Item | One item of that revision, with its manifest flags | `search_item` |
| Searchable unit (SU) | Text a model wrote from one part of an item | `search_unit` |
| Anchor | The place in the item that a unit or chunk came from, as JSON | `anchor` columns |
| Chunk | A piece of a unit, small enough to embed, with its vector. Also called a VSU | `search_chunk` |
| Summary | One chunk that stands for a whole item, for broad queries | `search_chunk` |

Examples of an anchor: `{"page_start": 12, "page_end": 13}`, `{"slide": 4}`,
`{"sheet": "Grades", "range": "A1:F40"}`, `{"t_start": 870, "t_end": 960}`.

## Diagram

Keys and links only. `run` is Core's.

```mermaid
erDiagram
    direction LR
    run ||--o{ search_index : "indexed as"
    run ||--o{ search_item : "has, per revision"
    search_item ||--o{ search_unit : "is split into"
    search_unit |o--o{ search_chunk : "is cut into"
    search_index ||--o{ search_chunk : holds

    run {
        uuid id PK
    }
    search_index {
        uuid id PK
        uuid run_id FK
        int rev_no
    }
    search_item {
        uuid id PK
        uuid run_id FK
        int rev_no
        text item_id
    }
    search_unit {
        uuid id PK
        uuid search_item_id FK
    }
    search_chunk {
        uuid id PK
        uuid search_index_id FK
        uuid search_item_id FK
        uuid search_unit_id FK
    }
```

A chunk also points to its item directly, so that a summary, which has no unit,
still has one. The keys include the Run and revision, so an index, an item and
a unit of different revisions can never be mixed in one chunk.

## Tables

All tables follow the conventions of `commons`: `uuid` ids, singular names,
`meta` with a GIN index, `created_at`, and `updated_at` with its trigger unless
the rows never change.

### search_index

- One row per Run revision and embedding model. Two models can index the same
  revision side by side, which is how a model is swapped: index with the new
  one, compare, then delete the old index.
- `status` is `queued`, `processing`, `succeeded` or `failed`, like a Core Job.
  Only `succeeded` indexes are searched. `finished_at` is set exactly when the
  status is final, and `problem` says why it failed.
- `rev_no` must be a revision of the Run. A trigger checks it, since a foreign
  key into `run.revisions` is not possible.

### search_item

- One row per item of a revision. `item_id` is Core's stable id (`ccc-rrr-ii`),
  and a trigger checks that it is in the revision's `item_ids`.
- `teaser`, `preview` and `hidden` are the item's flags in the manifest.
  `starts_at` comes from the revision's schedule. Null means the item starts
  with the Run. A revision never changes, so these are copied once.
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
- `ts_config` is the text search configuration of the Run's language
  (`run.meta.language` in Core). `tsv` is filled by the database from it.
- `embedding` has 1024 dimensions, the size of the embedding model. A model
  with another size needs a migration.
- A chunk is never changed. Indexing again writes a new index with new chunks.

| Index | Used for |
|-------|----------|
| `search_chunk_embedding_idx` | Vector search, by cosine distance (HNSW) |
| `search_chunk_tsv_idx` | Keyword search (GIN) |
| `search_chunk_item_idx` | The access filter, by item |

### Deletes

The search tables are derived data, so the data model says they are erased with
their parent: deleting an index deletes its chunks, and deleting an item
deletes its units and chunks. Nothing here deletes Core rows, and a Core Run
cannot be deleted while search data points to it.

## Who finds what

Search returns an item only to someone who may read it, by the decision table
in `commons` `docs/api.md`, flow 3. The functions are in
`src/migrations/20261221015200_search_access.sql`.

- Only the current revision of a Run is searched.
- A `draft`, `submitted` or `suspended` Run is found only by holders of
  `run.write`, `run.approve` or `run.takedown` on it. Suspending a Run hides
  it from search at once, because search reads the Run's status itself.
- Holders of `run.write` or `run.approve` find every item, hidden or not
  started too, so authors can check their work.
- Otherwise a `hidden` item is never found, and a `teaser` item is found by
  anyone.
- A learner (`content.read_enrolled`) finds items that have started.
- An `open` Run with audience `all` is found by anyone, and so are the
  `preview` items of a `preview` Run with audience `all`.
- With audience `run_auditor`, the User needs `content.read` (open) or
  `preview.read` (preview items), and the item must have started.
- Anonymous and suspended Users hold no permissions.

Permissions are checked on the Run, its Course, its Org and the platform, as in
Core. The check is `search_has_permission()`, a stand-in for Core's
`access_check()`, which `commons` has not built yet.

## Searching

Two functions, both with the access filter built in. Neither returns the full
text: a snippet is at most 200 characters.

```sql
-- By meaning. $2 is the query's vector, made by the model named.
SELECT * FROM search_by_vector($1::uuid, $2::vector, 'model-id', 'model-version', 20);

-- By keyword, for exact terms such as names, codes and formulas.
SELECT * FROM search_by_keyword($1::uuid, 'learning rate', 'model-id', 'model-version', 20);
```

`$1` is the caller's `app_user.id`, or null when signed out. Each returns the
chunk, the Run, the item id, the anchor and a snippet, best first. The
application merges the two lists, for example by reciprocal rank fusion, and
groups the results by item. `search_by_vector` uses the iterative HNSW scan of
pgvector 0.8, so the filter does not leave it short of results.

## Indexing

Done by a worker, outside this repository:

1. Insert a `search_index` row, `queued`, for the Run revision and the model.
2. Insert `search_item` rows from the revision's manifest.
3. Write each unit to S3 and insert `search_unit` rows.
4. Insert the chunks with their vectors.
5. Set the index to `succeeded`, with `finished_at`. Search sees it from then.

Old revisions stay searchable by nobody, because only the current revision is
searched. Deleting their index rows removes their chunks.
