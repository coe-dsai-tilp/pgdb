-- Constraint checks for identity and roles. Run with ON_ERROR_STOP.
\o /dev/null
BEGIN;

CREATE FUNCTION pg_temp.refused(stmt text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE stmt;
  EXCEPTION WHEN check_violation OR unique_violation OR not_null_violation
              OR foreign_key_violation THEN
    RETURN;
  END;
  RAISE EXCEPTION 'accepted a bad write: %', stmt;
END $$;

INSERT INTO app_user (id, oidc_subject, email, onboarding_ends_at) VALUES
  ('00000000-0000-0000-0000-000000000001', 'open', 'a@example.org', now() + interval '7 days'),
  ('00000000-0000-0000-0000-000000000002', 'locked', 'b@example.org', now() - interval '1 day'),
  ('00000000-0000-0000-0000-000000000003', 'late', 'c@example.org', now() - interval '1 day');

-- Inside the window identity fields change, and is_minor is derived.
UPDATE app_user SET legal_name = 'A', date_of_birth = current_date - 365 * 10,
  onboarding_finished_at = now() WHERE oidc_subject = 'open';
DO $$ BEGIN
  ASSERT (SELECT is_minor FROM app_user WHERE oidc_subject = 'open'), 'minor not derived';
END $$;
UPDATE app_user SET date_of_birth = '2000-01-01', is_minor = true WHERE oidc_subject = 'open';
DO $$ BEGIN
  ASSERT NOT (SELECT is_minor FROM app_user WHERE oidc_subject = 'open'), 'is_minor hand-set';
END $$;

-- First on-boarding after the window is allowed once, then locked.
UPDATE app_user SET legal_name = 'C', date_of_birth = '2000-01-01',
  onboarding_finished_at = now() WHERE oidc_subject = 'late';
SELECT pg_temp.refused($q$UPDATE app_user SET legal_name = 'X' WHERE oidc_subject = 'late'$q$);
SELECT pg_temp.refused($q$UPDATE app_user SET date_of_birth = '1999-01-01' WHERE oidc_subject = 'late'$q$);
SELECT pg_temp.refused($q$UPDATE app_user SET onboarding_ends_at = now() + interval '1 day' WHERE oidc_subject = 'locked'$q$);
UPDATE app_user SET identity_locked_at = now() WHERE oidc_subject = 'open';
SELECT pg_temp.refused($q$UPDATE app_user SET legal_name = 'X' WHERE oidc_subject = 'open'$q$);
SELECT pg_temp.refused($q$UPDATE app_user SET identity_locked_at = NULL WHERE oidc_subject = 'open'$q$);

-- The APAAR id can be set after the identity lock, then has its own window.
UPDATE app_user SET apaar_abc_id = '111' WHERE oidc_subject = 'locked';
UPDATE app_user SET apaar_abc_id = '222' WHERE oidc_subject = 'locked';
DO $$ BEGIN
  ASSERT (SELECT apaar_locks_at > now() FROM app_user WHERE oidc_subject = 'locked'), 'no apaar window';
END $$;
INSERT INTO app_user (oidc_subject, email, onboarding_ends_at, apaar_abc_id, apaar_locks_at)
  VALUES ('apaar', 'd@example.org', now() + interval '7 days', '333', now() - interval '1 day');
DO $$ BEGIN
  ASSERT (SELECT apaar_locks_at > now() FROM app_user WHERE oidc_subject = 'apaar'), 'apaar_locks_at hand-set';
END $$;
-- Close the window the only way a test can: with the trigger off.
ALTER TABLE app_user DISABLE TRIGGER app_user_25_apaar_lock;
UPDATE app_user SET apaar_locks_at = now() - interval '1 second' WHERE oidc_subject = 'apaar';
ALTER TABLE app_user ENABLE TRIGGER app_user_25_apaar_lock;
SELECT pg_temp.refused($q$UPDATE app_user SET apaar_abc_id = '444' WHERE oidc_subject = 'apaar'$q$);
SELECT pg_temp.refused($q$UPDATE app_user SET apaar_abc_id = NULL WHERE oidc_subject = 'apaar'$q$);

-- The admin correction path.
SET LOCAL commons.identity_override = 'on';
UPDATE app_user SET legal_name = 'Corrected' WHERE oidc_subject = 'late';
SET LOCAL commons.identity_override = 'off';

-- Erasure scrubs, keeps oidc_subject, and the row stays.
SELECT pg_temp.refused($q$UPDATE app_user SET status = 'erased' WHERE oidc_subject = 'late'$q$);
UPDATE app_user SET guardian_email = 'g@example.org' WHERE oidc_subject = 'late';
SELECT pg_temp.refused($q$UPDATE app_user SET status = 'erased', legal_name = NULL,
  date_of_birth = NULL, apaar_abc_id = NULL, email = NULL, meta = '{}',
  guardian_email = NULL WHERE oidc_subject = 'late'$q$);
SELECT pg_temp.refused($q$UPDATE app_user SET status = 'erased', legal_name = NULL,
  date_of_birth = NULL, apaar_abc_id = NULL, email = NULL, meta = '{}',
  display_name = 'erased user' WHERE oidc_subject = 'late'$q$);
UPDATE app_user SET status = 'erased', legal_name = NULL, date_of_birth = NULL,
  apaar_abc_id = NULL, email = NULL, meta = '{}', guardian_email = NULL,
  display_name = 'erased user' WHERE oidc_subject = 'late';
SELECT pg_temp.refused($q$DELETE FROM app_user WHERE oidc_subject = 'late'$q$);
SELECT pg_temp.refused($q$UPDATE app_user SET email = NULL WHERE oidc_subject = 'open'$q$);

-- The display name: 1 to 64 characters with a letter, in any script. A writer
-- that does not know the column gets a name.
DO $$ BEGIN
  ASSERT (SELECT display_name = 'Curious Koel' FROM app_user WHERE oidc_subject = 'open'), 'no default name';
END $$;
UPDATE app_user SET display_name = 'Alpha123' WHERE oidc_subject = 'open';
UPDATE app_user SET display_name = U&'\0906\0936\093E' WHERE oidc_subject = 'open';
UPDATE app_user SET display_name = repeat('a', 64) WHERE oidc_subject = 'open';
SELECT pg_temp.refused($q$UPDATE app_user SET display_name = repeat('a', 65) WHERE oidc_subject = 'open'$q$);
SELECT pg_temp.refused($q$UPDATE app_user SET display_name = '123' WHERE oidc_subject = 'open'$q$);
SELECT pg_temp.refused($q$UPDATE app_user SET display_name = '' WHERE oidc_subject = 'open'$q$);
SELECT pg_temp.refused($q$UPDATE app_user SET display_name = NULL WHERE oidc_subject = 'open'$q$);

-- A sign-in is not an edit: it leaves updated_at, and so the ETag, alone. Any
-- other change moves it, also together with a sign-in.
INSERT INTO app_user (oidc_subject, email, onboarding_ends_at, updated_at)
  VALUES ('signin', 's@example.org', now() + interval '7 days', '2026-01-01');
UPDATE app_user SET last_auth_time = '2026-02-01' WHERE oidc_subject = 'signin';
DO $$ BEGIN
  ASSERT (SELECT updated_at = '2026-01-01' AND last_auth_time = '2026-02-01'
            FROM app_user WHERE oidc_subject = 'signin'), 'a sign-in moved updated_at';
END $$;
UPDATE app_user SET last_auth_time = '2026-03-01', email = 't@example.org' WHERE oidc_subject = 'signin';
DO $$ BEGIN
  ASSERT (SELECT updated_at = now() FROM app_user WHERE oidc_subject = 'signin'), 'an edit with a sign-in was missed';
END $$;
INSERT INTO app_user (oidc_subject, email, onboarding_ends_at, updated_at)
  VALUES ('edit', 'u@example.org', now() + interval '7 days', '2026-01-01');
UPDATE app_user SET meta = '{"a": 1}' WHERE oidc_subject = 'edit';
DO $$ BEGIN
  ASSERT (SELECT updated_at = now() FROM app_user WHERE oidc_subject = 'edit'), 'an edit was missed';
END $$;

-- Only a Notice of kind forum has a ref, and a retry of the forum adds nothing.
INSERT INTO notice (user_id, kind, text)
  SELECT id, unnest('{consent,run,account,incident}'::text[]), 't' FROM app_user WHERE oidc_subject = 'open';
INSERT INTO notice (user_id, kind, text, ref, idempotency_key)
  SELECT id, 'forum', 't', 'RPT-1', '00000000-0000-0000-0000-0000000000f1' FROM app_user WHERE oidc_subject = 'open';
SELECT pg_temp.refused($q$INSERT INTO notice (user_id, kind, text, ref, idempotency_key)
  SELECT id, 'forum', 't', 'RPT-1', '00000000-0000-0000-0000-0000000000f1' FROM app_user WHERE oidc_subject = 'open'$q$);
SELECT pg_temp.refused($q$INSERT INTO notice (user_id, kind, text)
  SELECT id, 'forum', 't' FROM app_user WHERE oidc_subject = 'open'$q$);
SELECT pg_temp.refused($q$INSERT INTO notice (user_id, kind, text, ref)
  SELECT id, 'run', 't', 'RPT-1' FROM app_user WHERE oidc_subject = 'open'$q$);
SELECT pg_temp.refused($q$INSERT INTO notice (user_id, kind, text, ref)
  SELECT id, 'other', 't', 'RPT-1' FROM app_user WHERE oidc_subject = 'open'$q$);

-- Consent is append-only.
INSERT INTO consent (user_id, notice_version, notice_sha256, purpose, action, source)
VALUES ('00000000-0000-0000-0000-000000000001', 'https://example.org/n', repeat('a', 64),
        'platform_use', 'grant', 'web');
SELECT pg_temp.refused($q$UPDATE consent SET action = 'withdraw'$q$);
SELECT pg_temp.refused($q$DELETE FROM consent$q$);
SELECT pg_temp.refused($q$TRUNCATE consent$q$);

-- Grants: scope shape, no delete.
SELECT pg_temp.refused($q$INSERT INTO role_grant (user_id, role_id, scope_type)
  SELECT '00000000-0000-0000-0000-000000000001', id, 'run' FROM role WHERE name = 'author'$q$);
INSERT INTO role_grant (user_id, role_id, scope_type)
  SELECT '00000000-0000-0000-0000-000000000001', id, 'platform' FROM role WHERE name = 'run_auditor';
SELECT pg_temp.refused($q$DELETE FROM role_grant$q$);

DO $$ BEGIN
  ASSERT (SELECT count(*) FROM role) >= 11, 'roles not seeded';
  ASSERT NOT has_table_privilege('commons_app', 'consent', 'UPDATE'), 'consent updatable';
  ASSERT NOT has_table_privilege('commons_app', 'role_grant', 'DELETE'), 'grant deletable';
  ASSERT has_table_privilege('commons_app', 'role_grant', 'UPDATE'), 'grant not updatable';
END $$;

ROLLBACK;
