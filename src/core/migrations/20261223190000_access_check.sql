-- The permission check, and the role of the background jobs. Both come from the
-- rbac repository (20261221000500_access_check, and parts of
-- 20261221000100_runtime_roles and 20261221000700_db_grants).
--
-- docs/api-internal.md: Core checks each permission with the stored function
-- access_check(user, permission, scope_chain). Code asks for a permission on a
-- resource, never for a role name.
--
-- The functions that read grants run with the rights of the schema owner. So
-- they work for a caller who may not read role_grant, and row-level policies can
-- call them without recursing. Their search_path names pg_temp last. Left out, it
-- is searched first, and a caller could put a temporary table named role_grant in
-- place of the real one.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- The background jobs. It may call the functions below. Its rights on tables come
-- with the row-level policies.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'commons_worker') THEN
    CREATE ROLE commons_worker NOLOGIN;
  END IF;
END $$;
GRANT USAGE ON SCHEMA public TO commons_worker;

-- The caller of this transaction, for the row-level policies. The API sets it with
-- set_config('commons.user_id', value, true). Unset means nobody.
CREATE FUNCTION core_uid() RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT nullif(current_setting('commons.user_id', true), '')::uuid
$$;

-- Does this User hold this permission on this Run, Course or Org, or on the
-- platform? A grant covers its own scope only, and the caller names the Course and
-- Org of a Run. A User who is not active holds nothing.
CREATE FUNCTION role_has(p_user uuid, p_permission text, p_run uuid, p_course uuid, p_org uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT EXISTS (
    SELECT 1
      FROM role_grant g
      JOIN role r     ON r.id = g.role_id
      JOIN app_user u ON u.id = g.user_id
     WHERE g.user_id = p_user
       AND u.status = 'active'
       AND r.permissions ? p_permission
       AND g.valid_from <= now()
       AND (g.valid_to IS NULL OR g.valid_to > now())
       AND (g.scope_type = 'platform'
         OR (g.scope_type = 'run'    AND p_run    IS NOT NULL AND g.scope_id = p_run)
         OR (g.scope_type = 'course' AND p_course IS NOT NULL AND g.scope_id = p_course)
         OR (g.scope_type = 'org'    AND p_org    IS NOT NULL AND g.scope_id = p_org))
  )
$$;

-- The same question for a Run, with its Course and Org looked up. For policies on
-- rows that carry only a run_id.
CREATE FUNCTION run_scope_has(p_user uuid, p_permission text, p_run uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT EXISTS (
    SELECT 1
      FROM run r
      JOIN course c ON c.id = r.course_id
     WHERE r.id = p_run
       AND role_has(p_user, p_permission, r.id, c.id, r.org_id)
  )
$$;

-- The chain is a JSON array. A level that does not apply is left out, and is not
-- looked up: a Course grant counts only if the chain names the Course. A platform
-- grant always counts, also when the chain does not name the platform. The chain is
-- trusted, so the caller must build it from Core's own rows.
--   [{"type":"run","id":"..."},{"type":"course","id":"..."},{"type":"org","id":"..."},{"type":"platform"}]
CREATE FUNCTION access_check(p_user uuid, p_permission text, p_chain jsonb)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT role_has(
    p_user,
    p_permission,
    (SELECT (e ->> 'id')::uuid FROM jsonb_array_elements(p_chain) e WHERE e ->> 'type' = 'run'    LIMIT 1),
    (SELECT (e ->> 'id')::uuid FROM jsonb_array_elements(p_chain) e WHERE e ->> 'type' = 'course' LIMIT 1),
    (SELECT (e ->> 'id')::uuid FROM jsonb_array_elements(p_chain) e WHERE e ->> 'type' = 'org'    LIMIT 1)
  )
$$;

-- For GET /users/me/permissions (docs/api-internal.md): every permission the User
-- holds, with the scope of the grant that gives it. A User who is not active gets
-- no rows. It answers for any User, so the caller decides whom it may ask about.
CREATE FUNCTION user_permissions(p_user uuid, p_names text[] DEFAULT NULL)
RETURNS TABLE (permission text, scope_type text, scope_id uuid)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT DISTINCT p.permission, g.scope_type, g.scope_id
    FROM role_grant g
    JOIN role r     ON r.id = g.role_id
    JOIN app_user u ON u.id = g.user_id
   CROSS JOIN LATERAL jsonb_array_elements_text(r.permissions) AS p (permission)
   WHERE g.user_id = p_user
     AND u.status = 'active'
     AND g.valid_from <= now()
     AND (g.valid_to IS NULL OR g.valid_to > now())
     AND (p_names IS NULL OR p.permission = ANY (p_names))
$$;

-- Only the two roles of Core may call them.
REVOKE ALL ON FUNCTION core_uid() FROM PUBLIC;
REVOKE ALL ON FUNCTION role_has(uuid, text, uuid, uuid, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION run_scope_has(uuid, text, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION access_check(uuid, text, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION user_permissions(uuid, text[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION core_uid() TO commons_app, commons_worker;
GRANT EXECUTE ON FUNCTION role_has(uuid, text, uuid, uuid, uuid) TO commons_app, commons_worker;
GRANT EXECUTE ON FUNCTION run_scope_has(uuid, text, uuid) TO commons_app, commons_worker;
GRANT EXECUTE ON FUNCTION access_check(uuid, text, jsonb) TO commons_app, commons_worker;
GRANT EXECUTE ON FUNCTION user_permissions(uuid, text[]) TO commons_app, commons_worker;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP FUNCTION user_permissions(uuid, text[]);
DROP FUNCTION access_check(uuid, text, jsonb);
DROP FUNCTION run_scope_has(uuid, text, uuid);
DROP FUNCTION role_has(uuid, text, uuid, uuid, uuid);
DROP FUNCTION core_uid();
REVOKE USAGE ON SCHEMA public FROM commons_worker;
-- The commons_worker role is cluster-wide and may be shared, so it stays.
