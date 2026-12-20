# Data model

What the tables mean, how they fit together, and which rules the database keeps.
The columns themselves are in `src/schema.sql`. Items marked _(assumed)_ need
confirmation.

## The idea

A creator uploads a file: a PDF, a slide deck, a sheet, an image, a video or
plain text. A pipeline writes a text description of each part of it, cuts that
text into chunks, and turns each chunk into a vector. A search matches the
chunks and opens the file at the right page, slide or timestamp.

```
file -> version -> searchable units -> chunks with vectors -> search result
```

PostgreSQL holds the metadata, the chunks, the vectors and the keyword index.
The files and the full text of the searchable units stay in S3. The database
holds only their keys.

## Terms

| Term | Meaning | Table |
|------|---------|-------|
| Content item | One uploaded file | `content_items` |
| Version | One upload of that file. A re-upload makes the next version | `content_versions` |
| Searchable unit (SU) | Text a model wrote from one part of a version, such as a page or a slide | `searchable_units` |
| Anchor | The place in the original that an SU or chunk came from, as JSON | `anchor` columns |
| Chunk | A piece of an SU, small enough to embed | `vsus` |
| VSU | Vectorised searchable unit: a chunk, its vector, and what search needs to filter it | `vsus` |
| Embedding | The vector of a chunk. Close vectors mean close meaning | `vsus.embedding` |

Examples of an anchor: `{"page_start": 12, "page_end": 13}`, `{"slide": 4}`,
`{"sheet": "Grades", "range": "A1:F40"}`, `{"t_start": 870, "t_end": 960}`.

## Diagram

Main columns only.

```mermaid
erDiagram
    users ||--o{ content_items : owns
    users ||--o{ vsus : "owner copy"
    users ||--o{ audit_events : acts
    content_items ||--o{ content_versions : has
    content_versions ||--o{ searchable_units : has
    content_versions ||--o{ vsus : has
    searchable_units |o--o{ vsus : "cut into"

    users {
        text sub PK
        text display_name
        timestamptz suspended_at
    }
    content_items {
        text content_id PK
        text owner_id FK
        text title
        int current_version
        text status
        text visibility
        text protection_tier
        text lock_reason
    }
    content_versions {
        text content_id PK, FK
        int version PK
        text s3_raw_key
        text sha256
        bigint size_bytes
    }
    searchable_units {
        text su_id PK
        text content_id FK
        int version FK
        text modality
        jsonb anchor
        text s3_key
        jsonb generated_by
    }
    vsus {
        text chunk_id PK
        text su_id FK
        text content_id FK
        int version FK
        text chunk_kind
        text chunk_text
        tsvector tsv
        vector embedding
        text status
        text visibility
        text owner_id FK
    }
    audit_events {
        bigint event_id PK
        text actor_sub FK
        text action
        text target_type
        text target_id
        text reason
    }
```

Deleting a content item deletes its versions, SUs and chunks. Deleting a user is
refused while they own content or appear in the audit log.

## Tables

### users

- `sub` is the subject the sign-in service issues for the person.
- `suspended_at` is set while a creator is suspended.
- Roles (User, Creator, Moderator) are not stored here. The design takes them
  from the sign-in token.

### content_items

- `status` is the one true status of the item. See Lifecycle.
- `current_version` is the version that is live.
- `visibility` says who may see a published item. The values are not decided.
- `protection_tier`: `A` is access control, `B` adds encrypted streaming and
  view-only documents, `C` adds full DRM for video. `B` is the default.
- `processing_stage` and `error` tell the creator how the pipeline is doing.
- `lock_reason` is what the creator reads while the item is locked.

### content_versions

- One row per upload, with the S3 key, the checksum and the size.

### searchable_units

- The text is a Markdown file at `s3_key`.
- `modality` is the kind of source, such as `text` or `video`.
- `generated_by` records the model and the prompt version, so that old SUs can
  be found and written again.

### vsus

- `chunk_id` is `{su_id}:{n}`. The same input gives the same id, so a retry
  overwrites and does not duplicate.
- `chunk_kind` is `chunk`, or `summary` for one vector that stands for a whole
  item. A summary has no `su_id`.
- `tsv` is filled by the database from `chunk_text`, always as English.
- `status`, `visibility` and `owner_id` are copies from the item, so that search
  can filter without a join.
- `embedding_model_id` and `embedding_model_version` say which model made the
  vector. Vectors from different models cannot be compared.

| Index | Used for |
|-------|----------|
| `vsus_embedding_hnsw` | Vector search, by cosine distance |
| `vsus_tsv_gin` | Keyword search |
| `vsus_filter` | The status and visibility filter |
| `vsus_content` | Updating all chunks of an item |

### audit_events

- One row per action: who, what, on which object, why, and the state before and
  after. `target_id` has no foreign key, because the target may be of any type
  and may be gone.

## Lifecycle

```mermaid
stateDiagram-v2
    [*] --> uploaded
    uploaded --> processing
    processing --> ready
    processing --> failed
    failed --> processing
    ready --> published
    published --> ready
    ready --> locked
    published --> locked
    locked --> published
    ready --> quarantined
    published --> quarantined
    locked --> quarantined
    quarantined --> ready
    ready --> removed
    published --> removed
    quarantined --> removed
    removed --> [*]
```

| Status | Meaning |
|--------|---------|
| `uploaded` | The file is in, the pipeline has not started |
| `processing` | The pipeline is running |
| `failed` | A step failed after its retries |
| `ready` | Processed, not public |
| `published` | Users can find and open it |
| `locked` | A moderator stopped it. The owner sees it read-only, with the reason |
| `quarantined` | A moderator hid it from everyone, the owner too |
| `removed` | Hidden at once, rows and files are deleted later |

Chunks have one more status, `retired`: the chunk belongs to an old version.

## What the database enforces

- Statuses, protection tiers and chunk kinds come from their lists.
- A locked item has a reason that is not blank.
- An item, a chunk and an audit event name a user that exists.
- A version, an SU and a chunk belong to an item and version that exist.

## What the application must do

The database accepts a write that breaks these rules.

- Follow the arrows in Lifecycle. Any listed status can be set from any other.
- Keep `status`, `visibility` and `owner_id` of the chunks in step with the item,
  in the same transaction.
- Set `updated_at` on every change to an item.
- Point `current_version` at a version that exists.
- Give a chunk the same item and version as its SU.
- Never change or delete a row in `audit_events`.
- Check who the caller is. There is no row-level security here.

## Common operations

Lock an item. The three writes go in one transaction, so that the next search no
longer finds it.

```sql
BEGIN;
UPDATE content_items
   SET status = 'locked', lock_reason = 'Copyright claim', updated_at = now()
 WHERE content_id = 'c_42';
UPDATE vsus SET status = 'locked'
 WHERE content_id = 'c_42' AND status <> 'retired';
INSERT INTO audit_events (actor_sub, action, target_type, target_id, reason)
VALUES ('mod_1', 'item.lock', 'content_item', 'c_42', 'Copyright claim');
COMMIT;
```

Search by meaning. `$1` is the vector of the query, made by the same model as the
stored vectors. `$2` is the list of visibilities the caller may see.

```sql
SELECT content_id, anchor, left(chunk_text, 200) AS snippet
  FROM vsus
 WHERE status = 'published' AND visibility = ANY ($2)
 ORDER BY embedding <=> $1
 LIMIT 10;
```

Search by keyword, for exact terms such as names and formulas. The design merges
the two result lists in the application.

```sql
SELECT content_id, anchor, left(chunk_text, 200) AS snippet
  FROM vsus, websearch_to_tsquery('english', $1) AS q
 WHERE status = 'published' AND visibility = ANY ($2) AND tsv @@ q
 ORDER BY ts_rank(tsv, q) DESC
 LIMIT 10;
```

The status and visibility filter is never optional. Without it a search shows
locked and unpublished content.

## Differences from the design

The schema follows a design document that is not in this repository. It differs
on these points.

| Design | Schema |
|--------|--------|
| `users.role_cache` | Missing. Roles come from the sign-in token |
| `vsus.vsu_id`, a `uuid` primary key | Missing. `chunk_id` is the primary key |
| `vsus.created_at` | Missing |
| Six statuses on `vsus` | Nine. It also takes `uploaded`, `processing` and `failed` |
| Keyword search in the language of the content | Always English |
| The context put before a chunk is stored | No column for it |
| Tier `A` always applies, creators choose `B` or `C` | `A` can be chosen |
