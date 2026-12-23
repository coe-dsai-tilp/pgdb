-- Checks for search: who finds what, who may touch what, and the constraints.
-- Rolled back. Each Run below matches rows of the decision table in commons
-- docs/api.md, flow 3.
\set ON_ERROR_STOP on
\o /dev/null
BEGIN;

CREATE FUNCTION pg_temp.id(n text) RETURNS uuid LANGUAGE sql IMMUTABLE AS
  $$ SELECT ('00000000-0000-0000-0000-' || lpad(n, 12, '0'))::uuid $$;

-- Permissions as Core would return them, on one scope.
CREATE FUNCTION pg_temp.g(perms text[], st text, sid uuid DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS
  $$ SELECT jsonb_agg(jsonb_build_object('permission', p, 'scope_type', st, 'scope_id', sid)) FROM unnest(perms) p $$;

-- The item ids found with these permissions, sorted and joined. The search runs
-- as search_app, like the API, by vector and by keyword. Both must agree.
CREATE FUNCTION pg_temp.found(grants jsonb DEFAULT '[]') RETURNS text LANGUAGE plpgsql AS $$
DECLARE v text; k text;
BEGIN
  PERFORM set_config('search.grants', grants::text, true);
  SET LOCAL ROLE search_app;
  SELECT coalesce(string_agg(item_id, ',' ORDER BY item_id), '') INTO v
    FROM search_by_vector(array_fill(0.1::real, ARRAY[1024])::vector, 'm', '1', 100);
  SELECT coalesce(string_agg(item_id, ',' ORDER BY item_id), '') INTO k
    FROM search_by_keyword('learning rate', 'm', '1', 100);
  RESET ROLE;
  PERFORM set_config('search.grants', '', true);
  IF v <> k THEN RAISE EXCEPTION 'by vector %, by keyword %', v, k; END IF;
  RETURN v;
END $$;

CREATE FUNCTION pg_temp.eq(label text, got text, want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF got IS DISTINCT FROM want THEN
    RAISE EXCEPTION '%: got %, want %', label, got, want;
  END IF;
END $$;

-- The statement must fail, with this code, when run as this role.
CREATE FUNCTION pg_temp.refused(code text, stmt text, who text DEFAULT 'postgres') RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE format('SET LOCAL ROLE %I', who);
    EXECUTE stmt;
  EXCEPTION WHEN OTHERS THEN
    IF SQLSTATE = code THEN RETURN; END IF;
    RAISE EXCEPTION 'refused with % (%) but wanted %: %', SQLSTATE, SQLERRM, code, stmt;
  END;
  RAISE EXCEPTION 'accepted but must be refused: %', stmt;
END $$;

-- Sets a Run's access, as the worker, with the answer asked for just now.
CREATE FUNCTION pg_temp.run(n text, status text, mode text, audience text, starts timestamptz,
                            rev int, asked timestamptz DEFAULT now()) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE ok boolean;
BEGIN
  SET LOCAL ROLE search_worker;
  ok := search_run_put(pg_temp.id(n), pg_temp.id('cc01'), pg_temp.id('bb01'),
                       status, mode, audience, starts, rev, asked);
  RESET ROLE;
  RETURN ok;
END $$;

-- Run a1: closed, two revisions, the second current. a2: open to all, not
-- started. a3: preview for run auditors. a4: draft. a5: suspended. a6: preview
-- for all. a7: open for run auditors. a8: as a7, not started. a9: a status that
-- search does not know.
SELECT pg_temp.run('a1', 'running',   'closed',  NULL,          now() - interval '1 day',  2);
SELECT pg_temp.run('a2', 'running',   'open',    'all',         now() + interval '9 days', 1);
SELECT pg_temp.run('a3', 'running',   'preview', 'run_auditor', now() - interval '1 day',  1);
SELECT pg_temp.run('a4', 'draft',     'open',    'all',         NULL, 1);
SELECT pg_temp.run('a5', 'suspended', 'open',    'all',         NULL, 1);
SELECT pg_temp.run('a6', 'archived',  'preview', 'all',         now() - interval '1 day',  1);
SELECT pg_temp.run('a7', 'closed',    'open',    'run_auditor', NULL, 1);
SELECT pg_temp.run('a8', 'scheduled', 'open',    'run_auditor', now() + interval '9 days', 1);
SELECT pg_temp.run('a9', 'paused',    'open',    'all',         NULL, 1);

-- The rest is written by the worker too, so its privileges are checked.
SET LOCAL ROLE search_worker;

INSERT INTO search_index (run_id, rev_no, embedding_model_id, embedding_model_version, status, finished_at)
SELECT run_id, current_rev, 'm', '1', 'succeeded', now() FROM search_run;
INSERT INTO search_index (run_id, rev_no, embedding_model_id, embedding_model_version, status, finished_at)
VALUES (pg_temp.id('a1'), 1, 'm', '1', 'succeeded', now());

-- In a1: a teaser, a plain item, a hidden one, one that starts later and a
-- preview one. The old revision of a1 has its own item.
INSERT INTO search_item (run_id, rev_no, item_id, kind, teaser, preview, hidden, starts_at) VALUES
  (pg_temp.id('a1'), 1, '1-old',     'pdf',   false, false, false, NULL),
  (pg_temp.id('a1'), 2, '1-teaser',  'pdf',   true,  false, false, NULL),
  (pg_temp.id('a1'), 2, '1-plain',   'pdf',   false, false, false, NULL),
  (pg_temp.id('a1'), 2, '1-hidden',  'pdf',   false, false, true,  NULL),
  (pg_temp.id('a1'), 2, '1-later',   'pdf',   false, false, false, now() + interval '7 days'),
  (pg_temp.id('a1'), 2, '1-preview', 'pdf',   false, true,  false, NULL),
  (pg_temp.id('a2'), 1, '2-plain',   'video', false, false, false, NULL),
  (pg_temp.id('a2'), 1, '2-hidden',  'pdf',   true,  true,  true,  NULL),
  (pg_temp.id('a3'), 1, '3-preview', 'pdf',   false, true,  false, NULL),
  (pg_temp.id('a3'), 1, '3-plain',   'pdf',   false, false, false, NULL),
  (pg_temp.id('a4'), 1, '4-teaser',  'pdf',   true,  false, false, NULL),
  (pg_temp.id('a5'), 1, '5-teaser',  'pdf',   true,  false, false, NULL),
  (pg_temp.id('a6'), 1, '6-preview', 'pdf',   false, true,  false, NULL),
  (pg_temp.id('a6'), 1, '6-plain',   'pdf',   false, false, false, NULL),
  (pg_temp.id('a7'), 1, '7-plain',   'pdf',   false, false, false, NULL),
  (pg_temp.id('a8'), 1, '8-plain',   'pdf',   false, false, false, NULL),
  (pg_temp.id('a9'), 1, '9-teaser',  'pdf',   true,  false, false, NULL);

-- One unit and one chunk per item, all with the same vector and text.
INSERT INTO search_unit (search_item_id, unit_no, modality, anchor, s3_key, generated_by)
SELECT id, 0, 'pdf', '{"page_start": 1}', 'su/' || item_id || '.md', '{"model": "x"}' FROM search_item;
INSERT INTO search_chunk (search_index_id, run_id, rev_no, search_item_id, search_unit_id, chunk_no,
                          chunk_kind, anchor, chunk_text, embedding)
SELECT x.id, i.run_id, i.rev_no, i.id, u.id, 0, 'chunk', '{"page_start": 1}',
       'Gradient descent and the learning rate. ' || repeat('More text. ', 40),
       array_fill(0.1::real, ARRAY[1024])::vector
  FROM search_item i
  JOIN search_unit u ON u.search_item_id = i.id
  JOIN search_index x ON x.run_id = i.run_id AND x.rev_no = i.rev_no;
RESET ROLE;

-- Who finds what. Public: teasers (row 4), Runs open to all, started or not
-- (row 7), and preview items for all (row 8). Hidden comes first (row 3).
SELECT pg_temp.eq('signed out', pg_temp.found(), '1-teaser,2-plain,6-preview');
-- Every on-boarded User holds these two: also rows 9 and 10, not 11 or 13.
SELECT pg_temp.eq('auditor', pg_temp.found(pg_temp.g('{content.read,preview.read}', 'platform')),
  '1-teaser,2-plain,3-preview,6-preview,7-plain');
-- A learner of a1: its started items that are not hidden (rows 3, 5, 6).
SELECT pg_temp.eq('learner', pg_temp.found(pg_temp.g('{content.read_enrolled}', 'run', pg_temp.id('a1'))),
  '1-plain,1-preview,1-teaser,2-plain,6-preview');
-- An author of a1: all of its current revision (row 2), and never the old one.
SELECT pg_temp.eq('author', pg_temp.found(pg_temp.g('{run.write}', 'run', pg_temp.id('a1'))),
  '1-hidden,1-later,1-plain,1-preview,1-teaser,2-plain,6-preview');
SELECT pg_temp.eq('author of the draft', pg_temp.found(pg_temp.g('{run.approve}', 'run', pg_temp.id('a4'))),
  '1-teaser,2-plain,4-teaser,6-preview');
-- run.takedown shows the Runs others cannot see, but no more of their items.
SELECT pg_temp.eq('takedown', pg_temp.found(pg_temp.g('{run.takedown}', 'platform')),
  '1-teaser,2-plain,4-teaser,5-teaser,6-preview,9-teaser');
-- A grant on the Course or the Org covers its Runs. One on another does not.
SELECT pg_temp.eq('course scope', pg_temp.found(pg_temp.g('{content.read}', 'course', pg_temp.id('cc01'))),
  '1-teaser,2-plain,6-preview,7-plain');
SELECT pg_temp.eq('org scope', pg_temp.found(pg_temp.g('{content.read}', 'org', pg_temp.id('bb01'))),
  '1-teaser,2-plain,6-preview,7-plain');
SELECT pg_temp.eq('another org', pg_temp.found(pg_temp.g('{content.read}', 'org', pg_temp.id('bb02'))), pg_temp.found());
SELECT pg_temp.eq('id of another kind', pg_temp.found(pg_temp.g('{content.read}', 'run', pg_temp.id('bb01'))), pg_temp.found());
SELECT pg_temp.eq('unknown permission', pg_temp.found(pg_temp.g('{post.read}', 'platform')), pg_temp.found());

-- Permissions that cannot be read stop the search. They never widen it.
SELECT set_config('search.grants', '{not json', true);
SELECT pg_temp.refused('22P02', $q$SELECT * FROM search_by_keyword('learning', 'm', '1')$q$, 'search_app');
SELECT set_config('search.grants', '', true);

-- The Run copy. Suspending hides a Run, and an older answer cannot undo it.
SELECT pg_temp.eq('suspend', pg_temp.run('a2', 'suspended', 'open', 'all', NULL, 1)::text, 'true');
SELECT pg_temp.eq('suspended', pg_temp.found(), '1-teaser,6-preview');
SELECT pg_temp.eq('late answer', pg_temp.run('a2', 'running', 'open', 'all', NULL, 1, now() - interval '1 second')::text, 'false');
SELECT pg_temp.eq('still suspended', pg_temp.found(), '1-teaser,6-preview');
SELECT pg_temp.run('a2', 'running', 'open', 'all', NULL, 1);
SELECT pg_temp.eq('unsuspended', pg_temp.found(), '1-teaser,2-plain,6-preview');
SELECT pg_temp.refused('23514', $q$SELECT pg_temp.run('a2', 'running', 'open', 'all', NULL, 1, now() + interval '1 hour')$q$);
-- Without a current revision there is nothing to find.
SELECT pg_temp.run('a2', 'running', 'open', 'all', NULL, NULL);
SELECT pg_temp.eq('no revision', pg_temp.found(pg_temp.g('{run.write}', 'run', pg_temp.id('a2'))), '1-teaser,6-preview');
SELECT pg_temp.run('a2', 'running', 'open', 'all', NULL, 1);

-- Only finished indexes of the model named are searched.
DO $$
DECLARE s text;
BEGIN
  FOREACH s IN ARRAY '{queued,processing,failed}'::text[] LOOP
    UPDATE search_index SET status = s, finished_at = CASE WHEN s = 'failed' THEN now() END
     WHERE run_id = pg_temp.id('a2');
    PERFORM pg_temp.eq('index ' || s, pg_temp.found(), '1-teaser,6-preview');
  END LOOP;
  UPDATE search_index SET status = 'succeeded', finished_at = now() WHERE run_id = pg_temp.id('a2');
  ASSERT (SELECT count(*) FROM search_by_vector(array_fill(0.1::real, ARRAY[1024])::vector, 'other', '1')) = 0,
    'another model matched by vector';
  ASSERT (SELECT count(*) FROM search_by_keyword('learning', 'm', '2')) = 0, 'another model matched by keyword';
  ASSERT (SELECT max(length(snippet)) FROM search_by_keyword('learning', 'm', '1')) = 200, 'snippet not capped';
  ASSERT (SELECT max(length(snippet)) FROM search_by_vector(array_fill(0.1::real, ARRAY[1024])::vector, 'm', '1')) = 200,
    'snippet not capped';
  ASSERT (SELECT count(*) FROM search_by_keyword('convolution', 'm', '1')) = 0, 'keyword false match';
END $$;

-- Each chunk is matched in its own language, and results come best first.
INSERT INTO search_index (id, run_id, rev_no, embedding_model_id, embedding_model_version, ts_config, status, finished_at)
VALUES (pg_temp.id('f1'), pg_temp.id('a2'), 1, 'l', '1', 'french', 'succeeded', now()),
       (pg_temp.id('e1'), pg_temp.id('a6'), 1, 'l', '1', 'english', 'succeeded', now());
INSERT INTO search_chunk (search_index_id, run_id, rev_no, search_item_id, chunk_no, chunk_kind, anchor,
                          chunk_text, ts_config, embedding)
SELECT x.id, x.run_id, x.rev_no, i.id, n, 'summary', '{}',
       CASE x.ts_config WHEN 'french'::regconfig THEN 'Les chevaux' ELSE 'The horses' END, x.ts_config,
       (SELECT array_agg(CASE WHEN d <= n THEN 1 ELSE 0.1 END ORDER BY d) FROM generate_series(1, 1024) d)::vector
  FROM search_index x JOIN search_item i ON i.run_id = x.run_id AND i.item_id IN ('2-plain', '6-preview'),
       generate_series(1, 30) n
 WHERE x.embedding_model_id = 'l';
DO $$
DECLARE d double precision[];
BEGIN
  ASSERT (SELECT string_agg(DISTINCT item_id, ',') FROM search_by_keyword('cheval', 'l', '1')) = '2-plain', 'french';
  ASSERT (SELECT string_agg(DISTINCT item_id, ',') FROM search_by_keyword('horse', 'l', '1')) = '6-preview', 'english';
  d := ARRAY(SELECT distance FROM search_by_vector(array_fill(0.1::real, ARRAY[1024])::vector, 'l', '1', 100));
  ASSERT cardinality(d) = 60, 'vector search returned ' || cardinality(d);
  ASSERT d = ARRAY(SELECT x FROM unnest(d) x ORDER BY x), 'not in order';
END $$;

-- The API's role calls the two searches and nothing else.
SELECT pg_temp.refused('42501', 'SELECT * FROM ' || t, 'search_app')
  FROM unnest('{search_run,search_index,search_item,search_unit,search_chunk}'::text[]) t;
SELECT pg_temp.refused('42501', 'SELECT * FROM ' || f, 'search_app')
  FROM unnest('{search_grants(),search_run_access(),search_readable_items()}'::text[]) f;
SELECT pg_temp.refused('42501',
  $q$SELECT search_run_put(gen_random_uuid(), gen_random_uuid(), gen_random_uuid(), 'running', 'open', 'all', NULL, 1, now())$q$,
  'search_app');
-- The worker writes a Run only through the function, and never edits an item or
-- a chunk.
SELECT pg_temp.refused('42501', $q$UPDATE search_run SET status = 'running'$q$, 'search_worker');
SELECT pg_temp.refused('42501', $q$UPDATE search_item SET hidden = false$q$, 'search_worker');
SELECT pg_temp.refused('42501', $q$UPDATE search_chunk SET chunk_text = 'x'$q$, 'search_worker');
SELECT pg_temp.refused('23514', $q$UPDATE search_item SET hidden = false$q$);
SELECT pg_temp.refused('23514', $q$UPDATE search_chunk SET chunk_text = 'x'$q$);
-- A login of another service, when the services share one server, reads nothing.
CREATE ROLE other_service;
SELECT pg_temp.refused('42501', 'SELECT * FROM ' || t, 'other_service')
  FROM unnest('{search_run,search_index,search_item,search_unit,search_chunk,search_grants(),search_run_access(),search_readable_items()}'::text[]) t;
SELECT pg_temp.refused('42501', $q$SELECT * FROM search_by_keyword('learning', 'm', '1')$q$, 'other_service');
SELECT pg_temp.refused('42501', $q$SELECT * FROM search_by_vector(array_fill(0.1::real, ARRAY[1024])::vector, 'm', '1')$q$, 'other_service');
SELECT pg_temp.refused('42501',
  $q$SELECT search_run_put(gen_random_uuid(), gen_random_uuid(), gen_random_uuid(), 'running', 'open', 'all', NULL, 1, now())$q$,
  'other_service');
-- Nobody else can run any of our functions that read data.
DO $$ BEGIN
  ASSERT NOT EXISTS (
    SELECT 1 FROM pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
     WHERE p.pronamespace = 'public'::regnamespace AND p.proname LIKE 'search\_%' AND a.grantee = 0),
    'a search function is open to PUBLIC';
END $$;

-- The complete list of rights on the tables and functions of search. A new right
-- must be added here on purpose.
SELECT pg_temp.eq('rights', (SELECT string_agg(x, ' ' ORDER BY x COLLATE "C") FROM (
  SELECT c.relname || ':' || coalesce(r.rolname, 'PUBLIC') || ':' || string_agg(left(a.privilege_type, 3), ',' ORDER BY a.privilege_type) AS x
    FROM pg_class c, aclexplode(c.relacl) a LEFT JOIN pg_roles r ON r.oid = a.grantee
   WHERE c.relnamespace = 'public'::regnamespace AND c.relname LIKE 'search\_%' AND a.grantee <> c.relowner GROUP BY c.relname, r.rolname
  UNION ALL
  SELECT p.proname || ':' || coalesce(r.rolname, 'PUBLIC')
    FROM pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a LEFT JOIN pg_roles r ON r.oid = a.grantee
   WHERE p.pronamespace = 'public'::regnamespace AND p.proname LIKE 'search\_%' AND a.grantee <> p.proowner) s),
  'search_by_keyword:search_app search_by_vector:search_app search_chunk:search_worker:DEL,INS,SEL search_index:search_worker:DEL,INS,SEL,UPD '
  'search_item:search_worker:DEL,INS,SEL search_run:search_worker:SEL search_run_put:search_worker search_unit:search_worker:DEL,INS,SEL,UPD');
DO $$ BEGIN
  ASSERT NOT EXISTS (SELECT 1 FROM pg_attribute WHERE attacl IS NOT NULL AND attrelid IN
    (SELECT oid FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relname LIKE 'search\_%')), 'a column has rights of its own';
  ASSERT NOT has_schema_privilege('other_service', 'public', 'CREATE'), 'anyone can create in public';
  ASSERT NOT EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname LIKE 'search\_%' AND prosecdef
    AND NOT coalesce('search_path=public, pg_temp' = ANY (proconfig), false)), 'a definer function has no fixed search_path';
END $$;
-- Rows 2, 6 and 11 before a Run starts, the other statuses, and an item that
-- starts before its Run. A learner waits for the start even in an open Run,
-- because row 6 comes before row 7.
SELECT pg_temp.run('d1', 'running',   'open',    'all',         now() + interval '9 days', 1);
SELECT pg_temp.run('d2', 'running',   'preview', 'run_auditor', now() + interval '9 days', 1);
SELECT pg_temp.run('d3', 'enrolling', 'open',    'all', NULL, 1);
SELECT pg_temp.run('d4', 'submitted', 'open',    'all', NULL, 1);
SELECT pg_temp.run('d5', 'scheduled', 'open',    'all', NULL, 1);
INSERT INTO search_index (run_id, rev_no, embedding_model_id, embedding_model_version, status, finished_at)
SELECT run_id, 1, 'n', '1', 'succeeded', now() FROM search_run WHERE run_id::text LIKE '%d_';
INSERT INTO search_item (run_id, rev_no, item_id, kind, preview, starts_at)
SELECT run_id, 1, right(run_id::text, 2), 'pdf', true, NULL::timestamptz FROM search_run WHERE run_id::text LIKE '%d_'
UNION ALL SELECT pg_temp.id('d1'), 1, 'd1-early', 'pdf', true, now() - interval '1 day';
INSERT INTO search_chunk (search_index_id, run_id, rev_no, search_item_id, chunk_no, chunk_kind, anchor, chunk_text, embedding)
SELECT x.id, i.run_id, 1, i.id, 0, 'summary', '{}', 'learning', array_fill(0.1::real, ARRAY[1024])::vector
  FROM search_index x JOIN search_item i USING (run_id) WHERE x.embedding_model_id = 'n';
CREATE FUNCTION pg_temp.found_n(grants jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT set_config('search.grants', grants::text, true);
  SELECT string_agg(item_id, ',' ORDER BY item_id) FROM search_by_keyword('learning', 'n', '1', 100) $$;
SELECT pg_temp.eq('signed out, n', pg_temp.found_n('[]'), 'd1,d1-early,d3,d5');
SELECT pg_temp.eq('learner before the start', pg_temp.found_n(pg_temp.g('{content.read_enrolled}', 'run', pg_temp.id('d1'))), 'd1-early,d3,d5');
SELECT pg_temp.eq('auditor before the start', pg_temp.found_n(pg_temp.g('{preview.read}', 'platform')), 'd1,d1-early,d3,d5');
SELECT pg_temp.eq('approver', pg_temp.found_n(pg_temp.g('{run.approve}', 'run', pg_temp.id('d2'))), 'd1,d1-early,d2,d3,d5');
SELECT set_config('search.grants', '', true);

-- Constraints.
SELECT pg_temp.refused('23503', $q$INSERT INTO search_index (run_id, rev_no, embedding_model_id, embedding_model_version)
  VALUES (gen_random_uuid(), 1, 'm', '1')$q$);
SELECT pg_temp.refused('23505', $q$INSERT INTO search_index (run_id, rev_no, embedding_model_id, embedding_model_version)
  VALUES (pg_temp.id('a2'), 1, 'm', '1')$q$);
SELECT pg_temp.refused('23505', $q$INSERT INTO search_item (run_id, rev_no, item_id, kind)
  VALUES (pg_temp.id('a2'), 1, '2-plain', 'pdf')$q$);
SELECT pg_temp.refused('23514', $q$UPDATE search_index SET finished_at = NULL WHERE status = 'succeeded'$q$);
SELECT pg_temp.refused('23514', $q$UPDATE search_unit SET modality = 'hologram'$q$);
-- A chunk of a2 cannot use an item of a3, or another language than its index.
SELECT pg_temp.refused('23503', $q$INSERT INTO search_chunk (search_index_id, run_id, rev_no, search_item_id, chunk_no,
    chunk_kind, anchor, chunk_text, embedding)
  SELECT x.id, x.run_id, x.rev_no, i.id, 99, 'summary', '{}', 't', array_fill(0.1::real, ARRAY[1024])::vector
    FROM search_index x, search_item i
   WHERE x.run_id = pg_temp.id('a2') AND x.embedding_model_id = 'm' AND i.item_id = '3-preview'$q$);
SELECT pg_temp.refused('23503', $q$INSERT INTO search_chunk (search_index_id, run_id, rev_no, search_item_id, chunk_no,
    chunk_kind, anchor, chunk_text, ts_config, embedding)
  SELECT c.search_index_id, c.run_id, c.rev_no, c.search_item_id, 99, 'summary', '{}', 't', 'german', c.embedding
    FROM search_chunk c LIMIT 1$q$);
-- A summary has no unit, a chunk has one.
SELECT pg_temp.refused('23514', $q$INSERT INTO search_chunk (search_index_id, run_id, rev_no, search_item_id, search_unit_id,
    chunk_no, chunk_kind, anchor, chunk_text, embedding)
  SELECT c.search_index_id, c.run_id, c.rev_no, c.search_item_id, c.search_unit_id, 99, 'summary', '{}', 't', c.embedding
    FROM search_chunk c WHERE c.search_unit_id IS NOT NULL LIMIT 1$q$);
SELECT pg_temp.refused('23514', $q$INSERT INTO search_chunk (search_index_id, run_id, rev_no, search_item_id,
    chunk_no, chunk_kind, anchor, chunk_text, embedding)
  SELECT c.search_index_id, c.run_id, c.rev_no, c.search_item_id, 99, 'chunk', '{}', 't', c.embedding
    FROM search_chunk c WHERE c.search_unit_id IS NOT NULL LIMIT 1$q$);

-- Deleting an index, as the worker, deletes its chunks and keeps the items.
SET LOCAL ROLE search_worker;
DELETE FROM search_index WHERE run_id = pg_temp.id('a3');
RESET ROLE;
DO $$ BEGIN
  ASSERT NOT EXISTS (SELECT 1 FROM search_chunk WHERE run_id = pg_temp.id('a3')), 'chunks left';
  ASSERT (SELECT count(*) FROM search_item WHERE run_id = pg_temp.id('a3')) = 2, 'items lost';
END $$;

ROLLBACK;

-- Times are IST for every new session.
DO $$ BEGIN
  ASSERT current_setting('TimeZone') = 'Asia/Kolkata', 'time zone is ' || current_setting('TimeZone');
END $$;
