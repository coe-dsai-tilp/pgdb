-- Checks of the Job that tells the authors of a rejected Run through the forum.
-- Run with ON_ERROR_STOP.
\o /dev/null
BEGIN;

CREATE FUNCTION pg_temp.is_same(what text, got text, want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF got IS DISTINCT FROM want THEN
    RAISE EXCEPTION '%: got "%", wanted "%"', what, got, want;
  END IF;
END $$;
CREATE FUNCTION pg_temp.queue(p_run text, p_reason text DEFAULT 'no') RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  RETURN queue_rejection_note(('00000000-0000-0000-0000-0000000000' || p_run)::uuid, p_reason);
EXCEPTION WHEN insufficient_privilege THEN
  RETURN 'forbidden';
END $$;

INSERT INTO org (id, name, kind) VALUES
  ('00000000-0000-0000-0000-0000000000a1', 'One', 'hei'), ('00000000-0000-0000-0000-0000000000a2', 'Two', 'hei');
INSERT INTO course (id, org_id, code, slug, title) VALUES
  ('00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000a1', 'fe1', 'note', 'Note'),
  ('00000000-0000-0000-0000-0000000000b2', '00000000-0000-0000-0000-0000000000a2', 'fe2', 'note-two', 'Note two');
INSERT INTO run (id, course_id, org_id, code, name, status) VALUES
  ('00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000a1', '001', 'Jan', 'draft'),
  ('00000000-0000-0000-0000-0000000000c2', '00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000a1', '002', 'Feb', 'draft'),
  ('00000000-0000-0000-0000-0000000000c3', '00000000-0000-0000-0000-0000000000b2', '00000000-0000-0000-0000-0000000000a2', '001', 'Mar', 'draft');

-- Who holds what, and whether they are an author of the first Run. d1 rejects.
CREATE TEMP TABLE person (id text, role text, scope_type text, scope text, from_days int, to_days int, status text, gets boolean);
INSERT INTO person VALUES
  ('d0', 'course_moderator', 'run', 'c1', -9, NULL, 'active', false), ('d0', 'course_moderator', 'run', 'c3', -9, NULL, 'active', false),
  ('d1', 'course_moderator', 'org', 'a1', -9, NULL, 'active', false), ('d1', 'author', 'run', 'c1', -9, NULL, 'active', false),
  ('d2', 'author', 'run', 'c1', -9, NULL, 'active', true), ('d2', 'author', 'org', 'a1', -9, 9, 'active', true),
  ('d3', 'author', 'course', 'b1', -9, NULL, 'active', true), ('d4', 'author', 'org', 'a1', -9, NULL, 'active', true),
  ('d5', 'org_admin', 'org', 'a1', -9, NULL, 'active', false), ('d6', 'platform_admin', 'platform', NULL, -9, NULL, 'active', false),
  ('d7', 'author', 'run', 'c2', -9, NULL, 'active', false), ('d8', 'author', 'run', 'c1', -9, -1, 'active', false),
  ('d9', 'author', 'run', 'c1', 1, NULL, 'active', false), ('e1', 'author', 'run', 'c1', -9, NULL, 'suspended', false),
  ('e2', 'author', 'run', 'c1', -9, NULL, 'erasure_pending', false), ('e3', 'author', 'org', 'a2', -9, NULL, 'active', false);
INSERT INTO app_user (id, oidc_subject, email, display_name, status, onboarding_ends_at, onboarding_finished_at)
  SELECT DISTINCT ('00000000-0000-0000-0000-0000000000' || id)::uuid, 'rn-' || id, 'rn-' || id || '@example.org', 'Person', status, now(), now() FROM person;
INSERT INTO role_grant (user_id, role_id, scope_type, scope_id, granted_by, valid_from, valid_to)
  SELECT ('00000000-0000-0000-0000-0000000000' || p.id)::uuid, r.id, p.scope_type, ('00000000-0000-0000-0000-0000000000' || p.scope)::uuid,
         '00000000-0000-0000-0000-0000000000d6', now() + make_interval(days => from_days), now() + make_interval(days => to_days)
    FROM person p JOIN role r ON r.name = p.role;

SELECT pg_temp.is_same('who may call ' || p.proname, (
  SELECT string_agg(coalesce(r.rolname, 'PUBLIC'), ' ')
    FROM aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a LEFT JOIN pg_roles r ON r.oid = a.grantee
   WHERE a.grantee <> p.proowner), CASE p.proname WHEN 'queue_rejection_note' THEN 'commons_app' END)
  FROM pg_proc p WHERE p.proname IN ('queue_rejection_note', 'job_tries');

-- Only for those who may reject this Run.
SET LOCAL ROLE commons_app;
SELECT pg_temp.is_same('nobody', pg_temp.queue('c1'), 'forbidden');
SELECT set_config('commons.user_id', '00000000-0000-0000-0000-0000000000d2', true);
SELECT pg_temp.is_same('an author', pg_temp.queue('c1'), 'forbidden');
SELECT set_config('commons.user_id', '00000000-0000-0000-0000-0000000000d1', true);
SELECT pg_temp.is_same('another Org', pg_temp.queue('c3'), 'forbidden');
SELECT pg_temp.is_same('a moderator', pg_temp.queue('c1', 'Licence'), '1');
RESET ROLE;

-- The authors, and no one else. Not the admins, who may also write the Run.
SELECT pg_temp.is_same('the Job', (SELECT concat_ws(' ', status, right(created_by::text, 2), right(run_id::text, 2), params - 'audience') FROM job WHERE kind = 'run.rejection_note'),
  'queued d1 c1 {"reason": "Licence", "run_name": "Jan", "run_short": "fe1-001"}');
SELECT pg_temp.is_same('the audience', (SELECT string_agg(right(a, 2), ' ' ORDER BY o) FROM job, jsonb_array_elements_text(params -> 'audience') WITH ORDINALITY x (a, o) WHERE kind = 'run.rejection_note'),
  (SELECT string_agg(DISTINCT id, ' ' ORDER BY id) FROM person WHERE gets));

-- Rejected again, by another, under another name: each Job keeps its own.
UPDATE run SET name = 'January' WHERE id = '00000000-0000-0000-0000-0000000000c1';
SET LOCAL ROLE commons_app;
SELECT set_config('commons.user_id', '00000000-0000-0000-0000-0000000000d0', true);
SELECT pg_temp.is_same('again', pg_temp.queue('c1', 'Captions'), '1');
RESET ROLE;
SELECT pg_temp.is_same('both', (SELECT string_agg(concat_ws(' ', right(created_by::text, 2), params ->> 'run_name', params ->> 'reason', jsonb_array_length(params -> 'audience')), ', ' ORDER BY created_by)
  FROM job WHERE kind = 'run.rejection_note'), 'd0 January Captions 4, d1 Jan Licence 3');
DELETE FROM job;

-- Nobody left. The caller is still d0.
UPDATE role_grant SET valid_to = now() WHERE scope_id = '00000000-0000-0000-0000-0000000000a2';
SET LOCAL ROLE commons_app;
SELECT pg_temp.is_same('no author', pg_temp.queue('c3'), '0');
RESET ROLE;
SELECT pg_temp.is_same('no Job', (SELECT count(*)::text FROM job), '0');

-- 102 more: everyone is in one note, and none has more than 50.
WITH u AS (
  INSERT INTO app_user (oidc_subject, email, onboarding_ends_at)
  SELECT 'rn-many-' || i, 'rn-many-' || i || '@example.org', now() FROM generate_series(1, 102) i RETURNING id
) INSERT INTO role_grant (user_id, role_id, scope_type, scope_id)
  SELECT u.id, r.id, 'run', '00000000-0000-0000-0000-0000000000c1' FROM u, role r WHERE r.name = 'author';
SET LOCAL ROLE commons_app;
SELECT set_config('commons.user_id', '00000000-0000-0000-0000-0000000000d1', true);
SELECT pg_temp.is_same('many', pg_temp.queue('c1'), '3');
RESET ROLE;
SELECT pg_temp.is_same('the parts', (SELECT string_agg(jsonb_array_length(params -> 'audience')::text, ' ' ORDER BY jsonb_array_length(params -> 'audience') DESC) FROM job), '50 50 5');
SELECT pg_temp.is_same('each once', (SELECT count(DISTINCT a)::text FROM job, jsonb_array_elements_text(params -> 'audience') a), '105');
DELETE FROM job;

-- It is tried 50 times, also if the worker was lost. Other kinds still get 3.
CREATE FUNCTION pg_temp.tried(p_kind text, p_attempts int, p_lost boolean) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
  j  uuid;
  st text;
BEGIN
  SET LOCAL session_replication_role = replica;
  INSERT INTO job (kind, status, attempts, run_id, started_at, updated_at)
  VALUES (p_kind, 'processing', p_attempts, '00000000-0000-0000-0000-0000000000c1', now(), now() - interval '6 minutes') RETURNING id INTO j;
  SET LOCAL session_replication_role = origin;
  IF p_lost THEN
    PERFORM requeue_lost_jobs('{"title": "Lost"}');
  ELSE
    PERFORM fail_job(j, p_attempts, '{"title": "Down"}', true);
  END IF;
  SELECT concat_ws(' ', status, attempts, problem ->> 'title') INTO st FROM job WHERE id = j;
  RETURN st;
END $$;
SELECT pg_temp.is_same(concat_ws(' ', k, n, lost), pg_temp.tried(k, n, lost),
         CASE WHEN n < most THEN 'queued ' || n ELSE concat_ws(' ', 'failed', n, CASE WHEN lost THEN 'Lost' ELSE 'Down' END) END)
  FROM (VALUES ('run.rejection_note', 3, 50), ('run.rejection_note', 49, 50), ('run.rejection_note', 50, 50),
               ('run.purge', 2, 3), ('run.purge', 3, 3), ('guardian.notify', 2, 3), ('guardian.notify', 3, 3)) v (k, n, most),
       unnest(ARRAY[false, true]) lost;
-- A problem that stays ends it at once. The admins of the Org hear of it, and the reason is not in the log.
DELETE FROM notice;
INSERT INTO job (id, kind, status, attempts, run_id, started_at, params) VALUES
  ('00000000-0000-0000-0000-0000000000f1', 'run.rejection_note', 'processing', 1, '00000000-0000-0000-0000-0000000000c1', now(), '{"reason": "Licence"}');
SELECT pg_temp.is_same('for good', fail_job('00000000-0000-0000-0000-0000000000f1', 1, '{"title": "Refused"}'), 'failed');
SELECT pg_temp.is_same('the admin', (SELECT string_agg(right(user_id::text, 2) || ' ' || text, '|') FROM notice),
  'd5 The Job run.rejection_note for "January" failed, and it does not start again by itself. An operator has to look at it. (Job 00000000-0000-0000-0000-0000000000f1)');
SELECT pg_temp.is_same('the log', (SELECT count(*)::text FROM audit_event WHERE action = 'job.fail' AND detail ->> 'job' = '00000000-0000-0000-0000-0000000000f1' AND detail::text NOT LIKE '%Licence%'), '1');

ROLLBACK;
