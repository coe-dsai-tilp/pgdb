-- Checks of public_copy_input(), and that build_published() still says the same.
-- Run with ON_ERROR_STOP.
\o /dev/null
BEGIN;

CREATE FUNCTION pg_temp.is_same(what text, got text, want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF got IS DISTINCT FROM want THEN
    RAISE EXCEPTION '%: got "%", wanted "%"', what, got, want;
  END IF;
END $$;
-- What the worker gets, in one line. Folders are shown from the Job on.
CREATE FUNCTION pg_temp.input(p_job text, p_attempt int DEFAULT 1) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
  got record;
BEGIN
  SELECT * INTO STRICT got FROM public_copy_input(('00000000-0000-0000-0000-0000000000' || p_job)::uuid, p_attempt);
  RETURN concat_ws(' ', right(got.run_id::text, 2), got.run_status, got.access_mode, coalesce(got.access_audience, '-'),
                   coalesce(got.revision ->> 'rev_no', 'none'),
                   '[' || (SELECT coalesce(string_agg(right(f, 5), ' '), '') FROM unnest(got.building) f) || ']');
EXCEPTION WHEN insufficient_privilege THEN
  RETURN 'forbidden';
WHEN object_not_in_prerequisite_state THEN
  RETURN sqlerrm;
END $$;

INSERT INTO org (id, name, kind) VALUES ('00000000-0000-0000-0000-0000000000a1', 'One', 'hei');
INSERT INTO app_user (id, oidc_subject, email, display_name, status, onboarding_ends_at) VALUES
  ('00000000-0000-0000-0000-0000000000d1', 'pc-author', 'pc-author@example.org', 'Author', 'active', now());
INSERT INTO course (id, org_id, code, slug, title) VALUES
  ('00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000a1', 'fe1', 'public-copy', 'Public copy');
INSERT INTO run (id, course_id, org_id, code, name, status, access_mode, access_audience, revisions, current_rev) VALUES
  ('00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000a1',
   '001', 'Jan', 'running', 'open', 'all', '[{"rev_no": 1, "item_ids": []}, {"rev_no": 2, "item_ids": []}]', 2),
  ('00000000-0000-0000-0000-0000000000c2', '00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000a1',
   '002', 'Feb', 'draft', 'closed', NULL, '[]', NULL);
INSERT INTO job (id, kind, status, attempts, run_id, started_at, created_at)
  SELECT ('00000000-0000-0000-0000-0000000000' || i)::uuid, k, s, a, ('00000000-0000-0000-0000-0000000000' || r)::uuid,
         CASE WHEN s <> 'queued' THEN now() END, now() - interval '1 day' + make_interval(mins => n)
    FROM (VALUES (1, 'e1', 'run.rebuild_public', 'processing', 1, 'c1'), (2, 'e2', 'run.purge', 'processing', 2, 'c1'),
                 (3, 'e3', 'run.rebuild_public', 'processing', 1, 'c2'), (4, 'e4', 'run.rebuild_public', 'queued', 1, 'c1'),
                 (5, 'f1', 'revision.build', 'processing', 1, 'c1'), (6, 'f2', 'revision.build', 'processing', 3, 'c1'),
                 (7, 'f3', 'revision.build', 'queued', 1, 'c1'), (8, 'f4', 'revision.build', 'processing', 1, 'c2')) v (n, i, k, s, a, r);

SELECT pg_temp.is_same('who may call it', (
  SELECT string_agg(coalesce(r.rolname, 'PUBLIC'), ' ')
    FROM pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a LEFT JOIN pg_roles r ON r.oid = a.grantee
   WHERE p.proname = 'public_copy_input' AND a.grantee <> p.proowner), 'commons_worker');
SET LOCAL ROLE commons_app;
SELECT pg_temp.is_same('the API', pg_temp.input('e1'), 'forbidden');
SET LOCAL ROLE commons_worker;
-- The current revision, and the builds of this Run that are in work, each with its try.
SELECT pg_temp.is_same('a rebuild', pg_temp.input('e1'), 'c1 running open all 2 [f1-1/ f2-3/]');
SELECT pg_temp.is_same('a purge', pg_temp.input('e2', 2), 'c1 running open all 2 [f1-1/ f2-3/]');
SELECT pg_temp.is_same('no revision yet', pg_temp.input('e3'), 'c2 draft closed - none [f4-1/]');
SELECT pg_temp.is_same('an older try', pg_temp.input('e2', 1), 'job-not-yours');
SELECT pg_temp.is_same('not taken', pg_temp.input('e4'), 'job-not-yours');
SELECT pg_temp.is_same('another kind', pg_temp.input('f1'), 'job-not-yours');
SELECT pg_temp.is_same('no Job', pg_temp.input('ee'), 'job-not-yours');
RESET ROLE;

-- It is the Run as it is now.
UPDATE run SET status = 'suspended', meta = '{"suspended_from": "running"}', access_mode = 'preview' WHERE id = '00000000-0000-0000-0000-0000000000c1';
UPDATE job SET status = 'queued', started_at = NULL WHERE id = '00000000-0000-0000-0000-0000000000f2';
SELECT pg_temp.is_same('later', pg_temp.input('e1'), 'c1 suspended preview all 2 [f1-1/]');

-- f1 is the oldest build, then f2, then f3.
CREATE FUNCTION pg_temp.published(p_job text) RETURNS text LANGUAGE sql AS $$
  SELECT coalesce(build_published('00000000-0000-0000-0000-0000000000c1', ('00000000-0000-0000-0000-0000000000' || p_job)::uuid), 'none')
$$;
SELECT pg_temp.is_same('none of them', pg_temp.published('f1'), 'none');
UPDATE run SET current_rev = 4, revisions = revisions || jsonb_build_array(
    jsonb_build_object('rev_no', 3, 'item_ids', '[]'::jsonb, 's3_prefix', build_prefix(id, '00000000-0000-0000-0000-0000000000f2', 3)),
    -- The folder of the last build of another Run does not count.
    jsonb_build_object('rev_no', 4, 'item_ids', '[]'::jsonb, 's3_prefix', build_prefix('00000000-0000-0000-0000-0000000000c2', '00000000-0000-0000-0000-0000000000f3', 1)))
 WHERE id = '00000000-0000-0000-0000-0000000000c1';
SELECT pg_temp.is_same('an older one', pg_temp.published('f1'), 'newer');
SELECT pg_temp.is_same('the one', pg_temp.published('f2'), 'this');
SELECT pg_temp.is_same('a newer one', pg_temp.published('f3'), 'none');

-- A build that is given back asks for a clean-up, whether it is tried again or not. Others do not.
UPDATE job SET status = 'failed', finished_at = now(), problem = '{"title": "x"}' WHERE status IN ('queued', 'processing');
DELETE FROM job WHERE kind = 'run.rebuild_public' AND status = 'queued';
SET LOCAL session_replication_role = replica;
INSERT INTO job (id, kind, status, attempts, run_id, created_by, started_at, updated_at)
  SELECT ('00000000-0000-0000-0000-0000000000' || i)::uuid, k, 'processing', a, '00000000-0000-0000-0000-0000000000c1',
         '00000000-0000-0000-0000-0000000000d1', now(), now() - interval '6 minutes'
    FROM (VALUES ('a1', 'revision.build', 1), ('a2', 'revision.build', 3), ('a3', 'run.purge', 1)) v (i, k, a);
SET LOCAL session_replication_role = origin;
SELECT pg_temp.is_same('lost', requeue_lost_jobs('{"title": "Lost"}')::text, '3');
SELECT pg_temp.is_same('asked for', (SELECT string_agg(concat_ws(' ', right(run_id::text, 2), right(created_by::text, 2), params ->> 'cause'), ', ' ORDER BY params ->> 'cause')
  FROM job WHERE kind = 'run.rebuild_public' AND status = 'queued'), 'c1 d1 build tried again, c1 d1 revision failed');
SELECT pg_temp.is_same('again', requeue_lost_jobs('{"title": "Lost"}')::text, '0');
UPDATE job SET status = 'processing', attempts = 2, started_at = now() WHERE id = '00000000-0000-0000-0000-0000000000a1';
SELECT pg_temp.is_same('not saved', fail_job('00000000-0000-0000-0000-0000000000a1', 2, '{"title": "x"}', true), 'queued');
SELECT pg_temp.is_same('asked for again', (SELECT count(*)::text FROM job WHERE kind = 'run.rebuild_public' AND status = 'queued'
  AND params ->> 'cause' = 'build tried again'), '2');

ROLLBACK;
