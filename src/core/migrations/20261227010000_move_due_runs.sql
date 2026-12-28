-- The status of a Run follows its dates (docs/api.md, section 5.4, Run states).
--
-- The API sets the status when someone approves a Run or changes a date. When a date
-- only arrives, nobody calls, so the worker does it, with this function. The rights in
-- the rbac repository let the worker read a Run, and not change it.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- Moves the Runs whose dates have come, at most p_limit of them, and returns what it
-- moved. A Run goes straight to the status its dates imply now, so one that was missed
-- for a while makes one move. It only goes forward: a date that is changed to a later
-- one is for the API. Safe to call again, and by two workers at once: a Run that
-- someone else has locked is left for the next call.
CREATE FUNCTION move_due_runs(p_limit int DEFAULT 100)
RETURNS TABLE (run_id uuid, old_status text, new_status text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 1000 THEN
    RAISE EXCEPTION 'limit-out-of-range' USING ERRCODE = '22023';
  END IF;
  RETURN QUERY
  WITH due AS (
    SELECT r.id, r.org_id, r.status AS old, i.status AS new
      FROM run r
     CROSS JOIN LATERAL (SELECT CASE
             WHEN r.ends_at        <= now() THEN 'closed'
             WHEN r.starts_at      <= now() THEN 'running'
             WHEN r.enrol_opens_at <= now() THEN 'enrolling'
             ELSE 'scheduled' END AS status) i
     WHERE (r.status = 'scheduled' AND i.status IN ('enrolling', 'running', 'closed'))
        OR (r.status = 'enrolling' AND i.status IN ('running', 'closed'))
        OR (r.status = 'running'   AND i.status = 'closed')
     LIMIT p_limit
       FOR NO KEY UPDATE OF r SKIP LOCKED
  ), moved AS (
    UPDATE run r SET status = due.new FROM due WHERE r.id = due.id
    RETURNING r.id, r.org_id, due.old, due.new
  ), events AS (
    -- The system did it, so there is no actor.
    INSERT INTO audit_event (action, object_type, object_id, org_id, run_id, detail)
    SELECT 'run.move', 'run', m.id, m.org_id, m.id,
           jsonb_build_object('from', m.old, 'to', m.new, 'cause', 'date reached')
      FROM moved m
  ), repo AS (
    -- The repository of a closed Run is read-only. The params are those of the API.
    INSERT INTO job (kind, run_id, params)
    SELECT 'repo.sync_access', m.id, jsonb_build_object('run', m.id) FROM moved m WHERE m.new = 'closed'
  )
  SELECT m.id, m.old, m.new FROM moved m;
END $$;

REVOKE ALL ON FUNCTION move_due_runs(int) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION move_due_runs(int) TO commons_worker;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP FUNCTION move_due_runs(int);
