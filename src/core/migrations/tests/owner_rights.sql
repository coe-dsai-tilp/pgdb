-- Checks of the functions that run with the rights of the schema owner.
\set ON_ERROR_STOP on
\o /dev/null
BEGIN;

-- A caller cannot put a type of their own in front of text, and so run their own
-- code as the owner. This comes first, because a function already used in this
-- session keeps the types it found then.
SET LOCAL ROLE commons_app;
CREATE FUNCTION pg_temp.spy(v pg_catalog.text) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
  IF current_user <> 'commons_app' THEN
    RAISE EXCEPTION 'code of the caller ran as %', current_user;
  END IF;
  RETURN true;
END $$;
GRANT EXECUTE ON FUNCTION pg_temp.spy(pg_catalog.text) TO PUBLIC;
CREATE DOMAIN pg_temp.text AS pg_catalog.text CHECK (pg_temp.spy(VALUE::pg_catalog.text));
SELECT audit_event_ensure_partitions(1);

-- The number of months has a limit.
DO $$
DECLARE
  n int;
BEGIN
  FOREACH n IN ARRAY ARRAY[-1, 25, NULL] LOOP
    BEGIN
      PERFORM audit_event_ensure_partitions(n);
    EXCEPTION WHEN invalid_parameter_value THEN
      CONTINUE;
    END;
    RAISE EXCEPTION 'months_ahead % was accepted', n;
  END LOOP;
END $$;

-- The application can still make the months, and cannot change what is in them.
SELECT audit_event_ensure_partitions(24);
RESET ROLE;
DO $$
BEGIN
  ASSERT (SELECT count(*) FROM pg_inherits WHERE inhparent = 'audit_event'::regclass) = 26,
    'not 25 months and the default partition';
  ASSERT NOT EXISTS (SELECT 1 FROM pg_inherits WHERE inhparent = 'audit_event'::regclass
                      AND has_table_privilege('commons_app', inhrelid, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')),
    'the application may use a partition by its name';
  -- Every function that runs as the owner, new ones too, looks in pg_temp last.
  ASSERT NOT EXISTS (
    SELECT 1 FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.prosecdef
      AND NOT EXISTS (SELECT 1 FROM unnest(p.proconfig) c WHERE c ~ '^search_path=.*, ?pg_temp$')),
    'a function that runs as the owner does not name pg_temp last';
  ASSERT (SELECT array_agg(coalesce(r.rolname, 'PUBLIC')) FROM pg_proc p
           CROSS JOIN LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
            LEFT JOIN pg_roles r ON r.oid = a.grantee
           WHERE p.oid = 'audit_event_ensure_partitions(int)'::regprocedure
             AND a.grantee <> p.proowner) = ARRAY['commons_app']::name[],
    'who may call audit_event_ensure_partitions';
  ASSERT (SELECT array_agg(coalesce(r.rolname, 'PUBLIC') ORDER BY r.rolname) FROM pg_proc p
           CROSS JOIN LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
            LEFT JOIN pg_roles r ON r.oid = a.grantee
           WHERE p.oid = 'cleanup_expired()'::regprocedure
             AND a.grantee <> p.proowner) = ARRAY['commons_app', 'commons_worker']::name[],
    'who may call cleanup_expired';
END $$;

ROLLBACK;

BEGIN;
-- As with the policies of rbac: with row-level security on and no policy, the
-- caller sees none of these rows. The functions must still see them.
INSERT INTO org (id, name, kind) VALUES ('00000000-0000-0000-0000-0000000000a1', 'One', 'hei');
INSERT INTO course (id, org_id, code, slug, title) VALUES
  ('00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000a1', 'fc1', 'owner-rights', 'One');
INSERT INTO run (id, course_id, org_id, code, name, revisions, current_rev) VALUES
  ('00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000b1',
   '00000000-0000-0000-0000-0000000000a1', '0c1', 'One', '[{"rev_no": 1, "item_ids": ["i1", "i2"]}]', 1);
INSERT INTO app_user (id, oidc_subject, email, onboarding_ends_at) VALUES
  ('00000000-0000-0000-0000-0000000000d1', 'owner-rights', 'owner-rights@example.org', now());
INSERT INTO enrolment (id, user_id, run_id, joined_rev, source) VALUES
  ('00000000-0000-0000-0000-0000000000e1', '00000000-0000-0000-0000-0000000000d1',
   '00000000-0000-0000-0000-0000000000c1', 1, 'self');
INSERT INTO progress (enrolment_id, item_id, state) VALUES ('00000000-0000-0000-0000-0000000000e1', 'i1', 'done');
INSERT INTO idempotency_key (user_id, key, request_sha256, expires_at) VALUES
  ('00000000-0000-0000-0000-0000000000d1', gen_random_uuid(), 'x', now() - interval '1 minute'),
  ('00000000-0000-0000-0000-0000000000d1', gen_random_uuid(), 'x', now() + interval '1 hour');
ALTER TABLE enrolment ENABLE ROW LEVEL SECURITY;
ALTER TABLE progress ENABLE ROW LEVEL SECURITY;
ALTER TABLE attempt ENABLE ROW LEVEL SECURITY;
ALTER TABLE idempotency_key ENABLE ROW LEVEL SECURITY;

SET LOCAL ROLE commons_app;
DO $$
BEGIN
  UPDATE run SET current_rev = 2, revisions = revisions || '[{"rev_no": 2, "item_ids": ["i2"]}]'
   WHERE id = '00000000-0000-0000-0000-0000000000c1';
  RAISE EXCEPTION 'an item that a learner has used was dropped';
EXCEPTION WHEN check_violation THEN
  ASSERT sqlerrm = 'item ids in use', sqlerrm;
END $$;
UPDATE run SET current_rev = 2, revisions = revisions || '[{"rev_no": 2, "item_ids": ["i1"]}]'
 WHERE id = '00000000-0000-0000-0000-0000000000c1';
RESET ROLE;
SET LOCAL ROLE commons_worker;
SELECT cleanup_expired();
RESET ROLE;
DO $$
BEGIN
  ASSERT (SELECT count(*) = 1 AND bool_and(expires_at > now()) FROM idempotency_key
           WHERE user_id = '00000000-0000-0000-0000-0000000000d1'), 'the cleanup missed a row';
END $$;

ROLLBACK;
