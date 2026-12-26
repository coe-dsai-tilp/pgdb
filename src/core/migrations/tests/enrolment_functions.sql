-- Checks of the functions for enrolling, the creator of a Run and Notices.
-- Run with ON_ERROR_STOP.
\o /dev/null
BEGIN;

-- As with the policies of rbac: with row-level security on and no policy, the
-- application can do nothing with these tables itself.
ALTER TABLE app_user ENABLE ROW LEVEL SECURITY;
ALTER TABLE role_grant ENABLE ROW LEVEL SECURITY;
ALTER TABLE enrolment ENABLE ROW LEVEL SECURITY;
ALTER TABLE notice ENABLE ROW LEVEL SECURITY;

INSERT INTO org (id, name, kind) VALUES
  ('00000000-0000-0000-0000-0000000000a1', 'One', 'hei'), ('00000000-0000-0000-0000-0000000000a2', 'Two', 'hei');
INSERT INTO course (id, org_id, code, slug, title) VALUES
  ('00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000a1', 'fb1', 'enrol-one', 'One'),
  ('00000000-0000-0000-0000-0000000000b2', '00000000-0000-0000-0000-0000000000a2', 'fb2', 'enrol-two', 'Two');

-- Run c1 is open with two seats, d1 to d5 are not open, e1 is a new draft, f1 is in
-- the other Course.
INSERT INTO run (id, course_id, org_id, code, name, status, enrol_opens_at, enrol_closes_at, capacity)
SELECT ('00000000-0000-0000-0000-0000000000' || v.id)::uuid, ('00000000-0000-0000-0000-0000000000' || v.course)::uuid,
       ('00000000-0000-0000-0000-0000000000' || v.org)::uuid, '0' || v.id, v.id, v.status,
       now() + v.opens, now() + v.closes, v.seats
  FROM (VALUES
    ('c1', 'b1', 'a1', 'draft', interval '-1 day', interval '1 day', 2),
    ('d1', 'b1', 'a1', 'draft', '-1 day', '1 day', NULL),
    ('d2', 'b1', 'a1', 'draft', '1 day', '2 days', NULL),
    ('d3', 'b1', 'a1', 'draft', '-2 days', '-1 day', NULL),
    ('d4', 'b1', 'a1', 'draft', NULL, NULL, NULL),
    ('d5', 'b1', 'a1', 'draft', '-1 day', '1 day', NULL),
    ('e1', 'b1', 'a1', 'draft', NULL, NULL, NULL),
    ('f1', 'b2', 'a2', 'draft', '-1 day', '1 day', NULL)
  ) AS v (id, course, org, status, opens, closes, seats);

CREATE TEMP TABLE person (name text PRIMARY KEY, id uuid NOT NULL DEFAULT gen_random_uuid());
GRANT SELECT ON person TO commons_app;
INSERT INTO person (name) VALUES ('l1'), ('l2'), ('l3'), ('l4'), ('new'), ('suspended'),
  ('course_mod'), ('other_mod'), ('author'), ('org_author'), ('was_author'), ('admin');
INSERT INTO app_user (id, oidc_subject, email, display_name, onboarding_ends_at, onboarding_finished_at, status)
  SELECT id, 'enrol-' || name, name || '@example.org', 'Somebody', now() + interval '7 days',
         CASE WHEN name <> 'new' THEN now() END, CASE WHEN name = 'suspended' THEN 'suspended' ELSE 'active' END
    FROM person;
INSERT INTO role_grant (user_id, role_id, scope_type, scope_id, valid_from, valid_to)
  SELECT p.id, r.id, v.scope_type, v.scope_id::uuid, now() - interval '2 days', now() + v.ends
    FROM (VALUES
      ('course_mod', 'course_moderator', 'course',   '00000000-0000-0000-0000-0000000000b1', NULL::interval),
      ('other_mod',  'course_moderator', 'course',   '00000000-0000-0000-0000-0000000000b2', NULL),
      ('author',     'author',           'course',   '00000000-0000-0000-0000-0000000000b1', NULL),
      ('author',     'author',           'org',      '00000000-0000-0000-0000-0000000000a1', NULL),
      ('org_author', 'author',           'org',      '00000000-0000-0000-0000-0000000000a1', NULL),
      ('other_mod',  'forum_moderator',  'run',      '00000000-0000-0000-0000-0000000000c1', NULL),
      ('was_author', 'author',           'course',   '00000000-0000-0000-0000-0000000000b1', '-1 day'),
      ('admin',      'platform_admin',   'platform', NULL,                                   NULL)
    ) AS v (name, role, scope_type, scope_id, ends)
    JOIN person p USING (name) JOIN role r ON r.name = v.role;

-- Statuses are set afterwards, because a Run needs a revision and dates to be live.
ALTER TABLE run DISABLE TRIGGER USER;
UPDATE run SET starts_at = now() - interval '1 hour', ends_at = now() + interval '30 days',
       current_rev = 1, revisions = '[{"rev_no": 1, "item_ids": []}]'
 WHERE id::text ~ '0(c1|d2|d3|d4|d5|f1)$';
UPDATE run SET status = 'running' WHERE id::text ~ '0(c1|d2|d3|d4|f1)$';
UPDATE run SET status = 'closed' WHERE id::text ~ '0d5$';
ALTER TABLE run ENABLE TRIGGER USER;

-- Act as someone, and say how the call was refused.
CREATE FUNCTION pg_temp.be(who text) RETURNS void LANGUAGE sql AS $$
  SELECT set_config('commons.user_id', coalesce((SELECT id::text FROM person WHERE name = who), ''), true) $$;
CREATE FUNCTION pg_temp.try(call text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
  n int;
BEGIN
  EXECUTE call;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN 'ok';
EXCEPTION WHEN insufficient_privilege OR no_data_found OR check_violation OR invalid_parameter_value THEN
  RETURN sqlerrm;
END $$;
CREATE FUNCTION pg_temp.enrol(who text, run text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.be(who);
  RETURN pg_temp.try(format('SELECT * FROM enrol_self(%L, %L, %L)',
    '00000000-0000-0000-0000-0000000000' || run, '10.0.0.1', 'by-' || who));
END $$;
CREATE FUNCTION pg_temp.is_same(what text, got text, want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF got IS DISTINCT FROM want THEN
    RAISE EXCEPTION '%: got "%", wanted "%"', what, got, want;
  END IF;
END $$;
-- What a person has in a Run: the Enrolment, and the learner grants that count.
CREATE FUNCTION pg_temp.state(who text, run text) RETURNS text LANGUAGE sql AS $$
  SELECT coalesce((SELECT e.status || ' ' || e.source || ' ' || coalesce(e.joined_rev::text, '-') FROM enrolment e
                    WHERE e.user_id = p.id AND e.run_id = u.id), 'none')
         || ' ' || (SELECT count(*) FROM role_grant g JOIN role r ON r.id = g.role_id AND r.name = 'learner'
                     WHERE g.user_id = p.id AND g.scope_type = 'run' AND g.scope_id = u.id
                       AND (g.valid_to IS NULL OR g.valid_to > now()))
    FROM person p, (SELECT ('00000000-0000-0000-0000-0000000000' || run)::uuid AS id) u WHERE p.name = who $$;

SET LOCAL ROLE commons_app;

-- The database itself refuses the application here.
DO $$
BEGIN
  PERFORM pg_temp.be('l1');
  ASSERT pg_temp.try($q$INSERT INTO enrolment (user_id, run_id, source)
    SELECT id, '00000000-0000-0000-0000-0000000000c1', 'self' FROM person WHERE name = 'l1'$q$) <> 'ok',
    'the application can write an enrolment itself';
END $$;

-- Who cannot enrol, and where.
SELECT pg_temp.is_same('nobody',     pg_temp.enrol('nobody', 'c1'),    'unauthenticated');
SELECT pg_temp.is_same('suspended',  pg_temp.enrol('suspended', 'c1'), 'user-suspended');
SELECT pg_temp.is_same('new',        pg_temp.enrol('new', 'c1'),       'onboarding-required');
SELECT pg_temp.is_same('no run',     pg_temp.enrol('l1', 'ff'),        'not-found');
SELECT pg_temp.is_same('draft',      pg_temp.enrol('l1', 'd1'),        'enrolment-closed');
SELECT pg_temp.is_same('too early',  pg_temp.enrol('l1', 'd2'),        'enrolment-closed');
SELECT pg_temp.is_same('too late',   pg_temp.enrol('l1', 'd3'),        'enrolment-closed');
SELECT pg_temp.is_same('no window',  pg_temp.enrol('l1', 'd4'),        'enrolment-closed');
SELECT pg_temp.is_same('closed run', pg_temp.enrol('l1', 'd5'),        'enrolment-closed');

-- Two seats: the third is refused, and a learner who has one hears that.
SELECT pg_temp.is_same('first',  pg_temp.enrol('l1', 'c1'), 'ok');
SELECT pg_temp.is_same('second', pg_temp.enrol('l2', 'c1'), 'ok');
SELECT pg_temp.is_same('full',   pg_temp.enrol('l3', 'c1'), 'run-full');
SELECT pg_temp.is_same('again',  pg_temp.enrol('l1', 'c1'), 'already-enrolled');
RESET ROLE;
SELECT pg_temp.is_same('enrolled', pg_temp.state('l1', 'c1'), 'enrolled self 1 1');
SELECT pg_temp.is_same('refused',  pg_temp.state('l3', 'c1'), 'none 0');
SELECT pg_temp.is_same('audit of enrolling', (SELECT string_agg(action || ' ' || object_type, ', ' ORDER BY action)
  FROM audit_event a JOIN person p ON p.id = a.actor_user_id
 WHERE p.name = 'l1' AND a.request_id = 'by-l1' AND a.client_ip = '10.0.0.1'
   AND a.run_id = '00000000-0000-0000-0000-0000000000c1' AND a.org_id = '00000000-0000-0000-0000-0000000000a1'),
  'enrolment.create enrolment, role.grant role_grant');
SELECT set_config('test.e1', (SELECT e.id::text FROM enrolment e JOIN person p ON p.id = e.user_id WHERE p.name = 'l1'), true),
       set_config('test.g2', (SELECT g.id::text FROM role_grant g JOIN person p ON p.id = g.user_id WHERE p.name = 'l2'), true);

-- Withdrawing: only one's own, once, and the seat is free again.
SET LOCAL ROLE commons_app;
SELECT pg_temp.be('l2');
SELECT pg_temp.is_same('withdraw another', pg_temp.try(format('SELECT withdraw_self(%L)', current_setting('test.e1'))), 'not-found');
SELECT pg_temp.be('l1');
SELECT pg_temp.is_same('withdraw', pg_temp.try(format('SELECT withdraw_self(%L)', current_setting('test.e1'))), 'ok');
SELECT pg_temp.is_same('withdraw twice', pg_temp.try(format('SELECT withdraw_self(%L)', current_setting('test.e1'))), 'invalid-transition');
SELECT pg_temp.is_same('the free seat', pg_temp.enrol('l3', 'c1'), 'ok');
SELECT pg_temp.is_same('full again', pg_temp.enrol('l1', 'c1'), 'run-full');
RESET ROLE;
SELECT pg_temp.is_same('withdrawn', pg_temp.state('l1', 'c1'), 'withdrawn self 1 0');
SELECT pg_temp.is_same('audit of withdrawing', (SELECT string_agg(action || ' ' || detail::text, ', ' ORDER BY action)
  FROM audit_event a JOIN person p ON p.id = a.actor_user_id WHERE p.name = 'l1' AND a.request_id IS NULL),
  'enrolment.withdraw {"from": "enrolled"}, role.revoke {"role": "learner", "reason": "withdrawn"}');

-- Staff: only a moderator of this Course, past the seats, and only a User who is ready.
SET LOCAL ROLE commons_app;
CREATE FUNCTION pg_temp.add(who text, learner text, run text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.be(who);
  RETURN pg_temp.try(format('SELECT * FROM grant_run_learner(%L, %L)', (SELECT id FROM person WHERE name = learner),
    '00000000-0000-0000-0000-0000000000' || run));
END $$;
SELECT pg_temp.is_same('add by a learner',       pg_temp.add('l3', 'l4', 'c1'),                'forbidden');
SELECT pg_temp.is_same('add to oneself',         pg_temp.add('l4', 'l4', 'c1'),                'forbidden');
SELECT pg_temp.is_same('add by an author',       pg_temp.add('author', 'l4', 'c1'),            'forbidden');
SELECT pg_temp.is_same('add by another course',  pg_temp.add('other_mod', 'l4', 'c1'),         'forbidden');
SELECT pg_temp.is_same('add to another course',  pg_temp.add('course_mod', 'l4', 'f1'),        'forbidden');
SELECT pg_temp.is_same('add to no run',          pg_temp.add('course_mod', 'l4', 'ff'),        'forbidden');
SELECT pg_temp.is_same('add a suspended user',   pg_temp.add('course_mod', 'suspended', 'c1'), 'user-not-ready');
SELECT pg_temp.is_same('add a new user',         pg_temp.add('course_mod', 'new', 'c1'),       'user-not-ready');
SELECT pg_temp.is_same('add nobody',             pg_temp.add('course_mod', 'nobody', 'c1'),    'user-not-ready');
SELECT pg_temp.is_same('add when full',          pg_temp.add('course_mod', 'l4', 'c1'),        'ok');
SELECT pg_temp.is_same('add twice',              pg_temp.add('course_mod', 'l4', 'c1'),        'already-enrolled');
SELECT pg_temp.is_same('add one who withdrew',   pg_temp.add('course_mod', 'l1', 'c1'),        'ok');

-- Removing, by the grant.
CREATE FUNCTION pg_temp.remove(who text, reason text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.be(who);
  RETURN pg_temp.try(format('SELECT end_run_learner(%L, %L)', current_setting('test.g2'), reason));
END $$;
SELECT pg_temp.is_same('remove by the learner',     pg_temp.remove('l2', 'x'),         'not-found');
SELECT pg_temp.is_same('remove by another course',  pg_temp.remove('other_mod', 'x'),  'not-found');
SELECT pg_temp.is_same('remove without a reason',   pg_temp.remove('course_mod', ' '), 'the reason is missing');
SELECT pg_temp.is_same('remove',                    pg_temp.remove('course_mod', 'x'), 'ok');
SELECT pg_temp.is_same('remove twice',              pg_temp.remove('course_mod', 'x'), 'invalid-transition');
RESET ROLE;
SELECT pg_temp.is_same('added',        pg_temp.state('l4', 'c1'), 'enrolled admin 1 1');
SELECT pg_temp.is_same('added again',  pg_temp.state('l1', 'c1'), 'enrolled admin 1 1');
SELECT pg_temp.is_same('removed',      pg_temp.state('l2', 'c1'), 'removed self 1 0');
SELECT pg_temp.is_same('audit of staff', (SELECT string_agg(action || ' ' || n, ', ' ORDER BY action)
  FROM (SELECT action, count(*) AS n FROM audit_event a JOIN person p ON p.id = a.actor_user_id
         WHERE p.name = 'course_mod' GROUP BY action) x),
  'enrolment.create 1, enrolment.reactivate 1, enrolment.remove 1, role.grant 2, role.revoke 1');
-- Another role in the same Run cannot be ended this way.
SELECT set_config('test.g2', (SELECT g.id::text FROM role_grant g JOIN person p ON p.id = g.user_id
  WHERE p.name = 'other_mod' AND g.scope_type = 'run'), true);
SET LOCAL ROLE commons_app;
SELECT pg_temp.is_same('end another role', pg_temp.remove('course_mod', 'x'), 'not-found');

-- The creator of a Run.
CREATE FUNCTION pg_temp.create_roles(who text, run text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.be(who);
  RETURN pg_temp.try(format('SELECT grant_run_creator(%L)', '00000000-0000-0000-0000-0000000000' || run));
END $$;
SELECT pg_temp.is_same('creator: a learner',     pg_temp.create_roles('l3', 'e1'),        'forbidden');
SELECT pg_temp.is_same('creator: other course',  pg_temp.create_roles('other_mod', 'e1'), 'forbidden');
SELECT pg_temp.is_same('creator: a live run',    pg_temp.create_roles('author', 'd2'),    'invalid-transition');
SELECT pg_temp.is_same('creator',                pg_temp.create_roles('author', 'e1'),    'ok');
SELECT pg_temp.is_same('creator: a second one',  pg_temp.create_roles('org_author', 'e1'), 'invalid-transition');
RESET ROLE;
SELECT pg_temp.is_same('roles of the creator', (SELECT string_agg(r.name || ' ' || p.name, ', ' ORDER BY r.name)
  FROM role_grant g JOIN role r ON r.id = g.role_id JOIN person p ON p.id = g.user_id AND g.granted_by = p.id
 WHERE g.scope_id = '00000000-0000-0000-0000-0000000000e1'), 'author author, course_moderator author');
SELECT pg_temp.is_same('audit of the creator', (SELECT count(*)::text FROM audit_event
 WHERE run_id = '00000000-0000-0000-0000-0000000000e1' AND action = 'role.grant'), '2');

-- Completing: only one's own, once, only when enrolled, and not in a suspended Run.
SELECT set_config('test.' || p.name, e.id::text, true) FROM enrolment e JOIN person p ON p.id = e.user_id
 WHERE p.name IN ('l1', 'l2', 'l3');
CREATE FUNCTION pg_temp.complete(who text, whose text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.be(who);
  RETURN pg_temp.try(format('SELECT complete_self(%L, %L, %L)', current_setting('test.' || whose), '10.0.0.2', 'done-' || who));
END $$;
UPDATE app_user SET status = 'suspended' WHERE id = (SELECT id FROM person WHERE name = 'l3');
ALTER TABLE run DISABLE TRIGGER USER;
UPDATE run SET status = 'suspended', meta = '{"suspended_from": "running"}' WHERE id = '00000000-0000-0000-0000-0000000000c1';
SET LOCAL ROLE commons_app;
SELECT pg_temp.is_same('complete in a suspended run', pg_temp.complete('l1', 'l1'), 'invalid-transition');
RESET ROLE;
UPDATE run SET status = 'running', meta = '{}' WHERE id = '00000000-0000-0000-0000-0000000000c1';
ALTER TABLE run ENABLE TRIGGER USER;
SET LOCAL ROLE commons_app;
SELECT pg_temp.is_same('complete as nobody',           pg_temp.complete('nobody', 'l1'),     'unauthenticated');
SELECT pg_temp.is_same('complete as a suspended user', pg_temp.complete('l3', 'l3'),         'user-suspended');
SELECT pg_temp.is_same('complete another',             pg_temp.complete('l4', 'l1'),         'not-found');
SELECT pg_temp.is_same('complete by a moderator',      pg_temp.complete('course_mod', 'l1'), 'not-found');
SELECT pg_temp.is_same('complete when removed',        pg_temp.complete('l2', 'l2'),         'invalid-transition');
SELECT pg_temp.is_same('complete',                     pg_temp.complete('l1', 'l1'),         'ok');
SELECT pg_temp.is_same('complete twice',               pg_temp.complete('l1', 'l1'),         'invalid-transition');
RESET ROLE;
SELECT pg_temp.is_same('completed', pg_temp.state('l1', 'c1'), 'completed admin 1 1');
SELECT pg_temp.is_same('others stay as they were', pg_temp.state('l2', 'c1') || ', ' || pg_temp.state('l3', 'c1'),
  'removed self 1 0, enrolled self 1 1');
SELECT pg_temp.is_same('audit of completing', (SELECT string_agg(concat_ws(' ', p.name, a.object_type, a.request_id,
    host(a.client_ip), a.object_id = current_setting('test.l1')::uuid, right(a.run_id::text, 2), right(a.org_id::text, 2)), ', ')
  FROM audit_event a JOIN person p ON p.id = a.actor_user_id WHERE a.action = 'enrolment.complete'),
  'l1 enrolment done-l1 10.0.0.2 t c1 a1');
UPDATE app_user SET status = 'active' WHERE id = (SELECT id FROM person WHERE name = 'l3');

-- Notices.
SET LOCAL ROLE commons_app;
SELECT pg_temp.be('course_mod');
SELECT pg_temp.is_same('account notice by a moderator',
  pg_temp.try('SELECT notify_account(' || quote_literal((SELECT id FROM person WHERE name = 'l1')) || ', ''x'')'), 'forbidden');
SELECT pg_temp.is_same('notice to the authors',
  pg_temp.try('SELECT notify_run_authors(''00000000-0000-0000-0000-0000000000c1'', ''rejected'')'), 'ok');
SELECT pg_temp.be('author');
SELECT pg_temp.is_same('notice to the authors by an author',
  pg_temp.try('SELECT notify_run_authors(''00000000-0000-0000-0000-0000000000c1'', ''x'')'), 'forbidden');
SELECT pg_temp.be('admin');
SELECT pg_temp.is_same('account notice by an admin',
  pg_temp.try('SELECT notify_account(' || quote_literal((SELECT id FROM person WHERE name = 'suspended')) || ', ''suspended'')'), 'ok');
RESET ROLE;
SELECT pg_temp.is_same('who got a notice', (SELECT string_agg(p.name || ' ' || n.kind || ' ' || n.text, ', ' ORDER BY p.name)
  FROM notice n JOIN person p ON p.id = n.user_id),
  'author run rejected, org_author run rejected, suspended account suspended');
-- The learners of a Run: only an admin may tell them, and only those still in it. One
-- is enrolled, one is done, one was removed, one withdrew, and one is in another Run.
UPDATE enrolment SET status = 'completed' WHERE user_id = (SELECT id FROM person WHERE name = 'l4');
UPDATE enrolment SET status = 'withdrawn' WHERE user_id = (SELECT id FROM person WHERE name = 'l3');
INSERT INTO enrolment (user_id, run_id, source)
  SELECT id, '00000000-0000-0000-0000-0000000000f1', 'self' FROM person WHERE name = 'other_mod';
SET LOCAL ROLE commons_app;
SELECT pg_temp.be('course_mod');
SELECT pg_temp.is_same('notice to the learners by a moderator',
  pg_temp.try('SELECT notify_run_learners(''00000000-0000-0000-0000-0000000000c1'', ''x'')'), 'forbidden');
SELECT pg_temp.be('l1');
SELECT pg_temp.is_same('notice to the learners by a learner',
  pg_temp.try('SELECT notify_run_learners(''00000000-0000-0000-0000-0000000000c1'', ''x'')'), 'forbidden');
SELECT pg_temp.be('admin');
SELECT pg_temp.is_same('notice to the learners by an admin',
  pg_temp.try('SELECT notify_run_learners(''00000000-0000-0000-0000-0000000000c1'', ''paused'')'), 'ok');
RESET ROLE;
SELECT pg_temp.is_same('learners who got a notice', (SELECT string_agg(p.name || ' ' || n.kind || ' ' || n.text, ', ' ORDER BY p.name)
  FROM notice n JOIN person p ON p.id = n.user_id WHERE n.text IN ('paused', 'x')),
  'l1 run paused, l4 run paused');
SELECT set_config('test.n', (SELECT n.id::text FROM notice n WHERE n.kind = 'account' AND n.text = 'suspended'), true);
SET LOCAL ROLE commons_app;
SELECT pg_temp.be('author');
SELECT pg_temp.is_same('read the notice of another', mark_notice_read(current_setting('test.n')::uuid)::text, 'false');
SELECT pg_temp.be('nobody');
SELECT pg_temp.is_same('read as nobody', mark_notice_read(current_setting('test.n')::uuid)::text, 'false');
SELECT pg_temp.be('suspended');
SELECT pg_temp.is_same('read', mark_notice_read(current_setting('test.n')::uuid)::text, 'true');
RESET ROLE;
SELECT pg_temp.is_same('notices read', (SELECT count(*)::text FROM notice n JOIN person p ON p.id = n.user_id
 WHERE n.read_at IS NOT NULL AND p.name = 'suspended'), '1');

-- Who may call what. The three helpers are for the functions themselves.
SELECT pg_temp.is_same('who may call', (
  SELECT string_agg(p.proname || ' ' || coalesce((SELECT string_agg(coalesce(r.rolname, 'PUBLIC'), '+')
           FROM aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a LEFT JOIN pg_roles r ON r.oid = a.grantee
          WHERE a.grantee <> p.proowner), '-'), ', ' ORDER BY p.proname)
    FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname IN ('caller_ready', 'learner_add', 'learner_end',
      'enrol_self', 'withdraw_self', 'complete_self', 'grant_run_learner', 'end_run_learner', 'grant_run_creator',
      'mark_notice_read', 'notify_account', 'notify_run_authors', 'notify_run_learners')),
  'caller_ready -, complete_self commons_app, end_run_learner commons_app, enrol_self commons_app, grant_run_creator commons_app, '
  'grant_run_learner commons_app, learner_add -, learner_end -, mark_notice_read commons_app, '
  'notify_account commons_app, notify_run_authors commons_app, notify_run_learners commons_app, '
  'withdraw_self commons_app');

ROLLBACK;
