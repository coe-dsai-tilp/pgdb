-- Finds the User of a sign-in, and makes the User the first time.
--
-- The row-level policies of the rbac repository show a caller only their own rows,
-- by commons.user_id. At sign-in that is not known yet, so the API cannot look the
-- User up, and cannot give a new User their first role. This function does only
-- that, with the rights of the schema owner. The caller cannot choose the role, its
-- scope or who gave it.
--
-- The API calls it only after it has checked the token. The database cannot check
-- a token, so it believes the subject it is given.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- Returns the User, whatever their status, so the API must still refuse a User who
-- is not active. The email and the name are used only for a new User. No row means
-- that the User would be new and there is no email.
--
-- It also sets commons.user_id until the end of the transaction. In any later
-- transaction the API sets it itself.
CREATE FUNCTION resolve_user_at_sign_in(
  p_subject      text,
  p_email        text,
  p_display_name text,
  p_client_ip    inet DEFAULT NULL,
  p_request_id   text DEFAULT NULL
) RETURNS SETOF app_user
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  -- Every User has this role on the platform (docs/api.md, flow 1).
  first_role CONSTANT text := 'run_auditor';
  found_user app_user%ROWTYPE;
  grant_id   uuid;
BEGIN
  IF p_subject IS NULL OR btrim(p_subject) = '' THEN
    RAISE EXCEPTION 'the subject is missing' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO found_user FROM app_user WHERE oidc_subject = p_subject;
  IF NOT FOUND THEN
    IF p_email IS NULL OR btrim(p_email) = '' THEN
      RETURN;
    END IF;

    INSERT INTO app_user (oidc_subject, email, display_name, onboarding_ends_at)
    VALUES (p_subject, p_email, p_display_name, now() + coalesce(
      (SELECT (value #>> '{}')::interval FROM platform_setting WHERE key = 'onboarding_window'),
      interval 'P7D'))
    ON CONFLICT (oidc_subject) DO NOTHING
    RETURNING * INTO found_user;

    IF FOUND THEN
      INSERT INTO role_grant (user_id, role_id, scope_type)
      SELECT found_user.id, id, 'platform' FROM role WHERE name = first_role
      RETURNING id INTO grant_id;
      IF grant_id IS NULL THEN
        RAISE EXCEPTION 'the role % is missing', first_role USING ERRCODE = '23503';
      END IF;

      INSERT INTO audit_event (actor_user_id, action, object_type, object_id, client_ip, request_id, detail)
      VALUES
        (found_user.id, 'user.create', 'user', found_user.id, p_client_ip, p_request_id, '{}'),
        (NULL, 'role.grant', 'role_grant', grant_id, p_client_ip, p_request_id,
         jsonb_build_object('role', first_role, 'scope_type', 'platform', 'user', found_user.id));
    ELSE
      -- Another first call of the same User was quicker, and made everything.
      SELECT * INTO found_user FROM app_user WHERE oidc_subject = p_subject;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'the User was made at the same time, try again' USING ERRCODE = '40001';
      END IF;
    END IF;
  END IF;

  PERFORM set_config('commons.user_id', found_user.id::text, true);
  RETURN NEXT found_user;
END $$;

REVOKE ALL ON FUNCTION resolve_user_at_sign_in(text, text, text, inet, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION resolve_user_at_sign_in(text, text, text, inet, text) TO commons_app;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP FUNCTION resolve_user_at_sign_in(text, text, text, inet, text);
