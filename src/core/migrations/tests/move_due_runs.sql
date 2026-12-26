-- Checks of the function that moves the Runs whose dates have come.
-- Run with ON_ERROR_STOP.
\o /dev/null
BEGIN;

INSERT INTO org (id, name, kind) VALUES ('00000000-0000-0000-0000-0000000000a1', 'One', 'hei');
INSERT INTO course (id, org_id, code, slug, title) VALUES
  ('00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000a1', 'fd1', 'moves', 'Moves');

-- The dates are days from now: enrolment opens, the Run starts, the Run ends.
CREATE TEMP TABLE want (name text PRIMARY KEY, status text, opens int, starts int, ends int, after text);
INSERT INTO want VALUES
  ('not yet',            'scheduled',  1,    2,    3,    'scheduled'),
  ('opens',              'scheduled',  0,    2,    3,    'enrolling'),
  ('starts',             'enrolling', -2,    0,    3,    'running'),
  ('ends',               'running',   -3,   -2,    0,    'closed'),
  ('missed one',         'scheduled', -2,   -1,    3,    'running'),
  ('missed all',         'scheduled', -3,   -2,   -1,    'closed'),
  ('missed the start',   'enrolling', -3,   -2,   -1,    'closed'),
  ('self-paced',         'running',   -3,   -2,    NULL, 'running'),
  ('self-paced, starts', 'enrolling', -3,   -2,    NULL, 'running'),
  ('no dates',           'scheduled',  NULL, NULL, NULL, 'scheduled'),
  ('in time',            'running',   -3,   -2,    3,    'running'),
  -- Never back, and never out of a status that a person sets.
  ('moved later',        'running',    1,    2,    3,    'running'),
  ('moved later, open',  'enrolling',  1,    2,    3,    'enrolling'),
  ('reopened',           'closed',    -3,   -2,    3,    'closed'),
  ('draft',              'draft',     -3,   -2,   -1,    'draft'),
  ('submitted',          'submitted', -3,   -2,   -1,    'submitted'),
  ('archived',           'archived',  -3,   -2,   -1,    'archived'),
  ('suspended',          'suspended', -3,   -2,   -1,    'suspended');
INSERT INTO run (course_id, org_id, code, name, status, enrol_opens_at, starts_at, ends_at, meta)
  SELECT '00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000a1',
         lpad(to_hex(row_number() OVER (ORDER BY name)), 3, '0'), name, status,
         now() + make_interval(days => opens), now() + make_interval(days => starts), now() + make_interval(days => ends),
         CASE status WHEN 'suspended' THEN '{"suspended_from": "running"}' ELSE '{}' END::jsonb
    FROM want;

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
WHEN invalid_parameter_value THEN
  RETURN sqlerrm;
END $$;

-- Only the worker may call it.
SET LOCAL ROLE commons_app;
SELECT pg_temp.is_same('the application', pg_temp.try('SELECT * FROM move_due_runs()'), 'forbidden');
RESET ROLE;
SELECT pg_temp.is_same('who may call', (
  SELECT string_agg(coalesce(r.rolname, 'PUBLIC'), ' ') FROM pg_proc p
   CROSS JOIN LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
    LEFT JOIN pg_roles r ON r.oid = a.grantee
   WHERE p.oid = 'move_due_runs(int)'::regprocedure AND a.grantee <> p.proowner), 'commons_worker');

SET LOCAL ROLE commons_worker;
SELECT pg_temp.is_same('limit ' || n, pg_temp.try('SELECT * FROM move_due_runs(' || n || ')'), 'limit-out-of-range')
  FROM unnest(ARRAY['0', '-1', '1001', 'NULL']) n;
-- The limit holds, and the next calls do the rest. Then there is nothing to do.
CREATE TEMP TABLE got AS SELECT * FROM move_due_runs(2);
SELECT pg_temp.is_same('first call', (SELECT count(*)::text FROM got), '2');
INSERT INTO got SELECT * FROM move_due_runs();
SELECT pg_temp.is_same('all calls', (SELECT count(*)::text FROM got), '7');
SELECT pg_temp.is_same('one call more', (SELECT count(*)::text FROM move_due_runs()), '0');
RESET ROLE;

SELECT pg_temp.is_same(w.name, r.status, w.after) FROM want w JOIN run r ON r.name = w.name;
SELECT pg_temp.is_same('what it returns',
  (SELECT string_agg(r.name || ': ' || g.old_status || ' ' || g.new_status, ', ' ORDER BY r.name COLLATE "C") FROM got g JOIN run r ON r.id = g.run_id),
  (SELECT string_agg(name || ': ' || status || ' ' || after, ', ' ORDER BY name COLLATE "C") FROM want WHERE status <> after));
-- One event for each move, by nobody, and none for the others.
SELECT pg_temp.is_same('events',
  (SELECT string_agg(r.name || ': ' || (a.detail ->> 'from') || ' ' || (a.detail ->> 'to'), ', ' ORDER BY r.name COLLATE "C")
     FROM audit_event a JOIN run r ON r.id = a.object_id
    WHERE a.action = 'run.move' AND a.object_type = 'run' AND a.actor_user_id IS NULL
      AND a.run_id = r.id AND a.org_id = r.org_id AND a.detail ->> 'cause' = 'date reached'),
  (SELECT string_agg(name || ': ' || status || ' ' || after, ', ' ORDER BY name COLLATE "C") FROM want WHERE status <> after));
-- The repository of a Run that closed becomes read-only.
SELECT pg_temp.is_same('jobs',
  (SELECT string_agg(r.name, ', ' ORDER BY r.name COLLATE "C") FROM job j JOIN run r ON r.id = j.run_id
    WHERE j.kind = 'repo.sync_access' AND j.status = 'queued' AND j.created_by IS NULL
      AND j.params = jsonb_build_object('run', r.id)),
  'ends, missed all, missed the start');
SELECT pg_temp.is_same('no other jobs', (SELECT count(*)::text FROM job), '3');

ROLLBACK;
