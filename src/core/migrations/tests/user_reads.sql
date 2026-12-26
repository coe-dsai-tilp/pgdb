-- Checks of the functions for reading other Users, and of the calls of the forum.
-- Run with ON_ERROR_STOP.
\o /dev/null
BEGIN;

-- As with the policies of rbac: the application can read none of these itself.
ALTER TABLE app_user ENABLE ROW LEVEL SECURITY;
ALTER TABLE role_grant ENABLE ROW LEVEL SECURITY;
ALTER TABLE notice ENABLE ROW LEVEL SECURITY;

-- Org a1 has Course b1 with Run c1. Org a2 has Course b2 with Run c2.
INSERT INTO org (id, name, kind) VALUES
  ('00000000-0000-0000-0000-0000000000a1', 'One', 'hei'), ('00000000-0000-0000-0000-0000000000a2', 'Two', 'hei');
INSERT INTO course (id, org_id, code, slug, title) VALUES
  ('00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000a1', 'fd1', 'reads-one', 'One'),
  ('00000000-0000-0000-0000-0000000000b2', '00000000-0000-0000-0000-0000000000a2', 'fd2', 'reads-two', 'Two');
INSERT INTO run (id, course_id, org_id, code, name) VALUES
  ('00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000a1', '0c1', 'c1'),
  ('00000000-0000-0000-0000-0000000000c2', '00000000-0000-0000-0000-0000000000b2', '00000000-0000-0000-0000-0000000000a2', '0c2', 'c2');

CREATE TEMP TABLE person (name text PRIMARY KEY, id uuid NOT NULL DEFAULT gen_random_uuid());
GRANT SELECT ON person TO commons_app;
INSERT INTO person (name) VALUES ('platform'), ('org1'), ('org1_was'), ('org1_suspended'), ('mod1'), ('author1'), ('plain'),
  ('in_org'), ('in_course'), ('in_run'), ('ended'), ('future'), ('other_org'), ('gone');
INSERT INTO app_user (id, oidc_subject, email, display_name, legal_name, onboarding_ends_at, onboarding_finished_at, status)
  SELECT id, 'reads-' || name, name || '@Example.org', 'Show ' || name, 'Legal ' || name, now() + interval '7 days', now(),
         CASE WHEN name = 'org1_suspended' THEN 'suspended' ELSE 'active' END
    FROM person;
INSERT INTO role_grant (user_id, role_id, scope_type, scope_id, valid_from, valid_to)
  SELECT p.id, r.id, v.scope_type, ('00000000-0000-0000-0000-0000000000' || v.scope)::uuid, now() + v.starts, now() + v.ends
    FROM (VALUES
      ('platform',       'platform_admin',   'platform', NULL, interval '-2 days', NULL::interval),
      ('org1',           'org_admin',        'org',      'a1', '-2 days', NULL),
      ('org1_was',       'org_admin',        'org',      'a1', '-2 days', '-1 day'),
      ('org1_suspended', 'org_admin',        'org',      'a1', '-2 days', NULL),
      ('mod1',           'course_moderator', 'course',   'b1', '-2 days', NULL),
      ('author1',        'author',           'course',   'b1', '-2 days', NULL),
      ('in_org',         'author',           'org',      'a1', '-2 days', NULL),
      ('in_course',      'author',           'course',   'b1', '-2 days', NULL),
      ('in_run',         'learner',          'run',      'c1', '-2 days', NULL),
      ('ended',          'learner',          'run',      'c1', '-2 days', '-1 day'),
      ('future',         'learner',          'run',      'c1', '2 days',  NULL),
      ('other_org',      'learner',          'run',      'c2', '-2 days', NULL)
    ) AS v (name, role, scope_type, scope, starts, ends)
    JOIN person p USING (name) JOIN role r ON r.name = v.role;
UPDATE app_user SET status = 'erased', email = NULL, display_name = 'erased user', legal_name = NULL
 WHERE id = (SELECT id FROM person WHERE name = 'gone');

CREATE FUNCTION pg_temp.be(who text) RETURNS void LANGUAGE sql AS $$
  SELECT set_config('commons.user_id', coalesce((SELECT id::text FROM person WHERE name = who), ''), true) $$;
CREATE FUNCTION pg_temp.try(call text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE call;
  RETURN 'ok';
EXCEPTION WHEN insufficient_privilege OR no_data_found OR check_violation OR invalid_parameter_value THEN
  RETURN sqlerrm;
END $$;
CREATE FUNCTION pg_temp.is_same(what text, got text, want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF got IS DISTINCT FROM want THEN
    RAISE EXCEPTION '%: got "%", wanted "%"', what, got, want;
  END IF;
END $$;
CREATE FUNCTION pg_temp.id(who text) RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT id FROM person WHERE name = who $$;
-- Whom does this person read, find with a lookup (* with the legal name), or find by email?
CREATE FUNCTION pg_temp.reads(who text) RETURNS text LANGUAGE sql AS $$
  SELECT pg_temp.be(who);
  SELECT coalesce(string_agg(p.name, ' ' ORDER BY p.name), '-') FROM person p WHERE EXISTS (SELECT 1 FROM read_user(p.id)) $$;
CREATE FUNCTION pg_temp.looks_up(who text) RETURNS text LANGUAGE sql AS $$
  SELECT pg_temp.be(who);
  SELECT coalesce(string_agg(p.name || CASE WHEN l.legal_name = 'Legal ' || p.name THEN '*' ELSE '' END, ' ' ORDER BY p.name), '-')
    FROM lookup_users((SELECT array_agg(id) FROM person)) l JOIN person p ON p.id = l.id $$;

SET LOCAL ROLE commons_app;

SELECT pg_temp.be('org1');
SELECT pg_temp.is_same('the application reads the table itself', (SELECT count(*)::text FROM app_user), '0');

-- Reading one User.
SELECT pg_temp.is_same('org admin', pg_temp.reads('org1'),
  'author1 gone in_course in_org in_run mod1 org1 org1_suspended');
SELECT pg_temp.is_same('platform admin', pg_temp.reads('platform'), (SELECT string_agg(name, ' ' ORDER BY name) FROM person));
SELECT pg_temp.is_same(who, pg_temp.reads(who), '-')
  FROM unnest(ARRAY['org1_was', 'org1_suspended', 'mod1', 'author1', 'plain', 'in_run', 'nobody']) who;

-- Looking up names.
SELECT pg_temp.is_same('lookup, org admin', pg_temp.looks_up('org1'),
  'author1* ended future in_course* in_org* in_run* mod1* org1* org1_suspended* org1_was');
SELECT pg_temp.is_same('lookup, plain User', pg_temp.looks_up('plain'), 'plain');
SELECT pg_temp.is_same('lookup, nobody', pg_temp.looks_up('nobody'), '-');
SELECT pg_temp.is_same('lookup, platform admin', pg_temp.looks_up('platform'),
  'author1* ended* future* gone in_course* in_org* in_run* mod1* org1* org1_suspended* org1_was* other_org* plain* platform*');

-- Finding by email. A moderator may give the learner role, an author may not give any.
SELECT pg_temp.be('mod1');
SELECT pg_temp.is_same('email', (SELECT id || ' ' || legal_name FROM find_user_by_email('PLAIN@example.org')), pg_temp.id('plain') || ' Legal plain');
SELECT pg_temp.is_same('no such email', (SELECT count(*)::text FROM find_user_by_email('plain@example')), '0');
SELECT pg_temp.is_same('no email', (SELECT count(*)::text FROM find_user_by_email(NULL)), '0');
SELECT pg_temp.be(who), pg_temp.is_same('email, ' || who, pg_temp.try($q$SELECT * FROM find_user_by_email('plain@example.org')$q$), want)
  FROM (VALUES ('platform', 'ok'), ('org1', 'ok'), ('org1_was', 'forbidden'), ('org1_suspended', 'forbidden'),
               ('author1', 'forbidden'), ('plain', 'forbidden'), ('nobody', 'forbidden')) v (who, want);

-- The privacy notice changed.
SELECT pg_temp.be('org1');
SELECT pg_temp.is_same('consent notice by an org admin', pg_temp.try('SELECT notify_consent_change(''x'')'), 'forbidden');
SELECT pg_temp.be('nobody');
SELECT pg_temp.is_same('consent notice by nobody', pg_temp.try('SELECT notify_consent_change(''x'')'), 'unauthenticated');
SELECT pg_temp.be('platform');
SELECT pg_temp.is_same('consent notice', pg_temp.try('SELECT notify_consent_change(''changed'')'), 'ok');

-- The forum: only when no User is set.
SELECT pg_temp.is_same('forum names as a User', pg_temp.try('SELECT * FROM forum_display_names(ARRAY[]::uuid[])'), 'forbidden');
SELECT pg_temp.is_same('forum notice as a User',
  pg_temp.try(format('SELECT * FROM notify_forum(%L, ''t'', ''r'', gen_random_uuid())', pg_temp.id('plain'))), 'forbidden');
SELECT pg_temp.be('nobody');
SELECT pg_temp.is_same('forum names', (SELECT string_agg(f.display_name, ', ' ORDER BY f.display_name)
  FROM forum_display_names(ARRAY[pg_temp.id('plain'), pg_temp.id('in_run'), pg_temp.id('gone'), gen_random_uuid()]) f),
  'erased user, Show in_run, Show plain');
SELECT pg_temp.is_same('more than 100 names',
  pg_temp.try('SELECT * FROM forum_display_names((SELECT array_agg(gen_random_uuid()) FROM generate_series(1, 101)))'), 'too-many-ids');

CREATE FUNCTION pg_temp.forum(who text, ref text) RETURNS text LANGUAGE sql AS $$
  SELECT p.name || ' ' || n.ref || ' ' || n.is_new
    FROM notify_forum(pg_temp.id(who), 'news', ref, '0b1c2d3e-4f50-4a6b-8c7d-0123456789ab') n JOIN person p ON p.id = n.user_id $$;
SELECT pg_temp.is_same('forum notice', pg_temp.forum('plain', 'thread-1'), 'plain thread-1 true');
SELECT pg_temp.is_same('the same key', pg_temp.forum('plain', 'thread-1'), 'plain thread-1 false');
SELECT pg_temp.is_same('the key with something else', pg_temp.forum('in_run', 'thread-2'), 'plain thread-1 false');
SELECT pg_temp.is_same('forum notice to an erased User', pg_temp.try('SELECT pg_temp.forum(''gone'', ''r'')'), 'not-found');
SELECT pg_temp.is_same('forum notice to nobody', pg_temp.try('SELECT pg_temp.forum(''nobody'', ''r'')'), 'not-found');
SELECT pg_temp.is_same('forum notice without a key',
  pg_temp.try(format('SELECT * FROM notify_forum(%L, ''t'', ''r'', NULL)', pg_temp.id('plain'))), 'key-required');
RESET ROLE;

SELECT pg_temp.is_same('notices', (SELECT string_agg(DISTINCT n.kind || ' ' || n.text, ', ') || ' ' || count(*) || ' ' || count(DISTINCT n.user_id)
  FROM notice n JOIN person p ON p.id = n.user_id), 'consent changed, forum news 14 13');

-- Who may call what. The first is for the functions themselves.
SELECT pg_temp.is_same('who may call', (
  SELECT string_agg(p.proname || ' ' || coalesce((SELECT string_agg(coalesce(r.rolname, 'PUBLIC'), '+')
           FROM aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a LEFT JOIN pg_roles r ON r.oid = a.grantee
          WHERE a.grantee <> p.proowner), '-'), ', ' ORDER BY p.proname)
    FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname IN ('may_read_user', 'read_user', 'lookup_users',
      'find_user_by_email', 'notify_consent_change', 'forum_display_names', 'notify_forum')),
  'find_user_by_email commons_app, forum_display_names commons_app, lookup_users commons_app, may_read_user -, '
  'notify_consent_change commons_app, notify_forum commons_app, read_user commons_app');

ROLLBACK;
