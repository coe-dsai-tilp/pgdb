-- migrate:up
SET LOCAL lock_timeout = '5s';

-- What the worker needs to make the public copy of a Run match it, for the Jobs
-- run.rebuild_public and run.purge (docs/api.md, flow 3, Public copy, and flow 5).
-- It reads the Run as it is now, not as it was when the Job was queued: a purge that comes
-- late must not remove the files of a Run that is restored already, and the other way round.
--
-- revision is the current one, or null. building has the folders of builds that are in work.
-- They may be about to publish, so their public copy is no leftover. All of it is from one
-- moment: a build is either in work, or its revision is there.
CREATE FUNCTION public_copy_input(p_job uuid, p_attempt int)
RETURNS TABLE (run_id uuid, run_status text, access_mode text, access_audience text,
               revision jsonb, building text[])
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
  RETURN QUERY
  SELECT r.id, r.status, r.access_mode, r.access_audience, r.revisions -> (r.current_rev - 1),
         ARRAY(SELECT build_prefix(r.id, b.id, b.attempts) FROM job b
                WHERE b.run_id = r.id AND b.kind = 'revision.build' AND b.status = 'processing'
                ORDER BY b.created_at, b.id)
    FROM job j
    JOIN run r ON r.id = j.run_id
   WHERE j.id = p_job AND j.attempts = p_attempt AND j.status = 'processing'
     AND j.kind IN ('run.rebuild_public', 'run.purge');
  IF NOT FOUND THEN
    RAISE EXCEPTION 'job-not-yours' USING ERRCODE = '55000';
  END IF;
END $$;

REVOKE ALL ON FUNCTION public_copy_input(uuid, int) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public_copy_input(uuid, int) TO commons_worker;

-- As before, but it reads the revisions once, and not once for every newer build. With 300
-- large revisions and 300 uploads that took 20 seconds, while the Run was locked.
-- It has to be an ARRAY(): with IN, the revisions are read again for every build.
-- A folder is runs/<run>/<job>-<attempt>/, so the id of the Job begins at character 43.
CREATE OR REPLACE FUNCTION build_published(p_run uuid, p_job uuid) RETURNS text
LANGUAGE sql STABLE SET search_path = pg_catalog, public, pg_temp AS $$
  SELECT CASE WHEN o.id = j.id THEN 'this' ELSE 'newer' END
    FROM job j
    JOIN job o ON o.run_id = p_run AND o.kind = 'revision.build' AND (o.created_at, o.id) >= (j.created_at, j.id)
   WHERE j.id = p_job
     AND o.id::text = ANY (ARRAY(SELECT substr(v ->> 's3_prefix', 43, 36)
                                   FROM run r, jsonb_array_elements(r.revisions) v
                                  WHERE r.id = p_run AND starts_with(v ->> 's3_prefix', format('runs/%s/', p_run))))
   ORDER BY o.id = j.id DESC
   LIMIT 1
$$;

-- As before, and it also clears up after a build that was lost. Its worker may have written
-- public files after the Run was closed or taken down, and after the Job for that had ended.
-- The next try can be far away. One that failed for good asks for this already.
CREATE OR REPLACE FUNCTION requeue_lost_jobs(p_problem jsonb, p_silent interval DEFAULT '5 minutes') RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  n int;
BEGIN
  IF jsonb_typeof(p_problem) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'problem-not-an-object' USING ERRCODE = '22023';
  END IF;
  IF p_silent IS NULL OR p_silent < interval '1 minute' THEN
    RAISE EXCEPTION 'silence-too-short' USING ERRCODE = '22023';
  END IF;
  WITH lost AS (
    SELECT q.id FROM job q
     WHERE q.status = 'processing' AND q.updated_at < now() - p_silent
       FOR UPDATE SKIP LOCKED
  ), given_up AS (
  UPDATE job j
     SET status      = CASE WHEN j.attempts < 3 THEN 'queued' ELSE 'failed' END,
         started_at  = CASE WHEN j.attempts < 3 THEN NULL ELSE j.started_at END,
         finished_at = CASE WHEN j.attempts < 3 THEN NULL ELSE now() END,
         problem     = CASE WHEN j.attempts < 3 THEN NULL ELSE p_problem END
    FROM lost WHERE j.id = lost.id
  RETURNING j.kind, j.status, j.created_by, j.run_id
  ), cleared AS (
    INSERT INTO job (kind, created_by, run_id, params)
    SELECT 'run.rebuild_public', g.created_by, g.run_id, '{"cause": "build lost"}'
      FROM given_up g WHERE g.kind = 'revision.build' AND g.status = 'queued' AND g.run_id IS NOT NULL
  )
  SELECT count(*) INTO n FROM given_up;
  RETURN n;
END $$;

-- migrate:down
SET LOCAL lock_timeout = '5s';

CREATE OR REPLACE FUNCTION requeue_lost_jobs(p_problem jsonb, p_silent interval DEFAULT '5 minutes') RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  n int;
BEGIN
  IF jsonb_typeof(p_problem) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'problem-not-an-object' USING ERRCODE = '22023';
  END IF;
  IF p_silent IS NULL OR p_silent < interval '1 minute' THEN
    RAISE EXCEPTION 'silence-too-short' USING ERRCODE = '22023';
  END IF;
  WITH lost AS (
    SELECT q.id FROM job q
     WHERE q.status = 'processing' AND q.updated_at < now() - p_silent
       FOR UPDATE SKIP LOCKED
  )
  UPDATE job j
     SET status      = CASE WHEN j.attempts < 3 THEN 'queued' ELSE 'failed' END,
         started_at  = CASE WHEN j.attempts < 3 THEN NULL ELSE j.started_at END,
         finished_at = CASE WHEN j.attempts < 3 THEN NULL ELSE now() END,
         problem     = CASE WHEN j.attempts < 3 THEN NULL ELSE p_problem END
    FROM lost WHERE j.id = lost.id;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END $$;

CREATE OR REPLACE FUNCTION build_published(p_run uuid, p_job uuid) RETURNS text
LANGUAGE sql STABLE SET search_path = pg_catalog, public, pg_temp AS $$
  SELECT CASE WHEN o.id = j.id THEN 'this' ELSE 'newer' END
    FROM job j
    JOIN job o ON o.run_id = p_run AND o.kind = 'revision.build' AND (o.created_at, o.id) >= (j.created_at, j.id)
    JOIN run r ON r.id = p_run
   CROSS JOIN LATERAL jsonb_array_elements(r.revisions) v
   WHERE j.id = p_job AND starts_with(v ->> 's3_prefix', format('runs/%s/%s-', p_run, o.id))
   ORDER BY o.id = j.id DESC
   LIMIT 1
$$;
DROP FUNCTION public_copy_input(uuid, int);
