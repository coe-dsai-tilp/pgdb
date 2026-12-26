-- Reading other Users, and the calls the forum makes (docs/api.md, section 5.1, and
-- docs/api-internal.md, section 4).
--
-- The row-level policies of the rbac repository show a User to themselves and to who
-- holds user.read on the platform. So staff of an Org cannot read its members, nobody
-- can find the person to give a role to, and a service, which is not a User, sees
-- nobody. These functions follow the rules of docs/api.md instead, and return only
-- what the call answers with.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- For the functions below only. Does the caller hold user.read over this User: on the
-- platform, or at an Org where the User has an active grant, on the Org itself or on
-- one of its Courses or Runs?
CREATE FUNCTION may_read_user(p_user uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path = pg_catalog, public, pg_temp AS $$
  SELECT role_has(core_uid(), 'user.read', NULL, NULL, NULL) OR EXISTS (
    SELECT 1 FROM role_grant m
      LEFT JOIN run r ON m.scope_type = 'run' AND r.id = m.scope_id
      LEFT JOIN course c ON c.id = CASE m.scope_type WHEN 'course' THEN m.scope_id ELSE r.course_id END
     WHERE m.user_id = p_user
       AND m.scope_type IN ('org', 'course', 'run')
       AND m.valid_from <= now() AND (m.valid_to IS NULL OR m.valid_to > now())
       AND role_has(core_uid(), 'user.read', NULL, NULL,
                    CASE m.scope_type WHEN 'org' THEN m.scope_id ELSE c.org_id END))
$$;

-- A User, for who holds user.read over them, or no row. An erased User has no personal
-- data and no Org any more, so whoever holds user.read at some Org gets the row, and
-- can be told that the User was erased.
CREATE FUNCTION read_user(p_user uuid) RETURNS SETOF app_user
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
  SELECT u.* FROM app_user u
   WHERE u.id = p_user
     AND (may_read_user(u.id) OR (u.status = 'erased' AND EXISTS (
       SELECT 1 FROM role_grant g
        WHERE g.user_id = core_uid() AND g.scope_type = 'org'
          AND role_has(core_uid(), 'user.read', NULL, NULL, g.scope_id))))
$$;

-- Names for several Users: those the caller holds user.read over, the caller, and those
-- named in a grant the caller may read. Only the first come with the legal name.
CREATE FUNCTION lookup_users(p_ids uuid[]) RETURNS TABLE (id uuid, display_name text, legal_name text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
  SELECT u.id, u.display_name, CASE WHEN m.may THEN u.legal_name END
    FROM app_user u
   CROSS JOIN LATERAL (SELECT may_read_user(u.id) AS may) m
   WHERE u.id = ANY (p_ids)
     AND (m.may OR u.id = core_uid() OR EXISTS (
       SELECT 1 FROM role_grant g
         LEFT JOIN run r ON g.scope_type = 'run' AND r.id = g.scope_id
         LEFT JOIN course c ON c.id = CASE g.scope_type WHEN 'course' THEN g.scope_id ELSE r.course_id END
        WHERE g.user_id = u.id
          AND role_has(core_uid(), 'role.read', r.id, c.id,
                       CASE g.scope_type WHEN 'org' THEN g.scope_id ELSE c.org_id END)))
$$;

-- The User with this exact email, ignoring case. For who holds user.read, or may give
-- some role, at any scope.
CREATE FUNCTION find_user_by_email(p_email text) RETURNS TABLE (id uuid, legal_name text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM user_permissions(core_uid()) p
                  WHERE p.permission = 'user.read' OR p.permission LIKE 'role.grant:%') THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY SELECT u.id, u.legal_name FROM app_user u
                WHERE lower(u.email) = lower(p_email) AND u.status <> 'erased';
END $$;

-- Tells every User that a privacy notice changed. For who may change the settings. The
-- Job notice.fanout is to do this, once there is a worker.
CREATE FUNCTION notify_consent_change(p_text text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
  IF NOT role_has(caller_ready(), 'setting.update', NULL, NULL, NULL) THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  INSERT INTO notice (user_id, kind, text)
  SELECT u.id, 'consent', p_text FROM app_user u WHERE u.status <> 'erased';
END $$;

-- The two calls of the forum. The API checks its credential, which the database cannot,
-- and sets no User. So a call made for a User is refused, and can never end up here.

-- The display names of up to 100 Users, and nothing else about them.
CREATE FUNCTION forum_display_names(p_ids uuid[]) RETURNS TABLE (id uuid, display_name text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
  IF core_uid() IS NOT NULL THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  ELSIF cardinality(p_ids) > 100 THEN
    RAISE EXCEPTION 'too-many-ids' USING ERRCODE = '22023';
  END IF;
  RETURN QUERY SELECT u.id, u.display_name FROM app_user u WHERE u.id = ANY (p_ids);
END $$;

-- A Notice of kind forum. The same key again gives the Notice that is there, which may
-- be of another User or ref: the caller compares them.
CREATE FUNCTION notify_forum(p_user uuid, p_text text, p_ref text, p_key uuid)
RETURNS TABLE (id uuid, user_id uuid, ref text, created_at timestamptz, read_at timestamptz, is_new boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
  IF core_uid() IS NOT NULL THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  ELSIF p_key IS NULL THEN
    RAISE EXCEPTION 'key-required' USING ERRCODE = '22023';
  ELSIF NOT EXISTS (SELECT 1 FROM app_user u WHERE u.id = p_user AND u.status <> 'erased') THEN
    RAISE EXCEPTION 'not-found' USING ERRCODE = 'P0002';
  END IF;
  RETURN QUERY
    INSERT INTO notice AS n (user_id, kind, text, ref, idempotency_key)
    VALUES (p_user, 'forum', p_text, p_ref, p_key)
    ON CONFLICT ON CONSTRAINT notice_idempotency_key_key DO NOTHING
    RETURNING n.id, n.user_id, n.ref, n.created_at, n.read_at, true;
  IF NOT FOUND THEN
    RETURN QUERY SELECT n.id, n.user_id, n.ref, n.created_at, n.read_at, false
                   FROM notice n WHERE n.idempotency_key = p_key;
  END IF;
END $$;

REVOKE ALL ON FUNCTION may_read_user(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION read_user(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION lookup_users(uuid[]) FROM PUBLIC;
REVOKE ALL ON FUNCTION find_user_by_email(text) FROM PUBLIC;
REVOKE ALL ON FUNCTION notify_consent_change(text) FROM PUBLIC;
REVOKE ALL ON FUNCTION forum_display_names(uuid[]) FROM PUBLIC;
REVOKE ALL ON FUNCTION notify_forum(uuid, text, text, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION read_user(uuid) TO commons_app;
GRANT EXECUTE ON FUNCTION lookup_users(uuid[]) TO commons_app;
GRANT EXECUTE ON FUNCTION find_user_by_email(text) TO commons_app;
GRANT EXECUTE ON FUNCTION notify_consent_change(text) TO commons_app;
GRANT EXECUTE ON FUNCTION forum_display_names(uuid[]) TO commons_app;
GRANT EXECUTE ON FUNCTION notify_forum(uuid, text, text, uuid) TO commons_app;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP FUNCTION notify_forum(uuid, text, text, uuid);
DROP FUNCTION forum_display_names(uuid[]);
DROP FUNCTION notify_consent_change(text);
DROP FUNCTION find_user_by_email(text);
DROP FUNCTION lookup_users(uuid[]);
DROP FUNCTION read_user(uuid);
DROP FUNCTION may_read_user(uuid);
