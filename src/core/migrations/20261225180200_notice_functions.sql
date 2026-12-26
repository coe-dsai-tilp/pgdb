-- Reading a Notice, and the Notices that a call writes itself (docs/api.md, section
-- 3). The rights in the rbac repository let the API read Notices but not write them.
--
-- There is no function that writes any Notice to anyone. Each one here has a fixed
-- kind and fixed receivers. Notices for the learners of a Run or for every User are
-- for the Job notice.fanout, and those of the forum are not covered yet.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- Marks a Notice of the caller as read. The first time counts. False if the caller
-- has no such Notice. A suspended User may read theirs, so this does not ask for an
-- active one.
CREATE FUNCTION mark_notice_read(p_notice uuid) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
  UPDATE notice SET read_at = coalesce(read_at, now()) WHERE id = p_notice AND user_id = core_uid();
  RETURN FOUND;
END $$;

-- Tells a User that an admin changed their account. For those who may suspend a
-- User or correct their identity.
CREATE FUNCTION notify_account(p_user uuid, p_text text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  me uuid := caller_ready();
BEGIN
  IF NOT (role_has(me, 'user.suspend', NULL, NULL, NULL)
       OR role_has(me, 'user.correct_identity', NULL, NULL, NULL)) THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  INSERT INTO notice (user_id, kind, text) VALUES (p_user, 'account', p_text);
END $$;

-- Tells the authors of a Run that it was rejected. For those who may reject it.
CREATE FUNCTION notify_run_authors(p_run uuid, p_text text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  me uuid := caller_ready();
BEGIN
  IF NOT run_scope_has(me, 'run.reject', p_run) THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  INSERT INTO notice (user_id, kind, text)
  SELECT DISTINCT g.user_id, 'run', p_text
    FROM run ru
    JOIN role_grant g ON (g.scope_type = 'run' AND g.scope_id = ru.id)
                      OR (g.scope_type = 'course' AND g.scope_id = ru.course_id)
                      OR (g.scope_type = 'org' AND g.scope_id = ru.org_id)
    JOIN role ro ON ro.id = g.role_id AND ro.name = 'author'
   WHERE ru.id = p_run
     AND g.valid_from <= now() AND (g.valid_to IS NULL OR g.valid_to > now());
END $$;

REVOKE ALL ON FUNCTION mark_notice_read(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION notify_account(uuid, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION notify_run_authors(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION mark_notice_read(uuid) TO commons_app;
GRANT EXECUTE ON FUNCTION notify_account(uuid, text) TO commons_app;
GRANT EXECUTE ON FUNCTION notify_run_authors(uuid, text) TO commons_app;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP FUNCTION notify_run_authors(uuid, text);
DROP FUNCTION notify_account(uuid, text);
DROP FUNCTION mark_notice_read(uuid);
