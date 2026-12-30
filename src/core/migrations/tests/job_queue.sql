-- Checks of the functions with which the worker takes and ends Jobs.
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
BEGIN
  EXECUTE call;
  RETURN 'ok';
EXCEPTION WHEN insufficient_privilege THEN
  RETURN 'forbidden';
WHEN invalid_parameter_value OR object_not_in_prerequisite_state THEN
  RETURN sqlerrm;
END $$;

-- a is the oldest. The kinds of c and d are not asked for below.
CREATE TEMP TABLE name (name text PRIMARY KEY, id uuid DEFAULT gen_random_uuid());
INSERT INTO name (name) VALUES ('a'), ('b'), ('c'), ('d');
INSERT INTO job (id, kind, params, created_at)
  SELECT id, CASE name WHEN 'c' THEN 'repo.create' WHEN 'd' THEN 'qb.build' ELSE 'revision.build' END,
         jsonb_build_object('name', name), now() - CASE name WHEN 'a' THEN interval '9 days' WHEN 'b' THEN '8 days' ELSE '10 days' END
    FROM name;
GRANT SELECT ON name TO commons_worker;
CREATE FUNCTION pg_temp.state(p_name text) RETURNS text LANGUAGE sql AS $$
  SELECT concat_ws(' ', status, attempts, CASE WHEN (started_at IS NULL) <> (status = 'queued') THEN 'started_at is wrong' END, CASE WHEN finished_at IS NOT NULL THEN 'finished' END,
                   result ->> 'rev_no', problem ->> 'title', nullif(warnings, '[]'))
    FROM job WHERE id = (SELECT id FROM name WHERE name = p_name)
$$;
-- The clock stands still in a transaction, so the rows are made older instead.
CREATE FUNCTION pg_temp.earlier(p_name text, p interval) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  SET LOCAL session_replication_role = replica;
  UPDATE job SET started_at = started_at - p, updated_at = updated_at - p WHERE id = (SELECT id FROM name WHERE name = p_name);
  SET LOCAL session_replication_role = origin;
END $$;

-- Only the worker may call them, and it cannot reach the table by itself.
SELECT pg_temp.is_same('who may call ' || p.proname, (
  SELECT string_agg(coalesce(r.rolname, 'PUBLIC'), ' ')
    FROM aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a LEFT JOIN pg_roles r ON r.oid = a.grantee
   WHERE a.grantee <> p.proowner), 'commons_worker')
  FROM pg_proc p WHERE p.proname IN ('take_job', 'keep_job', 'finish_job', 'fail_job', 'requeue_lost_jobs');
SET LOCAL ROLE commons_worker;
SELECT pg_temp.is_same('the table', pg_temp.try('UPDATE job SET status = ''queued'''), 'forbidden');

-- The oldest first, only the kinds asked for, and each once.
CREATE TEMP TABLE took AS SELECT * FROM take_job(ARRAY['revision.build', 'run.purge']);
SELECT pg_temp.is_same('first', (SELECT params ->> 'name' || attempts FROM took), 'a1');
SELECT pg_temp.is_same('second', (SELECT params ->> 'name' FROM take_job(ARRAY['revision.build'])), 'b');
SELECT pg_temp.is_same('nothing left', (SELECT count(*)::text FROM take_job(ARRAY['revision.build'])), '0');
SELECT pg_temp.is_same('no kinds', (SELECT count(*)::text FROM take_job('{}')), '0');
SELECT pg_temp.is_same('null kinds', (SELECT count(*)::text FROM take_job(NULL)), '0');

-- Only the try that has the Job may keep or end it.
SELECT pg_temp.is_same('keep', keep_job(id, 1)::text, 'true') FROM name WHERE name = 'a';
SELECT pg_temp.is_same('keep, another try', keep_job(id, 2)::text, 'false') FROM name WHERE name = 'a';
SELECT pg_temp.is_same('keep, not taken', keep_job(id, 0)::text, 'false') FROM name WHERE name = 'c';
SELECT pg_temp.is_same('finish, ' || w, pg_temp.try(format('SELECT finish_job(%L, %s, ''{}'')', id, n)), 'job-not-yours')
  FROM name JOIN (VALUES ('a', 2, 'another try'), ('c', 0, 'not taken')) v (name, n, w) USING (name);
SELECT pg_temp.is_same('fail, another try', pg_temp.try(format('SELECT fail_job(%L, 2, ''{}'')', id)), 'job-not-yours') FROM name WHERE name = 'a';
SELECT pg_temp.is_same('fail, no problem', pg_temp.try(format('SELECT fail_job(%L, 1, %s)', id, p)), 'problem-not-an-object')
  FROM name, unnest(ARRAY['NULL', '''[]''']) p WHERE name = 'a';

-- A Job that worked stays as it is.
SELECT finish_job(id, 1, '{"rev_no": 4}', '["alt text"]') FROM name WHERE name = 'a';
SELECT pg_temp.is_same('finish twice', pg_temp.try(format('SELECT finish_job(%L, 1, ''{}'')', id)), 'job-not-yours') FROM name WHERE name = 'a';
SELECT pg_temp.is_same('fail after finish', pg_temp.try(format('SELECT fail_job(%L, 1, ''{}'')', id)), 'job-not-yours') FROM name WHERE name = 'a';
SELECT pg_temp.is_same('keep after finish', keep_job(id, 1)::text, 'false') FROM name WHERE name = 'a';
RESET ROLE;
SELECT pg_temp.is_same('finished', pg_temp.state('a'), 'succeeded 1 finished 4 ["alt text"]');

-- A passing failure: due after 1 minute, then after 2, and the third is the last.
SELECT pg_temp.earlier('b', '10 minutes'); -- a long try: the wait begins when it fails
SELECT pg_temp.is_same('again', fail_job(id, 1, '{"title": "Broken"}', true), 'queued') FROM name WHERE name = 'b';
SELECT pg_temp.is_same('queued again', pg_temp.state('b'), 'queued 1');
SELECT pg_temp.earlier('b', '59 seconds');
SELECT pg_temp.is_same('too early', (SELECT count(*)::text FROM take_job(ARRAY['revision.build'])), '0');
SELECT pg_temp.earlier('b', '1 second');
SELECT pg_temp.is_same('second try', (SELECT attempts::text FROM take_job(ARRAY['revision.build'])), '2');
SELECT pg_temp.is_same('again, second', fail_job(id, 2, '{"title": "Broken"}', true), 'queued') FROM name WHERE name = 'b';
SELECT pg_temp.earlier('b', '119 seconds');
SELECT pg_temp.is_same('too early, second', (SELECT count(*)::text FROM take_job(ARRAY['revision.build'])), '0');
SELECT pg_temp.earlier('b', '1 second');
SELECT pg_temp.is_same('third try', (SELECT attempts::text FROM take_job(ARRAY['revision.build'])), '3');
SELECT pg_temp.is_same('again, third', fail_job(id, 3, '{"title": "Broken"}', true), 'failed') FROM name WHERE name = 'b';
SELECT pg_temp.is_same('failed', pg_temp.state('b'), 'failed 3 finished Broken');

-- A failure that would come again ends the Job at once.
SELECT take_job(ARRAY['repo.create']);
SELECT pg_temp.is_same('for good', fail_job(id, 1, '{"title": "Not valid"}'), 'failed') FROM name WHERE name = 'c';

-- not_before is honoured. A date that cannot be read does not stop the Jobs behind it.
INSERT INTO job (kind, params, created_at)
  SELECT 'user.erasure', jsonb_build_object('name', n, 'not_before', d), now() - a
    FROM (VALUES ('broken', to_jsonb('soon'::text), interval '3 days'),
                 ('later', to_jsonb(now() + interval '1 minute'), '2 days'),
                 ('due', to_jsonb(to_char(now() AT TIME ZONE 'Asia/Kolkata' - interval '1 minute', 'YYYY-MM-DD"T"HH24:MI:SS"+05:30"')), '1 day')) v (n, d, a);
SELECT pg_temp.is_same('not before', (SELECT params ->> 'name' FROM take_job(ARRAY['user.erasure'])), 'due');
SELECT pg_temp.is_same('not yet', (SELECT count(*)::text FROM take_job(ARRAY['user.erasure'])), '0');

-- A worker that went silent. One that says something in time keeps its Job.
SELECT take_job(ARRAY['qb.build']);
SELECT pg_temp.earlier('d', '4 minutes');
SELECT pg_temp.is_same('not yet lost', requeue_lost_jobs('{"title": "Lost"}')::text, '0');
SELECT keep_job(id, 1) FROM name WHERE name = 'd';
SELECT pg_temp.earlier('d', '4 minutes');
SELECT pg_temp.is_same('kept', requeue_lost_jobs('{"title": "Lost"}')::text, '0');
SELECT pg_temp.earlier('d', '2 minutes');
SELECT pg_temp.is_same('lost', requeue_lost_jobs('{"title": "Lost"}')::text, '1');
SELECT pg_temp.is_same('queued after loss', pg_temp.state('d'), 'queued 1');
SELECT pg_temp.is_same('the lost worker', pg_temp.try(format('SELECT finish_job(%L, 1, ''{}'')', id)), 'job-not-yours') FROM name WHERE name = 'd';
SELECT pg_temp.is_same('lost, too early', (SELECT count(*)::text FROM take_job(ARRAY['qb.build'])), '0');
SELECT pg_temp.earlier('d', '1 minute');
SELECT pg_temp.is_same('taken again', (SELECT attempts::text FROM take_job(ARRAY['qb.build'])), '2');
SELECT pg_temp.is_same('the lost worker, later', pg_temp.try(format('SELECT finish_job(%L, 1, ''{}'')', id)), 'job-not-yours') FROM name WHERE name = 'd';
SELECT pg_temp.earlier('d', '6 minutes');
SELECT requeue_lost_jobs('{"title": "Lost"}');
SELECT pg_temp.earlier('d', '2 minutes');
SELECT take_job(ARRAY['qb.build']);
SELECT pg_temp.earlier('d', '6 minutes');
SELECT pg_temp.is_same('lost three times', requeue_lost_jobs('{"title": "Lost"}')::text, '1');
SELECT pg_temp.is_same('given up', pg_temp.state('d'), 'failed 3 finished Lost');
SELECT pg_temp.is_same('silence ' || p, pg_temp.try('SELECT requeue_lost_jobs(''{}'', ' || p || ')'), 'silence-too-short')
  FROM unnest(ARRAY['NULL', '''59 seconds''']) p;
SELECT pg_temp.is_same('lost, no problem', pg_temp.try('SELECT requeue_lost_jobs(NULL)'), 'problem-not-an-object');

ROLLBACK;
