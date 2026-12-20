-- Constraint checks for content, search and audit. Run with ON_ERROR_STOP.
\o /dev/null
BEGIN;

CREATE FUNCTION pg_temp.refused(stmt text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE stmt;
  EXCEPTION WHEN check_violation OR unique_violation OR not_null_violation
              OR foreign_key_violation THEN
    RETURN;
  END;
  RAISE EXCEPTION 'accepted a bad write: %', stmt;
END $$;

INSERT INTO users (sub, display_name) VALUES ('u1', 'Creator');
INSERT INTO content_items (content_id, owner_id, title, mime_type, visibility)
  VALUES ('c1', 'u1', 'Notes', 'application/pdf', 'public');
INSERT INTO content_versions (content_id, version, s3_raw_key, sha256, size_bytes)
  VALUES ('c1', 1, 'raw/c1/v1', repeat('a', 64), 10);
INSERT INTO searchable_units (su_id, content_id, version, modality, anchor, s3_key, generated_by)
  VALUES ('s1', 'c1', 1, 'text', '{"page": 1}', 'su/s1', '{}');
INSERT INTO vsus (chunk_id, su_id, content_id, version, chunk_kind, anchor, chunk_text,
                  embedding, status, visibility, owner_id, embedding_model_id, embedding_model_version)
  VALUES ('s1:0', 's1', 'c1', 1, 'chunk', '{"page": 1}', 'Matrices and vectors',
          array_fill(0.1::real, ARRAY[1024])::vector, 'published', 'public', 'u1', 'model', '1');

-- Defaults, and the generated keyword column.
DO $$ BEGIN
  ASSERT (SELECT status = 'uploaded' AND protection_tier = 'B' AND current_version = 1
            FROM content_items WHERE content_id = 'c1'), 'wrong defaults';
  ASSERT (SELECT tsv @@ to_tsquery('english', 'vector') FROM vsus), 'keyword search misses';
  ASSERT (SELECT embedding <=> array_fill(0.1::real, ARRAY[1024])::vector < 0.001 FROM vsus),
    'vector search misses';
END $$;

-- Listed values only.
SELECT pg_temp.refused($q$UPDATE content_items SET status = 'hidden'$q$);
SELECT pg_temp.refused($q$UPDATE content_items SET status = 'retired'$q$);
SELECT pg_temp.refused($q$UPDATE content_items SET protection_tier = 'D'$q$);
SELECT pg_temp.refused($q$UPDATE vsus SET status = 'hidden'$q$);
SELECT pg_temp.refused($q$UPDATE vsus SET chunk_kind = 'page'$q$);
UPDATE vsus SET status = 'retired';

-- Every row belongs to something that exists.
SELECT pg_temp.refused($q$UPDATE content_items SET owner_id = 'nobody'$q$);
SELECT pg_temp.refused($q$UPDATE searchable_units SET version = 2$q$);
SELECT pg_temp.refused($q$UPDATE vsus SET su_id = 'none'$q$);
SELECT pg_temp.refused($q$INSERT INTO audit_events (actor_sub, action, target_type, target_id)
  VALUES ('nobody', 'item.lock', 'content_item', 'c1')$q$);
SELECT pg_temp.refused($q$DELETE FROM users WHERE sub = 'u1'$q$);

-- Deleting an item deletes its versions, units and chunks. Audit events stay.
INSERT INTO audit_events (actor_sub, action, target_type, target_id)
  VALUES ('u1', 'item.remove', 'content_item', 'c1');
DELETE FROM content_items WHERE content_id = 'c1';
DO $$ BEGIN
  ASSERT NOT EXISTS (SELECT 1 FROM content_versions), 'versions left';
  ASSERT NOT EXISTS (SELECT 1 FROM searchable_units), 'units left';
  ASSERT NOT EXISTS (SELECT 1 FROM vsus), 'chunks left';
  ASSERT (SELECT count(*) FROM audit_events) = 1, 'audit event lost';
END $$;

ROLLBACK;
