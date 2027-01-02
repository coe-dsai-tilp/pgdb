-- Checks of the functions that publish a build, and of what follows a failed Job.
-- Run with ON_ERROR_STOP.
\o /dev/null
BEGIN;

CREATE FUNCTION pg_temp.is_same(what text, got text, want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF got IS DISTINCT FROM want THEN
    RAISE EXCEPTION '%: got "%", wanted "%"', what, got, want;
  END IF;
END $$;
CREATE FUNCTION pg_temp.try(call text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
  more text;
BEGIN
  EXECUTE call;
  RETURN 'ok';
EXCEPTION WHEN insufficient_privilege THEN
  RETURN 'forbidden';
WHEN invalid_parameter_value OR object_not_in_prerequisite_state OR check_violation THEN
  GET STACKED DIAGNOSTICS more = PG_EXCEPTION_DETAIL;
  RETURN concat_ws(': ', sqlerrm, nullif(more, ''));
END $$;

-- One has an admin of its own, and one who is suspended. Two has none.
INSERT INTO org (id, name, kind) VALUES
  ('00000000-0000-0000-0000-0000000000a1', 'One', 'hei'), ('00000000-0000-0000-0000-0000000000a2', 'Two', 'hei');
INSERT INTO app_user (id, oidc_subject, email, display_name, status, onboarding_ends_at) VALUES
  ('00000000-0000-0000-0000-0000000000d1', 'pr-author', 'pr-author@example.org', 'Author', 'active', now()),
  ('00000000-0000-0000-0000-0000000000d2', 'pr-admin', 'pr-admin@example.org', 'Admin', 'active', now()),
  ('00000000-0000-0000-0000-0000000000d3', 'pr-gone', 'pr-gone@example.org', 'Gone', 'suspended', now()),
  ('00000000-0000-0000-0000-0000000000d4', 'pr-platform', 'pr-platform@example.org', 'Platform', 'active', now());
INSERT INTO role_grant (user_id, role_id, scope_type, scope_id, granted_by)
  SELECT u::uuid, r.id, s, i::uuid, '00000000-0000-0000-0000-0000000000d4'
    FROM (VALUES ('00000000-0000-0000-0000-0000000000d2', 'org_admin', 'org', '00000000-0000-0000-0000-0000000000a1'),
                 ('00000000-0000-0000-0000-0000000000d3', 'org_admin', 'org', '00000000-0000-0000-0000-0000000000a1'),
                 ('00000000-0000-0000-0000-0000000000d3', 'org_admin', 'org', '00000000-0000-0000-0000-0000000000a2'),
                 ('00000000-0000-0000-0000-0000000000d1', 'author', 'run', '00000000-0000-0000-0000-0000000000c1'),
                 ('00000000-0000-0000-0000-0000000000d4', 'platform_admin', 'platform', NULL)) v (u, n, s, i)
    JOIN role r ON r.name = n;
INSERT INTO course (id, org_id, code, slug, title) VALUES
  ('00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000a1', 'fe1', 'publish', 'Publish'),
  ('00000000-0000-0000-0000-0000000000b2', '00000000-0000-0000-0000-0000000000a2', 'fe2', 'publish-two', 'Publish two');
INSERT INTO run (id, course_id, org_id, code, name, status) VALUES
  ('00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000a1', '001', 'Jan', 'draft'),
  ('00000000-0000-0000-0000-0000000000c2', '00000000-0000-0000-0000-0000000000b2', '00000000-0000-0000-0000-0000000000a2', '001', 'Feb', 'draft');

-- The Jobs are taken in this order. For "wrong" the upload is of another Run.
CREATE TEMP TABLE name (n int, name text PRIMARY KEY, id uuid DEFAULT gen_random_uuid(), upload uuid DEFAULT gen_random_uuid());
INSERT INTO name (n, name) VALUES (1, 'first'), (2, 'second'), (3, 'late'), (4, 'drops'), (5, 'forge'), (6, 'wrong'), (7, 'fails');
INSERT INTO upload (id, created_by, run_id, s3_key, s3_upload_id, size_bytes, sha256, part_size, parts_total, status, expires_at)
  SELECT upload, '00000000-0000-0000-0000-0000000000d1',
         ('00000000-0000-0000-0000-0000000000c' || CASE name WHEN 'wrong' THEN 2 ELSE 1 END)::uuid,
         'uploads/' || name, 'x', 10 + n, repeat(n::text, 64), 10, 1, 'complete', now() + interval '1 day' FROM name;
INSERT INTO job (id, kind, created_by, run_id, upload_id, params, created_at)
  SELECT id, 'revision.build', '00000000-0000-0000-0000-0000000000d1', '00000000-0000-0000-0000-0000000000c1',
         CASE WHEN name <> 'forge' THEN upload END, jsonb_build_object('note', 'Note ' || name, 'question_bank_id', NULL),
         now() - interval '9 days' + make_interval(hours => n)
    FROM name;
GRANT SELECT ON name TO commons_worker;

CREATE FUNCTION pg_temp.build(p_ids text[], p_schedule jsonb DEFAULT '{}') RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('item_ids', to_jsonb(p_ids), 'schedule', p_schedule, 'manifest', jsonb_build_object('items',
    (SELECT coalesce(jsonb_agg(jsonb_build_object('item_id', i, 'title', 'T', 'kind', 'page', 'path', i || '/', 'flags', '{"teaser": true}'::jsonb, 'was', 'old/', 'was_in', 1)), '[]') FROM unnest(p_ids) i)))
$$;
CREATE FUNCTION pg_temp.publish(p_name text, p_base int, p_build jsonb, p_attempt int DEFAULT 1) RETURNS text LANGUAGE sql AS $$
  SELECT pg_temp.try(format('SELECT finish_job(%1$L, %2$s, jsonb_build_object(''rev_no'', publish_revision(%1$L, %2$s, %3$s, %4$L)), ''["w"]'')', id, p_attempt, p_base, p_build)) FROM name WHERE name = p_name
$$;
-- What is there of the Run: revisions, the current one, audit events, copies to make.
CREATE FUNCTION pg_temp.state() RETURNS text LANGUAGE sql AS $$
  SELECT concat_ws(' ', jsonb_array_length(revisions), coalesce(current_rev, 0),
         (SELECT count(*) FROM audit_event a WHERE a.run_id = r.id AND a.action = 'revision.append'),
         (SELECT count(*) FROM job j WHERE j.run_id = r.id AND j.kind = 'run.rebuild_public'))
    FROM run r WHERE id = '00000000-0000-0000-0000-0000000000c1'
$$;

-- Only the worker, and it cannot reach the tables by itself.
SELECT pg_temp.is_same('who may call ' || f, (
  SELECT string_agg(coalesce(r.rolname, 'PUBLIC'), ' ')
    FROM pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a LEFT JOIN pg_roles r ON r.oid = a.grantee
   WHERE p.proname = f AND a.grantee <> p.proowner), want)
  FROM (VALUES ('build_input', 'commons_worker'), ('publish_revision', 'commons_worker'),
               ('build_prefix', NULL), ('build_published', NULL), ('build_fault', NULL), ('job_failed', NULL)) v (f, want);

SET LOCAL ROLE commons_worker;
SELECT pg_temp.is_same('not taken yet, ' || f, pg_temp.try(format('SELECT * FROM %s', c)), 'job-not-yours')
  FROM name, LATERAL (VALUES ('input', format('build_input(%L, 0)', id)),
                             ('publish', format('publish_revision(%L, 0, 0, %L)', id, pg_temp.build('{a}')))) v (f, c) WHERE name = 'first';
DO $$ BEGIN FOR i IN 1 .. 7 LOOP PERFORM take_job(ARRAY['revision.build']); END LOOP; END $$;
SELECT pg_temp.is_same('taken', (SELECT count(*)::text FROM take_job(ARRAY['revision.build'])), '0');

SELECT pg_temp.is_same('input', (SELECT concat_ws(' ', run_short, run_status, access_mode, access_audience, revisions, upload_key, left(upload_sha256, 2), upload_bytes,
                                                  s3_prefix = format('runs/%s/%s-1/', run_id, id)) FROM name, build_input(id, 1) WHERE name = 'first'),
                       'fe1-001 draft closed [] uploads/first 11 11 t');
SELECT pg_temp.is_same('input, ' || name, (SELECT concat_ws(' ', run_short, upload_key) FROM build_input(id, 1)), 'fe1-001') FROM name WHERE name IN ('forge', 'wrong');
SELECT pg_temp.is_same('input, another try', pg_temp.try(format('SELECT * FROM build_input(%L, 2)', id)), 'job-not-yours') FROM name WHERE name = 'first';

-- A build that is not whole is refused, and says why.
SELECT pg_temp.is_same('bad build ' || b, pg_temp.publish('first', 0, b::jsonb), 'bad-build: ' || want) FROM (VALUES
  ('null', 'item_ids, schedule or manifest.items is missing'),
  ('[]', 'item_ids, schedule or manifest.items is missing'),
  ('{"item_ids": ["a"], "schedule": {}, "manifest": {}}', 'item_ids, schedule or manifest.items is missing'),
  ('{"item_ids": [], "schedule": {}, "manifest": {"items": []}}', 'there are no items'),
  ('{"item_ids": [null], "schedule": {}, "manifest": {"items": [{}]}}', 'an item id is not a string'),
  ('{"item_ids": [""], "schedule": {}, "manifest": {"items": [{}]}}', 'an item id is not a string'),
  ('{"item_ids": ["a"], "schedule": {}, "manifest": {"items": [{}]}}', 'an item needs item_id, title, kind and path as text, flags that are true or false, and no other field than was and was_in'),
  ('{"item_ids": ["a", "b"], "schedule": {}, "manifest": {"items": [{"item_id": "a", "title": "", "kind": "", "path": "", "flags": {}}, {"item_id": "a", "title": "", "kind": "", "path": "", "flags": {}}]}}', 'item_ids and manifest.items differ'),
  ('{"item_ids": ["a", "a"], "schedule": {}, "manifest": {"items": [{"item_id": "a", "title": "", "kind": "", "path": "", "flags": {}}, {"item_id": "a", "title": "", "kind": "", "path": "", "flags": {}}]}}', 'item_ids and manifest.items differ')) v (b, want);
SELECT pg_temp.is_same('bad item ' || i, pg_temp.publish('first', 0, jsonb_set(pg_temp.build('{a}'), '{manifest,items,0}', pg_temp.build('{a}') #> '{manifest,items,0}' || i::jsonb)),
    'bad-build: an item needs item_id, title, kind and path as text, flags that are true or false, and no other field than was and was_in') FROM (VALUES ('{"item_id": 5}'), ('{"title": 5}'), ('{"path": null}'), ('{"flags": "hidden"}'), ('{"flags": {"hidden": "true"}}'), ('{"flags": {"hidden": [true]}}'), ('{"flags": {"hidden": []}}'), ('{"flags": {"hiden": true}}'), ('{"flags": {"Hidden": true}}'),
      ('{"Title": 5}'), ('{"was": 5}'), ('{"was": null}'), ('{"was_in": "1"}'), ('{"was_in": 1.5}'), ('{"was_in": -1}'), ('{"id": "x"}')) v (i);
SELECT pg_temp.is_same('bad key', pg_temp.publish('first', 0, jsonb_set(pg_temp.build('{a}'), '{manifest,Items}', '5')),
    'bad-build: a key of the manifest has other characters than a to z and _');
SELECT pg_temp.is_same('bad path ' || i, pg_temp.publish('first', 0, jsonb_set(pg_temp.build('{a,b}'), '{manifest,items,0,path}', to_jsonb(i))),
    'bad-build: a path is empty, or not inside the course') FROM unnest(ARRAY['', '/', '/x', '../x', 'x/../y/', 'x/..', './x', 'x//y', 'x//']) i;
SELECT pg_temp.is_same('path ' || i, pg_temp.publish('first', 0, jsonb_set(pg_temp.build('{a,b,b-c}'), '{manifest,items,0,path}', to_jsonb(i))),
    'bad-build: a path is there twice, or inside of another') FROM unnest(ARRAY['b', 'b/', 'b/x', 'b/x/y/', 'b-c/x']) i;
SELECT pg_temp.is_same('too large', pg_temp.publish('first', 0, pg_temp.build('{a}') || jsonb_build_object('x', repeat('अ', 1400000))), 'bad-build: it is larger than 4 MB');
SELECT pg_temp.is_same('bad schedule ' || s, pg_temp.publish('first', 0, pg_temp.build('{a}', s::jsonb)), 'bad-build: the schedule' || want) FROM (VALUES
  ('{"b": {}}', ' has an item that is not in item_ids'),
  ('{"a": 1}', ' of a is not an object'),
  ('{"a": {"starts_at": "tomorrow"}}', ' of a has a date that cannot be read'),
  ('{"a": {"starts_at": "2027-02-30T00:00:00Z"}}', ' of a has a date that cannot be read'),
  ('{"a": {"starts_at": "2027-06-01T24:00:00+05:30"}}', ' of a has a date that cannot be read'),
  ('{"a": {"starts_at": "2027-06-01T23:59:60Z"}}', ' of a has a date that cannot be read'),
  ('{"a": {"starts_at": 5}}', ' of a has a date that cannot be read'),
  ('{"a": {"start": null}}', ' of a has a date that cannot be read'),
  ('{"a": {"starts_at": "2027-01-02T00:00:00+05:30", "ends_at": "2027-01-01T18:30:00Z"}}', ' of a ends before it starts')) v (s, want);
SELECT pg_temp.is_same('publish, another try', pg_temp.publish('first', 0, pg_temp.build('{a}'), 2), 'job-not-yours');
SELECT pg_temp.is_same('publish, ' || name, pg_temp.publish(name, 0, pg_temp.build('{a}')), 'no-upload') FROM name WHERE name IN ('forge', 'wrong');
SELECT pg_temp.is_same('publish, no base', pg_temp.try(format('SELECT publish_revision(%L, 1, NULL, %L)', id, pg_temp.build('{a}'))), 'revision-moved') FROM name WHERE name = 'first';
RESET ROLE;
SELECT pg_temp.is_same('nothing yet', pg_temp.state(), '0 0 0 0');

-- The first one, of a draft.
SET LOCAL ROLE commons_worker;
SELECT pg_temp.is_same('publish', pg_temp.publish('first', 0, pg_temp.build('{a,b}', '{"a": {"starts_at": "2027-01-01T00:00:00+05:30", "ends_at": null}}')), 'ok');
SELECT pg_temp.is_same('publish twice', pg_temp.publish('first', 1, pg_temp.build('{a,b}')), 'job-not-yours');
SELECT pg_temp.is_same('publish on an old base', pg_temp.publish('late', 0, pg_temp.build('{a,b}')), 'revision-moved');
RESET ROLE;
SELECT pg_temp.is_same('after the first', pg_temp.state(), '1 1 1 1');
SELECT pg_temp.is_same('the revision', (SELECT (revisions -> 0 #- '{manifest}' #- '{at}' #- '{s3_prefix}')::text FROM run WHERE id = '00000000-0000-0000-0000-0000000000c1'),
  jsonb_build_object('rev_no', 1, 'by', '{"id": "00000000-0000-0000-0000-0000000000d1"}'::jsonb, 'note', 'Note first', 'bundle_sha256', repeat('1', 64),
    'item_ids', '["a", "b"]'::jsonb, 'schedule', '{"a": {"starts_at": "2027-01-01T00:00:00+05:30", "ends_at": null}}'::jsonb, 'question_bank_id', NULL)::text);
SELECT pg_temp.is_same('its time and folder', (SELECT concat_ws(' ', (r.revisions -> 0 ->> 'at')::timestamptz = date_trunc('second', now()),
    r.revisions -> 0 ->> 's3_prefix' = format('runs/%s/%s-1/', r.id, name.id)) FROM run r, name WHERE r.id = '00000000-0000-0000-0000-0000000000c1' AND name.name = 'first'), 't t');
SELECT pg_temp.is_same('its Job', (SELECT concat_ws(' ', status, result, warnings) FROM job JOIN name USING (id) WHERE name = 'first'), 'succeeded {"rev_no": 1} ["w"]');

-- The public copy is always made again, or removed: the Run may have been taken down.
UPDATE run SET status = 'running' WHERE id = '00000000-0000-0000-0000-0000000000c1';
SET LOCAL ROLE commons_worker;
SELECT pg_temp.is_same('publish the second', pg_temp.publish('second', 1, pg_temp.build('{a,c}')), 'ok');
RESET ROLE;
SELECT pg_temp.is_same('after the second', pg_temp.state(), '2 2 2 2');
UPDATE run SET status = 'suspended', meta = '{"suspended_from": "running"}' WHERE id = '00000000-0000-0000-0000-0000000000c1';
SET LOCAL ROLE commons_worker;
SELECT pg_temp.is_same('publish while suspended', pg_temp.publish('late', 2, pg_temp.build('{a,c}')), 'ok');
RESET ROLE;
SELECT pg_temp.is_same('after the third', pg_temp.state(), '3 3 3 3');

-- An item that a learner used cannot go, and then nothing of the build is there.
INSERT INTO enrolment (id, user_id, run_id, source) VALUES ('00000000-0000-0000-0000-0000000000e1', '00000000-0000-0000-0000-0000000000d2', '00000000-0000-0000-0000-0000000000c1', 'self');
INSERT INTO progress (enrolment_id, item_id) VALUES ('00000000-0000-0000-0000-0000000000e1', 'c');
SET LOCAL ROLE commons_worker;
SELECT pg_temp.is_same('an item in use', pg_temp.publish('drops', 3, pg_temp.build('{a}')), 'item ids in use: c');
RESET ROLE;
SELECT pg_temp.is_same('after the refusal', pg_temp.state() || (SELECT ' ' || status FROM job JOIN name USING (id) WHERE name = 'drops'), '3 3 3 3 processing');

-- An upload that was sent before the last one does not come back.
SAVEPOINT older;
UPDATE job SET created_at = now() - interval '20 days' WHERE id = (SELECT id FROM name WHERE name = 'drops');
SELECT pg_temp.is_same('older than the last, base ' || b, pg_temp.publish('drops', b, pg_temp.build('{a,c}')), 'newer-published') FROM generate_series(2, 3) b;
UPDATE job SET status = 'processing', finished_at = NULL WHERE status = 'succeeded' AND run_id = '00000000-0000-0000-0000-0000000000c1';
SELECT pg_temp.is_same('and finish_job() was forgotten', pg_temp.publish('drops', 3, pg_temp.build('{a,c}')), 'newer-published');
SELECT fail_job(id, 1, '{"title": "Too late"}') FROM name WHERE name = 'drops';
SELECT pg_temp.is_same('told of an older one', (SELECT replace(text, name.id::text, 'ID') FROM notice JOIN name ON text LIKE '%' || name.id || '%' WHERE name.name = 'drops'),
  'Your new version of the course for "Jan" was not published. Too late. A version that was sent later is published already, so there is nothing to do. (Job ID)');
ROLLBACK TO older;

-- Without finish_job(), the same Job does not publish again.
SAVEPOINT forgot;
UPDATE job SET status = 'processing', finished_at = NULL, attempts = 2 WHERE id = (SELECT id FROM name WHERE name = 'late');
SELECT pg_temp.is_same('published before', pg_temp.publish('late', 3, pg_temp.build('{a,c}'), 2), 'already-published');
SELECT fail_job(id, 2, '{"title": "Forgot"}') FROM name WHERE name = 'late';
SELECT pg_temp.is_same('told of a published one', (SELECT string_agg(u.display_name, ',') FROM notice n JOIN app_user u ON u.id = n.user_id
  WHERE n.text LIKE '%' || name.id || '%'), 'Admin') FROM name WHERE name = 'late';
ROLLBACK TO forgot;

-- Failed Jobs. A try that is made again tells nobody.
CREATE FUNCTION pg_temp.told(p_job uuid) RETURNS text LANGUAGE sql AS $$
  SELECT concat_ws(' ', (SELECT string_agg(u.display_name, ',' ORDER BY u.display_name) FROM notice n JOIN app_user u ON u.id = n.user_id
                          WHERE n.kind = 'incident' AND n.text LIKE '%' || p_job || '%'),
                   (SELECT string_agg(concat_ws(' ', a.object_type, a.org_id IS NOT NULL, a.run_id IS NOT NULL, a.actor_user_id), ',') FROM audit_event a
                     WHERE a.action = 'job.fail' AND a.detail ->> 'job' = p_job::text))
$$;
SET LOCAL ROLE commons_worker;
SELECT fail_job(id, 1, '{"title": "Later"}', true) FROM name WHERE name = 'fails';
SELECT fail_job(id, 1, '{"title": "Bad", "detail": "The file has no manifest."}') FROM name WHERE name = 'drops';
SELECT fail_job(id, 1, '{"detail": "", "title": "Internal error"}') FROM name WHERE name = 'forge';
SELECT fail_job(id, 1, jsonb_build_object('title', 'Long', 'detail', repeat('x', 20000))) FROM name WHERE name = 'wrong';
RESET ROLE;
-- One for each, also for the one that is tried again: it may have left public files.
SELECT pg_temp.is_same('copies after failures', pg_temp.state(), '3 3 3 7');
SELECT pg_temp.is_same('a long problem', (SELECT length((detail -> 'problem')::text)::text FROM audit_event a JOIN name ON detail ->> 'job' = name.id::text WHERE name = 'wrong'), '513');
SELECT pg_temp.is_same('told of ' || name, pg_temp.told(id), want) FROM name JOIN (VALUES ('fails', ''), ('drops', 'Author run t t'), ('forge', 'Author run t t')) v (name, want) USING (name);
SELECT pg_temp.is_same('the Notice', (SELECT replace(text, name.id::text, 'ID') FROM notice JOIN name ON text LIKE '%' || name.id || '%' WHERE name.name = v.name), want) FROM (VALUES
  ('drops', 'Your new version of the course for "Jan" was not published. The file has no manifest. To try again, upload the file once more. (Job ID)'),
  ('forge', 'Your new version of the course for "Jan" was not published. Internal error. (Job ID)')) v (name, want);

-- What nobody can start again goes to the admins: those of the Org, or of the platform.
CREATE TEMP TABLE lost (name text PRIMARY KEY, kind text, run uuid, course uuid, want text, id uuid DEFAULT gen_random_uuid());
INSERT INTO lost (name, kind, run, course, want) VALUES
  ('org', 'run.purge', '00000000-0000-0000-0000-0000000000c1', NULL, 'Admin run t t'),
  ('org without an admin', 'run.purge', '00000000-0000-0000-0000-0000000000c2', NULL, 'Platform run t t'),
  ('course', 'repo.create', NULL, '00000000-0000-0000-0000-0000000000b1', 'Admin course t f'),
  ('system', 'user.erasure', NULL, NULL, 'Platform f f'),
  ('bank, by the author of a run', 'qb.build', NULL, '00000000-0000-0000-0000-0000000000b1', 'Author course t f'),
  ('bank of another course', 'qb.build', NULL, '00000000-0000-0000-0000-0000000000b2', 'Platform course t f'),
  ('build of one with no right', 'revision.build', '00000000-0000-0000-0000-0000000000c2', NULL, 'Platform run t t'),
  ('build of one who is gone', 'revision.build', '00000000-0000-0000-0000-0000000000c1', NULL, 'Admin run t t'),
  ('build of nobody', 'revision.build', '00000000-0000-0000-0000-0000000000c1', NULL, 'Admin run t t');
INSERT INTO job (id, kind, run_id, course_id, created_by, status, attempts, started_at)
  SELECT id, kind, run, course, CASE name WHEN 'build of nobody' THEN NULL WHEN 'build of one who is gone' THEN '00000000-0000-0000-0000-0000000000d3' ELSE '00000000-0000-0000-0000-0000000000d1' END::uuid, 'processing', 3, now() FROM lost;
SET LOCAL session_replication_role = replica;
UPDATE job SET updated_at = now() - interval '1 hour' FROM lost WHERE job.id = lost.id;
SET LOCAL session_replication_role = origin;
SET LOCAL ROLE commons_worker;
SELECT pg_temp.is_same('lost', requeue_lost_jobs('{"title": "The worker stopped."}')::text, '9');
RESET ROLE;
SELECT pg_temp.is_same('told of ' || name, pg_temp.told(id), want) FROM lost;
SELECT pg_temp.is_same('in the audit', (SELECT concat_ws(' ', detail ->> 'kind', detail ->> 'attempts', detail -> 'problem' ->> 'title', detail ->> 'created_by') FROM audit_event
  WHERE detail ->> 'job' = lost.id::text), 'run.purge 3 The worker stopped. 00000000-0000-0000-0000-0000000000d1') FROM lost WHERE name = 'org';

-- The API may add a Job, and not change one: it could send any text to anyone.
SET LOCAL ROLE commons_app;
SELECT pg_temp.is_same('the API, ' || c, pg_temp.try(c), 'forbidden') FROM (VALUES ('UPDATE job SET status = status'), ('DELETE FROM job')) v (c);
ROLLBACK;

-- With another isolation level a use of an item could go unseen.
BEGIN ISOLATION LEVEL REPEATABLE READ;
DO $$ BEGIN
  PERFORM publish_revision(gen_random_uuid(), 1, 0, '{}');
  RAISE 'published';
EXCEPTION WHEN object_not_in_prerequisite_state THEN
  IF sqlerrm <> 'needs-read-committed' THEN RAISE; END IF;
END $$;
ROLLBACK;
