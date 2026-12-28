-- A learner may be added to a Run with an end date. When it passes, the learner grant
-- ends by itself, but nobody calls the API then. The Enrolment stayed enrolled: it kept
-- the seat, and staff could not add or remove the learner.
--
-- Now a seat goes with access. A learner whose grants have all ended has no seat, and
-- can be added or enrol again. One who completed the Run stays completed. The worker
-- sets the others to removed, with end_lapsed_enrolments().

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- For the functions below only. The Enrolments whose User had learner grants in the Run,
-- all of which have ended. One that is still to start has not. No SET here, so that
-- PostgreSQL can put it into the query of the caller, which sets the search_path.
CREATE FUNCTION lapsed_enrolments() RETURNS TABLE (id uuid, run_id uuid, status text)
LANGUAGE sql STABLE AS $$
  -- The first date follows from the second, but makes this much faster.
  SELECT e.id, e.run_id, e.status FROM public.enrolment e
   WHERE EXISTS (
      SELECT 1 FROM public.role_grant g JOIN public.role r ON r.id = g.role_id AND r.name = 'learner'
       WHERE g.user_id = e.user_id AND g.scope_type = 'run' AND g.scope_id = e.run_id
         AND g.valid_to <= greatest(now(), g.valid_from))
     AND NOT EXISTS (
      SELECT 1 FROM public.role_grant g JOIN public.role r ON r.id = g.role_id AND r.name = 'learner'
       WHERE g.user_id = e.user_id AND g.scope_type = 'run' AND g.scope_id = e.run_id
         AND (g.valid_to IS NULL OR g.valid_to > greatest(now(), g.valid_from)))
$$;

-- As before, and a learner whose access has ended can be added again.
CREATE OR REPLACE FUNCTION learner_add(
  p_user uuid, p_run run, p_source text, p_valid_from timestamptz, p_valid_to timestamptz,
  p_client_ip inet, p_request_id text
) RETURNS TABLE (enrolment_id uuid, grant_id uuid, reactivated boolean)
LANGUAGE plpgsql SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  old_status text;
  keep       boolean;
BEGIN
  SELECT e.id, e.status INTO enrolment_id, old_status
    FROM enrolment e WHERE e.user_id = p_user AND e.run_id = p_run.id FOR UPDATE;
  reactivated := FOUND;
  IF reactivated AND old_status NOT IN ('withdrawn', 'removed')
     AND NOT EXISTS (SELECT 1 FROM lapsed_enrolments() l WHERE l.id = enrolment_id) THEN
    RAISE EXCEPTION 'already-enrolled' USING ERRCODE = '23514', DETAIL = enrolment_id::text;
  END IF;

  -- Who completed the Run stays completed, and only gets access again.
  keep := reactivated AND old_status NOT IN ('enrolled', 'withdrawn', 'removed');
  IF NOT reactivated THEN
    INSERT INTO enrolment (user_id, run_id, joined_rev, status, source)
    VALUES (p_user, p_run.id, p_run.current_rev, 'enrolled', p_source)
    RETURNING id INTO enrolment_id;
  ELSIF NOT keep THEN
    UPDATE enrolment e
       SET status = 'enrolled', enrolled_at = now(), joined_rev = p_run.current_rev, source = p_source
     WHERE e.id = enrolment_id;
  END IF;

  INSERT INTO role_grant (user_id, role_id, scope_type, scope_id, valid_from, valid_to, granted_by)
  SELECT p_user, r.id, 'run', p_run.id, p_valid_from, p_valid_to, core_uid()
    FROM role r WHERE r.name = 'learner'
  RETURNING id INTO STRICT grant_id;

  INSERT INTO audit_event (actor_user_id, action, object_type, object_id, org_id, run_id, client_ip, request_id, detail)
  SELECT core_uid(), v.action, v.object_type, v.object_id, p_run.org_id, p_run.id, p_client_ip, p_request_id, v.detail
    FROM (VALUES
      (CASE WHEN reactivated THEN 'enrolment.reactivate' ELSE 'enrolment.create' END,
       'enrolment', enrolment_id, jsonb_build_object('source', p_source)),
      ('role.grant', 'role_grant', grant_id,
       jsonb_build_object('role', 'learner', 'scope_type', 'run', 'user', p_user))
    ) AS v (action, object_type, object_id, detail)
   WHERE v.object_type = 'role_grant' OR NOT keep;
  RETURN NEXT;
END $$;

-- As before, and a learner whose access has ended does not take a seat.
CREATE OR REPLACE FUNCTION enrol_self(p_run uuid, p_client_ip inet DEFAULT NULL, p_request_id text DEFAULT NULL)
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
                        AND e.status NOT IN ('withdrawn', 'removed')
                        AND NOT EXISTS (SELECT 1 FROM lapsed_enrolments() l WHERE l.id = e.id)) THEN
    SELECT count(*) INTO taken FROM enrolment e
     WHERE e.run_id = r.id AND e.status NOT IN ('withdrawn', 'removed');
    IF taken >= r.capacity THEN
      -- Both counts in one query, so that the worker cannot end an Enrolment in between.
      SELECT (SELECT count(*) FROM enrolment e
               WHERE e.run_id = r.id AND e.status NOT IN ('withdrawn', 'removed'))
           - (SELECT count(*) FROM lapsed_enrolments() l
               WHERE l.run_id = r.id AND l.status NOT IN ('withdrawn', 'removed'))
        INTO taken;
    END IF;
    IF taken >= r.capacity THEN
      RAISE EXCEPTION 'run-full' USING ERRCODE = '23514';
    END IF;
  END IF;

  RETURN QUERY SELECT a.enrolment_id, a.reactivated
    FROM learner_add(me, r, 'self', now(), NULL, p_client_ip, p_request_id) a;
END $$;

-- As before, and a learner whose access has ended cannot complete the Run any more.
CREATE OR REPLACE FUNCTION complete_self(p_enrolment uuid, p_client_ip inet DEFAULT NULL, p_request_id text DEFAULT NULL)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  me uuid := caller_ready();
  e  enrolment%ROWTYPE;
  r  run%ROWTYPE;
BEGIN
  -- The Run is locked first, as when enrolling. It cannot be suspended meanwhile.
  SELECT u.* INTO r FROM run u JOIN enrolment n ON n.run_id = u.id
   WHERE n.id = p_enrolment AND n.user_id = me FOR SHARE OF u;
  SELECT * INTO e FROM enrolment WHERE id = p_enrolment AND user_id = me FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'not-found' USING ERRCODE = 'P0002';
  ELSIF e.status <> 'enrolled' OR r.status = 'suspended'
     OR EXISTS (SELECT 1 FROM lapsed_enrolments() l WHERE l.id = e.id) THEN
    RAISE EXCEPTION 'invalid-transition' USING ERRCODE = '23514';
  END IF;

  UPDATE enrolment SET status = 'completed' WHERE id = e.id;
  INSERT INTO audit_event (actor_user_id, action, object_type, object_id, org_id, run_id, client_ip, request_id)
  VALUES (me, 'enrolment.complete', 'enrolment', e.id, r.org_id, r.id, p_client_ip, p_request_id);
END $$;

-- Sets the Enrolments whose learner grants have ended to removed, at most p_limit of
-- them, and returns them. Safe to call again, and by two workers at once: an Enrolment
-- that someone else has locked is left for the next call.
CREATE FUNCTION end_lapsed_enrolments(p_limit int DEFAULT 100)
RETURNS TABLE (enrolment_id uuid, user_id uuid, run_id uuid)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  locked uuid[];
BEGIN
  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 1000 THEN
    RAISE EXCEPTION 'limit-out-of-range' USING ERRCODE = '22023';
  END IF;
  -- The Run is locked first, as in the other functions, so that they do not block each
  -- other.
  locked := ARRAY(
    SELECT e.id FROM enrolment e JOIN lapsed_enrolments() l ON l.id = e.id JOIN run r ON r.id = e.run_id
     WHERE e.status = 'enrolled' AND l.status = 'enrolled' LIMIT p_limit
       FOR KEY SHARE OF r SKIP LOCKED FOR UPDATE OF e SKIP LOCKED);

  -- Checked again, now that they are locked: someone may have been added meanwhile, and
  -- the query above does not see a grant that is newer than itself.
  RETURN QUERY
  WITH ended AS (
    UPDATE enrolment e SET status = 'removed' FROM run r
     WHERE r.id = e.run_id AND e.id = ANY (locked) AND e.status = 'enrolled'
       AND EXISTS (SELECT 1 FROM lapsed_enrolments() l WHERE l.id = e.id)
    RETURNING e.id, e.user_id, e.run_id, r.org_id
  ), events AS (
    -- The system did it, so there is no actor.
    INSERT INTO audit_event (action, object_type, object_id, org_id, run_id, detail)
    SELECT 'enrolment.remove', 'enrolment', d.id, d.org_id, d.run_id,
           jsonb_build_object('from', 'enrolled', 'cause', 'date reached')
      FROM ended d
  )
  SELECT d.id, d.user_id, d.run_id FROM ended d;
END $$;

REVOKE ALL ON FUNCTION lapsed_enrolments() FROM PUBLIC;
REVOKE ALL ON FUNCTION end_lapsed_enrolments(int) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION end_lapsed_enrolments(int) TO commons_worker;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP FUNCTION end_lapsed_enrolments(int);

-- The functions of 20261226140000_complete_self and 20261225180000_enrolment_functions.
CREATE OR REPLACE FUNCTION complete_self(p_enrolment uuid, p_client_ip inet DEFAULT NULL, p_request_id text DEFAULT NULL)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  me uuid := caller_ready();
  e  enrolment%ROWTYPE;
  r  run%ROWTYPE;
BEGIN
  -- The Run is locked first, as when enrolling. It cannot be suspended meanwhile.
  SELECT u.* INTO r FROM run u JOIN enrolment n ON n.run_id = u.id
   WHERE n.id = p_enrolment AND n.user_id = me FOR SHARE OF u;
  SELECT * INTO e FROM enrolment WHERE id = p_enrolment AND user_id = me FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'not-found' USING ERRCODE = 'P0002';
  ELSIF e.status <> 'enrolled' OR r.status = 'suspended' THEN
    RAISE EXCEPTION 'invalid-transition' USING ERRCODE = '23514';
  END IF;

  UPDATE enrolment SET status = 'completed' WHERE id = e.id;
  INSERT INTO audit_event (actor_user_id, action, object_type, object_id, org_id, run_id, client_ip, request_id)
  VALUES (me, 'enrolment.complete', 'enrolment', e.id, r.org_id, r.id, p_client_ip, p_request_id);
END $$;

CREATE OR REPLACE FUNCTION enrol_self(p_run uuid, p_client_ip inet DEFAULT NULL, p_request_id text DEFAULT NULL)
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

CREATE OR REPLACE FUNCTION learner_add(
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

DROP FUNCTION lapsed_enrolments();
