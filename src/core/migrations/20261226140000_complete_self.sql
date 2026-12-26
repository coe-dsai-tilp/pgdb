-- A learner finishes a course (docs/api.md, section 5.7).
--
-- The row-level policies of the rbac repository let a learner set their Enrolment to
-- enrolled or withdrawn only, so the API cannot set it to completed as the caller.
-- This function does it, in the way of withdraw_self(). A refusal is an error in the
-- same form.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- The caller completes their own Enrolment. The learner grant stays. A learner may
-- complete with items unfinished, so the items are not checked here. The certificate
-- is not part of this: the API queues its Job.
CREATE FUNCTION complete_self(p_enrolment uuid, p_client_ip inet DEFAULT NULL, p_request_id text DEFAULT NULL)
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

REVOKE ALL ON FUNCTION complete_self(uuid, inet, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION complete_self(uuid, inet, text) TO commons_app;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP FUNCTION complete_self(uuid, inet, text);
