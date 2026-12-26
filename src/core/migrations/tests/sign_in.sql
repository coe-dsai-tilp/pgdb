-- Checks of the sign-in function. Run with ON_ERROR_STOP.
\o /dev/null
BEGIN;

-- As with the policies of rbac: with row-level security on and no policy, the
-- application sees no row and can add none.
ALTER TABLE app_user ENABLE ROW LEVEL SECURITY;
ALTER TABLE role_grant ENABLE ROW LEVEL SECURITY;
UPDATE platform_setting SET value = '"P3D"' WHERE key = 'onboarding_window';

SET LOCAL ROLE commons_app;

-- A caller's own tables are not used in place of the real ones.
CREATE TEMP TABLE role (id uuid, name text);
CREATE TEMP TABLE role_grant (id uuid, user_id uuid, role_id uuid, scope_type text);

DO $$
DECLARE
  first  public.app_user%ROWTYPE;
  again  public.app_user%ROWTYPE;
  n      int;
  bad    text;
BEGIN
  -- A new User without an email: no row, and nobody is signed in.
  FOREACH bad IN ARRAY ARRAY[NULL, '', '  '] LOOP
    SELECT count(*) INTO n FROM resolve_user_at_sign_in('sign-in-1', bad, 'Asha');
    ASSERT n = 0, 'a User was made without an email';
  END LOOP;
  ASSERT core_uid() IS NULL, 'commons.user_id was set without a User';

  -- No subject is an error.
  FOREACH bad IN ARRAY ARRAY[NULL, '', '  '] LOOP
    BEGIN
      PERFORM resolve_user_at_sign_in(bad, 'a@example.org', 'Asha');
    EXCEPTION WHEN invalid_parameter_value THEN
      CONTINUE;
    END;
    RAISE EXCEPTION 'the subject "%" was accepted', bad;
  END LOOP;

  SELECT * INTO first FROM resolve_user_at_sign_in('sign-in-1', 'a@example.org', 'Asha', '10.0.0.1', 'request-1');
  ASSERT first.oidc_subject = 'sign-in-1' AND first.email = 'a@example.org'
     AND first.display_name = 'Asha' AND first.status = 'active', 'the new User';
  ASSERT first.onboarding_ends_at = now() + interval '3 days', 'the on-boarding time is not the setting';
  ASSERT core_uid() = first.id, 'commons.user_id is not the new User';

  -- The second time: the same User, unchanged, and no email is needed.
  PERFORM set_config('commons.user_id', '', true);
  SELECT * INTO again FROM resolve_user_at_sign_in('sign-in-1', NULL, NULL);
  ASSERT again = first, 'the second sign-in changed the User';
  ASSERT core_uid() = first.id, 'commons.user_id is not the known User';
  PERFORM resolve_user_at_sign_in('sign-in-1', 'other@example.org', 'Other');
END $$;
RESET ROLE;

DO $$
DECLARE
  who public.app_user%ROWTYPE;
BEGIN
  SELECT * INTO STRICT who FROM public.app_user WHERE oidc_subject = 'sign-in-1';
  ASSERT who.email = 'a@example.org' AND who.display_name = 'Asha', 'a later sign-in changed the User';
  ASSERT (SELECT array_agg(r.name || ' ' || g.scope_type || ' ' || coalesce(g.granted_by::text, 'system'))
            FROM public.role_grant g JOIN public.role r ON r.id = g.role_id
           WHERE g.user_id = who.id) = ARRAY['run_auditor platform system'], 'the first role';
  ASSERT (SELECT array_agg(action || ' ' || object_type || ' ' || (actor_user_id IS NOT NULL)::text ORDER BY action)
            FROM public.audit_event
           WHERE request_id = 'request-1' AND client_ip = '10.0.0.1'
             AND (object_id = who.id OR detail ->> 'user' = who.id::text))
         = ARRAY['role.grant role_grant false', 'user.create user true'], 'the audit events';
  ASSERT (SELECT count(*) FROM public.audit_event
           WHERE object_id = who.id OR detail ->> 'user' = who.id::text) = 2, 'a later sign-in was audited as new';
  UPDATE public.app_user SET status = 'suspended' WHERE id = who.id;
END $$;

-- A suspended User is found, and the API sees that they are suspended.
SET LOCAL ROLE commons_app;
DO $$
BEGIN
  ASSERT (SELECT status FROM resolve_user_at_sign_in('sign-in-1', NULL, NULL)) = 'suspended', 'the status';
END $$;
RESET ROLE;

-- Only the application may call it.
DO $$
BEGIN
  ASSERT (SELECT array_agg(coalesce(r.rolname, 'PUBLIC')) FROM pg_proc p
           CROSS JOIN LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
            LEFT JOIN pg_roles r ON r.oid = a.grantee
           WHERE p.proname = 'resolve_user_at_sign_in' AND a.grantee <> p.proowner)
         = ARRAY['commons_app']::name[], 'who may call resolve_user_at_sign_in';
END $$;

ROLLBACK;
