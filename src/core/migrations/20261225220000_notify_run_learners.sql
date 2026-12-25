-- The Notice that tells the learners of a Run that it is suspended or back.
--
-- docs/api.md, section 3, gives this Notice to the Job notice.fanout, and there is no
-- worker for it yet. With the rights in the rbac repository the API cannot write it
-- either, so suspending a Run fails. Until there is a worker, the call writes it here.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- Tells everyone who is in the Run, and not those who left or were removed. For those
-- who may suspend or restore it.
CREATE FUNCTION notify_run_learners(p_run uuid, p_text text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  me uuid := caller_ready();
BEGIN
  IF NOT (run_scope_has(me, 'run.takedown', p_run) OR run_scope_has(me, 'run.restore', p_run)) THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  INSERT INTO notice (user_id, kind, text)
  SELECT e.user_id, 'run', p_text FROM enrolment e
   WHERE e.run_id = p_run AND e.status NOT IN ('withdrawn', 'removed');
END $$;

REVOKE ALL ON FUNCTION notify_run_learners(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION notify_run_learners(uuid, text) TO commons_app;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP FUNCTION notify_run_learners(uuid, text);
