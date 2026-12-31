-- What a build of a course needs from the database (docs/api.md, flow 2, steps 4 to 7),
-- and what follows when a Job fails (section 3, Failed Jobs).
--
-- commons_worker cannot change a Run, and should not: it handles files from outside. So it
-- hands over what it built, and the database decides the number, the author and the rest.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- This reads every audit event under a lock. There is little data yet.
ALTER TABLE audit_event DROP CONSTRAINT audit_event_action_check;
ALTER TABLE audit_event ADD CONSTRAINT audit_event_action_check CHECK (action IN (
    'user.create', 'user.login', 'user.onboard', 'user.update',
    'user.identity_lock', 'user.identity_correct', 'user.suspend', 'user.unsuspend',
    'user.read', 'user.erasure_request', 'user.erasure_cancel', 'user.erase',
    'query.unbounded', 'consent.grant', 'consent.withdraw', 'role.grant',
    'role.revoke', 'role.create', 'role.update', 'org.update', 'course.create',
    'course.update', 'run.create', 'run.update', 'run.submit', 'run.approve',
    'run.reject', 'run.archive', 'run.suspend', 'run.restore', 'run.move',
    'run.purge', 'upload.create', 'upload.complete', 'upload.abort',
    'revision.append', 'qb.append', 'enrolment.create', 'enrolment.reactivate',
    'enrolment.withdraw', 'enrolment.remove', 'certificate.issue', 'setting.update',
    'audit.search', 'certificate.revoke', 'consent.read', 'incident.open',
    'incident.close', 'org.create', 'revision.build', 'qb.build',
    'enrolment.complete', 'enrolment.certify', 'notice.create', 'job.fail'));

-- A Job has failed for good. It leaves an AuditEvent, as the row goes after 30 days, and
-- a Notice: to its starter, if they can do it again themselves (a build), else to the
-- admins of the Org. If there is no Org, or it has no admin, the platform admins get it.
--
-- This is a trigger, so that fail_job(), requeue_lost_jobs() and an operator all do it.
CREATE FUNCTION job_failed() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  the_org  uuid;
  the_name text;
  again    boolean := EXISTS (SELECT 1 FROM app_user u WHERE u.id = NEW.created_by AND u.status = 'active');
  -- What people read. A title has no full stop.
  reason   text := left(coalesce(
    CASE WHEN jsonb_typeof(NEW.problem -> 'detail') = 'string' THEN nullif(btrim(NEW.problem ->> 'detail'), '') END,
    CASE WHEN jsonb_typeof(NEW.problem -> 'title') = 'string' THEN nullif(btrim(NEW.problem ->> 'title'), '') END), 500);
BEGIN
  SELECT r.org_id, left(r.name, 200) INTO the_org, the_name FROM run r WHERE r.id = NEW.run_id;
  IF the_org IS NULL THEN
    SELECT c.org_id INTO the_org FROM course c WHERE c.id = NEW.course_id;
  END IF;

  again := again AND CASE NEW.kind
    WHEN 'revision.build' THEN role_has(NEW.created_by, 'revision.append', NEW.run_id, (SELECT r.course_id FROM run r WHERE r.id = NEW.run_id), the_org)
    WHEN 'qb.build'       THEN role_has(NEW.created_by, 'qb.write', NULL, NEW.course_id, the_org)
    ELSE false END
    -- It was published, and someone forgot finish_job(). To upload again would not help.
    AND NOT EXISTS (SELECT 1 FROM run r, jsonb_array_elements(r.revisions) v
                     WHERE r.id = NEW.run_id AND starts_with(v ->> 's3_prefix', format('runs/%s/%s-', r.id, NEW.id)));

  -- The system did it, so there is no actor. The object is what the Job was about, if any.
  INSERT INTO audit_event (action, object_type, object_id, org_id, run_id, detail)
  VALUES ('job.fail',
          CASE WHEN NEW.run_id IS NOT NULL THEN 'run' WHEN NEW.course_id IS NOT NULL THEN 'course' END,
          coalesce(NEW.run_id, NEW.course_id), the_org, NEW.run_id,
          jsonb_build_object('job', NEW.id, 'kind', NEW.kind, 'created_by', NEW.created_by, 'attempts', NEW.attempts, 'problem',
            -- It can never be deleted, so a very long one is cut.
            CASE WHEN length(NEW.problem::text) <= 10000 THEN NEW.problem ELSE jsonb_build_object('title', reason) END));

  -- The build may have written public files, and the Run may be closed or taken down since.
  IF NEW.kind = 'revision.build' AND NEW.run_id IS NOT NULL THEN
    INSERT INTO job (kind, created_by, run_id, params)
    VALUES ('run.rebuild_public', NEW.created_by, NEW.run_id, '{"cause": "revision failed"}');
  END IF;

  IF again THEN
    INSERT INTO notice (user_id, kind, text)
    VALUES (NEW.created_by, 'incident', concat(
      CASE NEW.kind WHEN 'revision.build' THEN 'Your new version of the course' ELSE 'Your new version of the question bank' END,
      CASE WHEN the_name IS NOT NULL THEN ' for "' || the_name || '"' END,
      ' was not published.',
      ' ' || reason || CASE WHEN reason ~ '[.!?]$' THEN '' ELSE '.' END,
      CASE WHEN NEW.upload_id IS NOT NULL THEN ' To try again, upload the file once more.' ELSE ' Please try again.' END,
      ' (Job ', NEW.id, ')'));
    RETURN NULL;
  END IF;

  WITH admin AS (
    SELECT DISTINCT g.user_id, ro.name
      FROM role_grant g
      JOIN role ro ON ro.id = g.role_id
      JOIN app_user u ON u.id = g.user_id AND u.status = 'active'
     WHERE ((ro.name = 'org_admin' AND g.scope_type = 'org' AND g.scope_id = the_org)
         OR (ro.name = 'platform_admin' AND g.scope_type = 'platform'))
       AND g.valid_from <= now() AND (g.valid_to IS NULL OR g.valid_to > now())
  )
  INSERT INTO notice (user_id, kind, text)
  SELECT a.user_id, 'incident', concat('The Job ', NEW.kind,
         CASE WHEN the_name IS NOT NULL THEN ' for "' || the_name || '"' END,
         ' failed, and it does not start again by itself. An operator has to look at it. (Job ', NEW.id, ')')
    FROM admin a
   WHERE a.name = 'org_admin' OR NOT EXISTS (SELECT 1 FROM admin o WHERE o.name = 'org_admin');
  RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION job_failed() FROM PUBLIC;

-- The API adds Jobs and reads them. It never changes one, and a Job that fails sends its
-- problem to a User, so it does not keep that right.
REVOKE UPDATE, DELETE ON job FROM commons_app;

CREATE TRIGGER job_failed AFTER UPDATE OF status ON job
  FOR EACH ROW WHEN (NEW.status = 'failed' AND OLD.status <> 'failed')
  EXECUTE FUNCTION job_failed();

-- Where a try puts its files. Each has a folder of its own, so a worker that was given up
-- can still write, but never into files that are published.
-- docs/data-model.md has runs/<run>/<rev_no>/. The number is only known at the end.
CREATE FUNCTION build_prefix(p_run uuid, p_job uuid, p_attempt int) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, public, pg_temp AS $$
  SELECT format('runs/%s/%s-%s/', p_run, p_job, p_attempt)
$$;

-- What a revision.build Job works on. Only for the try that has the Job. The upload fields
-- are null when the author chose a commit of the forge, or if the upload cannot be used.
--
-- The files go to s3_prefix. If the public may see any of them, the worker also writes
-- those to public/ and s3_prefix, before it publishes: the address of the public copy
-- follows the current revision, and must never point at missing files.
CREATE FUNCTION build_input(p_job uuid, p_attempt int)
RETURNS TABLE (run_id uuid, run_short text, run_status text, access_mode text, access_audience text,
               revisions jsonb, s3_prefix text, upload_key text, upload_sha256 text, upload_bytes bigint)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
  RETURN QUERY
  SELECT r.id, c.code || '-' || r.code, r.status, r.access_mode, r.access_audience, r.revisions,
         build_prefix(r.id, j.id, j.attempts), u.s3_key, u.sha256, u.size_bytes
    FROM job j
    JOIN run r ON r.id = j.run_id
    JOIN course c ON c.id = r.course_id
    LEFT JOIN upload u ON u.id = j.upload_id AND u.run_id = r.id AND u.status = 'complete'
   WHERE j.id = p_job AND j.attempts = p_attempt AND j.status = 'processing' AND j.kind = 'revision.build';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'job-not-yours' USING ERRCODE = '55000';
  END IF;
END $$;

-- What is wrong with a build, or null. Learners read what a revision holds, and it can
-- never be changed. The API opens an item at once if it cannot read its date, and
-- PostgreSQL reads some that Go does not, such as 24:00:00.
CREATE FUNCTION build_fault(p_build jsonb) RETURNS text
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  items jsonb := p_build -> 'manifest' -> 'items';
  ids   text[];
  id    text;
  entry jsonb;
  k     text;
  v     jsonb;
BEGIN
  -- A Run holds 256 MB of revisions, and none can be removed. A manifest.json has at most 1 MB.
  IF length(p_build::text) > 4000000 THEN
    RETURN 'it is larger than 4 MB';
  END IF;
  IF jsonb_typeof(p_build -> 'item_ids') IS DISTINCT FROM 'array'
     OR jsonb_typeof(p_build -> 'schedule') IS DISTINCT FROM 'object'
     OR jsonb_typeof(items) IS DISTINCT FROM 'array' THEN
    RETURN 'item_ids, schedule or manifest.items is missing';
  END IF;
  IF jsonb_array_length(items) = 0 THEN
    RETURN 'there are no items';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_build -> 'item_ids') i WHERE jsonb_typeof(i) <> 'string' OR i = '""') THEN
    RETURN 'an item id is not a string';
  END IF;
  -- One field of another type, and the API cannot read the revision at all.
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(items) i
              WHERE jsonb_typeof(i) <> 'object'
                 OR EXISTS (SELECT 1 FROM unnest(ARRAY['item_id', 'title', 'kind', 'path']) f
                             WHERE jsonb_typeof(i -> f) IS DISTINCT FROM 'string')
                 OR jsonb_typeof(i -> 'flags') IS DISTINCT FROM 'object'
                 OR jsonb_path_exists(i, 'strict $.flags.* ? (@.type() != "boolean")')) THEN
    RETURN 'an item needs item_id, title, kind and path as text, and flags that are true or false';
  END IF;
  ids := ARRAY(SELECT jsonb_array_elements_text(p_build -> 'item_ids') ORDER BY 1);
  IF ids IS DISTINCT FROM ARRAY(SELECT DISTINCT i ->> 'item_id' FROM jsonb_array_elements(items) i ORDER BY 1)
     OR cardinality(ids) <> jsonb_array_length(items) THEN
    RETURN 'item_ids and manifest.items differ';
  END IF;
  -- Go reads "Title" as title.
  IF EXISTS (SELECT 1 FROM (SELECT p_build -> 'manifest' UNION ALL SELECT i FROM jsonb_array_elements(items) i
                            UNION ALL SELECT i -> 'flags' FROM jsonb_array_elements(items) i) o (o),
                           jsonb_object_keys(o) name WHERE name !~ '^[a-z_]+$') THEN
    RETURN 'a key of the manifest has other characters than a to z and _';
  END IF;
  -- The path decides which item a file belongs to, and so who may read it.
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(items) i WHERE i ->> 'path' ~ '^(/|$)|//|(^|/)\.\.?(/|$)') THEN
    RETURN 'a path is empty, or not inside the course';
  END IF;
  -- In this order whatever is inside of a folder comes right after it.
  IF EXISTS (SELECT 1 FROM (SELECT p, lag(p) OVER (ORDER BY p COLLATE "C") AS before
                              FROM (SELECT rtrim(i ->> 'path', '/') || '/' AS p FROM jsonb_array_elements(items) i) x) y
              WHERE starts_with(p, before)) THEN
    RETURN 'a path is there twice, or inside of another';
  END IF;
  FOR id, entry IN SELECT * FROM jsonb_each(p_build -> 'schedule') LOOP
    IF id <> ALL (ids) THEN
      RETURN 'the schedule has an item that is not in item_ids';
    END IF;
    IF jsonb_typeof(entry) <> 'object' THEN
      RETURN 'the schedule of ' || id || ' is not an object';
    END IF;
    FOR k, v IN SELECT * FROM jsonb_each(entry) LOOP
      IF k NOT IN ('starts_at', 'ends_at') OR jsonb_typeof(v) NOT IN ('string', 'null')
         OR v #>> '{}' !~ '^\d{4}-\d\d-\d\dT([01]\d|2[0-3]):[0-5]\d:[0-5]\d(\.\d{1,9})?(Z|[+-](0\d|1[0-5]):[0-5]\d)$'
         OR NOT pg_input_is_valid(v #>> '{}', 'timestamptz') THEN
        RETURN 'the schedule of ' || id || ' has a date that cannot be read';
      END IF;
    END LOOP;
    IF (entry ->> 'ends_at')::timestamptz <= (entry ->> 'starts_at')::timestamptz THEN
      RETURN 'the schedule of ' || id || ' ends before it starts';
    END IF;
  END LOOP;
  RETURN NULL;
END $$;

-- Publishes what a revision.build Job made of an upload. Returns the number of the new
-- revision. The files must be in place before. Call finish_job() in the same transaction,
-- so that all of it is there, or nothing: this does not end the Job.
--
-- p_base is how many revisions the Run had when the build began. If there is a new one
-- since, this refuses with revision-moved: the ids and dates were made for the old one, so
-- the build must begin again. If a build that was asked for later is there already, this
-- refuses with newer-published, so that a second try cannot bring old content back. p_build has item_ids, manifest and schedule. All else is
-- taken from the Job and its upload, not from the worker.
--
-- An item that a learner has used cannot be dropped: run_revisions_guard() refuses that
-- with "item ids in use", and the ids in DETAIL. It has to see what others saved just now,
-- so this needs READ COMMITTED.
CREATE FUNCTION publish_revision(p_job uuid, p_attempt int, p_base int, p_build jsonb) RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  j      job%ROWTYPE;
  r      run%ROWTYPE;
  sha    text;
  fault  text := build_fault(p_build);
  number int;
BEGIN
  IF current_setting('transaction_isolation') <> 'read committed' THEN
    RAISE EXCEPTION 'needs-read-committed' USING ERRCODE = '55000';
  END IF;
  SELECT * INTO j FROM job
   WHERE id = p_job AND attempts = p_attempt AND status = 'processing' AND kind = 'revision.build'
     FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'job-not-yours' USING ERRCODE = '55000';
  END IF;
  IF fault IS NOT NULL THEN
    RAISE EXCEPTION 'bad-build' USING ERRCODE = '22023', DETAIL = fault;
  END IF;
  SELECT u.sha256 INTO sha FROM upload u
   WHERE u.id = j.upload_id AND u.run_id = j.run_id AND u.status = 'complete';
  IF NOT FOUND THEN
    -- A build from the forge needs its commit in the revision, which is not written yet.
    RAISE EXCEPTION 'no-upload' USING ERRCODE = '55000';
  END IF;
  SELECT * INTO r FROM run WHERE id = j.run_id FOR NO KEY UPDATE;
  IF jsonb_array_length(r.revisions) IS DISTINCT FROM p_base THEN
    RAISE EXCEPTION 'revision-moved' USING ERRCODE = '55000';
  END IF;

  -- Someone forgot finish_job(), and the Job was tried again.
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(r.revisions) v
              WHERE starts_with(v ->> 's3_prefix', format('runs/%s/%s-', r.id, j.id))) THEN
    RAISE EXCEPTION 'already-published' USING ERRCODE = '55000';
  END IF;

  IF EXISTS (SELECT 1 FROM job n WHERE n.run_id = r.id AND n.kind = 'revision.build' AND n.status = 'succeeded'
                AND (n.created_at, n.id) > (j.created_at, j.id)) THEN
    RAISE EXCEPTION 'newer-published' USING ERRCODE = '55000';
  END IF;

  number := p_base + 1;
  UPDATE run SET current_rev = number, revisions = r.revisions || jsonb_build_array(jsonb_build_object(
      'rev_no', number,
      'at', to_char(now() AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD"T"HH24:MI:SS"+05:30"'),
      'by', jsonb_build_object('id', j.created_by),
      'note', j.params -> 'note',
      'bundle_sha256', sha,
      's3_prefix', build_prefix(r.id, j.id, j.attempts),
      'manifest', p_build -> 'manifest',
      'item_ids', p_build -> 'item_ids',
      'schedule', p_build -> 'schedule',
      'question_bank_id', j.params -> 'question_bank_id'))
   WHERE id = r.id;
  INSERT INTO audit_event (actor_user_id, action, object_type, object_id, org_id, run_id, detail)
  VALUES (j.created_by, 'revision.append', 'run', r.id, r.org_id, r.id,
          jsonb_build_object('rev_no', number, 'job', j.id));
  -- The build wrote the public copy for the access that the Run had when it began. That can
  -- have changed, and a Run that was taken down must not keep it. So this is always asked
  -- for, and that Job looks at the Run as it is then. The old copy has to go as well.
  INSERT INTO job (kind, created_by, run_id, params)
  VALUES ('run.rebuild_public', j.created_by, r.id, jsonb_build_object('cause', 'revision', 'rev_no', number));
  RETURN number;
END $$;

REVOKE ALL ON FUNCTION build_prefix(uuid, uuid, int), build_fault(jsonb), build_input(uuid, int),
  publish_revision(uuid, int, int, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION build_input(uuid, int), publish_revision(uuid, int, int, jsonb) TO commons_worker;

-- migrate:down
SET LOCAL lock_timeout = '5s';

GRANT UPDATE, DELETE ON job TO commons_app;
DROP FUNCTION publish_revision(uuid, int, int, jsonb);
DROP FUNCTION build_fault(jsonb);
DROP FUNCTION build_input(uuid, int);
DROP FUNCTION build_prefix(uuid, uuid, int);
DROP TRIGGER job_failed ON job;
DROP FUNCTION job_failed();
-- Audit events cannot be deleted, so those with job.fail stay, and are not checked.
ALTER TABLE audit_event DROP CONSTRAINT audit_event_action_check;
ALTER TABLE audit_event ADD CONSTRAINT audit_event_action_check CHECK (action IN (
    'user.create', 'user.login', 'user.onboard', 'user.update',
    'user.identity_lock', 'user.identity_correct', 'user.suspend', 'user.unsuspend',
    'user.read', 'user.erasure_request', 'user.erasure_cancel', 'user.erase',
    'query.unbounded', 'consent.grant', 'consent.withdraw', 'role.grant',
    'role.revoke', 'role.create', 'role.update', 'org.update', 'course.create',
    'course.update', 'run.create', 'run.update', 'run.submit', 'run.approve',
    'run.reject', 'run.archive', 'run.suspend', 'run.restore', 'run.move',
    'run.purge', 'upload.create', 'upload.complete', 'upload.abort',
    'revision.append', 'qb.append', 'enrolment.create', 'enrolment.reactivate',
    'enrolment.withdraw', 'enrolment.remove', 'certificate.issue', 'setting.update',
    'audit.search', 'certificate.revoke', 'consent.read', 'incident.open',
    'incident.close', 'org.create', 'revision.build', 'qb.build',
    'enrolment.complete', 'enrolment.certify', 'notice.create')) NOT VALID;
