-- Revision integrity, learning, audit and settings checks. Rolled back.
\set ON_ERROR_STOP on
BEGIN;
\o /dev/null

CREATE FUNCTION pg_temp.refused(stmt text, code text DEFAULT '23514') RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE stmt;
  EXCEPTION WHEN OTHERS THEN
    IF SQLSTATE = code THEN RETURN; END IF;
    RAISE;
  END;
  RAISE EXCEPTION 'accepted but should be refused: %', stmt;
END $$;

INSERT INTO app_user (id, oidc_subject, email, onboarding_ends_at) VALUES
  ('00000000-0000-0000-0000-000000000001', 'test-learning', 'l@example.org', now());
INSERT INTO org (id, name, kind) VALUES
  ('00000000-0000-0000-0000-000000000002', 'Test Org', 'hei');
INSERT INTO course (id, org_id, code, slug, title) VALUES
  ('00000000-0000-0000-0000-000000000003', '00000000-0000-0000-0000-000000000002',
   'fff', 'test-learning', 'Test');
INSERT INTO run (id, course_id, org_id, code, name) VALUES
  ('00000000-0000-0000-0000-000000000004', '00000000-0000-0000-0000-000000000003',
   '00000000-0000-0000-0000-000000000002', 'fff', 'T1');
UPDATE run SET revisions = '[{"rev_no": 1, "item_ids": ["a", "b", "c"]}]', current_rev = 1
  WHERE id = '00000000-0000-0000-0000-000000000004';
INSERT INTO enrolment (id, user_id, run_id, joined_rev, source) VALUES
  ('00000000-0000-0000-0000-000000000005', '00000000-0000-0000-0000-000000000001',
   '00000000-0000-0000-0000-000000000004', 1, 'self');

SELECT pg_temp.refused($q$INSERT INTO enrolment (user_id, run_id, source) VALUES
  ('00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000004', 'self')$q$,
  '23505');
SELECT pg_temp.refused($q$INSERT INTO progress (enrolment_id, item_id) VALUES
  ('00000000-0000-0000-0000-000000000005', 'zz')$q$);
SELECT pg_temp.refused($q$INSERT INTO attempt (enrolment_id, item_id, rev_no) VALUES
  ('00000000-0000-0000-0000-000000000005', 'a', 9)$q$);

INSERT INTO progress (enrolment_id, item_id) VALUES
  ('00000000-0000-0000-0000-000000000005', 'a');
INSERT INTO attempt (enrolment_id, item_id, rev_no) VALUES
  ('00000000-0000-0000-0000-000000000005', 'b', 1);

-- Dropping a used item is refused. Dropping an unused one is not.
SELECT pg_temp.refused($q$UPDATE run SET revisions = revisions ||
  '[{"rev_no": 2, "item_ids": ["b", "c"]}]'::jsonb$q$);
SELECT pg_temp.refused($q$UPDATE run SET revisions = revisions ||
  '[{"rev_no": 2, "item_ids": ["a", "c"]}]'::jsonb$q$);
UPDATE run SET revisions = revisions || '[{"rev_no": 2, "item_ids": ["a", "b", "d"]}]'::jsonb
  WHERE id = '00000000-0000-0000-0000-000000000004';
SELECT pg_temp.refused($q$INSERT INTO progress (enrolment_id, item_id) VALUES
  ('00000000-0000-0000-0000-000000000005', 'c')$q$);

-- Earlier entries cannot be edited or removed.
SELECT pg_temp.refused($q$UPDATE run SET revisions =
  jsonb_set(revisions, '{0,item_ids}', '["a","b"]')
  WHERE id = '00000000-0000-0000-0000-000000000004'$q$);
SELECT pg_temp.refused($q$UPDATE run SET revisions = revisions - 1, current_rev = 1
  WHERE id = '00000000-0000-0000-0000-000000000004'$q$);

INSERT INTO audit_event (action) VALUES ('audit.search');
SELECT pg_temp.refused($q$UPDATE audit_event SET detail = '{"x": 1}'$q$);
SELECT pg_temp.refused($q$DELETE FROM audit_event$q$);
SELECT pg_temp.refused($q$TRUNCATE audit_event$q$);
SELECT pg_temp.refused($q$INSERT INTO audit_event (action) VALUES ('user.nope')$q$);
INSERT INTO audit_event (action) SELECT unnest('{org.create,revision.build,qb.build,
  enrolment.complete,enrolment.certify,notice.create}'::text[]);
SELECT pg_temp.refused($q$INSERT INTO audit_event (action, object_type)
  VALUES ('user.read', 'user')$q$);

INSERT INTO idempotency_key (user_id, key, request_sha256) VALUES
  ('00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000a', 'x');
SELECT pg_temp.refused($q$INSERT INTO idempotency_key (user_id, key, request_sha256) VALUES
  ('00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000a', 'y')$q$,
  '23505');

DO $$
BEGIN
  IF has_table_privilege('commons_app', 'audit_event', 'UPDATE')
     OR NOT has_table_privilege('commons_app', 'audit_event', 'INSERT') THEN
    RAISE EXCEPTION 'wrong grants on audit_event';
  END IF;
  IF (SELECT count(*) FROM platform_setting WHERE updated_by IS NULL) < 10 THEN
    RAISE EXCEPTION 'settings not seeded';
  END IF;
  IF (SELECT count(*) FROM platform_setting WHERE (key, value) IN (
        ('page_size_default', '20'), ('unbounded_page_size_max', '10000'),
        ('cursor_expiry', '"PT24H"'))) <> 3 THEN
    RAISE EXCEPTION 'paging settings not seeded';
  END IF;
END $$;

-- Audit partitions, and the cleanup job as the application role.
INSERT INTO audit_event (action) VALUES ('audit.search');
DO $$ BEGIN
  ASSERT (SELECT count(*) FROM audit_event_default) = 0, 'row landed in the default partition';
  ASSERT (SELECT count(*) FROM pg_inherits WHERE inhparent = 'audit_event'::regclass) >= 14, 'partitions missing';
END $$;
DO $$
DECLARE part text := 'audit_event_' || to_char(now(), 'YYYY_MM');
BEGIN
  BEGIN
    EXECUTE format('DELETE FROM %I', part);
    RAISE EXCEPTION 'deleted from an audit partition';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
END $$;
INSERT INTO app_user (id, oidc_subject, email, onboarding_ends_at)
  VALUES ('00000000-0000-0000-0000-0000000000e9', 'cleanup', 'e@example.org', now());
INSERT INTO idempotency_key (user_id, key, request_sha256, expires_at) VALUES
  ('00000000-0000-0000-0000-0000000000e9', gen_random_uuid(), 'x', now() - interval '1 minute'),
  ('00000000-0000-0000-0000-0000000000e9', gen_random_uuid(), 'x', now() + interval '1 hour');
SET LOCAL ROLE commons_app;
SELECT cleanup_expired();
SELECT audit_event_ensure_partitions(13);
RESET ROLE;
DO $$ BEGIN
  ASSERT (SELECT count(*) FROM idempotency_key WHERE user_id = '00000000-0000-0000-0000-0000000000e9') = 1, 'cleanup';
END $$;

ROLLBACK;
