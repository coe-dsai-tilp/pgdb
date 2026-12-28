-- Checks of what happens when the end date of a learner passes.
-- Run with ON_ERROR_STOP.
\o /dev/null
BEGIN;

INSERT INTO org (id, name, kind) VALUES ('00000000-0000-0000-0000-0000000000a1', 'One', 'hei');
INSERT INTO course (id, org_id, code, slug, title) VALUES
  ('00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000a1', 'fe1', 'lapses', 'Lapses');
-- Two open Runs. The learners below are in c1.
INSERT INTO run (id, course_id, org_id, code, name, enrol_opens_at, enrol_closes_at, starts_at, ends_at, capacity, current_rev, revisions)
SELECT ('00000000-0000-0000-0000-0000000000' || c)::uuid, '00000000-0000-0000-0000-0000000000b1',
       '00000000-0000-0000-0000-0000000000a1', '0' || c, c, now() - interval '9 days', now() + interval '9 days',
       now() - interval '9 days', now() + interval '9 days', 5, 2, '[{"rev_no": 1, "item_ids": []}, {"rev_no": 2, "item_ids": []}]'
  FROM unnest('{c1,c2}'::text[]) c;
ALTER TABLE run DISABLE TRIGGER USER;
UPDATE run SET status = 'running';
ALTER TABLE run ENABLE TRIGGER USER;

-- Each person has one Enrolment in c1, and learner grants from and to a day from now.
-- seat: whether they take one. after: the status when the worker has been there.
CREATE TEMP TABLE want (name text PRIMARY KEY, status text, grants jsonb, seat boolean, after text);
INSERT INTO want VALUES
  ('ended',          'enrolled',  '[[-3, -1]]',            false, 'removed'),
  ('ended now',      'enrolled',  '[[-3, 0]]',             false, 'removed'),
  ('ended twice',    'enrolled',  '[[-5, -3], [-2, -1]]',  false, 'removed'),
  ('never started',  'enrolled',  '[[4, 4]]',              false, 'removed'),
  ('no end',         'enrolled',  '[[-3, null]]',          true,  'enrolled'),
  ('ends later',     'enrolled',  '[[-3, 1]]',             true,  'enrolled'),
  ('has another',    'enrolled',  '[[-3, -1], [-2, 5]]',   true,  'enrolled'),
  ('has a next one', 'enrolled',  '[[-3, -1], [2, null]]', true,  'enrolled'),
  ('no grant',       'enrolled',  '[]',                    true,  'enrolled'),
  ('completed',      'completed', '[[-3, -1]]',            false, 'completed'),
  ('completed, in',  'completed', '[[-3, null]]',          true,  'completed'),
  ('withdrawn',      'withdrawn', '[[-3, -1]]',            false, 'withdrawn'),
  ('taken out',      'removed',   '[[-3, -1]]',            false, 'removed');
-- Many, so that they would use up the limit of the worker if it looked at them.
INSERT INTO want SELECT 'completed ' || n, 'completed', '[[-3, -1]]', false, 'completed' FROM generate_series(1, 40) n;
INSERT INTO app_user (oidc_subject, email, onboarding_ends_at, onboarding_finished_at)
  SELECT 'lapse ' || n, md5(n) || '@example.org', now(), now()
    FROM (SELECT name FROM want UNION ALL VALUES ('staff'), ('new'), ('new two')) p (n);
CREATE TEMP VIEW person AS SELECT id, substr(oidc_subject, 7) AS name FROM app_user WHERE oidc_subject LIKE 'lapse %';
GRANT SELECT ON want, person TO commons_app, commons_worker;
INSERT INTO enrolment (user_id, run_id, source, status, joined_rev, enrolled_at)
  SELECT p.id, '00000000-0000-0000-0000-0000000000c1', 'self', w.status, 1, now() - interval '3 days' FROM want w JOIN person p USING (name);
INSERT INTO role_grant (user_id, role_id, scope_type, scope_id, valid_from, valid_to)
  SELECT p.id, r.id, 'run', '00000000-0000-0000-0000-0000000000c1',
         now() + make_interval(days => (g ->> 0)::int), now() + make_interval(days => (g ->> 1)::int)
    FROM want w JOIN person p USING (name) CROSS JOIN jsonb_array_elements(w.grants) g JOIN role r ON r.name = 'learner'
  UNION ALL
  SELECT p.id, r.id, v.scope_type, v.scope_id::uuid, now() - interval '3 days', NULL
    FROM (VALUES ('staff', 'course_moderator', 'course', '00000000-0000-0000-0000-0000000000b1'),
                 -- Neither another role in this Run nor another Run counts.
                 ('ended', 'forum_moderator', 'run', '00000000-0000-0000-0000-0000000000c1'),
                 ('ended', 'learner', 'run', '00000000-0000-0000-0000-0000000000c2')) v (name, role, scope_type, scope_id)
    JOIN person p USING (name) JOIN role r ON r.name = v.role
  UNION ALL
  -- And neither does when it has ended.
  SELECT p.id, r.id, 'run', v.scope_id::uuid, now() - interval '3 days', now() - interval '1 day'
    FROM (VALUES ('forum_moderator', '00000000-0000-0000-0000-0000000000c1'),
                 ('learner', '00000000-0000-0000-0000-0000000000c2')) v (role, scope_id)
    JOIN person p ON p.name = 'no grant' JOIN role r ON r.name = v.role;

-- A completed learner whose access ended in c2 frees no seat in c1.
INSERT INTO enrolment (user_id, run_id, source, status)
  SELECT id, '00000000-0000-0000-0000-0000000000c2', 'self', 'completed' FROM person WHERE name = 'no end';
INSERT INTO role_grant (user_id, role_id, scope_type, scope_id, valid_from, valid_to)
  SELECT p.id, r.id, 'run', '00000000-0000-0000-0000-0000000000c2', now() - interval '3 days', now() - interval '1 day'
    FROM person p, role r WHERE p.name = 'no end' AND r.name = 'learner';

CREATE FUNCTION pg_temp.is_same(what text, got text, want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF got IS DISTINCT FROM want THEN
    RAISE EXCEPTION '%: got "%", wanted "%"', what, got, want;
  END IF;
END $$;
CREATE FUNCTION pg_temp.try(who text, call text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('commons.user_id', coalesce((SELECT id::text FROM person WHERE name = who), ''), true);
  EXECUTE call;
  RETURN 'ok';
EXCEPTION WHEN insufficient_privilege OR check_violation OR invalid_parameter_value THEN
  RETURN sqlerrm;
END $$;
CREATE FUNCTION pg_temp.enrol(who text) RETURNS text LANGUAGE sql AS $$
  SELECT pg_temp.try(who, 'SELECT * FROM enrol_self(''00000000-0000-0000-0000-0000000000c1'', NULL, ''again'')') $$;
CREATE FUNCTION pg_temp.add(who text) RETURNS text LANGUAGE sql AS $$
  SELECT pg_temp.try('staff', format('SELECT * FROM grant_run_learner(%L, %L, NULL, now() + interval ''7 days'', NULL, ''again'')',
    (SELECT id FROM person WHERE name = who), '00000000-0000-0000-0000-0000000000c1')) $$;
CREATE FUNCTION pg_temp.state(who text) RETURNS text LANGUAGE sql AS $$
  SELECT concat_ws(' ', e.status, e.source, e.joined_rev, CASE WHEN e.enrolled_at = now() THEN 'now' ELSE 'before' END,
         (SELECT count(*) FROM role_grant g JOIN role r ON r.id = g.role_id AND r.name = 'learner'
           WHERE g.user_id = e.user_id AND g.scope_id = e.run_id AND (g.valid_to IS NULL OR g.valid_to > now())))
    FROM enrolment e JOIN person p ON p.id = e.user_id
   WHERE p.name = who AND e.run_id = '00000000-0000-0000-0000-0000000000c1' $$;
CREATE FUNCTION pg_temp.events(who text) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(a.action, ', ' ORDER BY a.action) FROM audit_event a
   WHERE a.request_id = 'again' AND (a.object_id IN (SELECT e.id FROM enrolment e JOIN person p ON p.id = e.user_id AND p.name = who)
      OR a.detail ->> 'user' = (SELECT id::text FROM person WHERE name = who)) $$;

-- Who may call what.
SELECT pg_temp.is_same('who may call', (
  SELECT string_agg(p.proname || ' ' || coalesce((SELECT string_agg(coalesce(r.rolname, 'PUBLIC'), '+')
           FROM aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a LEFT JOIN pg_roles r ON r.oid = a.grantee
          WHERE a.grantee <> p.proowner), '-'), ', ' ORDER BY p.proname)
    FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname IN ('lapsed_enrolments', 'end_lapsed_enrolments', 'learner_add', 'enrol_self')),
  'end_lapsed_enrolments commons_worker, enrol_self commons_app, lapsed_enrolments -, learner_add -');

-- Before the worker comes. Six have a seat, so with six seats it is full, and with
-- seven one more can enrol.
SELECT pg_temp.is_same('seats', (SELECT count(*)::text FROM want WHERE seat), '6');
UPDATE run SET capacity = 6 WHERE id = '00000000-0000-0000-0000-0000000000c1';
SET LOCAL ROLE commons_app;
SELECT pg_temp.is_same('full', pg_temp.enrol('new'), 'run-full');
SELECT pg_temp.is_same('full, for one who ended', pg_temp.enrol('ended'), 'run-full');
SELECT pg_temp.is_same('full, for one who completed', pg_temp.enrol('completed'), 'run-full');
RESET ROLE;
UPDATE run SET capacity = 7 WHERE id = '00000000-0000-0000-0000-0000000000c1';
SAVEPOINT before;
SET LOCAL ROLE commons_app;
SELECT pg_temp.is_same('a free seat', pg_temp.enrol('new'), 'ok');
SELECT pg_temp.is_same('and full again', pg_temp.enrol('new two'), 'run-full');
RESET ROLE;
ROLLBACK TO before;

-- Staff and the learner do not have to wait for the worker either.
SET LOCAL ROLE commons_app;
SELECT pg_temp.is_same('add ' || n, pg_temp.add(n), CASE WHEN seat THEN 'already-enrolled' ELSE 'ok' END)
  FROM (SELECT name AS n, seat FROM want) w;
SELECT pg_temp.is_same('add twice', pg_temp.add('completed'), 'already-enrolled');
RESET ROLE;
SELECT pg_temp.is_same('added again', pg_temp.state('ended'), 'enrolled admin 2 now 1');
SELECT pg_temp.is_same('events of that', pg_temp.events('ended'), 'enrolment.reactivate, role.grant');
SELECT pg_temp.is_same('added again, completed', pg_temp.state('completed'), 'completed self 1 before 1');
SELECT pg_temp.is_same('events of that', pg_temp.events('completed'), 'role.grant');
SELECT pg_temp.is_same('the new end date, ' || p.name, max(g.valid_to)::text, (now() + interval '7 days')::text)
  FROM role_grant g JOIN person p ON p.id = g.user_id
 WHERE p.name IN ('ended', 'completed') AND g.scope_id = '00000000-0000-0000-0000-0000000000c1' GROUP BY p.name;
ROLLBACK TO before;
SET LOCAL ROLE commons_app;
SELECT pg_temp.is_same('enrols again, completed', pg_temp.enrol('completed'), 'ok');
SELECT pg_temp.is_same('enrols again twice', pg_temp.enrol('completed'), 'already-enrolled');
RESET ROLE;
SELECT pg_temp.is_same('enrolled again, completed', pg_temp.state('completed'), 'completed self 1 before 1');
ROLLBACK TO before;

-- Completing needs access too.
SELECT set_config('test.' || replace(p.name, ' ', '_'), e.id::text, true) FROM enrolment e JOIN person p ON p.id = e.user_id
 WHERE p.name IN ('ended', 'has another') AND e.run_id = '00000000-0000-0000-0000-0000000000c1';
SET LOCAL ROLE commons_app;
SELECT pg_temp.is_same('complete ' || n, pg_temp.try(n, format('SELECT complete_self(%L)', current_setting('test.' || replace(n, ' ', '_')))), want)
  FROM (VALUES ('ended', 'invalid-transition'), ('has another', 'ok')) v (n, want);
RESET ROLE;
ROLLBACK TO before;

-- The worker. Only it may call, and the limit holds.
SET LOCAL ROLE commons_app;
SELECT pg_temp.is_same('the application', pg_temp.try('staff', 'SELECT * FROM end_lapsed_enrolments()'),
  'permission denied for function end_lapsed_enrolments');
RESET ROLE;
SELECT set_config('commons.user_id', '', true);
SET LOCAL ROLE commons_worker;
SELECT pg_temp.is_same('limit ' || n, pg_temp.try('', 'SELECT * FROM end_lapsed_enrolments(' || n || ')'), 'limit-out-of-range')
  FROM unnest(ARRAY['0', '-1', '1001', 'NULL']) n;
CREATE TEMP TABLE got AS SELECT * FROM end_lapsed_enrolments(1);
SELECT pg_temp.is_same('first call', (SELECT count(*)::text FROM got), '1');
INSERT INTO got SELECT * FROM end_lapsed_enrolments(3);
SELECT pg_temp.is_same('one call more', (SELECT count(*)::text FROM end_lapsed_enrolments()), '0');
RESET ROLE;
SELECT pg_temp.is_same(w.name, e.status, w.after) FROM want w JOIN person p USING (name)
  JOIN enrolment e ON e.user_id = p.id AND e.run_id = '00000000-0000-0000-0000-0000000000c1';
SELECT pg_temp.is_same('what it returns',
  (SELECT string_agg(p.name, ', ' ORDER BY p.name COLLATE "C") FROM got g
     JOIN enrolment e ON (e.id, e.user_id, e.run_id) = (g.enrolment_id, g.user_id, g.run_id) JOIN person p ON p.id = g.user_id),
  'ended, ended now, ended twice, never started');
-- One event for each, by nobody.
SELECT pg_temp.is_same('events',
  (SELECT string_agg(p.name || ' ' || a.detail::text, ', ' ORDER BY p.name COLLATE "C") FROM audit_event a
     JOIN enrolment e ON e.id = a.object_id JOIN person p ON p.id = e.user_id JOIN run r ON r.id = e.run_id
    WHERE a.action = 'enrolment.remove' AND a.object_type = 'enrolment' AND a.actor_user_id IS NULL
      AND a.run_id = r.id AND a.org_id = r.org_id),
  (SELECT string_agg(n || ' {"from": "enrolled", "cause": "date reached"}', ', ')
     FROM unnest('{ended,ended now,ended twice,never started}'::text[]) n));

-- And then they can come back, and stay.
SET LOCAL ROLE commons_app;
SELECT pg_temp.is_same('add after the worker', pg_temp.add('ended'), 'ok');
RESET ROLE;
SELECT pg_temp.is_same('added after the worker', pg_temp.state('ended'), 'enrolled admin 2 now 1');
SELECT set_config('commons.user_id', '', true);
SET LOCAL ROLE commons_worker;
SELECT pg_temp.is_same('the worker after that', (SELECT count(*)::text FROM end_lapsed_enrolments()), '0');
RESET ROLE;

ROLLBACK;
