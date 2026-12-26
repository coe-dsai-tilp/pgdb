-- Searchable units, and the chunks search reads: text, vector and keyword
-- column. Needs pgvector. See docs/search/data-model.md.

-- migrate:up
SET LOCAL lock_timeout = '5s';

CREATE EXTENSION IF NOT EXISTS vector;

-- The text a model wrote from one part of an item, such as a page, a slide or a
-- stretch of video. The text itself is a Markdown file at s3_key.
CREATE TABLE search_unit (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  -- Derived data, erased with its item.
  search_item_id uuid NOT NULL REFERENCES search_item (id) ON DELETE CASCADE,
  unit_no        integer NOT NULL CHECK (unit_no >= 0),
  modality       text NOT NULL
                 CHECK (modality IN ('text', 'pdf', 'slides', 'sheet', 'image', 'video')),
  -- Where in the original, for example {"page_start": 12, "page_end": 13}.
  anchor         jsonb NOT NULL CHECK (jsonb_typeof(anchor) = 'object'),
  s3_key         text NOT NULL,
  -- The model and prompt version, so old units can be found and written again.
  generated_by   jsonb NOT NULL CHECK (jsonb_typeof(generated_by) = 'object'),
  meta           jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(meta) = 'object'),
  created_at     timestamptz NOT NULL DEFAULT now(),
  updated_at     timestamptz NOT NULL DEFAULT now(),
  UNIQUE (search_item_id, unit_no),
  -- Target for search_chunk (search_unit_id, search_item_id).
  UNIQUE (id, search_item_id)
);

CREATE INDEX search_unit_meta_idx ON search_unit USING gin (meta);
CREATE TRIGGER search_unit_set_updated_at BEFORE UPDATE ON search_unit
  FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- A piece of a unit, small enough to embed, or one summary of a whole item.
-- The composite keys make the index, the item and the unit belong to the same
-- Run revision. A chunk is never changed. Indexing again writes new rows.
CREATE TABLE search_chunk (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  search_index_id uuid NOT NULL,
  run_id          uuid NOT NULL,
  rev_no          integer NOT NULL,
  search_item_id  uuid NOT NULL,
  search_unit_id  uuid,
  chunk_no        integer NOT NULL CHECK (chunk_no >= 0),
  chunk_kind      text NOT NULL CHECK (chunk_kind IN ('chunk', 'summary')),
  anchor          jsonb NOT NULL CHECK (jsonb_typeof(anchor) = 'object'),
  -- Put before the text when it was embedded, for example the course and the
  -- lecture. Kept so that embedding again gives the same vector.
  context         text NOT NULL DEFAULT '',
  chunk_text      text NOT NULL,
  -- The same as the index has. Kept here because tsv is made from it.
  ts_config       regconfig NOT NULL DEFAULT 'english',
  tsv             tsvector GENERATED ALWAYS AS (to_tsvector(ts_config, chunk_text)) STORED,
  -- The size of the embedding model. Another size needs a migration.
  embedding       vector(1024) NOT NULL,
  meta            jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(meta) = 'object'),
  created_at      timestamptz NOT NULL DEFAULT now(),
  -- Derived data, erased with its index, item or unit.
  FOREIGN KEY (search_index_id, run_id, rev_no, ts_config)
    REFERENCES search_index (id, run_id, rev_no, ts_config) ON DELETE CASCADE,
  FOREIGN KEY (search_item_id, run_id, rev_no)
    REFERENCES search_item (id, run_id, rev_no) ON DELETE CASCADE,
  FOREIGN KEY (search_unit_id, search_item_id)
    REFERENCES search_unit (id, search_item_id) ON DELETE CASCADE,
  -- A summary stands for the whole item, so it has no unit.
  CONSTRAINT search_chunk_summary_has_no_unit
    CHECK ((chunk_kind = 'summary') = (search_unit_id IS NULL)),
  UNIQUE NULLS NOT DISTINCT (search_index_id, search_item_id, search_unit_id, chunk_no)
);

CREATE INDEX search_chunk_embedding_idx ON search_chunk USING hnsw (embedding vector_cosine_ops);
CREATE INDEX search_chunk_tsv_idx ON search_chunk USING gin (tsv);
CREATE INDEX search_chunk_item_idx ON search_chunk (search_item_id);
CREATE INDEX search_chunk_unit_idx ON search_chunk (search_unit_id) WHERE search_unit_id IS NOT NULL;
CREATE INDEX search_chunk_meta_idx ON search_chunk USING gin (meta);

CREATE TRIGGER search_chunk_no_update BEFORE UPDATE ON search_chunk
  FOR EACH ROW EXECUTE FUNCTION forbid_change();

GRANT SELECT, INSERT, UPDATE, DELETE ON search_unit TO search_worker;
GRANT SELECT, INSERT, DELETE ON search_chunk TO search_worker;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP TABLE search_chunk;
DROP TABLE search_unit;
-- The vector extension stays. An administrator may have created it.
