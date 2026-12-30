-- Allow the forum service to check all seven staff permissions through
-- forum_permission_holders() so staff_note audience warnings work without 422.
-- Non-forum permissions (e.g. setting.update) remain refused.

-- migrate:up
SET LOCAL lock_timeout = '5s';

CREATE OR REPLACE FUNCTION forum_permission_holders(p_permission text, p_run uuid, p_course uuid, p_org uuid)
RETURNS TABLE (user_id uuid)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
  IF core_uid() IS NOT NULL THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  ELSIF (p_permission IN (
    'report.handle', 'run.write', 'grievance.handle',
    'note.create', 'note.read', 'post.moderate', 'infraction.record'
  )) IS NOT TRUE THEN
    RAISE EXCEPTION 'permission-not-allowed' USING ERRCODE = '22023';
  END IF;
  RETURN QUERY
    SELECT DISTINCT g.user_id
      FROM role_grant g
      JOIN role r     ON r.id = g.role_id
      JOIN app_user u ON u.id = g.user_id
     WHERE u.status = 'active'
       AND r.permissions ? p_permission
       AND g.valid_from <= now()
       AND (g.valid_to IS NULL OR g.valid_to > now())
       AND (g.scope_type = 'platform'
         OR (g.scope_type = 'run'    AND g.scope_id = p_run)
         OR (g.scope_type = 'course' AND g.scope_id = p_course)
         OR (g.scope_type = 'org'    AND g.scope_id = p_org))
     ORDER BY g.user_id;
END $$;

REVOKE ALL ON FUNCTION forum_permission_holders(text, uuid, uuid, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION forum_permission_holders(text, uuid, uuid, uuid) TO commons_app;

-- migrate:down
SET LOCAL lock_timeout = '5s';

CREATE OR REPLACE FUNCTION forum_permission_holders(p_permission text, p_run uuid, p_course uuid, p_org uuid)
RETURNS TABLE (user_id uuid)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
  IF core_uid() IS NOT NULL THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  ELSIF (p_permission IN ('report.handle', 'run.write', 'grievance.handle')) IS NOT TRUE THEN
    RAISE EXCEPTION 'permission-not-allowed' USING ERRCODE = '22023';
  END IF;
  RETURN QUERY
    SELECT DISTINCT g.user_id
      FROM role_grant g
      JOIN role r     ON r.id = g.role_id
      JOIN app_user u ON u.id = g.user_id
     WHERE u.status = 'active'
       AND r.permissions ? p_permission
       AND g.valid_from <= now()
       AND (g.valid_to IS NULL OR g.valid_to > now())
       AND (g.scope_type = 'platform'
         OR (g.scope_type = 'run'    AND g.scope_id = p_run)
         OR (g.scope_type = 'course' AND g.scope_id = p_course)
         OR (g.scope_type = 'org'    AND g.scope_id = p_org))
     ORDER BY g.user_id;
END $$;

REVOKE ALL ON FUNCTION forum_permission_holders(text, uuid, uuid, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION forum_permission_holders(text, uuid, uuid, uuid) TO commons_app;
