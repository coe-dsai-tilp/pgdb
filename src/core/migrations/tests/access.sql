-- Checks of the permission functions. Run with ON_ERROR_STOP.
\o /dev/null
BEGIN;

-- Two Runs of one Course, and one of another Course in another Org.
INSERT INTO org (id, name, kind) VALUES
  ('00000000-0000-0000-0000-0000000000a1', 'One', 'hei'),
  ('00000000-0000-0000-0000-0000000000a2', 'Two', 'hei');
INSERT INTO course (id, org_id, code, slug, title) VALUES
  ('00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000a1', 'fa1', 'access-one', 'One'),
  ('00000000-0000-0000-0000-0000000000b2', '00000000-0000-0000-0000-0000000000a2', 'fa2', 'access-two', 'Two');
INSERT INTO run (id, course_id, org_id, code, name) VALUES
  ('00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000a1', '0a1', 'One'),
  ('00000000-0000-0000-0000-0000000000c2', '00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000a1', '0a2', 'Two'),
  ('00000000-0000-0000-0000-0000000000c3', '00000000-0000-0000-0000-0000000000b2', '00000000-0000-0000-0000-0000000000a2', '0a3', 'Three');

INSERT INTO role (name, permissions) VALUES ('access_test', '["test.do", "test.see"]');

-- One User per case, named after it.
CREATE TEMP TABLE person (name text PRIMARY KEY, id uuid NOT NULL DEFAULT gen_random_uuid());
INSERT INTO person (name) VALUES ('run'), ('course'), ('org'), ('platform'), ('none'),
  ('ended'), ('ends_now'), ('starts_now'), ('later'), ('suspended'), ('erasure_pending'), ('erased');
INSERT INTO app_user (id, oidc_subject, email, display_name, onboarding_ends_at, status)
  SELECT id, 'access-' || name, CASE WHEN name <> 'erased' THEN name || '@example.org' END,
         CASE WHEN name = 'erased' THEN 'erased user' ELSE 'Somebody' END, now() + interval '7 days',
         CASE WHEN name IN ('suspended', 'erasure_pending', 'erased') THEN name ELSE 'active' END
    FROM person;
INSERT INTO role_grant (user_id, role_id, scope_type, scope_id, valid_from, valid_to)
  SELECT p.id, r.id, v.scope_type, v.scope_id::uuid, now() + v.starts, now() + v.ends
    FROM (VALUES
      ('run',             'run',      '00000000-0000-0000-0000-0000000000c1', interval '-1 day', NULL::interval),
      ('course',          'course',   '00000000-0000-0000-0000-0000000000b1', '-1 day', NULL),
      ('org',             'org',      '00000000-0000-0000-0000-0000000000a1', '-1 day', NULL),
      ('platform',        'platform', NULL,                                   '-1 day', NULL),
      ('ended',           'platform', NULL,                                   '-2 days', '-1 day'),
      ('ends_now',        'platform', NULL,                                   '-1 day', '0 days'),
      ('starts_now',      'platform', NULL,                                   '0 days', NULL),
      ('later',           'platform', NULL,                                   '1 day',  NULL),
      ('erased',          'platform', NULL,                                   '-1 day', NULL),
      ('suspended',       'platform', NULL,                                   '-1 day', NULL),
      ('erasure_pending', 'platform', NULL,                                   '-1 day', NULL)
    ) AS v (name, scope_type, scope_id, starts, ends)
    JOIN person p USING (name)
    JOIN role r ON r.name = 'access_test';

-- Who may act on each of the three Runs, written out by hand.
-- The scope is what user_permissions() has to say.
CREATE TEMP TABLE expected (name text, c1 boolean, c2 boolean, c3 boolean, scope text);
INSERT INTO expected VALUES
  ('run', true, false, false, 'run c1'), ('course', true, true, false, 'course b1'),
  ('org', true, true, false, 'org a1'), ('platform', true, true, true, 'platform -'),
  ('starts_now', true, true, true, 'platform -'), ('none', false, false, false, NULL),
  ('ended', false, false, false, NULL), ('ends_now', false, false, false, NULL),
  ('later', false, false, false, NULL), ('suspended', false, false, false, NULL),
  ('erasure_pending', false, false, false, NULL), ('erased', false, false, false, NULL);
GRANT SELECT ON person, expected TO commons_app, commons_worker;

CREATE FUNCTION pg_temp.chain(p_run text, p_course text, p_org text) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT jsonb_build_array(
    jsonb_build_object('type', 'run',    'id', '00000000-0000-0000-0000-0000000000' || p_run),
    jsonb_build_object('type', 'course', 'id', '00000000-0000-0000-0000-0000000000' || p_course),
    jsonb_build_object('type', 'org',    'id', '00000000-0000-0000-0000-0000000000' || p_org),
    jsonb_build_object('type', 'platform'))
$$;

CREATE FUNCTION pg_temp.check_access() RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  e record;
  got boolean[];
BEGIN
  FOR e IN SELECT x.*, p.id FROM expected x JOIN person p USING (name) LOOP
    got := ARRAY[access_check(e.id, 'test.do', pg_temp.chain('c1', 'b1', 'a1')),
                 access_check(e.id, 'test.do', pg_temp.chain('c2', 'b1', 'a1')),
                 access_check(e.id, 'test.do', pg_temp.chain('c3', 'b2', 'a2'))];
    ASSERT got = ARRAY[e.c1, e.c2, e.c3], format('access_check, %s: %s', e.name, got);
    got := ARRAY[run_scope_has(e.id, 'test.do', '00000000-0000-0000-0000-0000000000c1'),
                 run_scope_has(e.id, 'test.do', '00000000-0000-0000-0000-0000000000c2'),
                 run_scope_has(e.id, 'test.do', '00000000-0000-0000-0000-0000000000c3')];
    ASSERT got = ARRAY[e.c1, e.c2, e.c3], format('run_scope_has, %s: %s', e.name, got);
    got := ARRAY[role_has(e.id, 'test.do', '00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000a1'),
                 role_has(e.id, 'test.do', '00000000-0000-0000-0000-0000000000c2', '00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000a1'),
                 role_has(e.id, 'test.do', '00000000-0000-0000-0000-0000000000c3', '00000000-0000-0000-0000-0000000000b2', '00000000-0000-0000-0000-0000000000a2')];
    ASSERT got = ARRAY[e.c1, e.c2, e.c3], format('role_has, %s: %s', e.name, got);
    -- The levels of the chain are found by type, not by place.
    ASSERT access_check(e.id, 'test.do', (SELECT jsonb_agg(l ORDER BY l ->> 'type')
             FROM jsonb_array_elements(pg_temp.chain('c1', 'b1', 'a1')) l)) = e.c1,
      format('chain in another order, %s', e.name);
    -- The chain of a Course, and of an Org. A Run grant does not reach up.
    ASSERT access_check(e.id, 'test.do', pg_temp.chain('c1', 'b1', 'a1') - 0)
           = (e.c1 AND e.name <> 'run'), format('Course chain, %s', e.name);
    ASSERT access_check(e.id, 'test.do', pg_temp.chain('c1', 'b1', 'a1') - 0 - 0)
           = (e.c1 AND e.name NOT IN ('run', 'course')), format('Org chain, %s', e.name);
    ASSERT NOT access_check(e.id, 'test.other', pg_temp.chain('c1', 'b1', 'a1')),
      format('%s has a permission nobody gave', e.name);
    ASSERT (SELECT string_agg(permission || ' ' || scope_type || ' ' || coalesce(right(scope_id::text, 2), '-'),
                              ',' ORDER BY permission) FROM user_permissions(e.id))
           IS NOT DISTINCT FROM 'test.do ' || e.scope || ',test.see ' || e.scope,
      format('user_permissions, %s', e.name);
  END LOOP;
  ASSERT (SELECT array_agg(permission || ' ' || scope_type || ' ' || right(scope_id::text, 2))
            FROM user_permissions((SELECT id FROM person WHERE name = 'run'), ARRAY['test.see', 'x.y']))
         = ARRAY['test.see run c1'], 'user_permissions by name';
  -- Nobody is signed in, or the chain is empty or only the platform.
  ASSERT NOT access_check(NULL, 'test.do', pg_temp.chain('c1', 'b1', 'a1')), 'no User';
  ASSERT NOT access_check((SELECT id FROM person WHERE name = 'run'), 'test.do',
                          '[{"type": "platform"}]'), 'a Run grant counts on the platform';
  ASSERT access_check((SELECT id FROM person WHERE name = 'platform'), 'test.do',
                      '[{"type": "platform"}]'), 'platform grant';
  ASSERT access_check((SELECT id FROM person WHERE name = 'platform'), 'test.do', '[]'),
    'a platform grant needs no level in the chain';
END $$;

-- As each of the two roles, not as the superuser of these checks.
SET LOCAL ROLE commons_app;
SELECT pg_temp.check_access();
DO $$ BEGIN
  ASSERT core_uid() IS NULL, 'a caller by default';
  PERFORM set_config('commons.user_id', '00000000-0000-0000-0000-0000000000d1', true);
  ASSERT core_uid() = '00000000-0000-0000-0000-0000000000d1', 'the caller';
  PERFORM set_config('commons.user_id', '', true);
  ASSERT core_uid() IS NULL, 'an empty caller';
END $$;
RESET ROLE;
SET LOCAL ROLE commons_worker;
SELECT pg_temp.check_access();
RESET ROLE;

-- Temporary tables with the names of the real ones change nothing.
SET LOCAL ROLE commons_app;
CREATE TEMP TABLE role_grant AS SELECT p.id AS user_id, '00000000-0000-0000-0000-0000000000e1'::uuid AS role_id,
  'platform' AS scope_type, NULL::uuid AS scope_id, now() - interval '1 day' AS valid_from,
  NULL::timestamptz AS valid_to FROM person p;
CREATE TEMP TABLE role AS SELECT '00000000-0000-0000-0000-0000000000e1'::uuid AS id,
  '["test.do", "test.see", "test.other"]'::jsonb AS permissions;
CREATE TEMP TABLE app_user AS SELECT id, 'active' AS status FROM person;
CREATE TEMP TABLE run AS SELECT '00000000-0000-0000-0000-0000000000c3'::uuid AS id,
  '00000000-0000-0000-0000-0000000000b1'::uuid AS course_id, '00000000-0000-0000-0000-0000000000a1'::uuid AS org_id;
CREATE TEMP TABLE course AS SELECT '00000000-0000-0000-0000-0000000000b1'::uuid AS id;
GRANT SELECT ON role_grant, role, app_user, run, course TO PUBLIC;
-- The functions must be planned after the tables exist, or an old plan could hide it.
DISCARD PLANS;
SELECT pg_temp.check_access();
RESET ROLE;

-- Nobody else may call them, and the two roles may not pass the right on. The
-- complete list, so that a new right is noticed.
DO $$
DECLARE
  got text;
BEGIN
  SELECT string_agg(DISTINCT coalesce(r.rolname, 'PUBLIC'), ',' ORDER BY coalesce(r.rolname, 'PUBLIC'))
    INTO got
    FROM pg_proc p
   CROSS JOIN LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
    LEFT JOIN pg_roles r ON r.oid = a.grantee
   WHERE p.pronamespace = 'public'::regnamespace AND a.grantee <> p.proowner
     AND p.proname IN ('core_uid', 'role_has', 'run_scope_has', 'access_check', 'user_permissions');
  ASSERT got = 'commons_app,commons_worker', 'who may call them: ' || got;
  ASSERT NOT EXISTS (SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) a
                      WHERE p.pronamespace = 'public'::regnamespace AND a.grantee <> p.proowner AND a.is_grantable
                        AND p.proname IN ('core_uid', 'role_has', 'run_scope_has', 'access_check', 'user_permissions')),
    'the right to call one can be passed on';
  ASSERT (SELECT bool_and(has_function_privilege('commons_app', p.oid, 'EXECUTE')
                      AND has_function_privilege('commons_worker', p.oid, 'EXECUTE')) AND count(*) = 5
            FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace
             AND p.proname IN ('core_uid', 'role_has', 'run_scope_has', 'access_check', 'user_permissions')),
    'one of the two roles may not call one of them';
  -- The four that read grants run as their owner, and look at temporary tables last.
  ASSERT (SELECT count(*) FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.prosecdef
             AND 'search_path=public, pg_temp' = ANY (p.proconfig)
             AND p.proname IN ('role_has', 'run_scope_has', 'access_check', 'user_permissions')) = 4,
    'not run as the owner, or pg_temp is not last';
  -- The worker can do nothing else yet. This changes when its rights on tables come.
  ASSERT (SELECT NOT (rolcanlogin OR rolsuper OR rolcreaterole OR rolcreatedb OR rolbypassrls)
            FROM pg_roles WHERE rolname = 'commons_worker'), 'commons_worker has an attribute';
  ASSERT NOT EXISTS (SELECT 1 FROM pg_auth_members WHERE member = 'commons_worker'::regrole),
    'commons_worker is a member of a role';
  ASSERT NOT EXISTS (SELECT 1 FROM pg_class c WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p')
                      AND has_table_privilege('commons_worker', c.oid, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')),
    'commons_worker has rights on a table';
  ASSERT NOT has_schema_privilege('commons_app', 'public', 'CREATE')
     AND NOT has_schema_privilege('commons_worker', 'public', 'CREATE'), 'a role may create in public';
END $$;

ROLLBACK;
