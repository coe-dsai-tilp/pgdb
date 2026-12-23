-- Create the first platform admin, if no active one exists. Safe to re-run.
-- See docs/conduct-migrations.md, First platform admin.
--   psql "$DATABASE_URL" -v oidc_subject=... -v email=... -f platform_admin.sql
\set ON_ERROR_STOP on

BEGIN;
SELECT pg_advisory_xact_lock(hashtext('commons.bootstrap.platform_admin'));

CREATE TEMP TABLE needed ON COMMIT DROP AS
SELECT 1 AS yes WHERE NOT EXISTS (
  SELECT 1 FROM role_grant g
    JOIN role r ON r.id = g.role_id
    JOIN app_user u ON u.id = g.user_id
  WHERE r.name = 'platform_admin' AND g.scope_type = 'platform' AND u.status = 'active'
    AND g.valid_from <= now() AND (g.valid_to IS NULL OR g.valid_to > now()));

WITH made AS (
  INSERT INTO app_user (oidc_subject, email, onboarding_ends_at)
  SELECT :'oidc_subject', :'email', now() + (s.value #>> '{}')::interval
  FROM needed, platform_setting s WHERE s.key = 'onboarding_window'
  ON CONFLICT (oidc_subject) DO NOTHING
  RETURNING id
)
INSERT INTO audit_event (action, object_type, object_id, detail)
SELECT 'user.create', 'user', id, '{"source": "bootstrap"}' FROM made;

-- run_auditor too, because the first sign-in finds the User already there.
WITH granted AS (
  INSERT INTO role_grant (user_id, role_id, scope_type)
  SELECT u.id, r.id, 'platform'
  FROM needed, app_user u, role r
  WHERE u.oidc_subject = :'oidc_subject' AND u.status = 'active'
    AND r.name IN ('platform_admin', 'run_auditor')
    AND NOT EXISTS (
      SELECT 1 FROM role_grant g
      WHERE g.user_id = u.id AND g.role_id = r.id AND g.scope_type = 'platform'
        AND (g.valid_to IS NULL OR g.valid_to > now()))
  RETURNING id
)
INSERT INTO audit_event (action, object_type, object_id, detail)
SELECT 'role.grant', 'role_grant', id, '{"source": "bootstrap"}' FROM granted;

COMMIT;
