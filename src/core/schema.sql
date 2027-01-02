\restrict dbmate

-- Dumped from database version 18.0
-- Dumped by pg_dump version 18.0

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: access_check(uuid, text, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.access_check(p_user uuid, p_permission text, p_chain jsonb) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  SELECT role_has(
    p_user,
    p_permission,
    (SELECT (e ->> 'id')::uuid FROM jsonb_array_elements(p_chain) e WHERE e ->> 'type' = 'run'    LIMIT 1),
    (SELECT (e ->> 'id')::uuid FROM jsonb_array_elements(p_chain) e WHERE e ->> 'type' = 'course' LIMIT 1),
    (SELECT (e ->> 'id')::uuid FROM jsonb_array_elements(p_chain) e WHERE e ->> 'type' = 'org'    LIMIT 1)
  )
$$;


--
-- Name: app_user_apaar_lock(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.app_user_apaar_lock() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
  prior_id    text;
  prior_locks timestamptz;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    prior_id := OLD.apaar_abc_id;
    prior_locks := OLD.apaar_locks_at;
  END IF;

  IF NEW.status = 'erased' THEN
    NEW.apaar_locks_at := NULL;
    RETURN NEW;
  END IF;

  IF NEW.apaar_abc_id IS DISTINCT FROM prior_id
     AND prior_locks <= now()
     AND current_setting('commons.identity_override', true) IS DISTINCT FROM 'on' THEN
    RAISE EXCEPTION 'identity-locked' USING ERRCODE = '23514';
  END IF;

  NEW.apaar_locks_at := prior_locks;
  IF prior_locks IS NULL AND NEW.apaar_abc_id IS NOT NULL THEN
    NEW.apaar_locks_at := now() + coalesce(
      (SELECT (value #>> '{}')::interval FROM platform_setting WHERE key = 'onboarding_window'),
      interval 'P7D');
  END IF;
  RETURN NEW;
END $$;


--
-- Name: app_user_derive_is_minor(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.app_user_derive_is_minor() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  NEW.is_minor := NEW.date_of_birth
    > ((now() AT TIME ZONE 'Asia/Kolkata')::date - interval '18 years')::date;
  RETURN NEW;
END $$;


--
-- Name: app_user_identity_lock(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.app_user_identity_lock() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
  locked boolean;
BEGIN
  IF current_setting('commons.identity_override', true) = 'on'
     OR NEW.status = 'erased' THEN
    RETURN NEW;
  END IF;

  IF OLD.identity_locked_at IS NOT NULL
     AND NEW.identity_locked_at IS DISTINCT FROM OLD.identity_locked_at THEN
    RAISE EXCEPTION 'identity-locked' USING ERRCODE = '23514';
  END IF;

  locked := OLD.identity_locked_at IS NOT NULL OR now() >= OLD.onboarding_ends_at;

  IF locked AND NEW.onboarding_ends_at IS DISTINCT FROM OLD.onboarding_ends_at THEN
    RAISE EXCEPTION 'identity-locked' USING ERRCODE = '23514';
  END IF;

  -- A User who has not finished on-boarding may still fill empty fields.
  IF locked AND (
       (NEW.legal_name IS DISTINCT FROM OLD.legal_name
        AND (OLD.onboarding_finished_at IS NOT NULL OR OLD.legal_name IS NOT NULL))
       OR
       (NEW.date_of_birth IS DISTINCT FROM OLD.date_of_birth
        AND (OLD.onboarding_finished_at IS NOT NULL OR OLD.date_of_birth IS NOT NULL))
     ) THEN
    RAISE EXCEPTION 'identity-locked' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END $$;


--
-- Name: audit_event_ensure_partitions(integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.audit_event_ensure_partitions(months_ahead integer DEFAULT 12) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    SET "TimeZone" TO 'Asia/Kolkata'
    AS $$
DECLARE
  month timestamptz;
  part  text;
BEGIN
  IF months_ahead IS NULL OR months_ahead NOT BETWEEN 0 AND 24 THEN
    RAISE EXCEPTION 'months_ahead must be from 0 to 24' USING ERRCODE = '22023';
  END IF;
  FOR i IN 0 .. months_ahead LOOP
    month := date_trunc('month', now()) + make_interval(months => i);
    part := 'audit_event_' || to_char(month, 'YYYY_MM');
    IF to_regclass('public.' || part) IS NULL THEN
      EXECUTE format('CREATE TABLE public.%I PARTITION OF public.audit_event FOR VALUES FROM (%L) TO (%L)',
                     part, month, month + interval '1 month');
      EXECUTE format('REVOKE ALL ON public.%I FROM commons_app', part);
    END IF;
  END LOOP;
END $$;


--
-- Name: build_fault(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.build_fault(p_build jsonb) RETURNS text
    LANGUAGE plpgsql STABLE
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $_$
DECLARE
  items jsonb := p_build -> 'manifest' -> 'items';
  ids   text[];
  id    text;
  entry jsonb;
  k     text;
  v     jsonb;
BEGIN
  -- A Run holds 256 MB of revisions, and none can be removed. A manifest.json has at most 1 MB.
  IF octet_length(p_build::text) > 4000000 THEN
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
  -- One field of another type, and the API cannot read the revision at all, or no later
  -- build can number its items. A new field needs a migration.
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(items) i
              WHERE jsonb_typeof(i) <> 'object'
                 OR EXISTS (SELECT 1 FROM unnest(ARRAY['item_id', 'title', 'kind', 'path']) f
                             WHERE jsonb_typeof(i -> f) IS DISTINCT FROM 'string')
                 OR jsonb_typeof(i -> 'flags') IS DISTINCT FROM 'object'
                 OR jsonb_path_exists(i, 'strict $.flags.* ? (@.type() != "boolean")')
                 OR (i -> 'flags') - ARRAY['teaser', 'preview', 'hidden'] <> '{}'
                 OR i - ARRAY['item_id', 'title', 'kind', 'path', 'flags', 'was', 'was_in'] <> '{}'
                 OR jsonb_typeof(i -> 'was') <> 'string'
                 OR jsonb_typeof(i -> 'was_in') <> 'number' OR i ->> 'was_in' !~ '^\d{1,9}$') THEN
    RETURN 'an item needs item_id, title, kind and path as text, flags that are true or false, and no other field than was and was_in';
  END IF;
  ids := ARRAY(SELECT jsonb_array_elements_text(p_build -> 'item_ids') ORDER BY 1);
  IF ids IS DISTINCT FROM ARRAY(SELECT DISTINCT i ->> 'item_id' FROM jsonb_array_elements(items) i ORDER BY 1)
     OR cardinality(ids) <> jsonb_array_length(items) THEN
    RETURN 'item_ids and manifest.items differ';
  END IF;
  -- Go reads "Items" as items.
  IF EXISTS (SELECT 1 FROM jsonb_object_keys(p_build -> 'manifest') name WHERE name !~ '^[a-z_]+$') THEN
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
END $_$;


--
-- Name: build_given_back(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.build_given_back() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
BEGIN
  INSERT INTO job (kind, created_by, run_id, params)
  VALUES ('run.rebuild_public', NEW.created_by, NEW.run_id, '{"cause": "build tried again"}');
  RETURN NULL;
END $$;


--
-- Name: build_input(uuid, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.build_input(p_job uuid, p_attempt integer) RETURNS TABLE(run_id uuid, run_short text, run_status text, access_mode text, access_audience text, revisions jsonb, s3_prefix text, upload_key text, upload_sha256 text, upload_bytes bigint)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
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


--
-- Name: build_prefix(uuid, uuid, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.build_prefix(p_run uuid, p_job uuid, p_attempt integer) RETURNS text
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
  SELECT format('runs/%s/%s-%s/', p_run, p_job, p_attempt)
$$;


--
-- Name: build_published(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.build_published(p_run uuid, p_job uuid) RETURNS text
    LANGUAGE sql STABLE
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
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


--
-- Name: caller_ready(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.caller_ready() RETURNS uuid
    LANGUAGE plpgsql STABLE
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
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


--
-- Name: cleanup_expired(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.cleanup_expired() RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
  DELETE FROM idempotency_key WHERE expires_at < now();
  DELETE FROM job WHERE status IN ('succeeded', 'failed') AND finished_at < now() - interval '30 days';
  DELETE FROM upload u WHERE u.created_at < now() - interval '30 days'
    AND NOT EXISTS (SELECT 1 FROM job j WHERE j.upload_id = u.id AND j.status IN ('queued', 'processing'));
$$;


--
-- Name: complete_self(uuid, inet, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.complete_self(p_enrolment uuid, p_client_ip inet DEFAULT NULL::inet, p_request_id text DEFAULT NULL::text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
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


--
-- Name: core_uid(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.core_uid() RETURNS uuid
    LANGUAGE sql STABLE
    AS $$
  SELECT nullif(current_setting('commons.user_id', true), '')::uuid
$$;


--
-- Name: end_lapsed_enrolments(integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.end_lapsed_enrolments(p_limit integer DEFAULT 100) RETURNS TABLE(enrolment_id uuid, user_id uuid, run_id uuid)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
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


--
-- Name: end_run_learner(uuid, text, inet, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.end_run_learner(p_grant uuid, p_reason text, p_client_ip inet DEFAULT NULL::inet, p_request_id text DEFAULT NULL::text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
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


--
-- Name: enrol_self(uuid, inet, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.enrol_self(p_run uuid, p_client_ip inet DEFAULT NULL::inet, p_request_id text DEFAULT NULL::text) RETURNS TABLE(enrolment_id uuid, reactivated boolean)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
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


--
-- Name: fail_job(uuid, integer, jsonb, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.fail_job(p_job uuid, p_attempt integer, p_problem jsonb, p_again boolean DEFAULT false) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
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


--
-- Name: find_user_by_email(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.find_user_by_email(p_email text) RETURNS TABLE(id uuid, legal_name text)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM user_permissions(core_uid()) p
                  WHERE p.permission = 'user.read' OR p.permission LIKE 'role.grant:%') THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY SELECT u.id, u.legal_name FROM app_user u
                WHERE lower(u.email) = lower(p_email) AND u.status <> 'erased';
END $$;


--
-- Name: finish_job(uuid, integer, jsonb, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.finish_job(p_job uuid, p_attempt integer, p_result jsonb, p_warnings jsonb DEFAULT '[]'::jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
BEGIN
  UPDATE job j SET status = 'succeeded', finished_at = now(), result = p_result,
                   problem = NULL, warnings = coalesce(p_warnings, '[]')
   WHERE j.id = p_job AND j.attempts = p_attempt AND j.status = 'processing';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'job-not-yours' USING ERRCODE = '55000';
  END IF;
END $$;


--
-- Name: forbid_change(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.forbid_change() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  RAISE EXCEPTION '% is append-only', TG_TABLE_NAME USING ERRCODE = '23514';
END $$;


--
-- Name: forum_display_names(uuid[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.forum_display_names(p_ids uuid[]) RETURNS TABLE(id uuid, display_name text)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
BEGIN
  IF core_uid() IS NOT NULL THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  ELSIF cardinality(p_ids) > 100 THEN
    RAISE EXCEPTION 'too-many-ids' USING ERRCODE = '22023';
  END IF;
  RETURN QUERY SELECT u.id, u.display_name FROM app_user u WHERE u.id = ANY (p_ids);
END $$;


--
-- Name: forum_permission_holders(text, uuid, uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.forum_permission_holders(p_permission text, p_run uuid, p_course uuid, p_org uuid) RETURNS TABLE(user_id uuid)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
BEGIN
  IF core_uid() IS NOT NULL THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  ELSIF (p_permission IN (
    'report.handle', 'run.write', 'grievance.handle',
    'note.create', 'note.read', 'post.moderate', 'infraction.record'
  )) IS NOT TRUE THEN
    RAISE EXCEPTION 'permission-not-allowed' USING ERRCODE = '22023';
  END IF;
  RETURN QUERY
    SELECT DISTINCT g.user_id
      FROM role_grant g
      JOIN role r     ON r.id = g.role_id
      JOIN app_user u ON u.id = g.user_id
     WHERE u.status = 'active'
       AND r.permissions ? p_permission
       AND g.valid_from <= now()
       AND (g.valid_to IS NULL OR g.valid_to > now())
       AND (g.scope_type = 'platform'
         OR (g.scope_type = 'run'    AND g.scope_id = p_run)
         OR (g.scope_type = 'course' AND g.scope_id = p_course)
         OR (g.scope_type = 'org'    AND g.scope_id = p_org))
     ORDER BY g.user_id;
END $$;


--
-- Name: grant_run_creator(uuid, inet, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.grant_run_creator(p_run uuid, p_client_ip inet DEFAULT NULL::inet, p_request_id text DEFAULT NULL::text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  me uuid := caller_ready();
  r  run%ROWTYPE;
  n  int;
BEGIN
  SELECT * INTO r FROM run WHERE id = p_run FOR NO KEY UPDATE;
  IF NOT FOUND OR NOT role_has(me, 'run.create', NULL, r.course_id, r.org_id) THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  IF r.status <> 'draft'
     OR EXISTS (SELECT 1 FROM role_grant g WHERE g.scope_type = 'run' AND g.scope_id = r.id) THEN
    RAISE EXCEPTION 'invalid-transition' USING ERRCODE = '23514';
  END IF;

  WITH given AS (
    INSERT INTO role_grant (user_id, role_id, scope_type, scope_id, granted_by)
    SELECT me, ro.id, 'run', r.id, me FROM role ro WHERE ro.name IN ('author', 'course_moderator')
    RETURNING id, role_id)
  INSERT INTO audit_event (actor_user_id, action, object_type, object_id, org_id, run_id, client_ip, request_id, detail)
  SELECT me, 'role.grant', 'role_grant', given.id, r.org_id, r.id, p_client_ip, p_request_id,
         jsonb_build_object('role', ro.name, 'scope_type', 'run', 'user', me, 'reason', 'run creator')
    FROM given JOIN role ro ON ro.id = given.role_id;
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 2 THEN
    RAISE EXCEPTION 'a role of the creator is missing' USING ERRCODE = '23503';
  END IF;
END $$;


--
-- Name: grant_run_learner(uuid, uuid, timestamp with time zone, timestamp with time zone, inet, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.grant_run_learner(p_user uuid, p_run uuid, p_valid_from timestamp with time zone DEFAULT NULL::timestamp with time zone, p_valid_to timestamp with time zone DEFAULT NULL::timestamp with time zone, p_client_ip inet DEFAULT NULL::inet, p_request_id text DEFAULT NULL::text) RETURNS TABLE(grant_id uuid, enrolment_id uuid, reactivated boolean)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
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


--
-- Name: item_use_guard(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.item_use_guard() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
  revs jsonb;
BEGIN
  SELECT r.revisions INTO revs
  FROM run r JOIN enrolment e ON e.run_id = r.id
  WHERE e.id = NEW.enrolment_id
  FOR SHARE OF r;

  IF NOT coalesce((revs -> -1 -> 'item_ids') ? NEW.item_id, false) THEN
    RAISE EXCEPTION 'item id not in the latest revision' USING ERRCODE = '23514';
  END IF;
  -- Nested, because progress has no rev_no.
  IF TG_TABLE_NAME = 'attempt' THEN
    IF NOT EXISTS (
      SELECT 1 FROM jsonb_array_elements(revs) AS x
      WHERE x -> 'rev_no' = to_jsonb(NEW.rev_no) AND (x -> 'item_ids') ? NEW.item_id
    ) THEN
      RAISE EXCEPTION 'item id not in revision rev_no' USING ERRCODE = '23514';
    END IF;
  END IF;
  RETURN NEW;
END $$;


--
-- Name: job_failed(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.job_failed() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $_$
DECLARE
  the_org  uuid;
  the_name text;
  the_course uuid := NEW.course_id;
  again    boolean;
  there    text := build_published(NEW.run_id, NEW.id);
  -- What people read. A title has no full stop.
  reason   text := left(coalesce(
    CASE WHEN jsonb_typeof(NEW.problem -> 'detail') = 'string' THEN nullif(btrim(NEW.problem ->> 'detail'), '') END,
    CASE WHEN jsonb_typeof(NEW.problem -> 'title') = 'string' THEN nullif(btrim(NEW.problem ->> 'title'), '') END), 500);
BEGIN
  SELECT r.org_id, r.course_id, left(r.name, 200) INTO the_org, the_course, the_name FROM run r WHERE r.id = NEW.run_id;
  IF NOT FOUND THEN
    the_course := NEW.course_id;
    SELECT c.org_id INTO the_org FROM course c WHERE c.id = NEW.course_id;
  END IF;

  again := CASE NEW.kind
    -- If it was published, someone forgot finish_job(). To upload again would not help.
    WHEN 'revision.build' THEN there IS DISTINCT FROM 'this'
                               AND role_has(NEW.created_by, 'revision.append', NEW.run_id, the_course, the_org)
    -- An author of any Run of the Course may write its question bank (docs/data-model.md).
    WHEN 'qb.build' THEN role_has(NEW.created_by, 'qb.write', NULL, the_course, the_org)
                      OR EXISTS (SELECT 1 FROM run r WHERE r.course_id = the_course
                                    AND role_has(NEW.created_by, 'qb.write', r.id, the_course, the_org))
    ELSE false END;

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
      CASE WHEN there = 'newer' THEN ' A version that was sent later is published already, so there is nothing to do.'
           WHEN NEW.upload_id IS NOT NULL THEN ' To try again, upload the file once more.'
           WHEN NEW.kind = 'qb.build' THEN ' Please try again.' END,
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
END $_$;


--
-- Name: job_tries(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.job_tries(p_kind text) RETURNS integer
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
  SELECT CASE p_kind WHEN 'run.rejection_note' THEN 50 ELSE 3 END
$$;


--
-- Name: keep_job(uuid, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.keep_job(p_job uuid, p_attempt integer) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
BEGIN
  UPDATE job j SET status = 'processing'
   WHERE j.id = p_job AND j.attempts = p_attempt AND j.status = 'processing';
  RETURN FOUND;
END $$;


--
-- Name: lapsed_enrolments(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.lapsed_enrolments() RETURNS TABLE(id uuid, run_id uuid, status text)
    LANGUAGE sql STABLE
    AS $$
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


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: run; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.run (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    course_id uuid NOT NULL,
    org_id uuid NOT NULL,
    code text NOT NULL,
    name text NOT NULL,
    starts_at timestamp with time zone,
    ends_at timestamp with time zone,
    enrol_opens_at timestamp with time zone,
    enrol_closes_at timestamp with time zone,
    capacity integer,
    certificate_rules jsonb,
    meta jsonb DEFAULT '{}'::jsonb NOT NULL,
    revisions jsonb DEFAULT '[]'::jsonb NOT NULL,
    current_rev integer,
    status text DEFAULT 'draft'::text NOT NULL,
    access_mode text DEFAULT 'closed'::text NOT NULL,
    access_audience text,
    approved_by uuid,
    approved_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT run_access_audience_check CHECK ((access_audience = ANY (ARRAY['all'::text, 'run_auditor'::text]))),
    CONSTRAINT run_access_mode_check CHECK ((access_mode = ANY (ARRAY['open'::text, 'preview'::text, 'closed'::text]))),
    CONSTRAINT run_approval_complete CHECK (((approved_by IS NULL) = (approved_at IS NULL))),
    CONSTRAINT run_audience_matches_mode CHECK (((access_mode = 'closed'::text) = (access_audience IS NULL))),
    CONSTRAINT run_capacity_check CHECK ((capacity > 0)),
    CONSTRAINT run_code_check CHECK ((code ~ '^[0-9a-f]{3}$'::text)),
    CONSTRAINT run_current_rev_exists CHECK (((current_rev >= 1) AND (current_rev <= jsonb_array_length(revisions)))),
    CONSTRAINT run_ends_after_start CHECK ((ends_at > starts_at)),
    CONSTRAINT run_enrol_closes_after_opens CHECK ((enrol_closes_at > enrol_opens_at)),
    CONSTRAINT run_meta_check CHECK ((jsonb_typeof(meta) = 'object'::text)),
    CONSTRAINT run_revisions_check CHECK ((jsonb_typeof(revisions) = 'array'::text)),
    CONSTRAINT run_status_check CHECK ((status = ANY (ARRAY['draft'::text, 'submitted'::text, 'scheduled'::text, 'enrolling'::text, 'running'::text, 'closed'::text, 'archived'::text, 'suspended'::text]))),
    CONSTRAINT run_suspended_keeps_status CHECK (((status <> 'suspended'::text) OR (meta ? 'suspended_from'::text)))
);


--
-- Name: learner_add(uuid, public.run, text, timestamp with time zone, timestamp with time zone, inet, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.learner_add(p_user uuid, p_run public.run, p_source text, p_valid_from timestamp with time zone, p_valid_to timestamp with time zone, p_client_ip inet, p_request_id text) RETURNS TABLE(enrolment_id uuid, grant_id uuid, reactivated boolean)
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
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


--
-- Name: learner_end(uuid, uuid, uuid, text, inet, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.learner_end(p_user uuid, p_run uuid, p_org uuid, p_reason text, p_client_ip inet, p_request_id text) RETURNS void
    LANGUAGE sql
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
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


--
-- Name: lookup_users(uuid[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.lookup_users(p_ids uuid[]) RETURNS TABLE(id uuid, display_name text, legal_name text)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
  SELECT u.id, u.display_name, CASE WHEN m.may THEN u.legal_name END
    FROM app_user u
   CROSS JOIN LATERAL (SELECT may_read_user(u.id) AS may) m
   WHERE u.id = ANY (p_ids)
     AND (m.may OR u.id = core_uid() OR EXISTS (
       SELECT 1 FROM role_grant g
         LEFT JOIN run r ON g.scope_type = 'run' AND r.id = g.scope_id
         LEFT JOIN course c ON c.id = CASE g.scope_type WHEN 'course' THEN g.scope_id ELSE r.course_id END
        WHERE g.user_id = u.id
          AND role_has(core_uid(), 'role.read', r.id, c.id,
                       CASE g.scope_type WHEN 'org' THEN g.scope_id ELSE c.org_id END)))
$$;


--
-- Name: mark_notice_read(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.mark_notice_read(p_notice uuid) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
BEGIN
  UPDATE notice SET read_at = coalesce(read_at, now()) WHERE id = p_notice AND user_id = core_uid();
  RETURN FOUND;
END $$;


--
-- Name: may_read_user(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.may_read_user(p_user uuid) RETURNS boolean
    LANGUAGE sql STABLE
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
  SELECT role_has(core_uid(), 'user.read', NULL, NULL, NULL) OR EXISTS (
    SELECT 1 FROM role_grant m
      LEFT JOIN run r ON m.scope_type = 'run' AND r.id = m.scope_id
      LEFT JOIN course c ON c.id = CASE m.scope_type WHEN 'course' THEN m.scope_id ELSE r.course_id END
     WHERE m.user_id = p_user
       AND m.scope_type IN ('org', 'course', 'run')
       AND m.valid_from <= now() AND (m.valid_to IS NULL OR m.valid_to > now())
       AND role_has(core_uid(), 'user.read', NULL, NULL,
                    CASE m.scope_type WHEN 'org' THEN m.scope_id ELSE c.org_id END))
$$;


--
-- Name: move_due_runs(integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.move_due_runs(p_limit integer DEFAULT 100) RETURNS TABLE(run_id uuid, old_status text, new_status text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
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


--
-- Name: notify_account(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.notify_account(p_user uuid, p_text text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  me uuid := caller_ready();
BEGIN
  IF NOT (role_has(me, 'user.suspend', NULL, NULL, NULL)
       OR role_has(me, 'user.correct_identity', NULL, NULL, NULL)) THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  INSERT INTO notice (user_id, kind, text) VALUES (p_user, 'account', p_text);
END $$;


--
-- Name: notify_consent_change(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.notify_consent_change(p_text text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
BEGIN
  IF NOT role_has(caller_ready(), 'setting.update', NULL, NULL, NULL) THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  INSERT INTO notice (user_id, kind, text)
  SELECT u.id, 'consent', p_text FROM app_user u WHERE u.status <> 'erased';
END $$;


--
-- Name: notify_forum(uuid, text, text, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.notify_forum(p_user uuid, p_text text, p_ref text, p_key uuid) RETURNS TABLE(id uuid, user_id uuid, ref text, created_at timestamp with time zone, read_at timestamp with time zone, is_new boolean)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
BEGIN
  IF core_uid() IS NOT NULL THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  ELSIF p_key IS NULL THEN
    RAISE EXCEPTION 'key-required' USING ERRCODE = '22023';
  ELSIF NOT EXISTS (SELECT 1 FROM app_user u WHERE u.id = p_user AND u.status <> 'erased') THEN
    RAISE EXCEPTION 'not-found' USING ERRCODE = 'P0002';
  END IF;
  RETURN QUERY
    INSERT INTO notice AS n (user_id, kind, text, ref, idempotency_key)
    VALUES (p_user, 'forum', p_text, p_ref, p_key)
    ON CONFLICT ON CONSTRAINT notice_idempotency_key_key DO NOTHING
    RETURNING n.id, n.user_id, n.ref, n.created_at, n.read_at, true;
  IF NOT FOUND THEN
    RETURN QUERY SELECT n.id, n.user_id, n.ref, n.created_at, n.read_at, false
                   FROM notice n WHERE n.idempotency_key = p_key;
  END IF;
END $$;


--
-- Name: notify_run_authors(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.notify_run_authors(p_run uuid, p_text text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  me uuid := caller_ready();
BEGIN
  IF NOT run_scope_has(me, 'run.reject', p_run) THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  INSERT INTO notice (user_id, kind, text)
  SELECT DISTINCT g.user_id, 'run', p_text
    FROM run ru
    JOIN role_grant g ON (g.scope_type = 'run' AND g.scope_id = ru.id)
                      OR (g.scope_type = 'course' AND g.scope_id = ru.course_id)
                      OR (g.scope_type = 'org' AND g.scope_id = ru.org_id)
    JOIN role ro ON ro.id = g.role_id AND ro.name = 'author'
   WHERE ru.id = p_run
     AND g.valid_from <= now() AND (g.valid_to IS NULL OR g.valid_to > now());
END $$;


--
-- Name: notify_run_learners(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.notify_run_learners(p_run uuid, p_text text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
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


--
-- Name: public_copy_input(uuid, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.public_copy_input(p_job uuid, p_attempt integer) RETURNS TABLE(run_id uuid, run_status text, access_mode text, access_audience text, revision jsonb, building text[])
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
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


--
-- Name: publish_revision(uuid, integer, integer, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.publish_revision(p_job uuid, p_attempt integer, p_base integer, p_build jsonb) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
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
  -- These come before the next one: to build again would not help.
  CASE build_published(r.id, j.id)
    WHEN 'this' THEN RAISE EXCEPTION 'already-published' USING ERRCODE = '55000';
    WHEN 'newer' THEN RAISE EXCEPTION 'newer-published' USING ERRCODE = '55000';
    ELSE NULL;
  END CASE;
  IF jsonb_array_length(r.revisions) IS DISTINCT FROM p_base THEN
    RAISE EXCEPTION 'revision-moved' USING ERRCODE = '55000';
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


--
-- Name: queue_rejection_note(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.queue_rejection_note(p_run uuid, p_reason text) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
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


--
-- Name: app_user; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.app_user (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    oidc_subject text NOT NULL,
    legal_name text,
    date_of_birth date,
    is_minor boolean,
    apaar_abc_id text,
    apaar_locks_at timestamp with time zone,
    identity_locked_at timestamp with time zone,
    onboarding_ends_at timestamp with time zone NOT NULL,
    onboarding_finished_at timestamp with time zone,
    email text,
    status text DEFAULT 'active'::text NOT NULL,
    meta jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    last_auth_time timestamp with time zone,
    display_name text DEFAULT 'Curious Koel'::text NOT NULL,
    guardian_email text,
    CONSTRAINT app_user_display_name_valid CHECK ((((char_length(display_name) >= 1) AND (char_length(display_name) <= 64)) AND (display_name ~ '[[:alpha:]]'::text))),
    CONSTRAINT app_user_email_present CHECK (((status = 'erased'::text) OR (email IS NOT NULL))),
    CONSTRAINT app_user_erased_display_name CHECK (((status <> 'erased'::text) OR (display_name = 'erased user'::text))),
    CONSTRAINT app_user_erased_guardian_email CHECK (((status <> 'erased'::text) OR (guardian_email IS NULL))),
    CONSTRAINT app_user_erased_scrubbed CHECK (((status <> 'erased'::text) OR ((legal_name IS NULL) AND (date_of_birth IS NULL) AND (is_minor IS NULL) AND (apaar_abc_id IS NULL) AND (email IS NULL) AND (meta = '{}'::jsonb)))),
    CONSTRAINT app_user_meta_check CHECK ((jsonb_typeof(meta) = 'object'::text)),
    CONSTRAINT app_user_status_check CHECK ((status = ANY (ARRAY['active'::text, 'suspended'::text, 'erasure_pending'::text, 'erased'::text])))
);


--
-- Name: read_user(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.read_user(p_user uuid) RETURNS SETOF public.app_user
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
  SELECT u.* FROM app_user u
   WHERE u.id = p_user
     AND (may_read_user(u.id) OR (u.status = 'erased' AND EXISTS (
       SELECT 1 FROM role_grant g
        WHERE g.user_id = core_uid() AND g.scope_type = 'org'
          AND role_has(core_uid(), 'user.read', NULL, NULL, g.scope_id))))
$$;


--
-- Name: refresh_is_minor(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.refresh_is_minor() RETURNS bigint
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
  WITH due AS (
    SELECT u.id FROM app_user u
     WHERE u.is_minor
       AND u.date_of_birth <= ((now() AT TIME ZONE 'Asia/Kolkata')::date - interval '18 years')::date
       FOR NO KEY UPDATE SKIP LOCKED
  ), refreshed AS (
    UPDATE app_user u SET is_minor = false FROM due WHERE u.id = due.id
    RETURNING u.id
  )
  SELECT count(*) FROM refreshed;
$$;


--
-- Name: requeue_lost_jobs(jsonb, interval); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.requeue_lost_jobs(p_problem jsonb, p_silent interval DEFAULT '00:05:00'::interval) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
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


--
-- Name: resolve_user_at_sign_in(text, text, text, inet, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.resolve_user_at_sign_in(p_subject text, p_email text, p_display_name text, p_client_ip inet DEFAULT NULL::inet, p_request_id text DEFAULT NULL::text) RETURNS SETOF public.app_user
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  -- Every User has this role on the platform (docs/api.md, flow 1).
  first_role CONSTANT text := 'run_auditor';
  found_user app_user%ROWTYPE;
  grant_id   uuid;
BEGIN
  IF p_subject IS NULL OR btrim(p_subject) = '' THEN
    RAISE EXCEPTION 'the subject is missing' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO found_user FROM app_user WHERE oidc_subject = p_subject;
  IF NOT FOUND THEN
    IF p_email IS NULL OR btrim(p_email) = '' THEN
      RETURN;
    END IF;

    INSERT INTO app_user (oidc_subject, email, display_name, onboarding_ends_at)
    VALUES (p_subject, p_email, p_display_name, now() + coalesce(
      (SELECT (value #>> '{}')::interval FROM platform_setting WHERE key = 'onboarding_window'),
      interval 'P7D'))
    ON CONFLICT (oidc_subject) DO NOTHING
    RETURNING * INTO found_user;

    IF FOUND THEN
      INSERT INTO role_grant (user_id, role_id, scope_type)
      SELECT found_user.id, id, 'platform' FROM role WHERE name = first_role
      RETURNING id INTO grant_id;
      IF grant_id IS NULL THEN
        RAISE EXCEPTION 'the role % is missing', first_role USING ERRCODE = '23503';
      END IF;

      INSERT INTO audit_event (actor_user_id, action, object_type, object_id, client_ip, request_id, detail)
      VALUES
        (found_user.id, 'user.create', 'user', found_user.id, p_client_ip, p_request_id, '{}'),
        (NULL, 'role.grant', 'role_grant', grant_id, p_client_ip, p_request_id,
         jsonb_build_object('role', first_role, 'scope_type', 'platform', 'user', found_user.id));
    ELSE
      -- Another first call of the same User was quicker, and made everything.
      SELECT * INTO found_user FROM app_user WHERE oidc_subject = p_subject;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'the User was made at the same time, try again' USING ERRCODE = '40001';
      END IF;
    END IF;
  END IF;

  PERFORM set_config('commons.user_id', found_user.id::text, true);
  RETURN NEXT found_user;
END $$;


--
-- Name: role_has(uuid, text, uuid, uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.role_has(p_user uuid, p_permission text, p_run uuid, p_course uuid, p_org uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  SELECT EXISTS (
    SELECT 1
      FROM role_grant g
      JOIN role r     ON r.id = g.role_id
      JOIN app_user u ON u.id = g.user_id
     WHERE g.user_id = p_user
       AND u.status = 'active'
       AND r.permissions ? p_permission
       AND g.valid_from <= now()
       AND (g.valid_to IS NULL OR g.valid_to > now())
       AND (g.scope_type = 'platform'
         OR (g.scope_type = 'run'    AND p_run    IS NOT NULL AND g.scope_id = p_run)
         OR (g.scope_type = 'course' AND p_course IS NOT NULL AND g.scope_id = p_course)
         OR (g.scope_type = 'org'    AND p_org    IS NOT NULL AND g.scope_id = p_org))
  )
$$;


--
-- Name: run_revisions_guard(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.run_revisions_guard() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  old_len int := jsonb_array_length(OLD.revisions);
  new_len int;
  entry   jsonb;
  missing text;
BEGIN
  IF jsonb_typeof(NEW.revisions) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'run.revisions must be an array' USING ERRCODE = '23514';
  END IF;
  new_len := jsonb_array_length(NEW.revisions);
  IF new_len < old_len OR EXISTS (
    SELECT 1 FROM generate_series(0, old_len - 1) AS i
    WHERE NEW.revisions -> i IS DISTINCT FROM OLD.revisions -> i
  ) THEN
    RAISE EXCEPTION 'run.revisions is append-only' USING ERRCODE = '23514';
  END IF;

  FOR i IN old_len .. new_len - 1 LOOP
    entry := NEW.revisions -> i;
    IF jsonb_typeof(entry -> 'item_ids') IS DISTINCT FROM 'array' THEN
      RAISE EXCEPTION 'a revision needs an item_ids array' USING ERRCODE = '23514';
    END IF;
    SELECT string_agg(used.item_id, ',' ORDER BY used.item_id) INTO missing
    FROM (
      SELECT a.item_id FROM attempt a
        JOIN enrolment e ON e.id = a.enrolment_id WHERE e.run_id = NEW.id
      UNION
      SELECT p.item_id FROM progress p
        JOIN enrolment e ON e.id = p.enrolment_id WHERE e.run_id = NEW.id
    ) AS used
    WHERE NOT (entry -> 'item_ids') ? used.item_id;
    IF missing IS NOT NULL THEN
      -- DETAIL carries the ids for the item-ids-in-use problem.
      RAISE EXCEPTION 'item ids in use' USING ERRCODE = '23514', DETAIL = missing;
    END IF;
  END LOOP;
  RETURN NEW;
END $$;


--
-- Name: run_scope_has(uuid, text, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.run_scope_has(p_user uuid, p_permission text, p_run uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  SELECT EXISTS (
    SELECT 1
      FROM run r
      JOIN course c ON c.id = r.course_id
     WHERE r.id = p_run
       AND role_has(p_user, p_permission, r.id, c.id, r.org_id)
  )
$$;


--
-- Name: set_updated_at(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END $$;


--
-- Name: take_job(text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.take_job(p_kinds text[]) RETURNS TABLE(id uuid, kind text, created_by uuid, run_id uuid, course_id uuid, upload_id uuid, params jsonb, attempts integer)
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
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


--
-- Name: user_permissions(uuid, text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.user_permissions(p_user uuid, p_names text[] DEFAULT NULL::text[]) RETURNS TABLE(permission text, scope_type text, scope_id uuid)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  SELECT DISTINCT p.permission, g.scope_type, g.scope_id
    FROM role_grant g
    JOIN role r     ON r.id = g.role_id
    JOIN app_user u ON u.id = g.user_id
   CROSS JOIN LATERAL jsonb_array_elements_text(r.permissions) AS p (permission)
   WHERE g.user_id = p_user
     AND u.status = 'active'
     AND g.valid_from <= now()
     AND (g.valid_to IS NULL OR g.valid_to > now())
     AND (p_names IS NULL OR p.permission = ANY (p_names))
$$;


--
-- Name: withdraw_self(uuid, inet, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.withdraw_self(p_enrolment uuid, p_client_ip inet DEFAULT NULL::inet, p_request_id text DEFAULT NULL::text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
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


--
-- Name: attempt; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.attempt (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    enrolment_id uuid NOT NULL,
    item_id text NOT NULL,
    rev_no integer NOT NULL,
    generated jsonb,
    submitted_at timestamp with time zone,
    answers jsonb,
    score numeric,
    graded_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT attempt_rev_no_check CHECK ((rev_no >= 1))
);


--
-- Name: audit_event; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.audit_event (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    actor_user_id uuid,
    action text NOT NULL,
    object_type text,
    object_id uuid,
    client_ip inet,
    request_id text,
    detail jsonb DEFAULT '{}'::jsonb NOT NULL,
    org_id uuid,
    run_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT audit_event_action_check CHECK ((action = ANY (ARRAY['user.create'::text, 'user.login'::text, 'user.onboard'::text, 'user.update'::text, 'user.identity_lock'::text, 'user.identity_correct'::text, 'user.suspend'::text, 'user.unsuspend'::text, 'user.read'::text, 'user.erasure_request'::text, 'user.erasure_cancel'::text, 'user.erase'::text, 'query.unbounded'::text, 'consent.grant'::text, 'consent.withdraw'::text, 'role.grant'::text, 'role.revoke'::text, 'role.create'::text, 'role.update'::text, 'org.update'::text, 'course.create'::text, 'course.update'::text, 'run.create'::text, 'run.update'::text, 'run.submit'::text, 'run.approve'::text, 'run.reject'::text, 'run.archive'::text, 'run.suspend'::text, 'run.restore'::text, 'run.move'::text, 'run.purge'::text, 'upload.create'::text, 'upload.complete'::text, 'upload.abort'::text, 'revision.append'::text, 'qb.append'::text, 'enrolment.create'::text, 'enrolment.reactivate'::text, 'enrolment.withdraw'::text, 'enrolment.remove'::text, 'certificate.issue'::text, 'setting.update'::text, 'audit.search'::text, 'certificate.revoke'::text, 'consent.read'::text, 'incident.open'::text, 'incident.close'::text, 'org.create'::text, 'revision.build'::text, 'qb.build'::text, 'enrolment.complete'::text, 'enrolment.certify'::text, 'notice.create'::text, 'job.fail'::text]))),
    CONSTRAINT audit_event_check CHECK (((object_type IS NULL) = (object_id IS NULL))),
    CONSTRAINT audit_event_object_type_check CHECK ((object_type = ANY (ARRAY['user'::text, 'consent'::text, 'role_grant'::text, 'role'::text, 'org'::text, 'course'::text, 'run'::text, 'upload'::text, 'question_bank'::text, 'enrolment'::text, 'certificate'::text, 'setting'::text])))
)
PARTITION BY RANGE (occurred_at);


--
-- Name: audit_event_2027_01; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.audit_event_2027_01 (
    id uuid DEFAULT gen_random_uuid() CONSTRAINT audit_event_id_not_null NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_occurred_at_not_null NOT NULL,
    actor_user_id uuid,
    action text CONSTRAINT audit_event_action_not_null NOT NULL,
    object_type text,
    object_id uuid,
    client_ip inet,
    request_id text,
    detail jsonb DEFAULT '{}'::jsonb CONSTRAINT audit_event_detail_not_null NOT NULL,
    org_id uuid,
    run_id uuid,
    created_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_created_at_not_null NOT NULL,
    CONSTRAINT audit_event_action_check CHECK ((action = ANY (ARRAY['user.create'::text, 'user.login'::text, 'user.onboard'::text, 'user.update'::text, 'user.identity_lock'::text, 'user.identity_correct'::text, 'user.suspend'::text, 'user.unsuspend'::text, 'user.read'::text, 'user.erasure_request'::text, 'user.erasure_cancel'::text, 'user.erase'::text, 'query.unbounded'::text, 'consent.grant'::text, 'consent.withdraw'::text, 'role.grant'::text, 'role.revoke'::text, 'role.create'::text, 'role.update'::text, 'org.update'::text, 'course.create'::text, 'course.update'::text, 'run.create'::text, 'run.update'::text, 'run.submit'::text, 'run.approve'::text, 'run.reject'::text, 'run.archive'::text, 'run.suspend'::text, 'run.restore'::text, 'run.move'::text, 'run.purge'::text, 'upload.create'::text, 'upload.complete'::text, 'upload.abort'::text, 'revision.append'::text, 'qb.append'::text, 'enrolment.create'::text, 'enrolment.reactivate'::text, 'enrolment.withdraw'::text, 'enrolment.remove'::text, 'certificate.issue'::text, 'setting.update'::text, 'audit.search'::text, 'certificate.revoke'::text, 'consent.read'::text, 'incident.open'::text, 'incident.close'::text, 'org.create'::text, 'revision.build'::text, 'qb.build'::text, 'enrolment.complete'::text, 'enrolment.certify'::text, 'notice.create'::text, 'job.fail'::text]))),
    CONSTRAINT audit_event_check CHECK (((object_type IS NULL) = (object_id IS NULL))),
    CONSTRAINT audit_event_object_type_check CHECK ((object_type = ANY (ARRAY['user'::text, 'consent'::text, 'role_grant'::text, 'role'::text, 'org'::text, 'course'::text, 'run'::text, 'upload'::text, 'question_bank'::text, 'enrolment'::text, 'certificate'::text, 'setting'::text])))
);


--
-- Name: audit_event_2027_02; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.audit_event_2027_02 (
    id uuid DEFAULT gen_random_uuid() CONSTRAINT audit_event_id_not_null NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_occurred_at_not_null NOT NULL,
    actor_user_id uuid,
    action text CONSTRAINT audit_event_action_not_null NOT NULL,
    object_type text,
    object_id uuid,
    client_ip inet,
    request_id text,
    detail jsonb DEFAULT '{}'::jsonb CONSTRAINT audit_event_detail_not_null NOT NULL,
    org_id uuid,
    run_id uuid,
    created_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_created_at_not_null NOT NULL,
    CONSTRAINT audit_event_action_check CHECK ((action = ANY (ARRAY['user.create'::text, 'user.login'::text, 'user.onboard'::text, 'user.update'::text, 'user.identity_lock'::text, 'user.identity_correct'::text, 'user.suspend'::text, 'user.unsuspend'::text, 'user.read'::text, 'user.erasure_request'::text, 'user.erasure_cancel'::text, 'user.erase'::text, 'query.unbounded'::text, 'consent.grant'::text, 'consent.withdraw'::text, 'role.grant'::text, 'role.revoke'::text, 'role.create'::text, 'role.update'::text, 'org.update'::text, 'course.create'::text, 'course.update'::text, 'run.create'::text, 'run.update'::text, 'run.submit'::text, 'run.approve'::text, 'run.reject'::text, 'run.archive'::text, 'run.suspend'::text, 'run.restore'::text, 'run.move'::text, 'run.purge'::text, 'upload.create'::text, 'upload.complete'::text, 'upload.abort'::text, 'revision.append'::text, 'qb.append'::text, 'enrolment.create'::text, 'enrolment.reactivate'::text, 'enrolment.withdraw'::text, 'enrolment.remove'::text, 'certificate.issue'::text, 'setting.update'::text, 'audit.search'::text, 'certificate.revoke'::text, 'consent.read'::text, 'incident.open'::text, 'incident.close'::text, 'org.create'::text, 'revision.build'::text, 'qb.build'::text, 'enrolment.complete'::text, 'enrolment.certify'::text, 'notice.create'::text, 'job.fail'::text]))),
    CONSTRAINT audit_event_check CHECK (((object_type IS NULL) = (object_id IS NULL))),
    CONSTRAINT audit_event_object_type_check CHECK ((object_type = ANY (ARRAY['user'::text, 'consent'::text, 'role_grant'::text, 'role'::text, 'org'::text, 'course'::text, 'run'::text, 'upload'::text, 'question_bank'::text, 'enrolment'::text, 'certificate'::text, 'setting'::text])))
);


--
-- Name: audit_event_2027_03; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.audit_event_2027_03 (
    id uuid DEFAULT gen_random_uuid() CONSTRAINT audit_event_id_not_null NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_occurred_at_not_null NOT NULL,
    actor_user_id uuid,
    action text CONSTRAINT audit_event_action_not_null NOT NULL,
    object_type text,
    object_id uuid,
    client_ip inet,
    request_id text,
    detail jsonb DEFAULT '{}'::jsonb CONSTRAINT audit_event_detail_not_null NOT NULL,
    org_id uuid,
    run_id uuid,
    created_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_created_at_not_null NOT NULL,
    CONSTRAINT audit_event_action_check CHECK ((action = ANY (ARRAY['user.create'::text, 'user.login'::text, 'user.onboard'::text, 'user.update'::text, 'user.identity_lock'::text, 'user.identity_correct'::text, 'user.suspend'::text, 'user.unsuspend'::text, 'user.read'::text, 'user.erasure_request'::text, 'user.erasure_cancel'::text, 'user.erase'::text, 'query.unbounded'::text, 'consent.grant'::text, 'consent.withdraw'::text, 'role.grant'::text, 'role.revoke'::text, 'role.create'::text, 'role.update'::text, 'org.update'::text, 'course.create'::text, 'course.update'::text, 'run.create'::text, 'run.update'::text, 'run.submit'::text, 'run.approve'::text, 'run.reject'::text, 'run.archive'::text, 'run.suspend'::text, 'run.restore'::text, 'run.move'::text, 'run.purge'::text, 'upload.create'::text, 'upload.complete'::text, 'upload.abort'::text, 'revision.append'::text, 'qb.append'::text, 'enrolment.create'::text, 'enrolment.reactivate'::text, 'enrolment.withdraw'::text, 'enrolment.remove'::text, 'certificate.issue'::text, 'setting.update'::text, 'audit.search'::text, 'certificate.revoke'::text, 'consent.read'::text, 'incident.open'::text, 'incident.close'::text, 'org.create'::text, 'revision.build'::text, 'qb.build'::text, 'enrolment.complete'::text, 'enrolment.certify'::text, 'notice.create'::text, 'job.fail'::text]))),
    CONSTRAINT audit_event_check CHECK (((object_type IS NULL) = (object_id IS NULL))),
    CONSTRAINT audit_event_object_type_check CHECK ((object_type = ANY (ARRAY['user'::text, 'consent'::text, 'role_grant'::text, 'role'::text, 'org'::text, 'course'::text, 'run'::text, 'upload'::text, 'question_bank'::text, 'enrolment'::text, 'certificate'::text, 'setting'::text])))
);


--
-- Name: audit_event_2027_04; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.audit_event_2027_04 (
    id uuid DEFAULT gen_random_uuid() CONSTRAINT audit_event_id_not_null NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_occurred_at_not_null NOT NULL,
    actor_user_id uuid,
    action text CONSTRAINT audit_event_action_not_null NOT NULL,
    object_type text,
    object_id uuid,
    client_ip inet,
    request_id text,
    detail jsonb DEFAULT '{}'::jsonb CONSTRAINT audit_event_detail_not_null NOT NULL,
    org_id uuid,
    run_id uuid,
    created_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_created_at_not_null NOT NULL,
    CONSTRAINT audit_event_action_check CHECK ((action = ANY (ARRAY['user.create'::text, 'user.login'::text, 'user.onboard'::text, 'user.update'::text, 'user.identity_lock'::text, 'user.identity_correct'::text, 'user.suspend'::text, 'user.unsuspend'::text, 'user.read'::text, 'user.erasure_request'::text, 'user.erasure_cancel'::text, 'user.erase'::text, 'query.unbounded'::text, 'consent.grant'::text, 'consent.withdraw'::text, 'role.grant'::text, 'role.revoke'::text, 'role.create'::text, 'role.update'::text, 'org.update'::text, 'course.create'::text, 'course.update'::text, 'run.create'::text, 'run.update'::text, 'run.submit'::text, 'run.approve'::text, 'run.reject'::text, 'run.archive'::text, 'run.suspend'::text, 'run.restore'::text, 'run.move'::text, 'run.purge'::text, 'upload.create'::text, 'upload.complete'::text, 'upload.abort'::text, 'revision.append'::text, 'qb.append'::text, 'enrolment.create'::text, 'enrolment.reactivate'::text, 'enrolment.withdraw'::text, 'enrolment.remove'::text, 'certificate.issue'::text, 'setting.update'::text, 'audit.search'::text, 'certificate.revoke'::text, 'consent.read'::text, 'incident.open'::text, 'incident.close'::text, 'org.create'::text, 'revision.build'::text, 'qb.build'::text, 'enrolment.complete'::text, 'enrolment.certify'::text, 'notice.create'::text, 'job.fail'::text]))),
    CONSTRAINT audit_event_check CHECK (((object_type IS NULL) = (object_id IS NULL))),
    CONSTRAINT audit_event_object_type_check CHECK ((object_type = ANY (ARRAY['user'::text, 'consent'::text, 'role_grant'::text, 'role'::text, 'org'::text, 'course'::text, 'run'::text, 'upload'::text, 'question_bank'::text, 'enrolment'::text, 'certificate'::text, 'setting'::text])))
);


--
-- Name: audit_event_2027_05; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.audit_event_2027_05 (
    id uuid DEFAULT gen_random_uuid() CONSTRAINT audit_event_id_not_null NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_occurred_at_not_null NOT NULL,
    actor_user_id uuid,
    action text CONSTRAINT audit_event_action_not_null NOT NULL,
    object_type text,
    object_id uuid,
    client_ip inet,
    request_id text,
    detail jsonb DEFAULT '{}'::jsonb CONSTRAINT audit_event_detail_not_null NOT NULL,
    org_id uuid,
    run_id uuid,
    created_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_created_at_not_null NOT NULL,
    CONSTRAINT audit_event_action_check CHECK ((action = ANY (ARRAY['user.create'::text, 'user.login'::text, 'user.onboard'::text, 'user.update'::text, 'user.identity_lock'::text, 'user.identity_correct'::text, 'user.suspend'::text, 'user.unsuspend'::text, 'user.read'::text, 'user.erasure_request'::text, 'user.erasure_cancel'::text, 'user.erase'::text, 'query.unbounded'::text, 'consent.grant'::text, 'consent.withdraw'::text, 'role.grant'::text, 'role.revoke'::text, 'role.create'::text, 'role.update'::text, 'org.update'::text, 'course.create'::text, 'course.update'::text, 'run.create'::text, 'run.update'::text, 'run.submit'::text, 'run.approve'::text, 'run.reject'::text, 'run.archive'::text, 'run.suspend'::text, 'run.restore'::text, 'run.move'::text, 'run.purge'::text, 'upload.create'::text, 'upload.complete'::text, 'upload.abort'::text, 'revision.append'::text, 'qb.append'::text, 'enrolment.create'::text, 'enrolment.reactivate'::text, 'enrolment.withdraw'::text, 'enrolment.remove'::text, 'certificate.issue'::text, 'setting.update'::text, 'audit.search'::text, 'certificate.revoke'::text, 'consent.read'::text, 'incident.open'::text, 'incident.close'::text, 'org.create'::text, 'revision.build'::text, 'qb.build'::text, 'enrolment.complete'::text, 'enrolment.certify'::text, 'notice.create'::text, 'job.fail'::text]))),
    CONSTRAINT audit_event_check CHECK (((object_type IS NULL) = (object_id IS NULL))),
    CONSTRAINT audit_event_object_type_check CHECK ((object_type = ANY (ARRAY['user'::text, 'consent'::text, 'role_grant'::text, 'role'::text, 'org'::text, 'course'::text, 'run'::text, 'upload'::text, 'question_bank'::text, 'enrolment'::text, 'certificate'::text, 'setting'::text])))
);


--
-- Name: audit_event_2027_06; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.audit_event_2027_06 (
    id uuid DEFAULT gen_random_uuid() CONSTRAINT audit_event_id_not_null NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_occurred_at_not_null NOT NULL,
    actor_user_id uuid,
    action text CONSTRAINT audit_event_action_not_null NOT NULL,
    object_type text,
    object_id uuid,
    client_ip inet,
    request_id text,
    detail jsonb DEFAULT '{}'::jsonb CONSTRAINT audit_event_detail_not_null NOT NULL,
    org_id uuid,
    run_id uuid,
    created_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_created_at_not_null NOT NULL,
    CONSTRAINT audit_event_action_check CHECK ((action = ANY (ARRAY['user.create'::text, 'user.login'::text, 'user.onboard'::text, 'user.update'::text, 'user.identity_lock'::text, 'user.identity_correct'::text, 'user.suspend'::text, 'user.unsuspend'::text, 'user.read'::text, 'user.erasure_request'::text, 'user.erasure_cancel'::text, 'user.erase'::text, 'query.unbounded'::text, 'consent.grant'::text, 'consent.withdraw'::text, 'role.grant'::text, 'role.revoke'::text, 'role.create'::text, 'role.update'::text, 'org.update'::text, 'course.create'::text, 'course.update'::text, 'run.create'::text, 'run.update'::text, 'run.submit'::text, 'run.approve'::text, 'run.reject'::text, 'run.archive'::text, 'run.suspend'::text, 'run.restore'::text, 'run.move'::text, 'run.purge'::text, 'upload.create'::text, 'upload.complete'::text, 'upload.abort'::text, 'revision.append'::text, 'qb.append'::text, 'enrolment.create'::text, 'enrolment.reactivate'::text, 'enrolment.withdraw'::text, 'enrolment.remove'::text, 'certificate.issue'::text, 'setting.update'::text, 'audit.search'::text, 'certificate.revoke'::text, 'consent.read'::text, 'incident.open'::text, 'incident.close'::text, 'org.create'::text, 'revision.build'::text, 'qb.build'::text, 'enrolment.complete'::text, 'enrolment.certify'::text, 'notice.create'::text, 'job.fail'::text]))),
    CONSTRAINT audit_event_check CHECK (((object_type IS NULL) = (object_id IS NULL))),
    CONSTRAINT audit_event_object_type_check CHECK ((object_type = ANY (ARRAY['user'::text, 'consent'::text, 'role_grant'::text, 'role'::text, 'org'::text, 'course'::text, 'run'::text, 'upload'::text, 'question_bank'::text, 'enrolment'::text, 'certificate'::text, 'setting'::text])))
);


--
-- Name: audit_event_2027_07; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.audit_event_2027_07 (
    id uuid DEFAULT gen_random_uuid() CONSTRAINT audit_event_id_not_null NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_occurred_at_not_null NOT NULL,
    actor_user_id uuid,
    action text CONSTRAINT audit_event_action_not_null NOT NULL,
    object_type text,
    object_id uuid,
    client_ip inet,
    request_id text,
    detail jsonb DEFAULT '{}'::jsonb CONSTRAINT audit_event_detail_not_null NOT NULL,
    org_id uuid,
    run_id uuid,
    created_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_created_at_not_null NOT NULL,
    CONSTRAINT audit_event_action_check CHECK ((action = ANY (ARRAY['user.create'::text, 'user.login'::text, 'user.onboard'::text, 'user.update'::text, 'user.identity_lock'::text, 'user.identity_correct'::text, 'user.suspend'::text, 'user.unsuspend'::text, 'user.read'::text, 'user.erasure_request'::text, 'user.erasure_cancel'::text, 'user.erase'::text, 'query.unbounded'::text, 'consent.grant'::text, 'consent.withdraw'::text, 'role.grant'::text, 'role.revoke'::text, 'role.create'::text, 'role.update'::text, 'org.update'::text, 'course.create'::text, 'course.update'::text, 'run.create'::text, 'run.update'::text, 'run.submit'::text, 'run.approve'::text, 'run.reject'::text, 'run.archive'::text, 'run.suspend'::text, 'run.restore'::text, 'run.move'::text, 'run.purge'::text, 'upload.create'::text, 'upload.complete'::text, 'upload.abort'::text, 'revision.append'::text, 'qb.append'::text, 'enrolment.create'::text, 'enrolment.reactivate'::text, 'enrolment.withdraw'::text, 'enrolment.remove'::text, 'certificate.issue'::text, 'setting.update'::text, 'audit.search'::text, 'certificate.revoke'::text, 'consent.read'::text, 'incident.open'::text, 'incident.close'::text, 'org.create'::text, 'revision.build'::text, 'qb.build'::text, 'enrolment.complete'::text, 'enrolment.certify'::text, 'notice.create'::text, 'job.fail'::text]))),
    CONSTRAINT audit_event_check CHECK (((object_type IS NULL) = (object_id IS NULL))),
    CONSTRAINT audit_event_object_type_check CHECK ((object_type = ANY (ARRAY['user'::text, 'consent'::text, 'role_grant'::text, 'role'::text, 'org'::text, 'course'::text, 'run'::text, 'upload'::text, 'question_bank'::text, 'enrolment'::text, 'certificate'::text, 'setting'::text])))
);


--
-- Name: audit_event_2027_08; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.audit_event_2027_08 (
    id uuid DEFAULT gen_random_uuid() CONSTRAINT audit_event_id_not_null NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_occurred_at_not_null NOT NULL,
    actor_user_id uuid,
    action text CONSTRAINT audit_event_action_not_null NOT NULL,
    object_type text,
    object_id uuid,
    client_ip inet,
    request_id text,
    detail jsonb DEFAULT '{}'::jsonb CONSTRAINT audit_event_detail_not_null NOT NULL,
    org_id uuid,
    run_id uuid,
    created_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_created_at_not_null NOT NULL,
    CONSTRAINT audit_event_action_check CHECK ((action = ANY (ARRAY['user.create'::text, 'user.login'::text, 'user.onboard'::text, 'user.update'::text, 'user.identity_lock'::text, 'user.identity_correct'::text, 'user.suspend'::text, 'user.unsuspend'::text, 'user.read'::text, 'user.erasure_request'::text, 'user.erasure_cancel'::text, 'user.erase'::text, 'query.unbounded'::text, 'consent.grant'::text, 'consent.withdraw'::text, 'role.grant'::text, 'role.revoke'::text, 'role.create'::text, 'role.update'::text, 'org.update'::text, 'course.create'::text, 'course.update'::text, 'run.create'::text, 'run.update'::text, 'run.submit'::text, 'run.approve'::text, 'run.reject'::text, 'run.archive'::text, 'run.suspend'::text, 'run.restore'::text, 'run.move'::text, 'run.purge'::text, 'upload.create'::text, 'upload.complete'::text, 'upload.abort'::text, 'revision.append'::text, 'qb.append'::text, 'enrolment.create'::text, 'enrolment.reactivate'::text, 'enrolment.withdraw'::text, 'enrolment.remove'::text, 'certificate.issue'::text, 'setting.update'::text, 'audit.search'::text, 'certificate.revoke'::text, 'consent.read'::text, 'incident.open'::text, 'incident.close'::text, 'org.create'::text, 'revision.build'::text, 'qb.build'::text, 'enrolment.complete'::text, 'enrolment.certify'::text, 'notice.create'::text, 'job.fail'::text]))),
    CONSTRAINT audit_event_check CHECK (((object_type IS NULL) = (object_id IS NULL))),
    CONSTRAINT audit_event_object_type_check CHECK ((object_type = ANY (ARRAY['user'::text, 'consent'::text, 'role_grant'::text, 'role'::text, 'org'::text, 'course'::text, 'run'::text, 'upload'::text, 'question_bank'::text, 'enrolment'::text, 'certificate'::text, 'setting'::text])))
);


--
-- Name: audit_event_2027_09; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.audit_event_2027_09 (
    id uuid DEFAULT gen_random_uuid() CONSTRAINT audit_event_id_not_null NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_occurred_at_not_null NOT NULL,
    actor_user_id uuid,
    action text CONSTRAINT audit_event_action_not_null NOT NULL,
    object_type text,
    object_id uuid,
    client_ip inet,
    request_id text,
    detail jsonb DEFAULT '{}'::jsonb CONSTRAINT audit_event_detail_not_null NOT NULL,
    org_id uuid,
    run_id uuid,
    created_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_created_at_not_null NOT NULL,
    CONSTRAINT audit_event_action_check CHECK ((action = ANY (ARRAY['user.create'::text, 'user.login'::text, 'user.onboard'::text, 'user.update'::text, 'user.identity_lock'::text, 'user.identity_correct'::text, 'user.suspend'::text, 'user.unsuspend'::text, 'user.read'::text, 'user.erasure_request'::text, 'user.erasure_cancel'::text, 'user.erase'::text, 'query.unbounded'::text, 'consent.grant'::text, 'consent.withdraw'::text, 'role.grant'::text, 'role.revoke'::text, 'role.create'::text, 'role.update'::text, 'org.update'::text, 'course.create'::text, 'course.update'::text, 'run.create'::text, 'run.update'::text, 'run.submit'::text, 'run.approve'::text, 'run.reject'::text, 'run.archive'::text, 'run.suspend'::text, 'run.restore'::text, 'run.move'::text, 'run.purge'::text, 'upload.create'::text, 'upload.complete'::text, 'upload.abort'::text, 'revision.append'::text, 'qb.append'::text, 'enrolment.create'::text, 'enrolment.reactivate'::text, 'enrolment.withdraw'::text, 'enrolment.remove'::text, 'certificate.issue'::text, 'setting.update'::text, 'audit.search'::text, 'certificate.revoke'::text, 'consent.read'::text, 'incident.open'::text, 'incident.close'::text, 'org.create'::text, 'revision.build'::text, 'qb.build'::text, 'enrolment.complete'::text, 'enrolment.certify'::text, 'notice.create'::text, 'job.fail'::text]))),
    CONSTRAINT audit_event_check CHECK (((object_type IS NULL) = (object_id IS NULL))),
    CONSTRAINT audit_event_object_type_check CHECK ((object_type = ANY (ARRAY['user'::text, 'consent'::text, 'role_grant'::text, 'role'::text, 'org'::text, 'course'::text, 'run'::text, 'upload'::text, 'question_bank'::text, 'enrolment'::text, 'certificate'::text, 'setting'::text])))
);


--
-- Name: audit_event_2027_10; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.audit_event_2027_10 (
    id uuid DEFAULT gen_random_uuid() CONSTRAINT audit_event_id_not_null NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_occurred_at_not_null NOT NULL,
    actor_user_id uuid,
    action text CONSTRAINT audit_event_action_not_null NOT NULL,
    object_type text,
    object_id uuid,
    client_ip inet,
    request_id text,
    detail jsonb DEFAULT '{}'::jsonb CONSTRAINT audit_event_detail_not_null NOT NULL,
    org_id uuid,
    run_id uuid,
    created_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_created_at_not_null NOT NULL,
    CONSTRAINT audit_event_action_check CHECK ((action = ANY (ARRAY['user.create'::text, 'user.login'::text, 'user.onboard'::text, 'user.update'::text, 'user.identity_lock'::text, 'user.identity_correct'::text, 'user.suspend'::text, 'user.unsuspend'::text, 'user.read'::text, 'user.erasure_request'::text, 'user.erasure_cancel'::text, 'user.erase'::text, 'query.unbounded'::text, 'consent.grant'::text, 'consent.withdraw'::text, 'role.grant'::text, 'role.revoke'::text, 'role.create'::text, 'role.update'::text, 'org.update'::text, 'course.create'::text, 'course.update'::text, 'run.create'::text, 'run.update'::text, 'run.submit'::text, 'run.approve'::text, 'run.reject'::text, 'run.archive'::text, 'run.suspend'::text, 'run.restore'::text, 'run.move'::text, 'run.purge'::text, 'upload.create'::text, 'upload.complete'::text, 'upload.abort'::text, 'revision.append'::text, 'qb.append'::text, 'enrolment.create'::text, 'enrolment.reactivate'::text, 'enrolment.withdraw'::text, 'enrolment.remove'::text, 'certificate.issue'::text, 'setting.update'::text, 'audit.search'::text, 'certificate.revoke'::text, 'consent.read'::text, 'incident.open'::text, 'incident.close'::text, 'org.create'::text, 'revision.build'::text, 'qb.build'::text, 'enrolment.complete'::text, 'enrolment.certify'::text, 'notice.create'::text, 'job.fail'::text]))),
    CONSTRAINT audit_event_check CHECK (((object_type IS NULL) = (object_id IS NULL))),
    CONSTRAINT audit_event_object_type_check CHECK ((object_type = ANY (ARRAY['user'::text, 'consent'::text, 'role_grant'::text, 'role'::text, 'org'::text, 'course'::text, 'run'::text, 'upload'::text, 'question_bank'::text, 'enrolment'::text, 'certificate'::text, 'setting'::text])))
);


--
-- Name: audit_event_2027_11; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.audit_event_2027_11 (
    id uuid DEFAULT gen_random_uuid() CONSTRAINT audit_event_id_not_null NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_occurred_at_not_null NOT NULL,
    actor_user_id uuid,
    action text CONSTRAINT audit_event_action_not_null NOT NULL,
    object_type text,
    object_id uuid,
    client_ip inet,
    request_id text,
    detail jsonb DEFAULT '{}'::jsonb CONSTRAINT audit_event_detail_not_null NOT NULL,
    org_id uuid,
    run_id uuid,
    created_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_created_at_not_null NOT NULL,
    CONSTRAINT audit_event_action_check CHECK ((action = ANY (ARRAY['user.create'::text, 'user.login'::text, 'user.onboard'::text, 'user.update'::text, 'user.identity_lock'::text, 'user.identity_correct'::text, 'user.suspend'::text, 'user.unsuspend'::text, 'user.read'::text, 'user.erasure_request'::text, 'user.erasure_cancel'::text, 'user.erase'::text, 'query.unbounded'::text, 'consent.grant'::text, 'consent.withdraw'::text, 'role.grant'::text, 'role.revoke'::text, 'role.create'::text, 'role.update'::text, 'org.update'::text, 'course.create'::text, 'course.update'::text, 'run.create'::text, 'run.update'::text, 'run.submit'::text, 'run.approve'::text, 'run.reject'::text, 'run.archive'::text, 'run.suspend'::text, 'run.restore'::text, 'run.move'::text, 'run.purge'::text, 'upload.create'::text, 'upload.complete'::text, 'upload.abort'::text, 'revision.append'::text, 'qb.append'::text, 'enrolment.create'::text, 'enrolment.reactivate'::text, 'enrolment.withdraw'::text, 'enrolment.remove'::text, 'certificate.issue'::text, 'setting.update'::text, 'audit.search'::text, 'certificate.revoke'::text, 'consent.read'::text, 'incident.open'::text, 'incident.close'::text, 'org.create'::text, 'revision.build'::text, 'qb.build'::text, 'enrolment.complete'::text, 'enrolment.certify'::text, 'notice.create'::text, 'job.fail'::text]))),
    CONSTRAINT audit_event_check CHECK (((object_type IS NULL) = (object_id IS NULL))),
    CONSTRAINT audit_event_object_type_check CHECK ((object_type = ANY (ARRAY['user'::text, 'consent'::text, 'role_grant'::text, 'role'::text, 'org'::text, 'course'::text, 'run'::text, 'upload'::text, 'question_bank'::text, 'enrolment'::text, 'certificate'::text, 'setting'::text])))
);


--
-- Name: audit_event_2027_12; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.audit_event_2027_12 (
    id uuid DEFAULT gen_random_uuid() CONSTRAINT audit_event_id_not_null NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_occurred_at_not_null NOT NULL,
    actor_user_id uuid,
    action text CONSTRAINT audit_event_action_not_null NOT NULL,
    object_type text,
    object_id uuid,
    client_ip inet,
    request_id text,
    detail jsonb DEFAULT '{}'::jsonb CONSTRAINT audit_event_detail_not_null NOT NULL,
    org_id uuid,
    run_id uuid,
    created_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_created_at_not_null NOT NULL,
    CONSTRAINT audit_event_action_check CHECK ((action = ANY (ARRAY['user.create'::text, 'user.login'::text, 'user.onboard'::text, 'user.update'::text, 'user.identity_lock'::text, 'user.identity_correct'::text, 'user.suspend'::text, 'user.unsuspend'::text, 'user.read'::text, 'user.erasure_request'::text, 'user.erasure_cancel'::text, 'user.erase'::text, 'query.unbounded'::text, 'consent.grant'::text, 'consent.withdraw'::text, 'role.grant'::text, 'role.revoke'::text, 'role.create'::text, 'role.update'::text, 'org.update'::text, 'course.create'::text, 'course.update'::text, 'run.create'::text, 'run.update'::text, 'run.submit'::text, 'run.approve'::text, 'run.reject'::text, 'run.archive'::text, 'run.suspend'::text, 'run.restore'::text, 'run.move'::text, 'run.purge'::text, 'upload.create'::text, 'upload.complete'::text, 'upload.abort'::text, 'revision.append'::text, 'qb.append'::text, 'enrolment.create'::text, 'enrolment.reactivate'::text, 'enrolment.withdraw'::text, 'enrolment.remove'::text, 'certificate.issue'::text, 'setting.update'::text, 'audit.search'::text, 'certificate.revoke'::text, 'consent.read'::text, 'incident.open'::text, 'incident.close'::text, 'org.create'::text, 'revision.build'::text, 'qb.build'::text, 'enrolment.complete'::text, 'enrolment.certify'::text, 'notice.create'::text, 'job.fail'::text]))),
    CONSTRAINT audit_event_check CHECK (((object_type IS NULL) = (object_id IS NULL))),
    CONSTRAINT audit_event_object_type_check CHECK ((object_type = ANY (ARRAY['user'::text, 'consent'::text, 'role_grant'::text, 'role'::text, 'org'::text, 'course'::text, 'run'::text, 'upload'::text, 'question_bank'::text, 'enrolment'::text, 'certificate'::text, 'setting'::text])))
);


--
-- Name: audit_event_2028_01; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.audit_event_2028_01 (
    id uuid DEFAULT gen_random_uuid() CONSTRAINT audit_event_id_not_null NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_occurred_at_not_null NOT NULL,
    actor_user_id uuid,
    action text CONSTRAINT audit_event_action_not_null NOT NULL,
    object_type text,
    object_id uuid,
    client_ip inet,
    request_id text,
    detail jsonb DEFAULT '{}'::jsonb CONSTRAINT audit_event_detail_not_null NOT NULL,
    org_id uuid,
    run_id uuid,
    created_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_created_at_not_null NOT NULL,
    CONSTRAINT audit_event_action_check CHECK ((action = ANY (ARRAY['user.create'::text, 'user.login'::text, 'user.onboard'::text, 'user.update'::text, 'user.identity_lock'::text, 'user.identity_correct'::text, 'user.suspend'::text, 'user.unsuspend'::text, 'user.read'::text, 'user.erasure_request'::text, 'user.erasure_cancel'::text, 'user.erase'::text, 'query.unbounded'::text, 'consent.grant'::text, 'consent.withdraw'::text, 'role.grant'::text, 'role.revoke'::text, 'role.create'::text, 'role.update'::text, 'org.update'::text, 'course.create'::text, 'course.update'::text, 'run.create'::text, 'run.update'::text, 'run.submit'::text, 'run.approve'::text, 'run.reject'::text, 'run.archive'::text, 'run.suspend'::text, 'run.restore'::text, 'run.move'::text, 'run.purge'::text, 'upload.create'::text, 'upload.complete'::text, 'upload.abort'::text, 'revision.append'::text, 'qb.append'::text, 'enrolment.create'::text, 'enrolment.reactivate'::text, 'enrolment.withdraw'::text, 'enrolment.remove'::text, 'certificate.issue'::text, 'setting.update'::text, 'audit.search'::text, 'certificate.revoke'::text, 'consent.read'::text, 'incident.open'::text, 'incident.close'::text, 'org.create'::text, 'revision.build'::text, 'qb.build'::text, 'enrolment.complete'::text, 'enrolment.certify'::text, 'notice.create'::text, 'job.fail'::text]))),
    CONSTRAINT audit_event_check CHECK (((object_type IS NULL) = (object_id IS NULL))),
    CONSTRAINT audit_event_object_type_check CHECK ((object_type = ANY (ARRAY['user'::text, 'consent'::text, 'role_grant'::text, 'role'::text, 'org'::text, 'course'::text, 'run'::text, 'upload'::text, 'question_bank'::text, 'enrolment'::text, 'certificate'::text, 'setting'::text])))
);


--
-- Name: audit_event_default; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.audit_event_default (
    id uuid DEFAULT gen_random_uuid() CONSTRAINT audit_event_id_not_null NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_occurred_at_not_null NOT NULL,
    actor_user_id uuid,
    action text CONSTRAINT audit_event_action_not_null NOT NULL,
    object_type text,
    object_id uuid,
    client_ip inet,
    request_id text,
    detail jsonb DEFAULT '{}'::jsonb CONSTRAINT audit_event_detail_not_null NOT NULL,
    org_id uuid,
    run_id uuid,
    created_at timestamp with time zone DEFAULT now() CONSTRAINT audit_event_created_at_not_null NOT NULL,
    CONSTRAINT audit_event_action_check CHECK ((action = ANY (ARRAY['user.create'::text, 'user.login'::text, 'user.onboard'::text, 'user.update'::text, 'user.identity_lock'::text, 'user.identity_correct'::text, 'user.suspend'::text, 'user.unsuspend'::text, 'user.read'::text, 'user.erasure_request'::text, 'user.erasure_cancel'::text, 'user.erase'::text, 'query.unbounded'::text, 'consent.grant'::text, 'consent.withdraw'::text, 'role.grant'::text, 'role.revoke'::text, 'role.create'::text, 'role.update'::text, 'org.update'::text, 'course.create'::text, 'course.update'::text, 'run.create'::text, 'run.update'::text, 'run.submit'::text, 'run.approve'::text, 'run.reject'::text, 'run.archive'::text, 'run.suspend'::text, 'run.restore'::text, 'run.move'::text, 'run.purge'::text, 'upload.create'::text, 'upload.complete'::text, 'upload.abort'::text, 'revision.append'::text, 'qb.append'::text, 'enrolment.create'::text, 'enrolment.reactivate'::text, 'enrolment.withdraw'::text, 'enrolment.remove'::text, 'certificate.issue'::text, 'setting.update'::text, 'audit.search'::text, 'certificate.revoke'::text, 'consent.read'::text, 'incident.open'::text, 'incident.close'::text, 'org.create'::text, 'revision.build'::text, 'qb.build'::text, 'enrolment.complete'::text, 'enrolment.certify'::text, 'notice.create'::text, 'job.fail'::text]))),
    CONSTRAINT audit_event_check CHECK (((object_type IS NULL) = (object_id IS NULL))),
    CONSTRAINT audit_event_object_type_check CHECK ((object_type = ANY (ARRAY['user'::text, 'consent'::text, 'role_grant'::text, 'role'::text, 'org'::text, 'course'::text, 'run'::text, 'upload'::text, 'question_bank'::text, 'enrolment'::text, 'certificate'::text, 'setting'::text])))
);


--
-- Name: certificate; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.certificate (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    enrolment_id uuid NOT NULL,
    issued_at timestamp with time zone DEFAULT now() NOT NULL,
    serial text NOT NULL,
    signature text NOT NULL,
    storage_key text NOT NULL,
    status text DEFAULT 'valid'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT certificate_status_check CHECK ((status = ANY (ARRAY['valid'::text, 'revoked'::text])))
);


--
-- Name: consent; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.consent (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    notice_version text NOT NULL,
    notice_sha256 text NOT NULL,
    purpose text NOT NULL,
    action text NOT NULL,
    recorded_at timestamp with time zone DEFAULT now() NOT NULL,
    source text NOT NULL,
    given_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT consent_action_check CHECK ((action = ANY (ARRAY['grant'::text, 'withdraw'::text]))),
    CONSTRAINT consent_notice_sha256_check CHECK ((notice_sha256 ~ '^[0-9a-f]{64}$'::text)),
    CONSTRAINT consent_purpose_check CHECK ((purpose = ANY (ARRAY['platform_use'::text, 'marketing'::text]))),
    CONSTRAINT consent_source_check CHECK ((source = ANY (ARRAY['web'::text, 'app'::text, 'api'::text, 'guardian'::text, 'import'::text])))
);


--
-- Name: course; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.course (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    org_id uuid NOT NULL,
    code text NOT NULL,
    slug text NOT NULL,
    title text NOT NULL,
    summary text DEFAULT ''::text NOT NULL,
    meta jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT course_code_check CHECK ((code ~ '^[0-9a-f]{3}$'::text)),
    CONSTRAINT course_meta_check CHECK ((jsonb_typeof(meta) = 'object'::text)),
    CONSTRAINT course_slug_check CHECK (((slug ~ '^[a-z][a-z0-9]*(-[a-z0-9]+)*$'::text) AND ((length(slug) >= 3) AND (length(slug) <= 40))))
);


--
-- Name: enrolment; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.enrolment (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    run_id uuid NOT NULL,
    joined_rev integer,
    status text DEFAULT 'enrolled'::text NOT NULL,
    enrolled_at timestamp with time zone DEFAULT now() NOT NULL,
    source text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT enrolment_joined_rev_check CHECK ((joined_rev >= 1)),
    CONSTRAINT enrolment_source_check CHECK ((source = ANY (ARRAY['self'::text, 'hei'::text, 'admin'::text]))),
    CONSTRAINT enrolment_status_check CHECK ((status = ANY (ARRAY['enrolled'::text, 'completed'::text, 'withdrawn'::text, 'removed'::text])))
);


--
-- Name: idempotency_key; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.idempotency_key (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    key uuid NOT NULL,
    request_sha256 text NOT NULL,
    response_status integer,
    response_headers jsonb,
    response_body jsonb,
    expires_at timestamp with time zone DEFAULT (now() + '24:00:00'::interval) NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: job; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.job (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    kind text NOT NULL,
    status text DEFAULT 'queued'::text NOT NULL,
    created_by uuid,
    run_id uuid,
    course_id uuid,
    upload_id uuid,
    params jsonb DEFAULT '{}'::jsonb NOT NULL,
    result jsonb,
    problem jsonb,
    warnings jsonb DEFAULT '[]'::jsonb NOT NULL,
    attempts integer DEFAULT 0 NOT NULL,
    started_at timestamp with time zone,
    finished_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT job_attempts_check CHECK ((attempts >= 0)),
    CONSTRAINT job_finished_matches_status CHECK (((status = ANY (ARRAY['succeeded'::text, 'failed'::text])) = (finished_at IS NOT NULL))),
    CONSTRAINT job_kind_check CHECK ((kind = ANY (ARRAY['revision.build'::text, 'qb.build'::text, 'run.purge'::text, 'run.rebuild_public'::text, 'repo.create'::text, 'repo.sync_access'::text, 'run.status_move'::text, 'certificate.issue'::text, 'user.erasure'::text, 'system.identity_lock'::text, 'notice.fanout'::text, 'guardian.notify'::text, 'run.rejection_note'::text]))),
    CONSTRAINT job_params_check CHECK ((jsonb_typeof(params) = 'object'::text)),
    CONSTRAINT job_status_check CHECK ((status = ANY (ARRAY['queued'::text, 'processing'::text, 'succeeded'::text, 'failed'::text]))),
    CONSTRAINT job_warnings_check CHECK ((jsonb_typeof(warnings) = 'array'::text))
);


--
-- Name: notice; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.notice (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    kind text NOT NULL,
    text text NOT NULL,
    read_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    ref text,
    idempotency_key uuid,
    CONSTRAINT notice_forum_has_ref CHECK (((kind = 'forum'::text) = (ref IS NOT NULL))),
    CONSTRAINT notice_kind_check CHECK ((kind = ANY (ARRAY['consent'::text, 'run'::text, 'account'::text, 'incident'::text, 'forum'::text])))
);


--
-- Name: org; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.org (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    kind text NOT NULL,
    external_ref text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT org_kind_check CHECK ((kind = ANY (ARRAY['hei'::text, 'partner'::text, 'platform'::text])))
);


--
-- Name: platform_setting; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.platform_setting (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    key text NOT NULL,
    value jsonb NOT NULL,
    updated_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: progress; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.progress (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    enrolment_id uuid NOT NULL,
    item_id text NOT NULL,
    state text DEFAULT 'not_started'::text NOT NULL,
    last_position integer,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT progress_last_position_check CHECK ((last_position >= 0)),
    CONSTRAINT progress_state_check CHECK ((state = ANY (ARRAY['not_started'::text, 'in_progress'::text, 'done'::text])))
);


--
-- Name: question_bank; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.question_bank (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    course_id uuid NOT NULL,
    version_no integer NOT NULL,
    note text,
    sha256 text NOT NULL,
    s3_key text NOT NULL,
    created_by uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT question_bank_sha256_check CHECK ((sha256 ~ '^[0-9a-f]{64}$'::text)),
    CONSTRAINT question_bank_version_no_check CHECK ((version_no >= 1))
);


--
-- Name: question_bank_item; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.question_bank_item (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    question_bank_id uuid NOT NULL,
    question_id text NOT NULL,
    tags jsonb DEFAULT '[]'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT question_bank_item_tags_check CHECK (((jsonb_typeof(tags) = 'array'::text) AND (NOT jsonb_path_exists(tags, '$[*]?(@.type() != "string")'::jsonpath))))
);


--
-- Name: role; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.role (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    permissions jsonb DEFAULT '[]'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT role_name_check CHECK ((name ~ '^[a-z][a-z0-9_]*$'::text)),
    CONSTRAINT role_permissions_check CHECK ((jsonb_typeof(permissions) = 'array'::text))
);


--
-- Name: role_grant; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.role_grant (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    role_id uuid NOT NULL,
    scope_type text NOT NULL,
    scope_id uuid,
    granted_by uuid,
    valid_from timestamp with time zone DEFAULT now() NOT NULL,
    valid_to timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT role_grant_scope CHECK (((scope_type = 'platform'::text) = (scope_id IS NULL))),
    CONSTRAINT role_grant_scope_type_check CHECK ((scope_type = ANY (ARRAY['course'::text, 'run'::text, 'org'::text, 'platform'::text]))),
    CONSTRAINT role_grant_validity CHECK (((valid_to IS NULL) OR (valid_to >= valid_from)))
);


--
-- Name: schema_migrations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.schema_migrations (
    version character varying NOT NULL
);


--
-- Name: upload; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.upload (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    created_by uuid NOT NULL,
    run_id uuid,
    course_id uuid,
    s3_key text NOT NULL,
    s3_upload_id text NOT NULL,
    size_bytes bigint NOT NULL,
    sha256 text NOT NULL,
    part_size integer NOT NULL,
    parts_total integer NOT NULL,
    status text DEFAULT 'open'::text NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT upload_one_target CHECK ((num_nonnulls(run_id, course_id) = 1)),
    CONSTRAINT upload_part_size_check CHECK ((part_size > 0)),
    CONSTRAINT upload_parts_total_check CHECK ((parts_total > 0)),
    CONSTRAINT upload_sha256_check CHECK ((sha256 ~ '^[0-9a-f]{64}$'::text)),
    CONSTRAINT upload_size_bytes_check CHECK ((size_bytes > 0)),
    CONSTRAINT upload_status_check CHECK ((status = ANY (ARRAY['open'::text, 'complete'::text, 'aborted'::text, 'expired'::text])))
);


--
-- Name: user_org_verification; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.user_org_verification (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    org_id uuid NOT NULL,
    method text DEFAULT 'oidc_email'::text NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    verified_at timestamp with time zone,
    evidence_ref text,
    notes_json jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT user_org_verification_method_check CHECK ((method = ANY (ARRAY['oidc_email'::text, 'digilocker'::text, 'apaar'::text, 'nad'::text, 'manual'::text]))),
    CONSTRAINT user_org_verification_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'verified'::text, 'rejected'::text, 'revoked'::text])))
);


--
-- Name: audit_event_2027_01; Type: TABLE ATTACH; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event ATTACH PARTITION public.audit_event_2027_01 FOR VALUES FROM ('2027-01-01 00:00:00+05:30') TO ('2027-02-01 00:00:00+05:30');


--
-- Name: audit_event_2027_02; Type: TABLE ATTACH; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event ATTACH PARTITION public.audit_event_2027_02 FOR VALUES FROM ('2027-02-01 00:00:00+05:30') TO ('2027-03-01 00:00:00+05:30');


--
-- Name: audit_event_2027_03; Type: TABLE ATTACH; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event ATTACH PARTITION public.audit_event_2027_03 FOR VALUES FROM ('2027-03-01 00:00:00+05:30') TO ('2027-04-01 00:00:00+05:30');


--
-- Name: audit_event_2027_04; Type: TABLE ATTACH; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event ATTACH PARTITION public.audit_event_2027_04 FOR VALUES FROM ('2027-04-01 00:00:00+05:30') TO ('2027-05-01 00:00:00+05:30');


--
-- Name: audit_event_2027_05; Type: TABLE ATTACH; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event ATTACH PARTITION public.audit_event_2027_05 FOR VALUES FROM ('2027-05-01 00:00:00+05:30') TO ('2027-06-01 00:00:00+05:30');


--
-- Name: audit_event_2027_06; Type: TABLE ATTACH; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event ATTACH PARTITION public.audit_event_2027_06 FOR VALUES FROM ('2027-06-01 00:00:00+05:30') TO ('2027-07-01 00:00:00+05:30');


--
-- Name: audit_event_2027_07; Type: TABLE ATTACH; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event ATTACH PARTITION public.audit_event_2027_07 FOR VALUES FROM ('2027-07-01 00:00:00+05:30') TO ('2027-08-01 00:00:00+05:30');


--
-- Name: audit_event_2027_08; Type: TABLE ATTACH; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event ATTACH PARTITION public.audit_event_2027_08 FOR VALUES FROM ('2027-08-01 00:00:00+05:30') TO ('2027-09-01 00:00:00+05:30');


--
-- Name: audit_event_2027_09; Type: TABLE ATTACH; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event ATTACH PARTITION public.audit_event_2027_09 FOR VALUES FROM ('2027-09-01 00:00:00+05:30') TO ('2027-10-01 00:00:00+05:30');


--
-- Name: audit_event_2027_10; Type: TABLE ATTACH; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event ATTACH PARTITION public.audit_event_2027_10 FOR VALUES FROM ('2027-10-01 00:00:00+05:30') TO ('2027-11-01 00:00:00+05:30');


--
-- Name: audit_event_2027_11; Type: TABLE ATTACH; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event ATTACH PARTITION public.audit_event_2027_11 FOR VALUES FROM ('2027-11-01 00:00:00+05:30') TO ('2027-12-01 00:00:00+05:30');


--
-- Name: audit_event_2027_12; Type: TABLE ATTACH; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event ATTACH PARTITION public.audit_event_2027_12 FOR VALUES FROM ('2027-12-01 00:00:00+05:30') TO ('2028-01-01 00:00:00+05:30');


--
-- Name: audit_event_2028_01; Type: TABLE ATTACH; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event ATTACH PARTITION public.audit_event_2028_01 FOR VALUES FROM ('2028-01-01 00:00:00+05:30') TO ('2028-02-01 00:00:00+05:30');


--
-- Name: audit_event_default; Type: TABLE ATTACH; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event ATTACH PARTITION public.audit_event_default DEFAULT;


--
-- Name: app_user app_user_oidc_subject_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.app_user
    ADD CONSTRAINT app_user_oidc_subject_key UNIQUE (oidc_subject);


--
-- Name: app_user app_user_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.app_user
    ADD CONSTRAINT app_user_pkey PRIMARY KEY (id);


--
-- Name: attempt attempt_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.attempt
    ADD CONSTRAINT attempt_pkey PRIMARY KEY (id);


--
-- Name: audit_event audit_event_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event
    ADD CONSTRAINT audit_event_pkey PRIMARY KEY (id, occurred_at);


--
-- Name: audit_event_2027_01 audit_event_2027_01_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event_2027_01
    ADD CONSTRAINT audit_event_2027_01_pkey PRIMARY KEY (id, occurred_at);


--
-- Name: audit_event_2027_02 audit_event_2027_02_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event_2027_02
    ADD CONSTRAINT audit_event_2027_02_pkey PRIMARY KEY (id, occurred_at);


--
-- Name: audit_event_2027_03 audit_event_2027_03_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event_2027_03
    ADD CONSTRAINT audit_event_2027_03_pkey PRIMARY KEY (id, occurred_at);


--
-- Name: audit_event_2027_04 audit_event_2027_04_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event_2027_04
    ADD CONSTRAINT audit_event_2027_04_pkey PRIMARY KEY (id, occurred_at);


--
-- Name: audit_event_2027_05 audit_event_2027_05_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event_2027_05
    ADD CONSTRAINT audit_event_2027_05_pkey PRIMARY KEY (id, occurred_at);


--
-- Name: audit_event_2027_06 audit_event_2027_06_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event_2027_06
    ADD CONSTRAINT audit_event_2027_06_pkey PRIMARY KEY (id, occurred_at);


--
-- Name: audit_event_2027_07 audit_event_2027_07_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event_2027_07
    ADD CONSTRAINT audit_event_2027_07_pkey PRIMARY KEY (id, occurred_at);


--
-- Name: audit_event_2027_08 audit_event_2027_08_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event_2027_08
    ADD CONSTRAINT audit_event_2027_08_pkey PRIMARY KEY (id, occurred_at);


--
-- Name: audit_event_2027_09 audit_event_2027_09_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event_2027_09
    ADD CONSTRAINT audit_event_2027_09_pkey PRIMARY KEY (id, occurred_at);


--
-- Name: audit_event_2027_10 audit_event_2027_10_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event_2027_10
    ADD CONSTRAINT audit_event_2027_10_pkey PRIMARY KEY (id, occurred_at);


--
-- Name: audit_event_2027_11 audit_event_2027_11_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event_2027_11
    ADD CONSTRAINT audit_event_2027_11_pkey PRIMARY KEY (id, occurred_at);


--
-- Name: audit_event_2027_12 audit_event_2027_12_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event_2027_12
    ADD CONSTRAINT audit_event_2027_12_pkey PRIMARY KEY (id, occurred_at);


--
-- Name: audit_event_2028_01 audit_event_2028_01_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event_2028_01
    ADD CONSTRAINT audit_event_2028_01_pkey PRIMARY KEY (id, occurred_at);


--
-- Name: audit_event_default audit_event_default_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_event_default
    ADD CONSTRAINT audit_event_default_pkey PRIMARY KEY (id, occurred_at);


--
-- Name: certificate certificate_enrolment_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.certificate
    ADD CONSTRAINT certificate_enrolment_id_key UNIQUE (enrolment_id);


--
-- Name: certificate certificate_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.certificate
    ADD CONSTRAINT certificate_pkey PRIMARY KEY (id);


--
-- Name: certificate certificate_serial_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.certificate
    ADD CONSTRAINT certificate_serial_key UNIQUE (serial);


--
-- Name: consent consent_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.consent
    ADD CONSTRAINT consent_pkey PRIMARY KEY (id);


--
-- Name: course course_code_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.course
    ADD CONSTRAINT course_code_key UNIQUE (code);


--
-- Name: course course_id_org_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.course
    ADD CONSTRAINT course_id_org_id_key UNIQUE (id, org_id);


--
-- Name: course course_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.course
    ADD CONSTRAINT course_pkey PRIMARY KEY (id);


--
-- Name: course course_slug_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.course
    ADD CONSTRAINT course_slug_key UNIQUE (slug);


--
-- Name: enrolment enrolment_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.enrolment
    ADD CONSTRAINT enrolment_pkey PRIMARY KEY (id);


--
-- Name: enrolment enrolment_user_id_run_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.enrolment
    ADD CONSTRAINT enrolment_user_id_run_id_key UNIQUE (user_id, run_id);


--
-- Name: idempotency_key idempotency_key_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.idempotency_key
    ADD CONSTRAINT idempotency_key_pkey PRIMARY KEY (id);


--
-- Name: idempotency_key idempotency_key_user_id_key_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.idempotency_key
    ADD CONSTRAINT idempotency_key_user_id_key_key UNIQUE (user_id, key);


--
-- Name: job job_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.job
    ADD CONSTRAINT job_pkey PRIMARY KEY (id);


--
-- Name: job job_upload_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.job
    ADD CONSTRAINT job_upload_id_key UNIQUE (upload_id);


--
-- Name: notice notice_idempotency_key_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notice
    ADD CONSTRAINT notice_idempotency_key_key UNIQUE (idempotency_key);


--
-- Name: notice notice_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notice
    ADD CONSTRAINT notice_pkey PRIMARY KEY (id);


--
-- Name: org org_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.org
    ADD CONSTRAINT org_pkey PRIMARY KEY (id);


--
-- Name: platform_setting platform_setting_key_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.platform_setting
    ADD CONSTRAINT platform_setting_key_key UNIQUE (key);


--
-- Name: platform_setting platform_setting_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.platform_setting
    ADD CONSTRAINT platform_setting_pkey PRIMARY KEY (id);


--
-- Name: progress progress_enrolment_id_item_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.progress
    ADD CONSTRAINT progress_enrolment_id_item_id_key UNIQUE (enrolment_id, item_id);


--
-- Name: progress progress_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.progress
    ADD CONSTRAINT progress_pkey PRIMARY KEY (id);


--
-- Name: question_bank question_bank_course_id_version_no_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.question_bank
    ADD CONSTRAINT question_bank_course_id_version_no_key UNIQUE (course_id, version_no);


--
-- Name: question_bank_item question_bank_item_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.question_bank_item
    ADD CONSTRAINT question_bank_item_pkey PRIMARY KEY (id);


--
-- Name: question_bank_item question_bank_item_question_bank_id_question_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.question_bank_item
    ADD CONSTRAINT question_bank_item_question_bank_id_question_id_key UNIQUE (question_bank_id, question_id);


--
-- Name: question_bank question_bank_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.question_bank
    ADD CONSTRAINT question_bank_pkey PRIMARY KEY (id);


--
-- Name: role_grant role_grant_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role_grant
    ADD CONSTRAINT role_grant_pkey PRIMARY KEY (id);


--
-- Name: role role_name_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role
    ADD CONSTRAINT role_name_key UNIQUE (name);


--
-- Name: role role_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role
    ADD CONSTRAINT role_pkey PRIMARY KEY (id);


--
-- Name: run run_course_id_code_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.run
    ADD CONSTRAINT run_course_id_code_key UNIQUE (course_id, code);


--
-- Name: run run_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.run
    ADD CONSTRAINT run_pkey PRIMARY KEY (id);


--
-- Name: schema_migrations schema_migrations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.schema_migrations
    ADD CONSTRAINT schema_migrations_pkey PRIMARY KEY (version);


--
-- Name: upload upload_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.upload
    ADD CONSTRAINT upload_pkey PRIMARY KEY (id);


--
-- Name: user_org_verification user_org_verification_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_org_verification
    ADD CONSTRAINT user_org_verification_pkey PRIMARY KEY (id);


--
-- Name: app_user_email_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX app_user_email_idx ON public.app_user USING btree (lower(email));


--
-- Name: app_user_meta_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX app_user_meta_idx ON public.app_user USING gin (meta);


--
-- Name: attempt_enrolment_item_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX attempt_enrolment_item_idx ON public.attempt USING btree (enrolment_id, item_id);


--
-- Name: audit_event_actor_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_actor_idx ON ONLY public.audit_event USING btree (actor_user_id, occurred_at DESC);


--
-- Name: audit_event_2027_01_actor_user_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_01_actor_user_id_occurred_at_idx ON public.audit_event_2027_01 USING btree (actor_user_id, occurred_at DESC);


--
-- Name: audit_event_object_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_object_idx ON ONLY public.audit_event USING btree (object_id, occurred_at DESC);


--
-- Name: audit_event_2027_01_object_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_01_object_id_occurred_at_idx ON public.audit_event_2027_01 USING btree (object_id, occurred_at DESC);


--
-- Name: audit_event_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_occurred_at_idx ON ONLY public.audit_event USING btree (occurred_at DESC, id);


--
-- Name: audit_event_2027_01_occurred_at_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_01_occurred_at_id_idx ON public.audit_event_2027_01 USING btree (occurred_at DESC, id);


--
-- Name: audit_event_org_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_org_idx ON ONLY public.audit_event USING btree (org_id, occurred_at DESC);


--
-- Name: audit_event_2027_01_org_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_01_org_id_occurred_at_idx ON public.audit_event_2027_01 USING btree (org_id, occurred_at DESC);


--
-- Name: audit_event_run_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_run_idx ON ONLY public.audit_event USING btree (run_id, occurred_at DESC);


--
-- Name: audit_event_2027_01_run_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_01_run_id_occurred_at_idx ON public.audit_event_2027_01 USING btree (run_id, occurred_at DESC);


--
-- Name: audit_event_2027_02_actor_user_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_02_actor_user_id_occurred_at_idx ON public.audit_event_2027_02 USING btree (actor_user_id, occurred_at DESC);


--
-- Name: audit_event_2027_02_object_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_02_object_id_occurred_at_idx ON public.audit_event_2027_02 USING btree (object_id, occurred_at DESC);


--
-- Name: audit_event_2027_02_occurred_at_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_02_occurred_at_id_idx ON public.audit_event_2027_02 USING btree (occurred_at DESC, id);


--
-- Name: audit_event_2027_02_org_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_02_org_id_occurred_at_idx ON public.audit_event_2027_02 USING btree (org_id, occurred_at DESC);


--
-- Name: audit_event_2027_02_run_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_02_run_id_occurred_at_idx ON public.audit_event_2027_02 USING btree (run_id, occurred_at DESC);


--
-- Name: audit_event_2027_03_actor_user_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_03_actor_user_id_occurred_at_idx ON public.audit_event_2027_03 USING btree (actor_user_id, occurred_at DESC);


--
-- Name: audit_event_2027_03_object_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_03_object_id_occurred_at_idx ON public.audit_event_2027_03 USING btree (object_id, occurred_at DESC);


--
-- Name: audit_event_2027_03_occurred_at_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_03_occurred_at_id_idx ON public.audit_event_2027_03 USING btree (occurred_at DESC, id);


--
-- Name: audit_event_2027_03_org_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_03_org_id_occurred_at_idx ON public.audit_event_2027_03 USING btree (org_id, occurred_at DESC);


--
-- Name: audit_event_2027_03_run_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_03_run_id_occurred_at_idx ON public.audit_event_2027_03 USING btree (run_id, occurred_at DESC);


--
-- Name: audit_event_2027_04_actor_user_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_04_actor_user_id_occurred_at_idx ON public.audit_event_2027_04 USING btree (actor_user_id, occurred_at DESC);


--
-- Name: audit_event_2027_04_object_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_04_object_id_occurred_at_idx ON public.audit_event_2027_04 USING btree (object_id, occurred_at DESC);


--
-- Name: audit_event_2027_04_occurred_at_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_04_occurred_at_id_idx ON public.audit_event_2027_04 USING btree (occurred_at DESC, id);


--
-- Name: audit_event_2027_04_org_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_04_org_id_occurred_at_idx ON public.audit_event_2027_04 USING btree (org_id, occurred_at DESC);


--
-- Name: audit_event_2027_04_run_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_04_run_id_occurred_at_idx ON public.audit_event_2027_04 USING btree (run_id, occurred_at DESC);


--
-- Name: audit_event_2027_05_actor_user_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_05_actor_user_id_occurred_at_idx ON public.audit_event_2027_05 USING btree (actor_user_id, occurred_at DESC);


--
-- Name: audit_event_2027_05_object_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_05_object_id_occurred_at_idx ON public.audit_event_2027_05 USING btree (object_id, occurred_at DESC);


--
-- Name: audit_event_2027_05_occurred_at_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_05_occurred_at_id_idx ON public.audit_event_2027_05 USING btree (occurred_at DESC, id);


--
-- Name: audit_event_2027_05_org_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_05_org_id_occurred_at_idx ON public.audit_event_2027_05 USING btree (org_id, occurred_at DESC);


--
-- Name: audit_event_2027_05_run_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_05_run_id_occurred_at_idx ON public.audit_event_2027_05 USING btree (run_id, occurred_at DESC);


--
-- Name: audit_event_2027_06_actor_user_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_06_actor_user_id_occurred_at_idx ON public.audit_event_2027_06 USING btree (actor_user_id, occurred_at DESC);


--
-- Name: audit_event_2027_06_object_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_06_object_id_occurred_at_idx ON public.audit_event_2027_06 USING btree (object_id, occurred_at DESC);


--
-- Name: audit_event_2027_06_occurred_at_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_06_occurred_at_id_idx ON public.audit_event_2027_06 USING btree (occurred_at DESC, id);


--
-- Name: audit_event_2027_06_org_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_06_org_id_occurred_at_idx ON public.audit_event_2027_06 USING btree (org_id, occurred_at DESC);


--
-- Name: audit_event_2027_06_run_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_06_run_id_occurred_at_idx ON public.audit_event_2027_06 USING btree (run_id, occurred_at DESC);


--
-- Name: audit_event_2027_07_actor_user_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_07_actor_user_id_occurred_at_idx ON public.audit_event_2027_07 USING btree (actor_user_id, occurred_at DESC);


--
-- Name: audit_event_2027_07_object_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_07_object_id_occurred_at_idx ON public.audit_event_2027_07 USING btree (object_id, occurred_at DESC);


--
-- Name: audit_event_2027_07_occurred_at_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_07_occurred_at_id_idx ON public.audit_event_2027_07 USING btree (occurred_at DESC, id);


--
-- Name: audit_event_2027_07_org_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_07_org_id_occurred_at_idx ON public.audit_event_2027_07 USING btree (org_id, occurred_at DESC);


--
-- Name: audit_event_2027_07_run_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_07_run_id_occurred_at_idx ON public.audit_event_2027_07 USING btree (run_id, occurred_at DESC);


--
-- Name: audit_event_2027_08_actor_user_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_08_actor_user_id_occurred_at_idx ON public.audit_event_2027_08 USING btree (actor_user_id, occurred_at DESC);


--
-- Name: audit_event_2027_08_object_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_08_object_id_occurred_at_idx ON public.audit_event_2027_08 USING btree (object_id, occurred_at DESC);


--
-- Name: audit_event_2027_08_occurred_at_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_08_occurred_at_id_idx ON public.audit_event_2027_08 USING btree (occurred_at DESC, id);


--
-- Name: audit_event_2027_08_org_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_08_org_id_occurred_at_idx ON public.audit_event_2027_08 USING btree (org_id, occurred_at DESC);


--
-- Name: audit_event_2027_08_run_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_08_run_id_occurred_at_idx ON public.audit_event_2027_08 USING btree (run_id, occurred_at DESC);


--
-- Name: audit_event_2027_09_actor_user_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_09_actor_user_id_occurred_at_idx ON public.audit_event_2027_09 USING btree (actor_user_id, occurred_at DESC);


--
-- Name: audit_event_2027_09_object_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_09_object_id_occurred_at_idx ON public.audit_event_2027_09 USING btree (object_id, occurred_at DESC);


--
-- Name: audit_event_2027_09_occurred_at_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_09_occurred_at_id_idx ON public.audit_event_2027_09 USING btree (occurred_at DESC, id);


--
-- Name: audit_event_2027_09_org_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_09_org_id_occurred_at_idx ON public.audit_event_2027_09 USING btree (org_id, occurred_at DESC);


--
-- Name: audit_event_2027_09_run_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_09_run_id_occurred_at_idx ON public.audit_event_2027_09 USING btree (run_id, occurred_at DESC);


--
-- Name: audit_event_2027_10_actor_user_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_10_actor_user_id_occurred_at_idx ON public.audit_event_2027_10 USING btree (actor_user_id, occurred_at DESC);


--
-- Name: audit_event_2027_10_object_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_10_object_id_occurred_at_idx ON public.audit_event_2027_10 USING btree (object_id, occurred_at DESC);


--
-- Name: audit_event_2027_10_occurred_at_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_10_occurred_at_id_idx ON public.audit_event_2027_10 USING btree (occurred_at DESC, id);


--
-- Name: audit_event_2027_10_org_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_10_org_id_occurred_at_idx ON public.audit_event_2027_10 USING btree (org_id, occurred_at DESC);


--
-- Name: audit_event_2027_10_run_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_10_run_id_occurred_at_idx ON public.audit_event_2027_10 USING btree (run_id, occurred_at DESC);


--
-- Name: audit_event_2027_11_actor_user_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_11_actor_user_id_occurred_at_idx ON public.audit_event_2027_11 USING btree (actor_user_id, occurred_at DESC);


--
-- Name: audit_event_2027_11_object_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_11_object_id_occurred_at_idx ON public.audit_event_2027_11 USING btree (object_id, occurred_at DESC);


--
-- Name: audit_event_2027_11_occurred_at_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_11_occurred_at_id_idx ON public.audit_event_2027_11 USING btree (occurred_at DESC, id);


--
-- Name: audit_event_2027_11_org_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_11_org_id_occurred_at_idx ON public.audit_event_2027_11 USING btree (org_id, occurred_at DESC);


--
-- Name: audit_event_2027_11_run_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_11_run_id_occurred_at_idx ON public.audit_event_2027_11 USING btree (run_id, occurred_at DESC);


--
-- Name: audit_event_2027_12_actor_user_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_12_actor_user_id_occurred_at_idx ON public.audit_event_2027_12 USING btree (actor_user_id, occurred_at DESC);


--
-- Name: audit_event_2027_12_object_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_12_object_id_occurred_at_idx ON public.audit_event_2027_12 USING btree (object_id, occurred_at DESC);


--
-- Name: audit_event_2027_12_occurred_at_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_12_occurred_at_id_idx ON public.audit_event_2027_12 USING btree (occurred_at DESC, id);


--
-- Name: audit_event_2027_12_org_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_12_org_id_occurred_at_idx ON public.audit_event_2027_12 USING btree (org_id, occurred_at DESC);


--
-- Name: audit_event_2027_12_run_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2027_12_run_id_occurred_at_idx ON public.audit_event_2027_12 USING btree (run_id, occurred_at DESC);


--
-- Name: audit_event_2028_01_actor_user_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2028_01_actor_user_id_occurred_at_idx ON public.audit_event_2028_01 USING btree (actor_user_id, occurred_at DESC);


--
-- Name: audit_event_2028_01_object_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2028_01_object_id_occurred_at_idx ON public.audit_event_2028_01 USING btree (object_id, occurred_at DESC);


--
-- Name: audit_event_2028_01_occurred_at_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2028_01_occurred_at_id_idx ON public.audit_event_2028_01 USING btree (occurred_at DESC, id);


--
-- Name: audit_event_2028_01_org_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2028_01_org_id_occurred_at_idx ON public.audit_event_2028_01 USING btree (org_id, occurred_at DESC);


--
-- Name: audit_event_2028_01_run_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_2028_01_run_id_occurred_at_idx ON public.audit_event_2028_01 USING btree (run_id, occurred_at DESC);


--
-- Name: audit_event_default_actor_user_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_default_actor_user_id_occurred_at_idx ON public.audit_event_default USING btree (actor_user_id, occurred_at DESC);


--
-- Name: audit_event_default_object_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_default_object_id_occurred_at_idx ON public.audit_event_default USING btree (object_id, occurred_at DESC);


--
-- Name: audit_event_default_occurred_at_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_default_occurred_at_id_idx ON public.audit_event_default USING btree (occurred_at DESC, id);


--
-- Name: audit_event_default_org_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_default_org_id_occurred_at_idx ON public.audit_event_default USING btree (org_id, occurred_at DESC);


--
-- Name: audit_event_default_run_id_occurred_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_event_default_run_id_occurred_at_idx ON public.audit_event_default USING btree (run_id, occurred_at DESC);


--
-- Name: consent_given_by_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX consent_given_by_idx ON public.consent USING btree (given_by) WHERE (given_by IS NOT NULL);


--
-- Name: consent_latest_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX consent_latest_idx ON public.consent USING btree (user_id, purpose, recorded_at DESC);


--
-- Name: course_meta_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX course_meta_idx ON public.course USING gin (meta);


--
-- Name: course_org_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX course_org_id_idx ON public.course USING btree (org_id);


--
-- Name: enrolment_run_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX enrolment_run_id_idx ON public.enrolment USING btree (run_id);


--
-- Name: idempotency_key_expires_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idempotency_key_expires_at_idx ON public.idempotency_key USING btree (expires_at);


--
-- Name: job_course_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX job_course_id_idx ON public.job USING btree (course_id);


--
-- Name: job_created_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX job_created_at_idx ON public.job USING btree (created_at);


--
-- Name: job_created_by_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX job_created_by_idx ON public.job USING btree (created_by);


--
-- Name: job_processing_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX job_processing_idx ON public.job USING btree (updated_at) WHERE (status = 'processing'::text);


--
-- Name: job_queued_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX job_queued_idx ON public.job USING btree (created_at) WHERE (status = 'queued'::text);


--
-- Name: job_run_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX job_run_id_idx ON public.job USING btree (run_id);


--
-- Name: notice_unread_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX notice_unread_idx ON public.notice USING btree (user_id, created_at DESC) WHERE (read_at IS NULL);


--
-- Name: notice_user_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX notice_user_idx ON public.notice USING btree (user_id, created_at DESC);


--
-- Name: question_bank_item_tags_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX question_bank_item_tags_idx ON public.question_bank_item USING gin (tags);


--
-- Name: role_grant_granted_by_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX role_grant_granted_by_idx ON public.role_grant USING btree (granted_by) WHERE (granted_by IS NOT NULL);


--
-- Name: role_grant_role_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX role_grant_role_idx ON public.role_grant USING btree (role_id);


--
-- Name: role_grant_scope_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX role_grant_scope_idx ON public.role_grant USING btree (scope_type, scope_id);


--
-- Name: role_grant_user_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX role_grant_user_idx ON public.role_grant USING btree (user_id, scope_type, scope_id);


--
-- Name: run_meta_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX run_meta_idx ON public.run USING gin (meta);


--
-- Name: run_org_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX run_org_id_idx ON public.run USING btree (org_id);


--
-- Name: run_status_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX run_status_idx ON public.run USING btree (status);


--
-- Name: upload_course_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX upload_course_id_idx ON public.upload USING btree (course_id);


--
-- Name: upload_created_by_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX upload_created_by_idx ON public.upload USING btree (created_by);


--
-- Name: upload_open_expiry_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX upload_open_expiry_idx ON public.upload USING btree (expires_at) WHERE (status = 'open'::text);


--
-- Name: upload_run_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX upload_run_id_idx ON public.upload USING btree (run_id);


--
-- Name: user_org_verification_org_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX user_org_verification_org_idx ON public.user_org_verification USING btree (org_id);


--
-- Name: user_org_verification_user_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX user_org_verification_user_idx ON public.user_org_verification USING btree (user_id);


--
-- Name: audit_event_2027_01_actor_user_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_actor_idx ATTACH PARTITION public.audit_event_2027_01_actor_user_id_occurred_at_idx;


--
-- Name: audit_event_2027_01_object_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_object_idx ATTACH PARTITION public.audit_event_2027_01_object_id_occurred_at_idx;


--
-- Name: audit_event_2027_01_occurred_at_id_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_occurred_at_idx ATTACH PARTITION public.audit_event_2027_01_occurred_at_id_idx;


--
-- Name: audit_event_2027_01_org_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_org_idx ATTACH PARTITION public.audit_event_2027_01_org_id_occurred_at_idx;


--
-- Name: audit_event_2027_01_pkey; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_pkey ATTACH PARTITION public.audit_event_2027_01_pkey;


--
-- Name: audit_event_2027_01_run_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_run_idx ATTACH PARTITION public.audit_event_2027_01_run_id_occurred_at_idx;


--
-- Name: audit_event_2027_02_actor_user_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_actor_idx ATTACH PARTITION public.audit_event_2027_02_actor_user_id_occurred_at_idx;


--
-- Name: audit_event_2027_02_object_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_object_idx ATTACH PARTITION public.audit_event_2027_02_object_id_occurred_at_idx;


--
-- Name: audit_event_2027_02_occurred_at_id_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_occurred_at_idx ATTACH PARTITION public.audit_event_2027_02_occurred_at_id_idx;


--
-- Name: audit_event_2027_02_org_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_org_idx ATTACH PARTITION public.audit_event_2027_02_org_id_occurred_at_idx;


--
-- Name: audit_event_2027_02_pkey; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_pkey ATTACH PARTITION public.audit_event_2027_02_pkey;


--
-- Name: audit_event_2027_02_run_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_run_idx ATTACH PARTITION public.audit_event_2027_02_run_id_occurred_at_idx;


--
-- Name: audit_event_2027_03_actor_user_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_actor_idx ATTACH PARTITION public.audit_event_2027_03_actor_user_id_occurred_at_idx;


--
-- Name: audit_event_2027_03_object_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_object_idx ATTACH PARTITION public.audit_event_2027_03_object_id_occurred_at_idx;


--
-- Name: audit_event_2027_03_occurred_at_id_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_occurred_at_idx ATTACH PARTITION public.audit_event_2027_03_occurred_at_id_idx;


--
-- Name: audit_event_2027_03_org_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_org_idx ATTACH PARTITION public.audit_event_2027_03_org_id_occurred_at_idx;


--
-- Name: audit_event_2027_03_pkey; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_pkey ATTACH PARTITION public.audit_event_2027_03_pkey;


--
-- Name: audit_event_2027_03_run_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_run_idx ATTACH PARTITION public.audit_event_2027_03_run_id_occurred_at_idx;


--
-- Name: audit_event_2027_04_actor_user_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_actor_idx ATTACH PARTITION public.audit_event_2027_04_actor_user_id_occurred_at_idx;


--
-- Name: audit_event_2027_04_object_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_object_idx ATTACH PARTITION public.audit_event_2027_04_object_id_occurred_at_idx;


--
-- Name: audit_event_2027_04_occurred_at_id_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_occurred_at_idx ATTACH PARTITION public.audit_event_2027_04_occurred_at_id_idx;


--
-- Name: audit_event_2027_04_org_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_org_idx ATTACH PARTITION public.audit_event_2027_04_org_id_occurred_at_idx;


--
-- Name: audit_event_2027_04_pkey; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_pkey ATTACH PARTITION public.audit_event_2027_04_pkey;


--
-- Name: audit_event_2027_04_run_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_run_idx ATTACH PARTITION public.audit_event_2027_04_run_id_occurred_at_idx;


--
-- Name: audit_event_2027_05_actor_user_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_actor_idx ATTACH PARTITION public.audit_event_2027_05_actor_user_id_occurred_at_idx;


--
-- Name: audit_event_2027_05_object_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_object_idx ATTACH PARTITION public.audit_event_2027_05_object_id_occurred_at_idx;


--
-- Name: audit_event_2027_05_occurred_at_id_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_occurred_at_idx ATTACH PARTITION public.audit_event_2027_05_occurred_at_id_idx;


--
-- Name: audit_event_2027_05_org_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_org_idx ATTACH PARTITION public.audit_event_2027_05_org_id_occurred_at_idx;


--
-- Name: audit_event_2027_05_pkey; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_pkey ATTACH PARTITION public.audit_event_2027_05_pkey;


--
-- Name: audit_event_2027_05_run_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_run_idx ATTACH PARTITION public.audit_event_2027_05_run_id_occurred_at_idx;


--
-- Name: audit_event_2027_06_actor_user_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_actor_idx ATTACH PARTITION public.audit_event_2027_06_actor_user_id_occurred_at_idx;


--
-- Name: audit_event_2027_06_object_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_object_idx ATTACH PARTITION public.audit_event_2027_06_object_id_occurred_at_idx;


--
-- Name: audit_event_2027_06_occurred_at_id_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_occurred_at_idx ATTACH PARTITION public.audit_event_2027_06_occurred_at_id_idx;


--
-- Name: audit_event_2027_06_org_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_org_idx ATTACH PARTITION public.audit_event_2027_06_org_id_occurred_at_idx;


--
-- Name: audit_event_2027_06_pkey; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_pkey ATTACH PARTITION public.audit_event_2027_06_pkey;


--
-- Name: audit_event_2027_06_run_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_run_idx ATTACH PARTITION public.audit_event_2027_06_run_id_occurred_at_idx;


--
-- Name: audit_event_2027_07_actor_user_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_actor_idx ATTACH PARTITION public.audit_event_2027_07_actor_user_id_occurred_at_idx;


--
-- Name: audit_event_2027_07_object_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_object_idx ATTACH PARTITION public.audit_event_2027_07_object_id_occurred_at_idx;


--
-- Name: audit_event_2027_07_occurred_at_id_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_occurred_at_idx ATTACH PARTITION public.audit_event_2027_07_occurred_at_id_idx;


--
-- Name: audit_event_2027_07_org_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_org_idx ATTACH PARTITION public.audit_event_2027_07_org_id_occurred_at_idx;


--
-- Name: audit_event_2027_07_pkey; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_pkey ATTACH PARTITION public.audit_event_2027_07_pkey;


--
-- Name: audit_event_2027_07_run_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_run_idx ATTACH PARTITION public.audit_event_2027_07_run_id_occurred_at_idx;


--
-- Name: audit_event_2027_08_actor_user_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_actor_idx ATTACH PARTITION public.audit_event_2027_08_actor_user_id_occurred_at_idx;


--
-- Name: audit_event_2027_08_object_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_object_idx ATTACH PARTITION public.audit_event_2027_08_object_id_occurred_at_idx;


--
-- Name: audit_event_2027_08_occurred_at_id_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_occurred_at_idx ATTACH PARTITION public.audit_event_2027_08_occurred_at_id_idx;


--
-- Name: audit_event_2027_08_org_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_org_idx ATTACH PARTITION public.audit_event_2027_08_org_id_occurred_at_idx;


--
-- Name: audit_event_2027_08_pkey; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_pkey ATTACH PARTITION public.audit_event_2027_08_pkey;


--
-- Name: audit_event_2027_08_run_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_run_idx ATTACH PARTITION public.audit_event_2027_08_run_id_occurred_at_idx;


--
-- Name: audit_event_2027_09_actor_user_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_actor_idx ATTACH PARTITION public.audit_event_2027_09_actor_user_id_occurred_at_idx;


--
-- Name: audit_event_2027_09_object_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_object_idx ATTACH PARTITION public.audit_event_2027_09_object_id_occurred_at_idx;


--
-- Name: audit_event_2027_09_occurred_at_id_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_occurred_at_idx ATTACH PARTITION public.audit_event_2027_09_occurred_at_id_idx;


--
-- Name: audit_event_2027_09_org_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_org_idx ATTACH PARTITION public.audit_event_2027_09_org_id_occurred_at_idx;


--
-- Name: audit_event_2027_09_pkey; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_pkey ATTACH PARTITION public.audit_event_2027_09_pkey;


--
-- Name: audit_event_2027_09_run_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_run_idx ATTACH PARTITION public.audit_event_2027_09_run_id_occurred_at_idx;


--
-- Name: audit_event_2027_10_actor_user_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_actor_idx ATTACH PARTITION public.audit_event_2027_10_actor_user_id_occurred_at_idx;


--
-- Name: audit_event_2027_10_object_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_object_idx ATTACH PARTITION public.audit_event_2027_10_object_id_occurred_at_idx;


--
-- Name: audit_event_2027_10_occurred_at_id_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_occurred_at_idx ATTACH PARTITION public.audit_event_2027_10_occurred_at_id_idx;


--
-- Name: audit_event_2027_10_org_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_org_idx ATTACH PARTITION public.audit_event_2027_10_org_id_occurred_at_idx;


--
-- Name: audit_event_2027_10_pkey; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_pkey ATTACH PARTITION public.audit_event_2027_10_pkey;


--
-- Name: audit_event_2027_10_run_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_run_idx ATTACH PARTITION public.audit_event_2027_10_run_id_occurred_at_idx;


--
-- Name: audit_event_2027_11_actor_user_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_actor_idx ATTACH PARTITION public.audit_event_2027_11_actor_user_id_occurred_at_idx;


--
-- Name: audit_event_2027_11_object_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_object_idx ATTACH PARTITION public.audit_event_2027_11_object_id_occurred_at_idx;


--
-- Name: audit_event_2027_11_occurred_at_id_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_occurred_at_idx ATTACH PARTITION public.audit_event_2027_11_occurred_at_id_idx;


--
-- Name: audit_event_2027_11_org_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_org_idx ATTACH PARTITION public.audit_event_2027_11_org_id_occurred_at_idx;


--
-- Name: audit_event_2027_11_pkey; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_pkey ATTACH PARTITION public.audit_event_2027_11_pkey;


--
-- Name: audit_event_2027_11_run_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_run_idx ATTACH PARTITION public.audit_event_2027_11_run_id_occurred_at_idx;


--
-- Name: audit_event_2027_12_actor_user_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_actor_idx ATTACH PARTITION public.audit_event_2027_12_actor_user_id_occurred_at_idx;


--
-- Name: audit_event_2027_12_object_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_object_idx ATTACH PARTITION public.audit_event_2027_12_object_id_occurred_at_idx;


--
-- Name: audit_event_2027_12_occurred_at_id_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_occurred_at_idx ATTACH PARTITION public.audit_event_2027_12_occurred_at_id_idx;


--
-- Name: audit_event_2027_12_org_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_org_idx ATTACH PARTITION public.audit_event_2027_12_org_id_occurred_at_idx;


--
-- Name: audit_event_2027_12_pkey; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_pkey ATTACH PARTITION public.audit_event_2027_12_pkey;


--
-- Name: audit_event_2027_12_run_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_run_idx ATTACH PARTITION public.audit_event_2027_12_run_id_occurred_at_idx;


--
-- Name: audit_event_2028_01_actor_user_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_actor_idx ATTACH PARTITION public.audit_event_2028_01_actor_user_id_occurred_at_idx;


--
-- Name: audit_event_2028_01_object_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_object_idx ATTACH PARTITION public.audit_event_2028_01_object_id_occurred_at_idx;


--
-- Name: audit_event_2028_01_occurred_at_id_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_occurred_at_idx ATTACH PARTITION public.audit_event_2028_01_occurred_at_id_idx;


--
-- Name: audit_event_2028_01_org_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_org_idx ATTACH PARTITION public.audit_event_2028_01_org_id_occurred_at_idx;


--
-- Name: audit_event_2028_01_pkey; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_pkey ATTACH PARTITION public.audit_event_2028_01_pkey;


--
-- Name: audit_event_2028_01_run_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_run_idx ATTACH PARTITION public.audit_event_2028_01_run_id_occurred_at_idx;


--
-- Name: audit_event_default_actor_user_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_actor_idx ATTACH PARTITION public.audit_event_default_actor_user_id_occurred_at_idx;


--
-- Name: audit_event_default_object_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_object_idx ATTACH PARTITION public.audit_event_default_object_id_occurred_at_idx;


--
-- Name: audit_event_default_occurred_at_id_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_occurred_at_idx ATTACH PARTITION public.audit_event_default_occurred_at_id_idx;


--
-- Name: audit_event_default_org_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_org_idx ATTACH PARTITION public.audit_event_default_org_id_occurred_at_idx;


--
-- Name: audit_event_default_pkey; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_pkey ATTACH PARTITION public.audit_event_default_pkey;


--
-- Name: audit_event_default_run_id_occurred_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_event_run_idx ATTACH PARTITION public.audit_event_default_run_id_occurred_at_idx;


--
-- Name: app_user app_user_10_is_minor; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER app_user_10_is_minor BEFORE INSERT OR UPDATE ON public.app_user FOR EACH ROW EXECUTE FUNCTION public.app_user_derive_is_minor();


--
-- Name: app_user app_user_20_identity_lock; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER app_user_20_identity_lock BEFORE UPDATE ON public.app_user FOR EACH ROW EXECUTE FUNCTION public.app_user_identity_lock();


--
-- Name: app_user app_user_25_apaar_lock; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER app_user_25_apaar_lock BEFORE INSERT OR UPDATE ON public.app_user FOR EACH ROW EXECUTE FUNCTION public.app_user_apaar_lock();


--
-- Name: app_user app_user_30_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER app_user_30_updated_at BEFORE UPDATE ON public.app_user FOR EACH ROW WHEN (((NOT (old.last_auth_time IS DISTINCT FROM new.last_auth_time)) OR ((to_jsonb(old.*) - 'last_auth_time'::text) IS DISTINCT FROM (to_jsonb(new.*) - 'last_auth_time'::text)))) EXECUTE FUNCTION public.set_updated_at();


--
-- Name: app_user app_user_no_delete; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER app_user_no_delete BEFORE DELETE ON public.app_user FOR EACH ROW EXECUTE FUNCTION public.forbid_change();


--
-- Name: attempt attempt_item_use; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER attempt_item_use BEFORE INSERT OR UPDATE OF enrolment_id, item_id, rev_no ON public.attempt FOR EACH ROW EXECUTE FUNCTION public.item_use_guard();


--
-- Name: attempt attempt_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER attempt_updated_at BEFORE UPDATE ON public.attempt FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: audit_event audit_event_append_only; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit_event_append_only BEFORE DELETE OR UPDATE ON public.audit_event FOR EACH ROW EXECUTE FUNCTION public.forbid_change();


--
-- Name: audit_event audit_event_no_truncate; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit_event_no_truncate BEFORE TRUNCATE ON public.audit_event FOR EACH STATEMENT EXECUTE FUNCTION public.forbid_change();


--
-- Name: job build_given_back; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER build_given_back AFTER UPDATE OF status ON public.job FOR EACH ROW WHEN (((new.kind = 'revision.build'::text) AND (new.run_id IS NOT NULL) AND (old.status = 'processing'::text) AND (new.status = 'queued'::text))) EXECUTE FUNCTION public.build_given_back();


--
-- Name: certificate certificate_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER certificate_updated_at BEFORE UPDATE ON public.certificate FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: consent consent_append_only; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER consent_append_only BEFORE DELETE OR UPDATE ON public.consent FOR EACH ROW EXECUTE FUNCTION public.forbid_change();


--
-- Name: consent consent_no_truncate; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER consent_no_truncate BEFORE TRUNCATE ON public.consent FOR EACH STATEMENT EXECUTE FUNCTION public.forbid_change();


--
-- Name: course course_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER course_set_updated_at BEFORE UPDATE ON public.course FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: enrolment enrolment_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER enrolment_updated_at BEFORE UPDATE ON public.enrolment FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: idempotency_key idempotency_key_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER idempotency_key_updated_at BEFORE UPDATE ON public.idempotency_key FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: job job_failed; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER job_failed AFTER UPDATE OF status ON public.job FOR EACH ROW WHEN (((new.status = 'failed'::text) AND (old.status <> 'failed'::text))) EXECUTE FUNCTION public.job_failed();


--
-- Name: job job_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER job_set_updated_at BEFORE UPDATE ON public.job FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: org org_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER org_updated_at BEFORE UPDATE ON public.org FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: platform_setting platform_setting_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER platform_setting_updated_at BEFORE UPDATE ON public.platform_setting FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: progress progress_item_move; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER progress_item_move BEFORE UPDATE OF enrolment_id, item_id ON public.progress FOR EACH ROW WHEN (((old.item_id IS DISTINCT FROM new.item_id) OR (old.enrolment_id IS DISTINCT FROM new.enrolment_id))) EXECUTE FUNCTION public.item_use_guard();


--
-- Name: progress progress_item_use; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER progress_item_use BEFORE INSERT ON public.progress FOR EACH ROW EXECUTE FUNCTION public.item_use_guard();


--
-- Name: progress progress_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER progress_updated_at BEFORE UPDATE ON public.progress FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: question_bank question_bank_append_only; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER question_bank_append_only BEFORE DELETE OR UPDATE ON public.question_bank FOR EACH ROW EXECUTE FUNCTION public.forbid_change();


--
-- Name: question_bank_item question_bank_item_append_only; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER question_bank_item_append_only BEFORE DELETE OR UPDATE ON public.question_bank_item FOR EACH ROW EXECUTE FUNCTION public.forbid_change();


--
-- Name: question_bank_item question_bank_item_no_truncate; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER question_bank_item_no_truncate BEFORE TRUNCATE ON public.question_bank_item FOR EACH STATEMENT EXECUTE FUNCTION public.forbid_change();


--
-- Name: question_bank question_bank_no_truncate; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER question_bank_no_truncate BEFORE TRUNCATE ON public.question_bank FOR EACH STATEMENT EXECUTE FUNCTION public.forbid_change();


--
-- Name: role_grant role_grant_no_delete; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER role_grant_no_delete BEFORE DELETE ON public.role_grant FOR EACH ROW EXECUTE FUNCTION public.forbid_change();


--
-- Name: role_grant role_grant_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER role_grant_updated_at BEFORE UPDATE ON public.role_grant FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: role role_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER role_updated_at BEFORE UPDATE ON public.role FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: run run_revisions_guard; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER run_revisions_guard BEFORE UPDATE OF revisions ON public.run FOR EACH ROW EXECUTE FUNCTION public.run_revisions_guard();


--
-- Name: run run_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER run_set_updated_at BEFORE UPDATE ON public.run FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: upload upload_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER upload_set_updated_at BEFORE UPDATE ON public.upload FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: user_org_verification user_org_verification_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER user_org_verification_updated_at BEFORE UPDATE ON public.user_org_verification FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: attempt attempt_enrolment_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.attempt
    ADD CONSTRAINT attempt_enrolment_id_fkey FOREIGN KEY (enrolment_id) REFERENCES public.enrolment(id);


--
-- Name: attempt attempt_graded_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.attempt
    ADD CONSTRAINT attempt_graded_by_fkey FOREIGN KEY (graded_by) REFERENCES public.app_user(id);


--
-- Name: audit_event audit_event_actor_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE public.audit_event
    ADD CONSTRAINT audit_event_actor_user_id_fkey FOREIGN KEY (actor_user_id) REFERENCES public.app_user(id);


--
-- Name: audit_event audit_event_org_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE public.audit_event
    ADD CONSTRAINT audit_event_org_id_fkey FOREIGN KEY (org_id) REFERENCES public.org(id);


--
-- Name: audit_event audit_event_run_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE public.audit_event
    ADD CONSTRAINT audit_event_run_id_fkey FOREIGN KEY (run_id) REFERENCES public.run(id);


--
-- Name: certificate certificate_enrolment_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.certificate
    ADD CONSTRAINT certificate_enrolment_id_fkey FOREIGN KEY (enrolment_id) REFERENCES public.enrolment(id);


--
-- Name: consent consent_given_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.consent
    ADD CONSTRAINT consent_given_by_fkey FOREIGN KEY (given_by) REFERENCES public.app_user(id);


--
-- Name: consent consent_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.consent
    ADD CONSTRAINT consent_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.app_user(id);


--
-- Name: course course_org_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.course
    ADD CONSTRAINT course_org_id_fkey FOREIGN KEY (org_id) REFERENCES public.org(id);


--
-- Name: enrolment enrolment_run_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.enrolment
    ADD CONSTRAINT enrolment_run_id_fkey FOREIGN KEY (run_id) REFERENCES public.run(id);


--
-- Name: enrolment enrolment_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.enrolment
    ADD CONSTRAINT enrolment_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.app_user(id);


--
-- Name: idempotency_key idempotency_key_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.idempotency_key
    ADD CONSTRAINT idempotency_key_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.app_user(id);


--
-- Name: job job_course_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.job
    ADD CONSTRAINT job_course_id_fkey FOREIGN KEY (course_id) REFERENCES public.course(id);


--
-- Name: job job_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.job
    ADD CONSTRAINT job_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.app_user(id);


--
-- Name: job job_run_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.job
    ADD CONSTRAINT job_run_id_fkey FOREIGN KEY (run_id) REFERENCES public.run(id);


--
-- Name: job job_upload_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.job
    ADD CONSTRAINT job_upload_id_fkey FOREIGN KEY (upload_id) REFERENCES public.upload(id) ON DELETE SET NULL;


--
-- Name: notice notice_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notice
    ADD CONSTRAINT notice_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.app_user(id);


--
-- Name: platform_setting platform_setting_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.platform_setting
    ADD CONSTRAINT platform_setting_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.app_user(id);


--
-- Name: progress progress_enrolment_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.progress
    ADD CONSTRAINT progress_enrolment_id_fkey FOREIGN KEY (enrolment_id) REFERENCES public.enrolment(id);


--
-- Name: question_bank question_bank_course_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.question_bank
    ADD CONSTRAINT question_bank_course_id_fkey FOREIGN KEY (course_id) REFERENCES public.course(id);


--
-- Name: question_bank question_bank_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.question_bank
    ADD CONSTRAINT question_bank_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.app_user(id);


--
-- Name: question_bank_item question_bank_item_question_bank_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.question_bank_item
    ADD CONSTRAINT question_bank_item_question_bank_id_fkey FOREIGN KEY (question_bank_id) REFERENCES public.question_bank(id);


--
-- Name: role_grant role_grant_granted_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role_grant
    ADD CONSTRAINT role_grant_granted_by_fkey FOREIGN KEY (granted_by) REFERENCES public.app_user(id);


--
-- Name: role_grant role_grant_role_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role_grant
    ADD CONSTRAINT role_grant_role_id_fkey FOREIGN KEY (role_id) REFERENCES public.role(id);


--
-- Name: role_grant role_grant_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role_grant
    ADD CONSTRAINT role_grant_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.app_user(id);


--
-- Name: run run_approved_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.run
    ADD CONSTRAINT run_approved_by_fkey FOREIGN KEY (approved_by) REFERENCES public.app_user(id);


--
-- Name: run run_course_id_org_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.run
    ADD CONSTRAINT run_course_id_org_id_fkey FOREIGN KEY (course_id, org_id) REFERENCES public.course(id, org_id);


--
-- Name: run run_org_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.run
    ADD CONSTRAINT run_org_id_fkey FOREIGN KEY (org_id) REFERENCES public.org(id);


--
-- Name: upload upload_course_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.upload
    ADD CONSTRAINT upload_course_id_fkey FOREIGN KEY (course_id) REFERENCES public.course(id);


--
-- Name: upload upload_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.upload
    ADD CONSTRAINT upload_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.app_user(id);


--
-- Name: upload upload_run_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.upload
    ADD CONSTRAINT upload_run_id_fkey FOREIGN KEY (run_id) REFERENCES public.run(id);


--
-- Name: user_org_verification user_org_verification_org_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_org_verification
    ADD CONSTRAINT user_org_verification_org_id_fkey FOREIGN KEY (org_id) REFERENCES public.org(id);


--
-- Name: user_org_verification user_org_verification_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_org_verification
    ADD CONSTRAINT user_org_verification_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.app_user(id);


--
-- PostgreSQL database dump complete
--

\unrestrict dbmate


--
-- Dbmate schema migrations
--

INSERT INTO public.schema_migrations (version) VALUES
    ('20261211000000'),
    ('20261211000100'),
    ('20261211000110'),
    ('20261211000200'),
    ('20261211000210'),
    ('20261211000300'),
    ('20261211000400'),
    ('20261211000500'),
    ('20261211000600'),
    ('20261211000700'),
    ('20261223120000'),
    ('20261223120100'),
    ('20261223120200'),
    ('20261223150000'),
    ('20261223150100'),
    ('20261223150200'),
    ('20261223150300'),
    ('20261223190000'),
    ('20261223200000'),
    ('20261225170000'),
    ('20261225180000'),
    ('20261225180100'),
    ('20261225180200'),
    ('20261225220000'),
    ('20261226140000'),
    ('20261226233000'),
    ('20261227010000'),
    ('20261227120000'),
    ('20261227130000'),
    ('20261227140000'),
    ('20261228150000'),
    ('20261230180000'),
    ('20261230190000'),
    ('20261231180000'),
    ('20270102090000'),
    ('20270102150000');
