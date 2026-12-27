-- Checks of the function that refreshes is_minor when a User turns 18.
-- Run with ON_ERROR_STOP.
\o /dev/null
BEGIN;

-- The age is 18 years and this many days. Everyone was a minor when last written.
CREATE TEMP TABLE want (name text PRIMARY KEY, days int, status text, was boolean, after boolean);
INSERT INTO want VALUES
  ('18 today',        0,    'active',          true,  false),
  ('18 last week',    7,    'active',          true,  false),
  ('suspended',       7,    'suspended',       true,  false),
  ('erasure pending', 7,    'erasure_pending', true,  false),
  ('18 tomorrow',    -1,    'active',          true,  true),
  ('a child',        -2000, 'active',          true,  true),
  ('an adult',        5000, 'active',          false, false),
  ('no birth date',   NULL, 'active',          NULL,  NULL),
  ('erased',          NULL, 'erased',          NULL,  NULL);
-- Without the triggers, so that is_minor can be out of date. The identity is locked,
-- as it is for a real User by then.
SET LOCAL session_replication_role = replica;
INSERT INTO app_user (oidc_subject, email, display_name, status, date_of_birth, is_minor,
                      onboarding_ends_at, identity_locked_at, updated_at)
  SELECT 'minor ' || name, CASE WHEN status <> 'erased' THEN 'minor@example.org' END,
         CASE status WHEN 'erased' THEN 'erased user' ELSE 'Curious Koel' END, status,
         ((now() AT TIME ZONE 'Asia/Kolkata')::date - interval '18 years')::date - days, was,
         now() - interval '1 year', now() - interval '1 year', now() - interval '1 year'
    FROM want;
SET LOCAL session_replication_role = origin;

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
END $$;

-- Only the worker may call it.
SET LOCAL ROLE commons_app;
SELECT pg_temp.is_same('the application', pg_temp.try('SELECT refresh_is_minor()'), 'forbidden');
RESET ROLE;
SELECT pg_temp.is_same('who may call', (
  SELECT string_agg(coalesce(r.rolname, 'PUBLIC'), ' ') FROM pg_proc p
   CROSS JOIN LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
    LEFT JOIN pg_roles r ON r.oid = a.grantee
   WHERE p.oid = 'refresh_is_minor()'::regprocedure AND a.grantee <> p.proowner), 'commons_worker');

SET LOCAL ROLE commons_worker;
SELECT pg_temp.is_same('first call', refresh_is_minor()::text, '4');
SELECT pg_temp.is_same('one call more', refresh_is_minor()::text, '0');
RESET ROLE;

SELECT pg_temp.is_same(w.name, u.is_minor::text, w.after::text)
  FROM want w JOIN app_user u ON u.oidc_subject = 'minor ' || w.name;
-- The others are not written at all.
SELECT pg_temp.is_same('written',
  (SELECT string_agg(oidc_subject, ', ' ORDER BY oidc_subject COLLATE "C") FROM app_user
    WHERE oidc_subject LIKE 'minor %' AND updated_at = now()),
  'minor 18 last week, minor 18 today, minor erasure pending, minor suspended');

ROLLBACK;
