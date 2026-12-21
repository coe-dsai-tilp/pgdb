-- Checks for search: who finds what, and the constraints. Run with ON_ERROR_STOP.
-- Each Run below matches rows of the decision table in commons docs/api.md,
-- flow 3.
\o /dev/null
BEGIN;

CREATE FUNCTION pg_temp.refused(stmt text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE stmt;
  EXCEPTION WHEN integrity_constraint_violation THEN
    RETURN;
  END;
  RAISE EXCEPTION 'accepted but must be refused: %', stmt;
END $$;

-- The item ids a User finds, sorted and joined, by vector and by keyword.
CREATE FUNCTION pg_temp.found(p_user uuid) RETURNS text LANGUAGE sql AS $$
  SELECT coalesce(string_agg(item_id, ',' ORDER BY item_id), '')
    FROM search_by_vector(p_user, array_fill(0.1::real, ARRAY[1024])::vector, 'm', '1', 100)
$$;
CREATE FUNCTION pg_temp.found_kw(p_user uuid, q text) RETURNS text LANGUAGE sql AS $$
  SELECT coalesce(string_agg(item_id, ',' ORDER BY item_id), '')
    FROM search_by_keyword(p_user, q, 'm', '1', 100)
$$;

-- The API makes app_user.display_name required ahead of Core. Give it a
-- default inside this transaction, so the checks run with or without it.
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM information_schema.columns
              WHERE table_name = 'app_user' AND column_name = 'display_name') THEN
    ALTER TABLE app_user ALTER COLUMN display_name SET DEFAULT 'Test user';
  END IF;
END $$;

-- Users: an on-boarded User (run_auditor), a learner of Run A, an author of
-- Run A, a suspended learner of Run A.
INSERT INTO app_user (id, oidc_subject, email, onboarding_ends_at, status) VALUES
  ('00000000-0000-0000-0000-00000000aa01', 's-auditor', 'a@example.org', now(), 'active'),
  ('00000000-0000-0000-0000-00000000aa02', 's-learner', 'l@example.org', now(), 'active'),
  ('00000000-0000-0000-0000-00000000aa03', 's-author',  'w@example.org', now(), 'active'),
  ('00000000-0000-0000-0000-00000000aa04', 's-susp',    's@example.org', now(), 'suspended');
INSERT INTO org (id, name, kind) VALUES ('00000000-0000-0000-0000-00000000bb01', 'Org', 'hei');
INSERT INTO course (id, org_id, code, slug, title) VALUES
  ('00000000-0000-0000-0000-00000000cc01', '00000000-0000-0000-0000-00000000bb01', 'a01', 'test-ml', 'ML');

-- Run A: closed, two revisions, the second current.
-- Run B: open to all. Run C: preview for run auditors.
-- Run D: draft, open to all. Run E: suspended, open to all.
INSERT INTO run (id, course_id, org_id, code, name, status, access_mode, access_audience,
                 starts_at, revisions, current_rev, meta) VALUES
  ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-00000000cc01',
   '00000000-0000-0000-0000-00000000bb01', '001', 'A', 'running', 'closed', NULL, now() - interval '1 day',
   '[{"rev_no": 1, "item_ids": ["a01-001-00"]},
     {"rev_no": 2, "item_ids": ["a01-001-01", "a01-001-02", "a01-001-03", "a01-001-04", "a01-001-05"]}]', 2, '{}'),
  ('00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-00000000cc01',
   '00000000-0000-0000-0000-00000000bb01', '002', 'B', 'running', 'open', 'all', now() + interval '9 days',
   '[{"rev_no": 1, "item_ids": ["a01-002-01"]}]', 1, '{}'),
  ('00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-00000000cc01',
   '00000000-0000-0000-0000-00000000bb01', '003', 'C', 'running', 'preview', 'run_auditor', now() - interval '1 day',
   '[{"rev_no": 1, "item_ids": ["a01-003-01", "a01-003-02"]}]', 1, '{}'),
  ('00000000-0000-0000-0000-0000000000d1', '00000000-0000-0000-0000-00000000cc01',
   '00000000-0000-0000-0000-00000000bb01', '004', 'D', 'draft', 'open', 'all', NULL,
   '[{"rev_no": 1, "item_ids": ["a01-004-01"]}]', 1, '{}'),
  ('00000000-0000-0000-0000-0000000000e1', '00000000-0000-0000-0000-00000000cc01',
   '00000000-0000-0000-0000-00000000bb01', '005', 'E', 'suspended', 'open', 'all', NULL,
   '[{"rev_no": 1, "item_ids": ["a01-005-01"]}]', 1, '{"suspended_from": "running"}');

INSERT INTO role_grant (user_id, role_id, scope_type, scope_id)
SELECT u, (SELECT id FROM role WHERE name = r), s, sid::uuid
  FROM (VALUES
    ('00000000-0000-0000-0000-00000000aa01'::uuid, 'run_auditor', 'platform', NULL),
    ('00000000-0000-0000-0000-00000000aa02', 'run_auditor', 'platform', NULL),
    ('00000000-0000-0000-0000-00000000aa02', 'learner', 'run', '00000000-0000-0000-0000-0000000000a1'),
    ('00000000-0000-0000-0000-00000000aa03', 'author', 'run', '00000000-0000-0000-0000-0000000000a1'),
    ('00000000-0000-0000-0000-00000000aa04', 'learner', 'run', '00000000-0000-0000-0000-0000000000a1')
  ) AS t (u, r, s, sid);

-- One finished index per current revision, and one for A's old revision.
INSERT INTO search_index (id, run_id, rev_no, embedding_model_id, embedding_model_version, status, finished_at)
SELECT gen_random_uuid(), r.id, rev, 'm', '1', 'succeeded', now()
  FROM run r CROSS JOIN LATERAL (SELECT r.current_rev AS rev UNION SELECT 1) AS v;

-- Items. In A: a teaser, a plain item, a hidden one, one that starts later and
-- a preview one. The old revision of A has its own item.
INSERT INTO search_item (run_id, rev_no, item_id, kind, teaser, preview, hidden, starts_at) VALUES
  ('00000000-0000-0000-0000-0000000000a1', 1, 'a01-001-00', 'pdf', false, false, false, NULL),
  ('00000000-0000-0000-0000-0000000000a1', 2, 'a01-001-01', 'pdf', true,  false, false, NULL),
  ('00000000-0000-0000-0000-0000000000a1', 2, 'a01-001-02', 'pdf', false, false, false, NULL),
  ('00000000-0000-0000-0000-0000000000a1', 2, 'a01-001-03', 'pdf', false, false, true,  NULL),
  ('00000000-0000-0000-0000-0000000000a1', 2, 'a01-001-04', 'pdf', false, false, false, now() + interval '7 days'),
  ('00000000-0000-0000-0000-0000000000a1', 2, 'a01-001-05', 'pdf', false, true,  false, NULL),
  ('00000000-0000-0000-0000-0000000000b1', 1, 'a01-002-01', 'video', false, false, false, NULL),
  ('00000000-0000-0000-0000-0000000000c1', 1, 'a01-003-01', 'pdf', false, true,  false, NULL),
  ('00000000-0000-0000-0000-0000000000c1', 1, 'a01-003-02', 'pdf', false, false, false, NULL),
  ('00000000-0000-0000-0000-0000000000d1', 1, 'a01-004-01', 'pdf', false, false, false, NULL),
  ('00000000-0000-0000-0000-0000000000e1', 1, 'a01-005-01', 'pdf', false, false, false, NULL);

-- One unit and one chunk per item, all with the same vector and text.
INSERT INTO search_unit (search_item_id, unit_no, modality, anchor, s3_key, generated_by)
SELECT id, 0, 'pdf', '{"page_start": 1}', 'su/' || item_id || '.md', '{"model": "x"}' FROM search_item;
INSERT INTO search_chunk (search_index_id, run_id, rev_no, search_item_id, search_unit_id, chunk_no,
                          chunk_kind, anchor, chunk_text, embedding)
SELECT x.id, i.run_id, i.rev_no, i.id, u.id, 0, 'chunk', '{"page_start": 1}',
       'Gradient descent and the learning rate', array_fill(0.1::real, ARRAY[1024])::vector
  FROM search_item i
  JOIN search_unit u ON u.search_item_id = i.id
  JOIN search_index x ON x.run_id = i.run_id AND x.rev_no = i.rev_no;

DO $$
DECLARE
  anon    text := pg_temp.found(NULL);
  auditor text := pg_temp.found('00000000-0000-0000-0000-00000000aa01');
  learner text := pg_temp.found('00000000-0000-0000-0000-00000000aa02');
  author  text := pg_temp.found('00000000-0000-0000-0000-00000000aa03');
  susp    text := pg_temp.found('00000000-0000-0000-0000-00000000aa04');
BEGIN
  -- Anonymous: teasers (row 4) and Runs open to all (row 7). Not C, D or E.
  ASSERT anon = 'a01-001-01,a01-002-01', 'anonymous found ' || anon;
  -- On-boarded: also preview items of C (row 10), not C's other item (row 13).
  ASSERT auditor = 'a01-001-01,a01-002-01,a01-003-01', 'auditor found ' || auditor;
  -- Learner of A: started, not hidden items of A (rows 3, 5, 6), plus the above.
  ASSERT learner = 'a01-001-01,a01-001-02,a01-001-05,a01-002-01,a01-003-01', 'learner found ' || learner;
  -- Author of A: all of A, hidden and not started too (row 2). Not C's preview:
  -- the author holds no preview.read.
  ASSERT author = 'a01-001-01,a01-001-02,a01-001-03,a01-001-04,a01-001-05,a01-002-01', 'author found ' || author;
  -- A suspended User holds nothing, so is anonymous.
  ASSERT susp = anon, 'suspended found ' || susp;
  -- The old revision of A is never found.
  ASSERT position('a01-001-00' IN author) = 0, 'old revision found';
END $$;

-- Keyword search follows the same rules, in the chunk's language.
DO $$ BEGIN
  ASSERT pg_temp.found_kw(NULL, 'learning rates') = 'a01-001-01,a01-002-01', 'keyword';
  ASSERT pg_temp.found_kw(NULL, 'convolution') = '', 'keyword false match';
  ASSERT (SELECT count(*) FROM search_by_vector(NULL, array_fill(0.1::real, ARRAY[1024])::vector, 'other', '1')) = 0,
    'another model matched';
  ASSERT (SELECT bool_and(length(snippet) <= 200) FROM search_by_keyword(NULL, 'learning', 'm', '1')), 'snippet not capped';
END $$;

-- Suspending a Run hides it at once. Unsuspending brings it back.
UPDATE run SET status = 'suspended', meta = '{"suspended_from": "running"}'
 WHERE id = '00000000-0000-0000-0000-0000000000b1';
DO $$ BEGIN
  ASSERT pg_temp.found(NULL) = 'a01-001-01', 'suspended Run found';
END $$;
UPDATE run SET status = 'running', meta = '{}' WHERE id = '00000000-0000-0000-0000-0000000000b1';

-- An index that has not finished is not searched.
UPDATE search_index SET status = 'processing', finished_at = NULL
 WHERE run_id = '00000000-0000-0000-0000-0000000000b1';
DO $$ BEGIN
  ASSERT pg_temp.found(NULL) = 'a01-001-01', 'unfinished index searched';
END $$;

-- Constraints.
SELECT pg_temp.refused($q$INSERT INTO search_index (run_id, rev_no, embedding_model_id, embedding_model_version)
  VALUES ('00000000-0000-0000-0000-0000000000b1', 9, 'm', '2')$q$);
SELECT pg_temp.refused($q$INSERT INTO search_index (run_id, rev_no, embedding_model_id, embedding_model_version)
  VALUES ('00000000-0000-0000-0000-0000000000b1', 1, 'm', '1')$q$);
SELECT pg_temp.refused($q$INSERT INTO search_item (run_id, rev_no, item_id, kind)
  VALUES ('00000000-0000-0000-0000-0000000000b1', 1, 'a01-002-99', 'pdf')$q$);
SELECT pg_temp.refused($q$UPDATE search_index SET status = 'succeeded' WHERE finished_at IS NULL$q$);
SELECT pg_temp.refused($q$UPDATE search_unit SET modality = 'hologram'$q$);
SELECT pg_temp.refused($q$UPDATE search_chunk SET chunk_text = 'x'$q$);
-- A chunk of B cannot use an item of C.
SELECT pg_temp.refused($q$INSERT INTO search_chunk (search_index_id, run_id, rev_no, search_item_id, chunk_no,
    chunk_kind, anchor, chunk_text, embedding)
  SELECT x.id, x.run_id, x.rev_no, i.id, 9, 'summary', '{}', 't', array_fill(0.1::real, ARRAY[1024])::vector
    FROM search_index x, search_item i
   WHERE x.run_id = '00000000-0000-0000-0000-0000000000b1' AND i.item_id = 'a01-003-01'$q$);
-- A summary has no unit, a chunk has one.
SELECT pg_temp.refused($q$INSERT INTO search_chunk (search_index_id, run_id, rev_no, search_item_id, search_unit_id,
    chunk_no, chunk_kind, anchor, chunk_text, embedding)
  SELECT c.search_index_id, c.run_id, c.rev_no, c.search_item_id, c.search_unit_id, 9, 'summary', '{}', 't', c.embedding
    FROM search_chunk c LIMIT 1$q$);
SELECT pg_temp.refused($q$INSERT INTO search_chunk (search_index_id, run_id, rev_no, search_item_id,
    chunk_no, chunk_kind, anchor, chunk_text, embedding)
  SELECT c.search_index_id, c.run_id, c.rev_no, c.search_item_id, 9, 'chunk', '{}', 't', c.embedding
    FROM search_chunk c LIMIT 1$q$);
-- Core is untouched: a Run with search data still cannot lose a revision.
SELECT pg_temp.refused($q$UPDATE run SET revisions = '[]' WHERE id = '00000000-0000-0000-0000-0000000000a1'$q$);

-- Deleting an index deletes its chunks and keeps the items and units.
DELETE FROM search_index WHERE run_id = '00000000-0000-0000-0000-0000000000c1';
DO $$ BEGIN
  ASSERT NOT EXISTS (SELECT 1 FROM search_chunk WHERE run_id = '00000000-0000-0000-0000-0000000000c1'), 'chunks left';
  ASSERT (SELECT count(*) FROM search_item WHERE run_id = '00000000-0000-0000-0000-0000000000c1') = 2, 'items lost';
  ASSERT NOT has_table_privilege('commons_app', 'search_chunk', 'UPDATE'), 'chunk updatable';
  ASSERT has_table_privilege('commons_app', 'search_chunk', 'SELECT'), 'chunk not readable';
END $$;

ROLLBACK;
