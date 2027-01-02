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

-- A build goes back to the queue when its worker was lost, or could not save or clear up.
-- It may have written public files after the Run was closed or taken down, and after the Job
-- for that had ended. The next try can be far away, so they are cleared now. job_failed()
-- does the same for a build that failed for good.
CREATE FUNCTION build_given_back() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
  INSERT INTO job (kind, created_by, run_id, params)
  VALUES ('run.rebuild_public', NEW.created_by, NEW.run_id, '{"cause": "build tried again"}');
  RETURN NULL;
END $$;

REVOKE ALL ON FUNCTION build_given_back() FROM PUBLIC;

CREATE TRIGGER build_given_back AFTER UPDATE OF status ON job
  FOR EACH ROW WHEN (NEW.kind = 'revision.build' AND NEW.run_id IS NOT NULL
                     AND OLD.status = 'processing' AND NEW.status = 'queued')
  EXECUTE FUNCTION build_given_back();

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP TRIGGER build_given_back ON job;
DROP FUNCTION build_given_back();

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
