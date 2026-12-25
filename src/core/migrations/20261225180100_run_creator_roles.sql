-- The creator of a Run gets author and course_moderator on it (docs/api.md, section
-- 5.4). The row-level policies of the rbac repository do not let them give
-- themselves a role, so the API calls this after it has made the Run, in the same
-- transaction.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- Works once for a Run: it must be a draft on which nobody has ever had a role. The
-- caller needs run.create on its Course or Org. Refusals are as in
-- 20261225180000_enrolment_functions.
CREATE FUNCTION grant_run_creator(p_run uuid, p_client_ip inet DEFAULT NULL, p_request_id text DEFAULT NULL)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  me uuid := caller_ready();
  r  run%ROWTYPE;
  n  int;
BEGIN
  SELECT * INTO r FROM run WHERE id = p_run FOR NO KEY UPDATE;
  IF NOT FOUND OR NOT role_has(me, 'run.create', NULL, r.course_id, r.org_id) THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  IF r.status <> 'draft'
     OR EXISTS (SELECT 1 FROM role_grant g WHERE g.scope_type = 'run' AND g.scope_id = r.id) THEN
    RAISE EXCEPTION 'invalid-transition' USING ERRCODE = '23514';
  END IF;

  WITH given AS (
    INSERT INTO role_grant (user_id, role_id, scope_type, scope_id, granted_by)
    SELECT me, ro.id, 'run', r.id, me FROM role ro WHERE ro.name IN ('author', 'course_moderator')
    RETURNING id, role_id)
  INSERT INTO audit_event (actor_user_id, action, object_type, object_id, org_id, run_id, client_ip, request_id, detail)
  SELECT me, 'role.grant', 'role_grant', given.id, r.org_id, r.id, p_client_ip, p_request_id,
         jsonb_build_object('role', ro.name, 'scope_type', 'run', 'user', me, 'reason', 'run creator')
    FROM given JOIN role ro ON ro.id = given.role_id;
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 2 THEN
    RAISE EXCEPTION 'a role of the creator is missing' USING ERRCODE = '23503';
  END IF;
END $$;

REVOKE ALL ON FUNCTION grant_run_creator(uuid, inet, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION grant_run_creator(uuid, inet, text) TO commons_app;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP FUNCTION grant_run_creator(uuid, inet, text);
