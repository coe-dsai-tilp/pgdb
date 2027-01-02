-- When a Run is rejected, the forum makes a staff note from the User who rejected it to
-- the authors (docs/api.md, section 3, Rejection). A Job sends it, and tries again until
-- the forum answers.

-- migrate:up
SET LOCAL lock_timeout = '5s';

ALTER TABLE job DROP CONSTRAINT job_kind_check;
ALTER TABLE job ADD CONSTRAINT job_kind_check
  CHECK (kind IN ('revision.build', 'qb.build', 'run.purge', 'run.rebuild_public',
                  'repo.create', 'repo.sync_access', 'run.status_move',
                  'certificate.issue', 'user.erasure', 'system.identity_lock',
                  'notice.fanout', 'guardian.notify', 'run.rejection_note'));

-- Queues the note for the authors of a Run. For those who may reject it, in the
-- transaction that does. Returns the number of Jobs.
--
-- All that the note says is fixed here. The Run can be approved and rejected again before
-- the Job runs. And the forum takes a second try for the same note only if it is the same
-- to the byte, so nothing may be read again later.
--
-- The authors are those of notify_run_authors(), without the caller, and without accounts
-- that are not active. A note of the forum has at most 50 readers, so more
-- authors get more notes. With no author left there is no Job.
CREATE FUNCTION queue_rejection_note(p_run uuid, p_reason text) RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  me uuid := caller_ready();
  n  int;
BEGIN
  IF NOT run_scope_has(me, 'run.reject', p_run) THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  WITH author AS (
    SELECT DISTINCT g.user_id
      FROM run ru
      JOIN role_grant g ON (g.scope_type = 'run' AND g.scope_id = ru.id)
                        OR (g.scope_type = 'course' AND g.scope_id = ru.course_id)
                        OR (g.scope_type = 'org' AND g.scope_id = ru.org_id)
      JOIN role ro ON ro.id = g.role_id AND ro.name = 'author'
      JOIN app_user u ON u.id = g.user_id AND u.status = 'active'
     WHERE ru.id = p_run AND g.user_id <> me
       AND g.valid_from <= now() AND (g.valid_to IS NULL OR g.valid_to > now())
  ), part AS (
    SELECT user_id, (row_number() OVER (ORDER BY user_id) - 1) / 50 AS no FROM author
  )
  INSERT INTO job (kind, created_by, run_id, params)
  SELECT 'run.rejection_note', me, ru.id, jsonb_build_object(
           'run_short', c.code || '-' || ru.code, 'run_name', ru.name, 'reason', p_reason,
           'audience', jsonb_agg(p.user_id ORDER BY p.user_id))
    FROM part p
    JOIN run ru ON ru.id = p_run
    JOIN course c ON c.id = ru.course_id
   GROUP BY p.no, ru.id, c.id;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END $$;

REVOKE ALL ON FUNCTION queue_rejection_note(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION queue_rejection_note(uuid, text) TO commons_app;

-- How often a Job is tried. The wait grows by a minute with each try, so 50 tries of a note
-- take about 20 hours. The forum forgets after 24 hours that it has made a note, and
-- a later try could make a second one.
CREATE FUNCTION job_tries(p_kind text) RETURNS int
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, public, pg_temp AS $$
  SELECT CASE p_kind WHEN 'run.rejection_note' THEN 50 ELSE 3 END
$$;
REVOKE ALL ON FUNCTION job_tries(text) FROM PUBLIC;

-- As before, but with job_tries() in place of 3.
CREATE OR REPLACE FUNCTION fail_job(p_job uuid, p_attempt int, p_problem jsonb, p_again boolean DEFAULT false)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  after text;
BEGIN
  IF jsonb_typeof(p_problem) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'problem-not-an-object' USING ERRCODE = '22023';
  END IF;
  UPDATE job j
     SET status      = CASE WHEN p_again AND j.attempts < job_tries(j.kind) THEN 'queued' ELSE 'failed' END,
         started_at  = CASE WHEN p_again AND j.attempts < job_tries(j.kind) THEN NULL ELSE j.started_at END,
         finished_at = CASE WHEN p_again AND j.attempts < job_tries(j.kind) THEN NULL ELSE now() END,
         problem     = CASE WHEN p_again AND j.attempts < job_tries(j.kind) THEN NULL ELSE p_problem END
   WHERE j.id = p_job AND j.attempts = p_attempt AND j.status = 'processing'
  RETURNING j.status INTO after;
  IF after IS NULL THEN
    RAISE EXCEPTION 'job-not-yours' USING ERRCODE = '55000';
  END IF;
  RETURN after;
END $$;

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
     SET status      = CASE WHEN j.attempts < job_tries(j.kind) THEN 'queued' ELSE 'failed' END,
         started_at  = CASE WHEN j.attempts < job_tries(j.kind) THEN NULL ELSE j.started_at END,
         finished_at = CASE WHEN j.attempts < job_tries(j.kind) THEN NULL ELSE now() END,
         problem     = CASE WHEN j.attempts < job_tries(j.kind) THEN NULL ELSE p_problem END
    FROM lost WHERE j.id = lost.id;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END $$;

-- migrate:down
SET LOCAL lock_timeout = '5s';

CREATE OR REPLACE FUNCTION fail_job(p_job uuid, p_attempt int, p_problem jsonb, p_again boolean DEFAULT false)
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

DROP FUNCTION job_tries(text);
DROP FUNCTION queue_rejection_note(uuid, text);

-- Fails while Jobs of this kind exist.
ALTER TABLE job DROP CONSTRAINT job_kind_check;
ALTER TABLE job ADD CONSTRAINT job_kind_check
  CHECK (kind IN ('revision.build', 'qb.build', 'run.purge', 'run.rebuild_public',
                  'repo.create', 'repo.sync_access', 'run.status_move',
                  'certificate.issue', 'user.erasure', 'system.identity_lock',
                  'notice.fanout', 'guardian.notify'));
