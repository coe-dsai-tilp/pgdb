-- The worker takes queued Jobs, and records how they end (docs/api.md, section 3, Job,
-- and flow 2, Queue and storage). The job row is the only truth about a Job.
--
-- Until now the API queued Jobs and nothing could take them: commons_worker has no
-- rights on the table. These functions are the only way in, so that the worker cannot
-- change what a Job is about, or one that has ended.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- For a worker that stopped: which Jobs are in work, and since when they are silent.
CREATE INDEX job_processing_idx ON job (updated_at) WHERE status = 'processing';

-- Takes the oldest Job of the given kinds that is due, and returns it. Nothing is
-- returned if there is none. A worker names only the kinds it can do, so the others
-- stay queued. Two workers never get the same Job: one that is locked is skipped.
-- Call this and keep_job in a transaction of their own. The time of a sign of life is
-- the start of its transaction, and a crash would undo the count of the tries.
--
-- attempts is also the ticket of this try. The calls below need it, so a worker that
-- was given up cannot end a Job that another one has taken since.
--
-- A Job that failed for a passing reason, or was lost, is due again 1 minute after
-- that, then 2. While it is queued, updated_at is when that was.
-- params.not_before, if there, is honoured as well: an erasure waits for its grace period.
-- A date that cannot be read is never due, and does not stop the other Jobs.
CREATE FUNCTION take_job(p_kinds text[])
RETURNS TABLE (id uuid, kind text, created_by uuid, run_id uuid, course_id uuid, upload_id uuid,
               params jsonb, attempts int)
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
  UPDATE job j
     SET status = 'processing', attempts = j.attempts + 1, started_at = now()
   WHERE j.id = (SELECT q.id FROM job q
                  WHERE q.status = 'queued'
                    AND q.kind = ANY (p_kinds)
                    AND (q.attempts = 0
                         OR q.updated_at <= now() - make_interval(mins => q.attempts))
                    AND CASE WHEN q.params ->> 'not_before' IS NULL THEN true
                             WHEN pg_input_is_valid(q.params ->> 'not_before', 'timestamptz')
                             THEN (q.params ->> 'not_before')::timestamptz <= now()
                             ELSE false END
                  ORDER BY q.created_at, q.id
                  LIMIT 1
                    FOR UPDATE SKIP LOCKED)
  RETURNING j.id, j.kind, j.created_by, j.run_id, j.course_id, j.upload_id, j.params, j.attempts
$$;

-- Says that the worker is still at it. False means that the Job is no longer its own,
-- and that it must stop. The trigger on job sets updated_at.
CREATE FUNCTION keep_job(p_job uuid, p_attempt int) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
  UPDATE job j SET status = 'processing'
   WHERE j.id = p_job AND j.attempts = p_attempt AND j.status = 'processing';
  RETURN FOUND;
END $$;

-- Ends a Job that worked. Call it in the transaction that saves the work, so that both
-- or neither are there. If the Job is no longer the caller's, it stops that transaction.
CREATE FUNCTION finish_job(p_job uuid, p_attempt int, p_result jsonb, p_warnings jsonb DEFAULT '[]')
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
  UPDATE job j SET status = 'succeeded', finished_at = now(), result = p_result,
                   problem = NULL, warnings = coalesce(p_warnings, '[]')
   WHERE j.id = p_job AND j.attempts = p_attempt AND j.status = 'processing';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'job-not-yours' USING ERRCODE = '55000';
  END IF;
END $$;

-- Ends a try that did not work. p_problem is a problem details object, and people read
-- it with GET /jobs/{id}. With p_again the Job is queued once more, unless this was
-- the third try. Returns the new status.
CREATE FUNCTION fail_job(p_job uuid, p_attempt int, p_problem jsonb, p_again boolean DEFAULT false)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  after text;
BEGIN
  IF jsonb_typeof(p_problem) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'problem-not-an-object' USING ERRCODE = '22023';
  END IF;
  UPDATE job j
     SET status      = CASE WHEN p_again AND j.attempts < 3 THEN 'queued' ELSE 'failed' END,
         started_at  = CASE WHEN p_again AND j.attempts < 3 THEN NULL ELSE j.started_at END,
         finished_at = CASE WHEN p_again AND j.attempts < 3 THEN NULL ELSE now() END,
         problem     = CASE WHEN p_again AND j.attempts < 3 THEN NULL ELSE p_problem END
   WHERE j.id = p_job AND j.attempts = p_attempt AND j.status = 'processing'
  RETURNING j.status INTO after;
  IF after IS NULL THEN
    RAISE EXCEPTION 'job-not-yours' USING ERRCODE = '55000';
  END IF;
  RETURN after;
END $$;

-- Gives up on workers that have been silent for p_silent: they crashed, or lost the
-- database. The Job is queued once more, or fails with p_problem after the third try.
-- Returns how many.
CREATE FUNCTION requeue_lost_jobs(p_problem jsonb, p_silent interval DEFAULT '5 minutes') RETURNS int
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

REVOKE ALL ON FUNCTION take_job(text[]), keep_job(uuid, int), finish_job(uuid, int, jsonb, jsonb),
  fail_job(uuid, int, jsonb, boolean), requeue_lost_jobs(jsonb, interval) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION take_job(text[]), keep_job(uuid, int), finish_job(uuid, int, jsonb, jsonb),
  fail_job(uuid, int, jsonb, boolean), requeue_lost_jobs(jsonb, interval) TO commons_worker;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP FUNCTION requeue_lost_jobs(jsonb, interval);
DROP FUNCTION fail_job(uuid, int, jsonb, boolean);
DROP FUNCTION finish_job(uuid, int, jsonb, jsonb);
DROP FUNCTION keep_job(uuid, int);
DROP FUNCTION take_job(text[]);
DROP INDEX job_processing_idx;
