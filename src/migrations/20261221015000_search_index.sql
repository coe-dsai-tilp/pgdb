-- What has been indexed for search: one row per Run revision and embedding
-- model, and the items of that revision. Builds on the Core schema in commons.
-- See docs/data-model.md.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- A revision is named by its rev_no in run.revisions, which is append-only, so
-- the check is needed only when the row is written.
CREATE FUNCTION search_revision_guard() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  rev jsonb;
BEGIN
  SELECT x INTO rev
  FROM run r, jsonb_array_elements(r.revisions) AS x
  WHERE r.id = NEW.run_id AND x -> 'rev_no' = to_jsonb(NEW.rev_no);
  IF rev IS NULL THEN
    RAISE EXCEPTION 'no such revision of the run' USING ERRCODE = '23514';
  END IF;
  -- Nested, because search_index has no item_id.
  IF TG_TABLE_NAME = 'search_item' THEN
    IF NOT coalesce((rev -> 'item_ids') ? NEW.item_id, false) THEN
      RAISE EXCEPTION 'item id not in the revision' USING ERRCODE = '23514';
    END IF;
  END IF;
  RETURN NEW;
END $$;

CREATE TABLE search_index (
  id                      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  run_id                  uuid NOT NULL REFERENCES run (id),
  rev_no                  integer NOT NULL CHECK (rev_no >= 1),
  embedding_model_id      text NOT NULL,
  embedding_model_version text NOT NULL,
  status                  text NOT NULL DEFAULT 'queued'
                          CHECK (status IN ('queued', 'processing', 'succeeded', 'failed')),
  problem                 jsonb,
  started_at              timestamptz,
  finished_at             timestamptz,
  meta                    jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(meta) = 'object'),
  created_at              timestamptz NOT NULL DEFAULT now(),
  updated_at              timestamptz NOT NULL DEFAULT now(),
  UNIQUE (run_id, rev_no, embedding_model_id, embedding_model_version),
  -- Target for search_chunk (search_index_id, run_id, rev_no).
  UNIQUE (id, run_id, rev_no),
  CONSTRAINT search_index_finished_matches_status
    CHECK ((status IN ('succeeded', 'failed')) = (finished_at IS NOT NULL))
);

CREATE INDEX search_index_meta_idx ON search_index USING gin (meta);
CREATE TRIGGER search_index_revision BEFORE INSERT OR UPDATE OF run_id, rev_no ON search_index
  FOR EACH ROW EXECUTE FUNCTION search_revision_guard();
CREATE TRIGGER search_index_set_updated_at BEFORE UPDATE ON search_index
  FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- One item of a revision, with the flags its manifest gives it. A revision
-- never changes, so these are copied once, at indexing.
CREATE TABLE search_item (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  run_id     uuid NOT NULL REFERENCES run (id),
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
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (run_id, rev_no, item_id),
  -- Target for search_chunk (search_item_id, run_id, rev_no).
  UNIQUE (id, run_id, rev_no)
);

CREATE INDEX search_item_meta_idx ON search_item USING gin (meta);
CREATE TRIGGER search_item_revision BEFORE INSERT OR UPDATE OF run_id, rev_no, item_id ON search_item
  FOR EACH ROW EXECUTE FUNCTION search_revision_guard();
CREATE TRIGGER search_item_set_updated_at BEFORE UPDATE ON search_item
  FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP TABLE search_item;
DROP TABLE search_index;
DROP FUNCTION search_revision_guard();
