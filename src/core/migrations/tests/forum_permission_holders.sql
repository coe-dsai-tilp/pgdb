-- Checks of forum_permission_holders(). Run with ON_ERROR_STOP.
\o /dev/null
BEGIN;

-- As with the policies of rbac: the application can read none of these itself.
ALTER TABLE app_user ENABLE ROW LEVEL SECURITY;
ALTER TABLE role_grant ENABLE ROW LEVEL SECURITY;

CREATE FUNCTION pg_temp.id(n text) RETURNS uuid LANGUAGE sql IMMUTABLE AS
  $$ SELECT ('00000000-0000-0000-0000-0000000000' || n)::uuid $$;

-- Run c1 is in Course b1 of Org a1, Run c2 in Course b2 of Org a2. Roles of its own,
-- because those of the forum are in rbac.
INSERT INTO role (name, permissions) VALUES
  ('test_moderator', '["report.handle", "post.read"]'), ('test_officer', '["grievance.handle"]'), ('test_author', '["run.write"]'),
  ('test_both', '["report.handle", "grievance.handle"]'), ('test_reader', '["post.read"]');

CREATE TEMP TABLE person (name text PRIMARY KEY, id uuid NOT NULL DEFAULT gen_random_uuid());
GRANT SELECT ON person TO commons_app;
INSERT INTO person (name) VALUES ('platform'), ('org1'), ('org2'), ('course1'), ('course2'), ('run1'), ('run2'), ('twice'),
  ('officer'), ('author'), ('reader'), ('ended'), ('future'), ('until_later'), ('suspended'), ('erased'), ('plain');
INSERT INTO app_user (id, oidc_subject, email, onboarding_ends_at)
  SELECT id, 'holders-' || name, name || '@holders.example.org', now() + interval '7 days' FROM person;
INSERT INTO role_grant (user_id, role_id, scope_type, scope_id, valid_from, valid_to)
  SELECT p.id, r.id, v.scope_type, pg_temp.id(v.scope), now() + v.starts, now() + v.ends
    FROM (VALUES
      ('platform',    'test_moderator', 'platform', NULL, interval '-2 days', NULL::interval),
      ('org1',        'test_moderator', 'org',      'a1', '-2 days', NULL),
      ('org2',        'test_moderator', 'org',      'a2', '-2 days', NULL),
      ('course1',     'test_moderator', 'course',   'b1', '-2 days', NULL),
      ('course2',     'test_moderator', 'course',   'b2', '-2 days', NULL),
      ('run1',        'test_moderator', 'run',      'c1', '-2 days', NULL),
      ('run2',        'test_moderator', 'run',      'c2', '-2 days', NULL),
      ('twice',       'test_moderator', 'run',      'c1', '-2 days', NULL),
      ('twice',       'test_both',      'org',      'a1', '-2 days', NULL),
      ('officer',     'test_officer',   'org',      'a1', '-2 days', NULL),
      ('author',      'test_author',    'course',   'b1', '-2 days', NULL),
      ('reader',      'test_reader',    'run',      'c1', '-2 days', NULL),
      ('ended',       'test_moderator', 'run',      'c1', '-2 days', '-1 day'),
      ('future',      'test_moderator', 'run',      'c1', '1 day',   NULL),
      ('until_later', 'test_moderator', 'run',      'c1', '-2 days', '1 day'),
      ('suspended',   'test_moderator', 'run',      'c1', '-2 days', NULL),
      ('erased',      'test_moderator', 'run',      'c1', '-2 days', NULL)
    ) AS v (name, role, scope_type, scope, starts, ends)
    JOIN person p USING (name) JOIN role r ON r.name = v.role;
UPDATE app_user SET status = 'suspended' WHERE id = (SELECT id FROM person WHERE name = 'suspended');
UPDATE app_user SET status = 'erased', email = NULL, display_name = 'erased user' WHERE id = (SELECT id FROM person WHERE name = 'erased');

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
EXCEPTION WHEN insufficient_privilege OR invalid_parameter_value THEN
  RETURN sqlerrm;
END $$;
CREATE FUNCTION pg_temp.holders(permission text, run text, course text, org text) RETURNS text LANGUAGE sql AS $$
  SELECT coalesce(string_agg(p.name, ' ' ORDER BY p.name), '-')
    FROM forum_permission_holders(permission, pg_temp.id(run), pg_temp.id(course), pg_temp.id(org)) h JOIN person p ON p.id = h.user_id $$;

SET LOCAL ROLE commons_app;
SELECT pg_temp.is_same('the application reads the table itself', (SELECT count(*)::text FROM role_grant), '0');

SELECT pg_temp.is_same('a Run', pg_temp.holders('report.handle', 'c1', 'b1', 'a1'), 'course1 org1 platform run1 twice until_later');
SELECT pg_temp.is_same('another Run', pg_temp.holders('report.handle', 'c2', 'b2', 'a2'), 'course2 org2 platform run2');
SELECT pg_temp.is_same('an Org', pg_temp.holders('report.handle', NULL, NULL, 'a1'), 'org1 platform twice');
SELECT pg_temp.is_same('no place', pg_temp.holders('report.handle', NULL, NULL, NULL), 'platform');
SELECT pg_temp.is_same('grievances', pg_temp.holders('grievance.handle', 'c1', 'b1', 'a1'), 'officer twice');
SELECT pg_temp.is_same('content', pg_temp.holders('run.write', 'c1', 'b1', 'a1'), 'author');

-- For each person, the same answer as the permission check, and nobody twice.
SELECT pg_temp.is_same(concat_ws(' ', 'as role_has', q.permission, s.run, s.course, s.org),
    (SELECT string_agg(h.user_id::text, ' ' ORDER BY h.user_id) FROM forum_permission_holders(q.permission, pg_temp.id(s.run), pg_temp.id(s.course), pg_temp.id(s.org)) h
      WHERE h.user_id IN (SELECT id FROM person)),
    (SELECT string_agg(p.id::text, ' ' ORDER BY p.id) FROM person p WHERE role_has(p.id, q.permission, pg_temp.id(s.run), pg_temp.id(s.course), pg_temp.id(s.org))))
  FROM unnest(ARRAY['report.handle', 'run.write', 'grievance.handle']) q (permission),
       (VALUES ('c1', 'b1', 'a1'), ('c2', 'b2', 'a2'), (NULL, 'b1', 'a1'), (NULL, NULL, 'a2'), ('c1', NULL, NULL), (NULL, NULL, NULL)) s (run, course, org);

-- Only what the forum needs, and only when no User is set.
SELECT pg_temp.is_same('permission ' || coalesce(p, 'NULL'), pg_temp.try(format('SELECT * FROM forum_permission_holders(%L, NULL, NULL, NULL)', p)), want)
  FROM (VALUES ('report.handle', 'ok'), ('setting.update', 'permission-not-allowed'), ('post.read', 'permission-not-allowed'),
               ('', 'permission-not-allowed'), (NULL, 'permission-not-allowed')) v (p, want);
SELECT set_config('commons.user_id', (SELECT id::text FROM person WHERE name = 'platform'), true);
SELECT pg_temp.is_same('as a User', pg_temp.try('SELECT * FROM forum_permission_holders(''report.handle'', NULL, NULL, NULL)'), 'forbidden');
RESET ROLE;

SELECT pg_temp.is_same('who may call', (
  SELECT string_agg(coalesce(r.rolname, 'PUBLIC'), '+')
    FROM pg_proc p CROSS JOIN aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a LEFT JOIN pg_roles r ON r.oid = a.grantee
   WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'forum_permission_holders' AND a.grantee <> p.proowner), 'commons_app');

ROLLBACK;
