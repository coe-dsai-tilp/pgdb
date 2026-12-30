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

-- In one Run the same rules hold: signed out, a learner, an author, a suspended
-- Run and one search does not know. Permissions on another Run change nothing.
CREATE FUNCTION pg_temp.found_in(n text, grants jsonb DEFAULT '[]') RETURNS text LANGUAGE plpgsql AS $$
DECLARE v text; k text;
BEGIN
  PERFORM set_config('search.grants', grants::text, true);
  SET LOCAL ROLE search_app;
  SELECT coalesce(string_agg(item_id, ',' ORDER BY item_id), '') INTO v
    FROM search_by_vector(array_fill(0.1::real, ARRAY[1024])::vector, 'm', '1', 100, pg_temp.id(n));
  SELECT coalesce(string_agg(item_id, ',' ORDER BY item_id), '') INTO k
    FROM search_by_keyword('learning rate', 'm', '1', 100, pg_temp.id(n));
  RESET ROLE;
  PERFORM set_config('search.grants', '', true);
  IF v <> k THEN RAISE EXCEPTION 'in %: by vector %, by keyword %', n, v, k; END IF;
  RETURN v;
END $$;
SELECT pg_temp.eq('signed out in a1', pg_temp.found_in('a1'), '1-teaser');
SELECT pg_temp.eq('signed out in a2', pg_temp.found_in('a2'), '2-plain');
SELECT pg_temp.eq('learner in a1', pg_temp.found_in('a1', pg_temp.g('{content.read_enrolled}', 'run', pg_temp.id('a1'))),
  '1-plain,1-preview,1-teaser');
SELECT pg_temp.eq('learner of a1 in a3', pg_temp.found_in('a3', pg_temp.g('{content.read_enrolled}', 'run', pg_temp.id('a1'))), '');
SELECT pg_temp.eq('author in a1', pg_temp.found_in('a1', pg_temp.g('{run.write}', 'run', pg_temp.id('a1'))),
  '1-hidden,1-later,1-plain,1-preview,1-teaser');
SELECT pg_temp.eq('author of a1 in a2', pg_temp.found_in('a2', pg_temp.g('{run.write}', 'run', pg_temp.id('a1'))), '2-plain');
SELECT pg_temp.eq('suspended a5', pg_temp.found_in('a5', pg_temp.g('{content.read,content.read_enrolled}', 'platform')), '');
SELECT pg_temp.eq('takedown in a5', pg_temp.found_in('a5', pg_temp.g('{run.takedown}', 'platform')), '5-teaser');
SELECT pg_temp.eq('unknown status, a9', pg_temp.found_in('a9'), '');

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
    PERFORM pg_temp.eq('index in a2 ' || s, pg_temp.found_in('a2'), '');
  END LOOP;
  UPDATE search_index SET status = 'succeeded', finished_at = now() WHERE run_id = pg_temp.id('a2');
  ASSERT (SELECT count(*) FROM search_by_vector(array_fill(0.1::real, ARRAY[1024])::vector, 'other', '1')) = 0,
    'another model matched by vector';
  ASSERT (SELECT count(*) FROM search_by_keyword('learning', 'm', '2')) = 0, 'another model matched by keyword';
  ASSERT (SELECT count(*) FROM search_by_vector(array_fill(0.1::real, ARRAY[1024])::vector, 'other', '1', 20, pg_temp.id('a2'))) = 0,
    'another model matched by vector in one Run';
  ASSERT (SELECT count(*) FROM search_by_keyword('learning', 'm', '2', 20, pg_temp.id('a2'))) = 0,
    'another model matched by keyword in one Run';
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
  -- 3 of each item.
  ASSERT cardinality(d) = 6, 'vector search returned ' || cardinality(d);
  ASSERT d = ARRAY(SELECT x FROM unnest(d) x ORDER BY x), 'not in order';
END $$;

-- The API's role calls the two searches and nothing else.
SELECT pg_temp.refused('42501', 'SELECT * FROM ' || t, 'search_app')
  FROM unnest('{search_run,search_index,search_item,search_unit,search_chunk,search_passage}'::text[]) t;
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
  FROM unnest('{search_run,search_index,search_item,search_unit,search_chunk,search_passage,search_grants(),search_run_access(),search_readable_items()}'::text[]) t;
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
  'search_item:search_worker:DEL,INS,SEL search_passage:search_worker:DEL,INS,SEL search_run:search_worker:SEL search_run_put:search_worker search_unit:search_worker:DEL,INS,SEL,UPD');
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

-- One Run or all, places per item, and snippets. pg_temp.v(a) is the vector at a
-- degrees from the query pg_temp.v(0), so a smaller angle is a better match.
CREATE FUNCTION pg_temp.v(a double precision) RETURNS vector LANGUAGE sql IMMUTABLE AS
  $$ SELECT (ARRAY[cosd(a), sind(a)] || array_fill(0::double precision, ARRAY[1022]))::vector $$;
-- b1 is a big Run and b2 a small one. b1 has one long item with the 30 best chunks
-- by both searches, and 110 items of 4 chunks, all better than those of b2. b3 and
-- b4 are for the snippets, and b4 is French.
SELECT pg_temp.run(r, 'running', 'open', 'all', NULL, 1) FROM unnest('{b1,b2,b3,b4}'::text[]) r;
SET LOCAL ROLE search_worker;
INSERT INTO search_index (id, run_id, rev_no, embedding_model_id, embedding_model_version, ts_config, status, finished_at)
SELECT pg_temp.id(r), pg_temp.id(r), 1, CASE WHEN r IN ('b1', 'b2') THEN 'p' ELSE 's' END, '1',
       (CASE r WHEN 'b4' THEN 'french' ELSE 'english' END)::regconfig, 'succeeded', now()
  FROM unnest('{b1,b2,b3,b4}'::text[]) r;
CREATE TEMP TABLE piece (run text, item text, no int, angle double precision, body text);
INSERT INTO piece
SELECT 'b1', 'long', n, n * 0.1, repeat('alpha ', 9) FROM generate_series(1, 30) n
UNION ALL SELECT 'b1', 'i' || lpad(l::text, 3, '0'), k, 4 + l * 0.4 + k * 0.05, repeat('alpha ', 5)
  FROM generate_series(1, 110) l, generate_series(1, 4) k
UNION ALL SELECT 'b2', 's1', n, 60 + n, 'alpha' FROM generate_series(1, 5) n
UNION ALL VALUES ('b2', 's2', 1, 70, 'alpha'), ('b2', 's3', 1, 75, 'alpha'),
  ('b3', 'w1', 1, 1, 'Nothing much here. The gradient shows the slope. Descent uses a gradient and a learning rate. A learning rate is for gradient descent.'),
  ('b3', 'w2', 1, 2, 'Rates of gradient change. ' || repeat('Old text without passages. ', 20)),
  ('b4', 'w3', 1, 3, 'Les chats dorment. Les chevaux mangent.');
INSERT INTO search_item (run_id, rev_no, item_id, kind) SELECT DISTINCT pg_temp.id(run), 1, item, 'pdf' FROM piece;
INSERT INTO search_unit (search_item_id, unit_no, modality, anchor, s3_key, generated_by)
SELECT id, 0, 'pdf', '{}', 'x', '{}' FROM search_item WHERE run_id IN (SELECT pg_temp.id(run) FROM piece);
INSERT INTO search_chunk (search_index_id, run_id, rev_no, search_item_id, search_unit_id, chunk_no, chunk_kind,
                          anchor, chunk_text, ts_config, embedding)
SELECT x.id, x.run_id, 1, i.id, u.id, p.no, 'chunk', '{}', p.body, x.ts_config, pg_temp.v(p.angle)
  FROM piece p JOIN search_index x ON x.id = pg_temp.id(p.run)
  JOIN search_item i ON i.run_id = x.run_id AND i.item_id = p.item
  JOIN search_unit u ON u.search_item_id = i.id;
-- By vector the passages of w1 are nearest in the order 1, 3, 2, 0. By keyword 2
-- and 3 have the same words, and 4 only repeats one.
INSERT INTO search_passage (search_chunk_id, passage_no, passage_text, embedding)
SELECT c.id, p.no, p.body, pg_temp.v(p.angle)
  FROM (VALUES ('w1', 0, 'Nothing much here.', 90), ('w1', 1, 'The gradient shows the slope.', 10),
               ('w1', 2, 'Descent uses a gradient and a learning rate.', 30),
               ('w1', 3, 'A learning rate is for gradient descent.', 20), ('w1', 4, 'Rate, rate, rate and rate.', 80),
               ('w3', 0, 'Les chats dorment.', 5), ('w3', 1, 'Les chevaux mangent.', 40)) AS p (item, no, body, angle)
  JOIN search_item i ON i.item_id = p.item
  JOIN search_chunk c ON c.search_item_id = i.id;
RESET ROLE;

-- b5 has one item, and its best chunks were written last. b6 is made by the same
-- model in another version.
SELECT pg_temp.run(r, 'running', 'open', 'all', NULL, 1) FROM unnest('{b5,b6}'::text[]) r;
INSERT INTO search_index (id, run_id, rev_no, embedding_model_id, embedding_model_version, status, finished_at)
VALUES (pg_temp.id('b5'), pg_temp.id('b5'), 1, 't', '1', 'succeeded', now()),
       (pg_temp.id('b6'), pg_temp.id('b6'), 1, 't', '2', 'succeeded', now());
INSERT INTO search_item (run_id, rev_no, item_id, kind)
VALUES (pg_temp.id('b5'), 1, 't1', 'pdf'), (pg_temp.id('b6'), 1, 'other', 'pdf');
INSERT INTO search_unit (search_item_id, unit_no, modality, anchor, s3_key, generated_by)
SELECT id, 0, 'pdf', '{}', 'x', '{}' FROM search_item WHERE run_id IN (pg_temp.id('b5'), pg_temp.id('b6'));
INSERT INTO search_chunk (id, search_index_id, run_id, rev_no, search_item_id, search_unit_id, chunk_no, chunk_kind,
                          anchor, chunk_text, embedding)
SELECT pg_temp.id('cc' || n), i.run_id, i.run_id, 1, i.id, u.id, n, 'chunk', '{}'::jsonb,
       rtrim(repeat('alpha ', n)), pg_temp.v(17 - n)
  FROM search_item i JOIN search_unit u ON u.search_item_id = i.id, generate_series(1, 6) n
 WHERE i.item_id = 't1'
UNION ALL
SELECT pg_temp.id('cd1'), i.run_id, i.run_id, 1, i.id, u.id, 1, 'chunk', '{}', 'alpha', pg_temp.v(1)
  FROM search_item i JOIN search_unit u ON u.search_item_id = i.id WHERE i.item_id = 'other';

-- Item ids in the order found, or snippets, by one of the two searches as the API.
CREATE FUNCTION pg_temp.hits(how text, model text, lim int, run text DEFAULT NULL, q text DEFAULT 'alpha', col text DEFAULT 'item_id',
                             vers text DEFAULT '1')
RETURNS text[] LANGUAGE plpgsql AS $$
DECLARE r text[];
BEGIN
  SET LOCAL ROLE search_app;
  IF how = 'vector' THEN
    EXECUTE format('SELECT array_agg(%I::text) FROM search_by_vector($1, $2, $3, $4, $5)', col)
      INTO r USING pg_temp.v(0), model, vers, lim, pg_temp.id(run);
  ELSE
    EXECUTE format('SELECT array_agg(%I::text) FROM search_by_keyword($1, $2, $3, $4, $5)', col)
      INTO r USING q, model, vers, lim, pg_temp.id(run);
  END IF;
  RESET ROLE;
  RETURN coalesce(r, '{}');
END $$;

DO $$
DECLARE how text; lim int; r text[]; d double precision[];
BEGIN
  FOREACH how IN ARRAY '{vector,keyword}'::text[] LOOP
    -- More than 100 chunks of b1 are better, and none of them hides b2.
    FOREACH lim IN ARRAY '{10,100}'::int[] LOOP
      r := pg_temp.hits(how, 'p', lim, 'b2');
      PERFORM pg_temp.eq(how || ' in b2', (SELECT string_agg(x, ',' ORDER BY x) FROM unnest(r) x), 's1,s1,s1,s2,s3');
    END LOOP;
    ASSERT cardinality(pg_temp.hits(how, 'p', 2, 'b2')) = 2, how || ': the limit does not count in one Run';
    ASSERT pg_temp.hits(how, 'p', 10, 'b9') = '{}', how || ': an unknown Run matched';
    -- The long item takes 3 places, and other items the rest.
    r := pg_temp.hits(how, 'p', 10);
    PERFORM pg_temp.eq(how || ' first', r[1:3]::text, '{long,long,long}');
    ASSERT cardinality(r) = 10 AND NOT 'long' = ANY (r[4:]), how || ' in all Runs: ' || r::text;
    r := pg_temp.hits(how, 'p', 1000);
    ASSERT cardinality(r) = 300, how || ' is not capped at 300: ' || cardinality(r);
    ASSERT (SELECT max(c) FROM (SELECT count(*) AS c FROM unnest(r) x GROUP BY x) z) = 3, how || ': not 3 per item';
  END LOOP;
  -- The best 3 are kept, best first. In b5 the best chunks were written last.
  PERFORM pg_temp.eq('best of t1 by vector', (SELECT string_agg(round(acosd(1 - x::numeric::double precision))::text, ',' ORDER BY o)
    FROM unnest(pg_temp.hits('vector', 't', 10, 'b5', col => 'distance')) WITH ORDINALITY AS t(x, o)), '11,12,13');
  PERFORM pg_temp.eq('best of t1 by keyword', pg_temp.hits('keyword', 't', 10, 'b5', col => 'snippet')::text,
    '{"alpha alpha alpha alpha alpha alpha","alpha alpha alpha alpha alpha","alpha alpha alpha alpha"}');
  -- The same model in another version is another model.
  FOREACH how IN ARRAY '{vector,keyword}'::text[] LOOP
    ASSERT pg_temp.hits(how, 't', 10, vers => '2') = '{other}', how || ' in all Runs mixes versions';
    ASSERT pg_temp.hits(how, 't', 10, 'b6', vers => '2') = '{other}', how || ' in one Run mixes versions';
    ASSERT pg_temp.hits(how, 't', 10, 'b6') = '{}', how || ' in one Run ignores the version';
    ASSERT NOT 'other' = ANY (pg_temp.hits(how, 't', 10)), how || ' in all Runs ignores the version';
  END LOOP;
  PERFORM pg_temp.eq('best of s1', (SELECT string_agg(round(acosd(1 - x::numeric::double precision))::text, ',' ORDER BY o)
    FROM unnest(pg_temp.hits('vector', 'p', 10, 'b2', col => 'distance')) WITH ORDINALITY AS t(x, o)), '61,62,63,70,75');
  PERFORM pg_temp.eq('vector order', pg_temp.hits('vector', 'p', 12)::text,
    '{long,long,long,i001,i001,i001,i002,i002,i002,i003,i003,i003}');
  d := ARRAY(SELECT distance FROM search_by_vector(pg_temp.v(0), 'p', '1', 300));
  ASSERT d = ARRAY(SELECT x FROM unnest(d) x ORDER BY x), 'vector search is not in order';
  -- Equal ranks come in a fixed order.
  ASSERT (SELECT array_agg(chunk_id ORDER BY o) = array_agg(chunk_id ORDER BY rank DESC, chunk_id)
            FROM search_by_keyword('alpha', 'p', '1', 300) WITH ORDINALITY AS t(chunk_id, run_id, rev_no, item_id, anchor, snippet, rank, o)),
    'keyword search is not in a fixed order';
  -- 4 arguments, as before, search all Runs.
  ASSERT ARRAY(SELECT chunk_id FROM search_by_vector(pg_temp.v(0), 'p', '1', 50))
       = ARRAY(SELECT chunk_id FROM search_by_vector(pg_temp.v(0), 'p', '1', 50, NULL)), '4 arguments by vector';
  ASSERT ARRAY(SELECT chunk_id FROM search_by_keyword('alpha', 'p', '1', 50))
       = ARRAY(SELECT chunk_id FROM search_by_keyword('alpha', 'p', '1', 50, NULL)), '4 arguments by keyword';
END $$;

-- The HNSW index is for a caller who may read more than 10,000 chunks. b7 has them,
-- all better than those of b1, and b8 has 3 items far from the query. ba1 (closed),
-- ba2 (another version), ba3 (not finished) and ba4 (another model) are as good as b7,
-- and nobody may find them. The index is made again after the chunks, which is faster.
DROP INDEX search_chunk_embedding_idx;
SELECT pg_temp.run(r, 'running', CASE WHEN r IN ('ba2', 'ba3', 'ba4') THEN 'open' ELSE 'closed' END, 'all', NULL, 1)
  FROM unnest('{b7,b8,ba1,ba2,ba3,ba4}'::text[]) r;
INSERT INTO search_index (id, run_id, rev_no, embedding_model_id, embedding_model_version, status, finished_at)
SELECT pg_temp.id(r), pg_temp.id(r), 1, CASE r WHEN 'ba4' THEN 'other' ELSE 'p' END, CASE r WHEN 'ba2' THEN '2' ELSE '1' END,
       CASE r WHEN 'ba3' THEN 'processing' ELSE 'succeeded' END, CASE WHEN r <> 'ba3' THEN now() END
  FROM unnest('{b7,b8,ba1,ba2,ba3,ba4}'::text[]) r;
INSERT INTO search_item (run_id, rev_no, item_id, kind)
SELECT pg_temp.id('b7'), 1, 'm' || n, 'pdf' FROM generate_series(101, 200) n
UNION ALL SELECT pg_temp.id('b8'), 1, 'f' || n, 'pdf' FROM generate_series(1, 3) n
UNION ALL SELECT pg_temp.id(r), 1, 'bad' || n, 'pdf' FROM unnest('{ba1,ba2,ba3,ba4}'::text[]) r, generate_series(10, 19) n;
INSERT INTO search_chunk (search_index_id, run_id, rev_no, search_item_id, chunk_no, chunk_kind, anchor, chunk_text, embedding)
SELECT i.run_id, i.run_id, 1, i.id, n, 'summary', '{}', 'beta',
       pg_temp.v(CASE WHEN i.item_id LIKE 'f%' THEN 90 ELSE n * 0.01 + right(i.item_id, 2)::int * 0.0001 END)
  FROM search_item i, generate_series(1, 101) n
 WHERE i.run_id = pg_temp.id('b7') OR i.item_id LIKE 'bad%' OR i.run_id = pg_temp.id('b8') AND n = 1;
CREATE INDEX search_chunk_embedding_idx ON search_chunk USING hnsw (embedding vector_cosine_ops) WITH (m = 4, ef_construction = 8);
ANALYZE search_chunk, search_item, search_index, search_run;

-- What is found with these permissions, and whether the HNSW index was used, even
-- when the planner is pushed to it. The plan is made again each time.
CREATE FUNCTION pg_temp.by_index(grants jsonb, lim int, run text DEFAULT NULL, OUT items text[], OUT used boolean) LANGUAGE plpgsql
SET plan_cache_mode = force_custom_plan SET enable_seqscan = off SET enable_bitmapscan = off SET enable_sort = off AS $$
DECLARE n bigint := pg_stat_get_xact_tuples_returned('search_chunk_embedding_idx'::regclass);
BEGIN
  PERFORM set_config('search.grants', grants::text, true);
  items := pg_temp.hits('vector', 'p', lim, run);
  used := pg_stat_get_xact_tuples_returned('search_chunk_embedding_idx'::regclass) > n;
  PERFORM set_config('search.grants', '', true);
END $$;
DO $$
DECLARE r record; far jsonb := pg_temp.g('{run.write}', 'run', pg_temp.id('b8')); near jsonb := pg_temp.g('{run.write}', 'run', pg_temp.id('b7'));
BEGIN
  r := pg_temp.by_index(near || far, 10);
  ASSERT r.used AND cardinality(r.items) = 10, 'who may read much is not searched with the HNSW index: ' || r::text;
  r := pg_temp.by_index(near || far, 300);
  ASSERT r.used AND cardinality(r.items) > 100, 'a long list with the HNSW index: ' || r::text;
  ASSERT NOT EXISTS (SELECT 1 FROM unnest(r.items) x WHERE x LIKE 'bad%'), 'the HNSW index gives what nobody may find: ' || r::text;
  r := pg_temp.by_index(near || far, 10, 'b2');
  ASSERT NOT r.used AND cardinality(r.items) = 5, 'one Run was searched with the HNSW index: ' || r::text;
  -- Who may read little finds all of it, also what is far from the query.
  r := pg_temp.by_index(far, 300, 'b8');
  ASSERT cardinality(r.items) = 3, 'far items in one Run: ' || r::text;
  r := pg_temp.by_index(far, 10);
  ASSERT NOT r.used AND r.items[1:3] = '{long,long,long}', 'who may read little was searched with the HNSW index: ' || r::text;
  UPDATE search_run SET access_mode = 'closed' WHERE run_id IN (pg_temp.id('b1'), pg_temp.id('b2'));
  r := pg_temp.by_index(far, 10);
  PERFORM pg_temp.eq('only far items', (SELECT string_agg(x, ',' ORDER BY x) FROM unnest(r.items) x), 'f1,f2,f3');
  -- Without this setting the index gives up after 40 chunks. Too few chunks here to see it.
  ASSERT (SELECT 'hnsw.iterative_scan=relaxed_order' = ANY (proconfig) FROM pg_proc WHERE proname = 'search_by_vector'),
    'search_by_vector does not scan the index iteratively';
END $$;

-- Snippets. The order found is w1, w2, w3 by vector.
SELECT pg_temp.eq('snippets by vector', pg_temp.hits('vector', 's', 10, col => 'snippet')::text,
  ARRAY['The gradient shows the slope.', left('Rates of gradient change. ' || repeat('Old text without passages. ', 20), 200),
        'Les chats dorment.']::text);
SELECT pg_temp.eq('snippet for ' || q, (pg_temp.hits('keyword', 's', 10, run, q, 'snippet'))[1], want)
  FROM (VALUES
    -- The most words, and the first of two equal ones.
    ('b3', 'gradient descent rate', 'Descent uses a gradient and a learning rate.'),
    ('b3', 'slopes', 'The gradient shows the slope.'),
    -- A repeated word counts once.
    ('b3', 'learning rate', 'Descent uses a gradient and a learning rate.'),
    ('b3', 'zebra or slope', 'The gradient shows the slope.'),
    -- A word after a minus does not count.
    ('b3', 'learn -"much nothing"', 'Descent uses a gradient and a learning rate.'),
    -- Also after "or", and for words in quotes. The other words still count.
    ('b3', 'slope or -tree', 'The gradient shows the slope.'),
    ('b3', 'slope or -"much nothing"', 'The gradient shows the slope.'),
    ('b3', '"gradient descent" or -"o''reilly\x tree"', 'Descent uses a gradient and a learning rate.'),
    -- In the language of the chunk: "cheval" is found as "chevaux".
    ('b4', 'cheval', 'Les chevaux mangent.')) AS t (run, q, want);
-- A chunk without passages gives its start.
SELECT pg_temp.eq('no passages', (pg_temp.hits('keyword', 's', 10, 'b3', 'old', 'snippet'))[1],
  left('Rates of gradient change. ' || repeat('Old text without passages. ', 20), 200));
-- Quotes, slashes and signs in a query are only text.
SELECT pg_temp.hits('keyword', 's', 10, NULL, q, 'snippet')
  FROM unnest(ARRAY['', '-rate', 'the', $q$o'reilly's '' c:\temp\x "a:b" & ! | ( ) <-> foo:* rate$q$, 'http://a.b/c?d=''e'' -f or -g']) q;

-- The constraints of a passage. 200 characters are not 200 bytes.
SET LOCAL ROLE search_worker;
INSERT INTO search_passage (search_chunk_id, passage_no, passage_text, embedding)
SELECT id, 5, repeat(chr(233), 200), embedding FROM search_chunk WHERE run_id = pg_temp.id('b4');
RESET ROLE;
SELECT pg_temp.refused(code, format('INSERT INTO search_passage (search_chunk_id, passage_no, passage_text, embedding)
    SELECT %s, %s, %L, embedding FROM search_chunk WHERE run_id = pg_temp.id(''b4'')', chunk, no, body), 'search_worker')
  FROM (VALUES ('23514', 'id', 6, repeat('x', 201)), ('23514', 'id', 6, ''), ('23514', 'id', -1, 'x'),
               ('23505', 'id', 0, 'x'), ('23503', 'gen_random_uuid()', 6, 'x')) AS t (code, chunk, no, body);
SELECT pg_temp.refused('42501', $q$UPDATE search_passage SET passage_text = 'x'$q$, 'search_worker');
SELECT pg_temp.refused('23514', $q$UPDATE search_passage SET passage_text = 'x'$q$);
-- Deleted with the chunk, and with the index.
SET LOCAL ROLE search_worker;
DELETE FROM search_chunk WHERE run_id = pg_temp.id('b4');
DO $$ BEGIN ASSERT (SELECT count(*) FROM search_passage) = 5, 'passages left after their chunk'; END $$;
DELETE FROM search_index WHERE run_id = pg_temp.id('b3');
DO $$ BEGIN ASSERT (SELECT count(*) FROM search_passage) = 0, 'passages left after their index'; END $$;
RESET ROLE;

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
