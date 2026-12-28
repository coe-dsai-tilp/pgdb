-- Whom the forum tells about a new report or grievance (docs/forum/data-model.md of this
-- repository, "For the worker"). The third call of the forum, next to those of
-- 20261226233000_user_reads_and_service_calls.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- The Users who hold this permission on this Run, Course or Org, or on the platform: those
-- for whom role_has() says yes. Any level may be NULL. As there, a grant covers its own
-- scope only, and the caller names the Course and Org of a Run.
--
-- The API checks the credential of the forum and sets no User, so a call made for a User
-- is refused. Only for the permissions that the forum writes to. Its credential must not
-- tell who has the other rights on the platform.
CREATE FUNCTION forum_permission_holders(p_permission text, p_run uuid, p_course uuid, p_org uuid)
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

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP FUNCTION forum_permission_holders(text, uuid, uuid, uuid);
