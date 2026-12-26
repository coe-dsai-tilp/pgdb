-- Enrolling, withdrawing, and adding or removing a learner (docs/api.md, flow 4).
--
-- The row-level policies of the rbac repository stop the API from doing these as
-- the caller. A learner may not give themselves the learner role or end it, and
-- sees only their own Enrolment, so cannot count the seats. A moderator of the
-- Course may not grant on its Runs. So each function runs with the rights of the
-- schema owner, takes the caller from commons.user_id, and checks for itself
-- whether they may. An Enrolment, its learner grant and the audit events are
-- written together.
--
-- A refusal is an error whose message is the name of the problem in docs/api.md,
-- for example run-full. The SQLSTATE is 42501 for forbidden, P0002 for not-found,
-- and 23514 for the others.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- The caller, if they are active and their on-boarding is finished.
CREATE FUNCTION caller_ready() RETURNS uuid
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  who app_user%ROWTYPE;
BEGIN
  SELECT * INTO who FROM app_user WHERE id = core_uid();
  IF NOT FOUND THEN
    RAISE EXCEPTION 'unauthenticated' USING ERRCODE = '42501';
  ELSIF who.status <> 'active' THEN
    RAISE EXCEPTION 'user-suspended' USING ERRCODE = '42501';
  ELSIF who.onboarding_finished_at IS NULL THEN
    RAISE EXCEPTION 'onboarding-required' USING ERRCODE = '42501';
  END IF;
  RETURN who.id;
END $$;

-- For the functions below only. Makes or reactivates the Enrolment and gives the
-- learner role. The caller of this function has locked the Run and checked the rest.
CREATE FUNCTION learner_add(
  p_user uuid, p_run run, p_source text, p_valid_from timestamptz, p_valid_to timestamptz,
  p_client_ip inet, p_request_id text
) RETURNS TABLE (enrolment_id uuid, grant_id uuid, reactivated boolean)
LANGUAGE plpgsql SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  old_status text;
BEGIN
  SELECT e.id, e.status INTO enrolment_id, old_status
    FROM enrolment e WHERE e.user_id = p_user AND e.run_id = p_run.id FOR UPDATE;
  reactivated := FOUND;
  IF reactivated AND old_status NOT IN ('withdrawn', 'removed') THEN
    RAISE EXCEPTION 'already-enrolled' USING ERRCODE = '23514', DETAIL = enrolment_id::text;
  END IF;

  IF reactivated THEN
    UPDATE enrolment e
       SET status = 'enrolled', enrolled_at = now(), joined_rev = p_run.current_rev, source = p_source
     WHERE e.id = enrolment_id;
  ELSE
    INSERT INTO enrolment (user_id, run_id, joined_rev, status, source)
    VALUES (p_user, p_run.id, p_run.current_rev, 'enrolled', p_source)
    RETURNING id INTO enrolment_id;
  END IF;

  INSERT INTO role_grant (user_id, role_id, scope_type, scope_id, valid_from, valid_to, granted_by)
  SELECT p_user, r.id, 'run', p_run.id, p_valid_from, p_valid_to, core_uid()
    FROM role r WHERE r.name = 'learner'
  RETURNING id INTO STRICT grant_id;

  INSERT INTO audit_event (actor_user_id, action, object_type, object_id, org_id, run_id, client_ip, request_id, detail)
  VALUES
    (core_uid(), CASE WHEN reactivated THEN 'enrolment.reactivate' ELSE 'enrolment.create' END,
     'enrolment', enrolment_id, p_run.org_id, p_run.id, p_client_ip, p_request_id,
     jsonb_build_object('source', p_source)),
    (core_uid(), 'role.grant', 'role_grant', grant_id, p_run.org_id, p_run.id, p_client_ip, p_request_id,
     jsonb_build_object('role', 'learner', 'scope_type', 'run', 'user', p_user));
  RETURN NEXT;
END $$;

-- For the functions below only. Ends every learner grant of the User in the Run
-- that has not ended.
CREATE FUNCTION learner_end(p_user uuid, p_run uuid, p_org uuid, p_reason text, p_client_ip inet, p_request_id text)
RETURNS void
LANGUAGE sql SET search_path = pg_catalog, public, pg_temp AS $$
  WITH ended AS (
    UPDATE role_grant g SET valid_to = greatest(now(), g.valid_from)
      FROM role r
     WHERE r.id = g.role_id AND r.name = 'learner'
       AND g.user_id = p_user AND g.scope_type = 'run' AND g.scope_id = p_run
       AND (g.valid_to IS NULL OR g.valid_to > now())
    RETURNING g.id)
  INSERT INTO audit_event (actor_user_id, action, object_type, object_id, org_id, run_id, client_ip, request_id, detail)
  SELECT core_uid(), 'role.revoke', 'role_grant', id, p_org, p_run, p_client_ip, p_request_id,
         jsonb_build_object('role', 'learner', 'reason', p_reason)
    FROM ended
$$;

-- The caller enrols in a Run. The API checks first whether the caller may see it.
CREATE FUNCTION enrol_self(p_run uuid, p_client_ip inet DEFAULT NULL, p_request_id text DEFAULT NULL)
RETURNS TABLE (enrolment_id uuid, reactivated boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  me    uuid := caller_ready();
  r     run%ROWTYPE;
  taken bigint;
BEGIN
  -- The lock makes the callers of one Run wait for each other, so that two of them
  -- cannot take the last seat.
  SELECT * INTO r FROM run WHERE id = p_run FOR NO KEY UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'not-found' USING ERRCODE = 'P0002';
  END IF;
  IF (r.status IN ('scheduled', 'enrolling', 'running')
      AND r.enrol_opens_at <= clock_timestamp() AND clock_timestamp() < r.enrol_closes_at) IS NOT TRUE THEN
    RAISE EXCEPTION 'enrolment-closed' USING ERRCODE = '23514';
  END IF;

  -- A learner who has a seat hears that, also when the Run is full.
  IF r.capacity IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM enrolment e WHERE e.run_id = r.id AND e.user_id = me
                        AND e.status NOT IN ('withdrawn', 'removed')) THEN
    SELECT count(*) INTO taken FROM enrolment e
     WHERE e.run_id = r.id AND e.status NOT IN ('withdrawn', 'removed');
    IF taken >= r.capacity THEN
      RAISE EXCEPTION 'run-full' USING ERRCODE = '23514';
    END IF;
  END IF;

  RETURN QUERY SELECT a.enrolment_id, a.reactivated
    FROM learner_add(me, r, 'self', now(), NULL, p_client_ip, p_request_id) a;
END $$;

-- The caller leaves a Run. Progress stays.
CREATE FUNCTION withdraw_self(p_enrolment uuid, p_client_ip inet DEFAULT NULL, p_request_id text DEFAULT NULL)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  me  uuid := caller_ready();
  e   enrolment%ROWTYPE;
  org uuid;
BEGIN
  SELECT * INTO e FROM enrolment WHERE id = p_enrolment AND user_id = me FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'not-found' USING ERRCODE = 'P0002';
  ELSIF e.status NOT IN ('enrolled', 'completed') THEN
    RAISE EXCEPTION 'invalid-transition' USING ERRCODE = '23514';
  END IF;
  SELECT org_id INTO org FROM run WHERE id = e.run_id;

  UPDATE enrolment SET status = 'withdrawn' WHERE id = e.id;
  INSERT INTO audit_event (actor_user_id, action, object_type, object_id, org_id, run_id, client_ip, request_id, detail)
  VALUES (me, 'enrolment.withdraw', 'enrolment', e.id, org, e.run_id, p_client_ip, p_request_id,
          jsonb_build_object('from', e.status));
  PERFORM learner_end(me, e.run_id, org, 'withdrawn', p_client_ip, p_request_id);
END $$;

-- Staff add a learner. The window and the seats do not count here. The caller needs
-- role.grant:learner on the Run, its Course or its Org.
CREATE FUNCTION grant_run_learner(
  p_user uuid, p_run uuid, p_valid_from timestamptz DEFAULT NULL, p_valid_to timestamptz DEFAULT NULL,
  p_client_ip inet DEFAULT NULL, p_request_id text DEFAULT NULL
) RETURNS TABLE (grant_id uuid, enrolment_id uuid, reactivated boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  me uuid := caller_ready();
  r  run%ROWTYPE;
BEGIN
  IF NOT run_scope_has(me, 'role.grant:learner', p_run) THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO r FROM run WHERE id = p_run FOR NO KEY UPDATE;

  -- docs/api.md refuses a User who is suspended or not on-boarded.
  IF NOT EXISTS (SELECT 1 FROM app_user u WHERE u.id = p_user AND u.status = 'active'
                    AND u.onboarding_finished_at IS NOT NULL) THEN
    RAISE EXCEPTION 'user-not-ready' USING ERRCODE = '23514';
  END IF;

  RETURN QUERY SELECT a.grant_id, a.enrolment_id, a.reactivated
    FROM learner_add(p_user, r, 'admin', coalesce(p_valid_from, now()), p_valid_to, p_client_ip, p_request_id) a;
END $$;

-- Staff remove a learner, by the learner grant. The Enrolment ends with it. Without
-- the permission, the caller hears that there is no such grant.
CREATE FUNCTION end_run_learner(p_grant uuid, p_reason text, p_client_ip inet DEFAULT NULL, p_request_id text DEFAULT NULL)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  me  uuid := caller_ready();
  g   role_grant%ROWTYPE;
  e   enrolment%ROWTYPE;
  org uuid;
BEGIN
  IF p_reason IS NULL OR btrim(p_reason) = '' THEN
    RAISE EXCEPTION 'the reason is missing' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO g FROM role_grant
   WHERE id = p_grant AND scope_type = 'run' AND role_id = (SELECT id FROM role WHERE name = 'learner');
  IF NOT FOUND OR NOT run_scope_has(me, 'role.grant:learner', g.scope_id) THEN
    RAISE EXCEPTION 'not-found' USING ERRCODE = 'P0002';
  END IF;

  -- The Enrolment is locked before the grant, as when the learner withdraws.
  SELECT * INTO e FROM enrolment WHERE user_id = g.user_id AND run_id = g.scope_id FOR UPDATE;
  SELECT * INTO g FROM role_grant WHERE id = p_grant FOR UPDATE;
  IF g.valid_to <= now() THEN
    RAISE EXCEPTION 'invalid-transition' USING ERRCODE = '23514';
  END IF;
  SELECT org_id INTO org FROM run WHERE id = g.scope_id;

  IF e.status IN ('enrolled', 'completed') THEN
    UPDATE enrolment SET status = 'removed' WHERE id = e.id;
    INSERT INTO audit_event (actor_user_id, action, object_type, object_id, org_id, run_id, client_ip, request_id, detail)
    VALUES (me, 'enrolment.remove', 'enrolment', e.id, org, e.run_id, p_client_ip, p_request_id,
            jsonb_build_object('from', e.status, 'reason', p_reason));
  END IF;
  PERFORM learner_end(g.user_id, g.scope_id, org, p_reason, p_client_ip, p_request_id);
END $$;

REVOKE ALL ON FUNCTION caller_ready() FROM PUBLIC;
REVOKE ALL ON FUNCTION learner_add(uuid, run, text, timestamptz, timestamptz, inet, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION learner_end(uuid, uuid, uuid, text, inet, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION enrol_self(uuid, inet, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION withdraw_self(uuid, inet, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION grant_run_learner(uuid, uuid, timestamptz, timestamptz, inet, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION end_run_learner(uuid, text, inet, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION enrol_self(uuid, inet, text) TO commons_app;
GRANT EXECUTE ON FUNCTION withdraw_self(uuid, inet, text) TO commons_app;
GRANT EXECUTE ON FUNCTION grant_run_learner(uuid, uuid, timestamptz, timestamptz, inet, text) TO commons_app;
GRANT EXECUTE ON FUNCTION end_run_learner(uuid, text, inet, text) TO commons_app;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP FUNCTION end_run_learner(uuid, text, inet, text);
DROP FUNCTION grant_run_learner(uuid, uuid, timestamptz, timestamptz, inet, text);
DROP FUNCTION withdraw_self(uuid, inet, text);
DROP FUNCTION enrol_self(uuid, inet, text);
DROP FUNCTION learner_end(uuid, uuid, uuid, text, inet, text);
DROP FUNCTION learner_add(uuid, run, text, timestamptz, timestamptz, inet, text);
DROP FUNCTION caller_ready();
