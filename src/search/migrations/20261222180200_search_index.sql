-- What has been indexed for search: one row per Run revision and embedding
-- model, and the items of that revision. See docs/search/data-model.md.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- Whether the revision exists, and which items it has, is known only to Core.
-- The worker takes both from the revision's manifest.
CREATE TABLE search_index (
  id                      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  run_id                  uuid NOT NULL REFERENCES search_run (run_id),
  rev_no                  integer NOT NULL CHECK (rev_no >= 1),
  embedding_model_id      text NOT NULL,
  embedding_model_version text NOT NULL,
  -- The text search configuration of the Run's language.
  ts_config               regconfig NOT NULL DEFAULT 'english',
  status                  text NOT NULL DEFAULT 'queued'
                          CHECK (status IN ('queued', 'processing', 'succeeded', 'failed')),
  problem                 jsonb,
  started_at              timestamptz,
  finished_at             timestamptz,
  meta                    jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(meta) = 'object'),
  created_at              timestamptz NOT NULL DEFAULT now(),
  updated_at              timestamptz NOT NULL DEFAULT now(),
  UNIQUE (run_id, rev_no, embedding_model_id, embedding_model_version),
  -- Target for search_chunk (search_index_id, run_id, rev_no, ts_config).
  UNIQUE (id, run_id, rev_no, ts_config),
  CONSTRAINT search_index_finished_matches_status
    CHECK ((status IN ('succeeded', 'failed')) = (finished_at IS NOT NULL))
);

CREATE INDEX search_index_meta_idx ON search_index USING gin (meta);
CREATE TRIGGER search_index_set_updated_at BEFORE UPDATE ON search_index
  FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- One item of a revision, with the flags its manifest gives it. A revision
-- never changes, so these are copied once, at indexing, and never changed.
CREATE TABLE search_item (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  run_id     uuid NOT NULL REFERENCES search_run (run_id),
  rev_no     integer NOT NULL CHECK (rev_no >= 1),
  item_id    text NOT NULL,
  title      text NOT NULL DEFAULT '',
  kind       text NOT NULL,
  teaser     boolean NOT NULL DEFAULT false,
  preview    boolean NOT NULL DEFAULT false,
  hidden     boolean NOT NULL DEFAULT false,
  -- From the revision's schedule. Null: the item starts with the Run.
  starts_at  timestamptz,
  meta       jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(meta) = 'object'),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (run_id, rev_no, item_id),
  -- Target for search_chunk (search_item_id, run_id, rev_no).
  UNIQUE (id, run_id, rev_no)
);

CREATE INDEX search_item_meta_idx ON search_item USING gin (meta);
CREATE TRIGGER search_item_no_update BEFORE UPDATE ON search_item
  FOR EACH ROW EXECUTE FUNCTION forbid_change();

GRANT SELECT, INSERT, UPDATE, DELETE ON search_index TO search_worker;
GRANT SELECT, INSERT, DELETE ON search_item TO search_worker;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP TABLE search_item;
DROP TABLE search_index;
