\restrict dbmate

-- Dumped from database version 18.2
-- Dumped by pg_dump version 18.2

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
-- Name: forbid_change(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.forbid_change() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  RAISE EXCEPTION '% rows never change', TG_TABLE_NAME USING ERRCODE = '23514';
END $$;


--
-- Name: forum_as_owner(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.forum_as_owner() RETURNS boolean
    LANGUAGE sql STABLE
    AS $$
  SELECT current_user = pg_get_userbyid(relowner) FROM pg_class WHERE oid = 'public.thread'::regclass
$$;


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: thread; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.thread (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    ref text NOT NULL,
    type text NOT NULL,
    run_id uuid,
    course_id uuid,
    org_id uuid,
    subject_type text,
    subject_ref text,
    author_id uuid NOT NULL,
    title text NOT NULL,
    body text NOT NULL,
    reason text,
    target_thread_id uuid,
    target_reply_id uuid,
    infraction_id uuid,
    audience uuid[] DEFAULT '{}'::uuid[] NOT NULL,
    participants uuid[] DEFAULT '{}'::uuid[] NOT NULL,
    excluded_id uuid,
    status text DEFAULT 'open'::text NOT NULL,
    assignee_id uuid,
    ack_due_at timestamp with time zone,
    due_at timestamp with time zone,
    acknowledged_at timestamp with time zone,
    resolution text,
    resolved_by uuid,
    resolved_at timestamp with time zone,
    closed_at timestamp with time zone,
    edited_at timestamp with time zone,
    last_activity_at timestamp with time zone DEFAULT now() NOT NULL,
    search tsvector GENERATED ALWAYS AS (to_tsvector('simple'::regconfig, ((title || ' '::text) || body))) STORED,
    meta jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT thread_appeal CHECK (((infraction_id IS NULL) OR (type = 'grievance'::text))),
    CONSTRAINT thread_assignee_not_author CHECK (((type <> ALL (ARRAY['post_report'::text, 'grievance'::text])) OR (assignee_id IS DISTINCT FROM author_id))),
    CONSTRAINT thread_audience CHECK (((type = 'staff_note'::text) = (audience <> '{}'::uuid[]))),
    CONSTRAINT thread_audience_check CHECK (((cardinality(audience) <= 50) AND (array_position(audience, NULL::uuid) IS NULL))),
    CONSTRAINT thread_audience_subject CHECK (((type <> 'staff_note'::text) OR (subject_type IS DISTINCT FROM 'user'::text) OR (subject_ref <> ALL ((audience)::text[])))),
    CONSTRAINT thread_body_check CHECK (((char_length(body) >= 1) AND (char_length(body) <= 10000))),
    CONSTRAINT thread_closed CHECK (((status = ANY (ARRAY['resolved'::text, 'dismissed'::text, 'withdrawn'::text, 'removed'::text, 'closed'::text])) = (closed_at IS NOT NULL))),
    CONSTRAINT thread_excluded CHECK (((excluded_id IS NULL) OR ((excluded_id <> ALL (participants)) AND (assignee_id IS DISTINCT FROM excluded_id)))),
    CONSTRAINT thread_meta_check CHECK ((jsonb_typeof(meta) = 'object'::text)),
    CONSTRAINT thread_participants_check CHECK (((cardinality(participants) <= 10) AND (array_position(participants, NULL::uuid) IS NULL))),
    CONSTRAINT thread_reason CHECK (((type = 'post_report'::text) = (reason IS NOT NULL))),
    CONSTRAINT thread_reason_check CHECK ((reason = ANY (ARRAY['abuse'::text, 'copyright'::text, 'privacy'::text, 'other'::text]))),
    CONSTRAINT thread_resolution CHECK (((status = ANY (ARRAY['resolved'::text, 'dismissed'::text])) = (resolution IS NOT NULL))),
    CONSTRAINT thread_resolution_check CHECK (((char_length(resolution) >= 1) AND (char_length(resolution) <= 10000))),
    CONSTRAINT thread_scope CHECK ((((run_id IS NULL) OR (course_id IS NOT NULL)) AND ((course_id IS NULL) OR (org_id IS NOT NULL)))),
    CONSTRAINT thread_status_check CHECK ((status = ANY (ARRAY['open'::text, 'in_progress'::text, 'resolved'::text, 'dismissed'::text, 'withdrawn'::text, 'locked'::text, 'hidden'::text, 'removed'::text, 'closed'::text]))),
    CONSTRAINT thread_subject CHECK (((subject_type IS NULL) = (subject_ref IS NULL))),
    CONSTRAINT thread_subject_ref_check CHECK (((char_length(subject_ref) >= 1) AND (char_length(subject_ref) <= 100))),
    CONSTRAINT thread_subject_type_check CHECK ((subject_type = ANY (ARRAY['run'::text, 'item'::text, 'course'::text, 'user'::text, 'enrolment'::text]))),
    CONSTRAINT thread_subject_user CHECK (((subject_type <> 'user'::text) OR (subject_ref ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'::text))),
    CONSTRAINT thread_target CHECK ((num_nonnulls(target_thread_id, target_reply_id) <=
CASE
    WHEN (type = 'post_report'::text) THEN 1
    ELSE 0
END)),
    CONSTRAINT thread_title_check CHECK (((char_length(title) >= 1) AND (char_length(title) <= 200))),
    CONSTRAINT thread_worked CHECK (((type <> ALL (ARRAY['discussion'::text, 'staff_note'::text])) OR ((participants = '{}'::uuid[]) AND (assignee_id IS NULL))))
);


--
-- Name: forum_can_create(public.thread); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.forum_can_create(t public.thread) RETURNS boolean
    LANGUAGE sql STABLE
    AS $$
  SELECT coalesce(t.author_id = forum_uid() AND CASE t.type
    WHEN 'discussion'     THEN forum_has('post.create', t.run_id, t.course_id, t.org_id)
    WHEN 'post_report'    THEN forum_has('post.read', t.run_id, t.course_id, t.org_id)
    WHEN 'content_report' THEN forum_has('content.read', t.run_id, t.course_id, t.org_id)
    WHEN 'grievance'      THEN true
    WHEN 'staff_note'     THEN forum_has('note.create', t.run_id, t.course_id, t.org_id)
  END, false)
$$;


--
-- Name: forum_can_reply(public.thread); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.forum_can_reply(t public.thread) RETURNS boolean
    LANGUAGE sql STABLE
    AS $$
  SELECT coalesce(forum_uid() IS NOT NULL AND t.status IN ('open', 'in_progress') AND CASE t.type
    WHEN 'discussion' THEN forum_has('post.create', t.run_id, t.course_id, t.org_id)
                        OR forum_has('post.moderate', t.run_id, t.course_id, t.org_id)
    WHEN 'staff_note' THEN t.author_id = forum_uid() OR forum_uid() = ANY (t.audience)
    ELSE true
  END, false)
$$;


--
-- Name: forum_can_see(public.thread); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.forum_can_see(t public.thread) RETURNS boolean
    LANGUAGE sql STABLE
    AS $$
  SELECT coalesce(forum_uid() IS NOT NULL AND ((t.author_id = forum_uid() AND t.type <> 'staff_note') OR forum_is_handler(t) OR CASE t.type
    WHEN 'discussion' THEN t.status IN ('open', 'locked') AND forum_has('post.read', t.run_id, t.course_id, t.org_id)
    WHEN 'staff_note' THEN ((forum_uid() = ANY (t.audience) AND forum_is_staff(t)) OR forum_has('note.read', t.run_id, t.course_id, t.org_id))
                       AND (t.subject_type = 'user' AND t.subject_ref = forum_uid()::text) IS NOT TRUE
    ELSE forum_uid() = ANY (t.participants)
  END), false)
$$;


--
-- Name: forum_cleanup(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.forum_cleanup() RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  old_threads uuid[] := ARRAY(
    SELECT t.id FROM thread t JOIN thread_type y ON y.type = t.type
     WHERE t.closed_at < now() - make_interval(days => y.retention_days) FOR UPDATE OF t);
BEGIN
  INSERT INTO outbox (kind, payload)
  SELECT 'attachment.purge', jsonb_build_object('storage_key', a.storage_key)
    FROM attachment a WHERE a.thread_id = ANY (old_threads);
  PERFORM set_config('forum.cleanup', 'on', true);
  DELETE FROM thread WHERE id = ANY (old_threads);
  PERFORM set_config('forum.cleanup', '', true);
  DELETE FROM outbox WHERE sent_at < now() - interval '30 days';
  DELETE FROM idempotency_key WHERE expires_at < now();
  RETURN cardinality(old_threads);
END $$;


--
-- Name: forum_erase_user(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.forum_erase_user(p_user uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
BEGIN
  IF forum_uid() IS NOT NULL THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  INSERT INTO forum_user AS f (user_id, display_name, erased_at) VALUES (p_user, 'Deleted user', now())
  ON CONFLICT (user_id) DO UPDATE SET display_name = 'Deleted user', erased_at = now() WHERE f.erased_at IS NULL;
  UPDATE thread SET assignee_id = NULL WHERE assignee_id = p_user AND closed_at IS NULL;
  DELETE FROM outbox WHERE user_id = p_user AND sent_at IS NULL;
  DELETE FROM idempotency_key WHERE user_id = p_user;
END $$;


--
-- Name: forum_has(text, uuid, uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.forum_has(p_perm text, p_run uuid, p_course uuid, p_org uuid) RETURNS boolean
    LANGUAGE sql STABLE
    AS $$
  SELECT EXISTS (
    SELECT 1
      FROM jsonb_to_recordset(
             coalesce(nullif(current_setting('forum.grants', true), '')::jsonb, '[]'::jsonb)
           ) AS g(permission text, scope_type text, scope_id uuid)
     WHERE g.permission = p_perm
       AND (g.scope_type = 'platform'
         OR (g.scope_type = 'run'    AND g.scope_id = p_run)
         OR (g.scope_type = 'course' AND g.scope_id = p_course)
         OR (g.scope_type = 'org'    AND g.scope_id = p_org)))
$$;


--
-- Name: forum_in_edit_window(text, timestamp with time zone); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.forum_in_edit_window(p_type text, p_created timestamp with time zone) RETURNS boolean
    LANGUAGE sql STABLE
    AS $$
  SELECT edit_minutes IS NULL OR clock_timestamp() < p_created + make_interval(mins => edit_minutes)
    FROM thread_type WHERE type = p_type
$$;


--
-- Name: forum_is_handler(public.thread); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.forum_is_handler(t public.thread) RETURNS boolean
    LANGUAGE sql STABLE
    AS $$
  SELECT coalesce(forum_uid() IS DISTINCT FROM t.excluded_id AND CASE t.type
    WHEN 'discussion'     THEN forum_has('post.moderate', t.run_id, t.course_id, t.org_id)
    WHEN 'post_report'    THEN t.author_id <> forum_uid()
                           AND forum_has('report.handle', t.run_id, t.course_id, t.org_id)
    WHEN 'content_report' THEN forum_has('run.write', t.run_id, t.course_id, t.org_id)
    WHEN 'grievance'      THEN t.author_id <> forum_uid()
                           AND forum_has('grievance.handle', t.run_id, t.course_id, t.org_id)
    WHEN 'staff_note'     THEN t.author_id = forum_uid() AND forum_is_staff(t)
  END, false)
$$;


--
-- Name: forum_is_staff(public.thread); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.forum_is_staff(t public.thread) RETURNS boolean
    LANGUAGE sql STABLE
    AS $$
  SELECT EXISTS (
    SELECT 1
      FROM jsonb_to_recordset(
             coalesce(nullif(current_setting('forum.grants', true), '')::jsonb, '[]'::jsonb)
           ) AS g(permission text)
     WHERE g.permission IN ('note.create', 'note.read', 'run.write', 'post.moderate', 'report.handle',
                            'grievance.handle', 'infraction.record')
       AND (t.run_id IS NULL OR forum_has(g.permission, t.run_id, t.course_id, t.org_id)))
$$;


--
-- Name: forum_next_ref(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.forum_next_ref(p_prefix text) RETURNS text
    LANGUAGE sql
    AS $$
  SELECT p_prefix || '-' || to_char(now(), 'YYYY') || '-' || lpad(n::text, greatest(6, length(n::text)), '0')
    FROM nextval('thread_ref_seq') n
$$;


--
-- Name: forum_outbox_done(uuid, text, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.forum_outbox_done(p_id uuid, p_error text DEFAULT NULL::text, p_give_up boolean DEFAULT false) RETURNS boolean
    LANGUAGE sql
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
  WITH done AS (
    UPDATE outbox SET last_error = p_error,
           sent_at = CASE WHEN p_error IS NULL THEN now() END,
           failed_at = CASE WHEN p_error IS NOT NULL AND (p_give_up OR attempts >= 10) THEN now() END
     WHERE id = p_id AND sent_at IS NULL AND failed_at IS NULL
    RETURNING id
  )
  SELECT EXISTS (SELECT FROM done)
$$;


--
-- Name: outbox; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.outbox (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    kind text NOT NULL,
    user_id uuid,
    ref text,
    payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    attempts integer DEFAULT 0 NOT NULL,
    next_attempt_at timestamp with time zone DEFAULT now() NOT NULL,
    last_error text,
    sent_at timestamp with time zone,
    failed_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT outbox_ended_once CHECK ((num_nonnulls(sent_at, failed_at) <= 1)),
    CONSTRAINT outbox_kind_check CHECK ((kind = ANY (ARRAY['thread.created'::text, 'thread.status'::text, 'thread.reply'::text, 'thread.assigned'::text, 'reply.status'::text, 'thread.invited'::text, 'infraction.recorded'::text, 'infraction.overturned'::text, 'attachment.purge'::text])))
);


--
-- Name: forum_outbox_take(integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.forum_outbox_take(p_limit integer) RETURNS SETOF public.outbox
    LANGUAGE sql
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
  UPDATE outbox o SET attempts = o.attempts + 1,
         next_attempt_at = now() + least(interval '1 minute' * power(2, least(o.attempts, 20)), interval '6 hours')
   WHERE o.id IN (SELECT id FROM outbox
                   WHERE sent_at IS NULL AND failed_at IS NULL AND next_attempt_at <= now()
                   ORDER BY next_attempt_at LIMIT p_limit FOR UPDATE SKIP LOCKED)
  RETURNING o.*
$$;


--
-- Name: forum_tell(text, text, uuid[], jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.forum_tell(p_kind text, p_ref text, p_users uuid[], p_payload jsonb DEFAULT '{}'::jsonb) RETURNS void
    LANGUAGE sql
    AS $$
  INSERT INTO outbox (kind, ref, user_id, payload)
  SELECT DISTINCT p_kind, p_ref, u.id, p_payload FROM unnest(p_users) u(id)
   WHERE u.id IS NOT NULL AND u.id IS DISTINCT FROM forum_uid()
     AND NOT EXISTS (SELECT 1 FROM forum_user f WHERE f.user_id = u.id AND f.erased_at IS NOT NULL)
$$;


--
-- Name: forum_uid(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.forum_uid() RETURNS uuid
    LANGUAGE sql STABLE
    AS $$
  SELECT nullif(current_setting('forum.user_id', true), '')::uuid
$$;


--
-- Name: forum_user_stays_erased(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.forum_user_stays_erased() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  RAISE EXCEPTION 'user-erased' USING ERRCODE = '23514';
END $$;


--
-- Name: infraction_after_write(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.infraction_after_write() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    PERFORM forum_tell('infraction.recorded', NEW.ref, ARRAY[NEW.user_id]);
  ELSIF NEW.status <> OLD.status THEN
    PERFORM forum_tell('infraction.overturned', NEW.ref, ARRAY[NEW.user_id, NEW.recorded_by]);
  END IF;
  RETURN NULL;
END $$;


--
-- Name: infraction_before_write(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.infraction_before_write() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
  report thread%ROWTYPE;
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.report_id IS NOT NULL THEN
      SELECT * INTO report FROM thread WHERE id = NEW.report_id AND type = 'post_report';
      IF report.id IS NULL OR report.excluded_id <> NEW.user_id THEN
        RAISE EXCEPTION 'target-not-found' USING ERRCODE = '23514';
      ELSIF report.author_id = NEW.recorded_by THEN
        RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
      END IF;
      NEW.run_id := report.run_id;
      NEW.course_id := report.course_id;
      NEW.org_id := report.org_id;
    END IF;
    NEW.ref := forum_next_ref('INF');
  ELSIF NEW.status <> OLD.status THEN
    IF NEW.status <> 'overturned' THEN
      RAISE EXCEPTION 'invalid-transition' USING ERRCODE = '23514';
    END IF;
    NEW.overturned_by := forum_uid();
    NEW.overturned_at := now();
  END IF;
  RETURN NEW;
END $$;


--
-- Name: reply_after_insert(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.reply_after_insert() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  t thread%ROWTYPE;
BEGIN
  SELECT * INTO t FROM thread WHERE id = NEW.thread_id FOR NO KEY UPDATE;
  IF t.status NOT IN ('open', 'in_progress') THEN
    RAISE EXCEPTION 'thread-closed' USING ERRCODE = '23514';
  END IF;
  UPDATE thread SET last_activity_at = clock_timestamp() WHERE id = t.id;
  PERFORM forum_tell('thread.reply', t.ref,
    CASE WHEN NEW.internal THEN ARRAY[t.assignee_id] ELSE ARRAY[t.author_id, t.assignee_id] || t.participants || t.audience END,
    jsonb_build_object('reply_id', NEW.id));
  RETURN NULL;
END $$;


--
-- Name: reply_after_update(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.reply_after_update() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
BEGIN
  INSERT INTO thread_event (thread_id, reply_id, actor_id, action, detail)
  VALUES (NEW.thread_id, NEW.id, forum_uid(), 'reply_status', jsonb_build_object('from', OLD.status, 'to', NEW.status));
  IF NOT NEW.internal THEN
    PERFORM forum_tell('reply.status', (SELECT ref FROM thread WHERE id = NEW.thread_id), ARRAY[NEW.author_id],
      jsonb_build_object('reply_id', NEW.id, 'from', OLD.status, 'to', NEW.status));
  END IF;
  RETURN NULL;
END $$;


--
-- Name: reply_before_update(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.reply_before_update() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
  t thread%ROWTYPE;
BEGIN
  SELECT * INTO t FROM thread WHERE id = OLD.thread_id;
  IF NEW.status <> OLD.status THEN
    IF t.type = 'staff_note' OR NOT forum_is_handler(t) THEN
      RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
    ELSIF OLD.status = 'removed' THEN
      RAISE EXCEPTION 'invalid-transition' USING ERRCODE = '23514';
    END IF;
  END IF;
  IF NEW.body <> OLD.body THEN
    IF OLD.author_id IS DISTINCT FROM forum_uid() THEN
      RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
    ELSIF t.status <> 'open' OR OLD.status <> 'visible' OR NOT forum_in_edit_window(t.type, OLD.created_at) THEN
      RAISE EXCEPTION 'not-editable' USING ERRCODE = '23514';
    ELSIF NOT forum_can_reply(t) THEN
      RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
    END IF;
    NEW.edited_at := now();
  END IF;
  RETURN NEW;
END $$;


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
-- Name: thread_after_insert(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.thread_after_insert() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
BEGIN
  INSERT INTO thread_event (thread_id, actor_id, action, detail)
  VALUES (NEW.id, forum_uid(), 'create', jsonb_build_object('type', NEW.type));

  IF NEW.type = 'post_report' THEN
    INSERT INTO reported_post (report_id, author_id, title, body, posted_at, edited_at)
    SELECT NEW.id, r.author_id, NULL, r.body, r.created_at, r.edited_at FROM reply r WHERE r.id = NEW.target_reply_id
    UNION ALL
    SELECT NEW.id, t.author_id, t.title, t.body, t.created_at, t.edited_at FROM thread t WHERE t.id = NEW.target_thread_id;
  END IF;

  IF NEW.type = 'staff_note' THEN
    PERFORM forum_tell('thread.created', NEW.ref, NEW.audience);
  ELSIF NEW.type <> 'discussion' THEN
    INSERT INTO outbox (kind, ref, payload) VALUES ('thread.created', NEW.ref, jsonb_build_object(
      'permission', CASE NEW.type WHEN 'post_report' THEN 'report.handle' WHEN 'content_report' THEN 'run.write'
                                  ELSE 'grievance.handle' END,
      'run_id', NEW.run_id, 'course_id', NEW.course_id, 'org_id', NEW.org_id, 'excluded_id', NEW.excluded_id));
  END IF;
  -- The receipt of a grievance.
  IF NEW.type = 'grievance' THEN
    INSERT INTO outbox (kind, ref, user_id) VALUES ('thread.created', NEW.ref, NEW.author_id);
  END IF;
  RETURN NULL;
END $$;


--
-- Name: thread_after_update(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.thread_after_update() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
BEGIN
  IF NEW.status <> OLD.status THEN
    INSERT INTO thread_event (thread_id, actor_id, action, detail)
    VALUES (NEW.id, forum_uid(), 'status', jsonb_strip_nulls(
      jsonb_build_object('from', OLD.status, 'to', NEW.status, 'resolution', NEW.resolution)));
    PERFORM forum_tell('thread.status', NEW.ref,
      CASE WHEN NEW.type = 'staff_note' THEN NEW.audience ELSE ARRAY[NEW.author_id, NEW.assignee_id] END,
      jsonb_build_object('from', OLD.status, 'to', NEW.status));
  END IF;
  IF NEW.assignee_id IS DISTINCT FROM OLD.assignee_id THEN
    INSERT INTO thread_event (thread_id, actor_id, action, detail)
    VALUES (NEW.id, forum_uid(), 'assign', jsonb_build_object('from', OLD.assignee_id, 'to', NEW.assignee_id));
    PERFORM forum_tell('thread.assigned', NEW.ref, ARRAY[NEW.assignee_id]);
  END IF;
  IF NEW.participants <> OLD.participants THEN
    INSERT INTO thread_event (thread_id, actor_id, action, detail)
    VALUES (NEW.id, forum_uid(), 'participants', jsonb_build_object('from', OLD.participants, 'to', NEW.participants));
    PERFORM forum_tell('thread.invited', NEW.ref,
      ARRAY(SELECT unnest(NEW.participants) EXCEPT SELECT unnest(OLD.participants)));
  END IF;
  RETURN NULL;
END $$;


--
-- Name: thread_before_insert(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.thread_before_insert() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
  t thread_type%ROWTYPE;
  post thread%ROWTYPE;
  writer uuid;
  i infraction%ROWTYPE;
BEGIN
  SELECT * INTO STRICT t FROM thread_type WHERE type = NEW.type;
  IF t.run_required AND NEW.run_id IS NULL THEN
    RAISE EXCEPTION 'run-required' USING ERRCODE = '23514';
  END IF;

  IF NEW.type = 'post_report' THEN
    IF NEW.target_reply_id IS NOT NULL THEN
      SELECT r.author_id INTO writer FROM reply r WHERE r.id = NEW.target_reply_id;
    END IF;
    SELECT th.* INTO post FROM thread th
     WHERE th.id = coalesce(NEW.target_thread_id, (SELECT r.thread_id FROM reply r WHERE r.id = NEW.target_reply_id));
    IF post.id IS NULL OR post.type <> 'discussion' OR post.run_id <> NEW.run_id THEN
      RAISE EXCEPTION 'target-not-found' USING ERRCODE = '23514';
    END IF;
    NEW.excluded_id := coalesce(writer, post.author_id);
  ELSIF NEW.infraction_id IS NOT NULL THEN
    SELECT * INTO i FROM infraction WHERE id = NEW.infraction_id AND user_id = NEW.author_id AND status = 'active';
    IF i.id IS NULL THEN
      RAISE EXCEPTION 'target-not-found' USING ERRCODE = '23514';
    END IF;
    NEW.run_id := i.run_id;
    NEW.course_id := i.course_id;
    NEW.org_id := i.org_id;
    NEW.excluded_id := i.recorded_by;
  ELSIF NEW.type = 'grievance' AND NEW.subject_type = 'user' THEN
    -- One that is not an id is refused by thread_subject_user.
    IF pg_input_is_valid(NEW.subject_ref, 'uuid') THEN
      NEW.excluded_id := NEW.subject_ref::uuid;
    END IF;
  END IF;

  NEW.ref := forum_next_ref(t.ref_prefix);
  NEW.ack_due_at := now() + make_interval(hours => t.ack_hours);
  NEW.due_at := now() + make_interval(days => t.due_days);
  RETURN NEW;
END $$;


--
-- Name: thread_before_update(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.thread_before_update() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
  move text := OLD.status || '>' || NEW.status;
  handler boolean := forum_as_owner() OR forum_is_handler(OLD);
BEGIN
  IF NEW.status <> OLD.status THEN
    IF NOT (CASE OLD.type
         WHEN 'discussion' THEN move IN ('open>locked', 'open>hidden', 'open>removed', 'locked>open', 'locked>hidden',
                                         'locked>removed', 'hidden>open', 'hidden>removed')
         WHEN 'staff_note' THEN move IN ('open>closed', 'closed>open')
         ELSE move IN ('open>in_progress', 'open>resolved', 'open>dismissed', 'open>withdrawn', 'in_progress>resolved',
                       'in_progress>dismissed', 'in_progress>withdrawn', 'resolved>open', 'dismissed>open') END) THEN
      RAISE EXCEPTION 'invalid-transition' USING ERRCODE = '23514';
    END IF;
    -- Only who filed it can withdraw it. Everything else is for the handler.
    IF NOT (CASE WHEN NEW.status = 'withdrawn' THEN OLD.author_id = forum_uid() ELSE handler END) THEN
      RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
    END IF;

    NEW.closed_at := CASE WHEN NEW.status IN ('resolved', 'dismissed', 'withdrawn', 'removed', 'closed') THEN now() END;
    IF NEW.status IN ('resolved', 'dismissed') THEN
      NEW.resolved_at := now();
      NEW.resolved_by := forum_uid();
    ELSIF OLD.status IN ('resolved', 'dismissed') THEN
      -- Opened again. The old resolution stays in the history.
      NEW.resolution := NULL;
      NEW.resolved_at := NULL;
      NEW.resolved_by := NULL;
    END IF;
    IF NEW.status IN ('in_progress', 'resolved', 'dismissed') THEN
      NEW.acknowledged_at := coalesce(OLD.acknowledged_at, now());
    END IF;
  ELSIF NEW.resolution IS DISTINCT FROM OLD.resolution THEN
    RAISE EXCEPTION 'not-editable' USING ERRCODE = '23514';
  END IF;

  IF (NEW.assignee_id IS DISTINCT FROM OLD.assignee_id OR NEW.participants <> OLD.participants) AND NOT handler THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;

  IF NEW.title <> OLD.title OR NEW.body <> OLD.body THEN
    IF OLD.author_id IS DISTINCT FROM forum_uid() THEN
      RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
    ELSIF OLD.status <> 'open' OR NOT forum_in_edit_window(OLD.type, OLD.created_at) THEN
      RAISE EXCEPTION 'not-editable' USING ERRCODE = '23514';
    ELSIF NOT forum_can_create(OLD) THEN
      -- They may no longer post, for example because they are suspended.
      RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
    END IF;
    NEW.edited_at := now();
  END IF;
  RETURN NEW;
END $$;


--
-- Name: attachment; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.attachment (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    thread_id uuid NOT NULL,
    reply_id uuid,
    uploaded_by uuid NOT NULL,
    name text NOT NULL,
    content_type text NOT NULL,
    size_bytes bigint NOT NULL,
    storage_key text NOT NULL,
    sha256 text NOT NULL,
    scan_status text DEFAULT 'pending'::text NOT NULL,
    meta jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT attachment_meta_check CHECK ((jsonb_typeof(meta) = 'object'::text)),
    CONSTRAINT attachment_name_check CHECK (((char_length(name) >= 1) AND (char_length(name) <= 255))),
    CONSTRAINT attachment_scan_status_check CHECK ((scan_status = ANY (ARRAY['pending'::text, 'clean'::text, 'blocked'::text]))),
    CONSTRAINT attachment_sha256_check CHECK ((sha256 ~ '^[0-9a-f]{64}$'::text)),
    CONSTRAINT attachment_size_bytes_check CHECK ((size_bytes > 0))
);


--
-- Name: forum_user; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.forum_user (
    user_id uuid NOT NULL,
    display_name text NOT NULL,
    erased_at timestamp with time zone,
    synced_at timestamp with time zone DEFAULT now() NOT NULL,
    meta jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT forum_user_display_name_check CHECK (((char_length(display_name) >= 1) AND (char_length(display_name) <= 64))),
    CONSTRAINT forum_user_meta_check CHECK ((jsonb_typeof(meta) = 'object'::text))
);


--
-- Name: idempotency_key; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.idempotency_key (
    user_id uuid NOT NULL,
    key uuid NOT NULL,
    request_sha256 text NOT NULL,
    response_status integer,
    response_headers jsonb,
    response_body jsonb,
    expires_at timestamp with time zone DEFAULT (now() + '24:00:00'::interval) NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: infraction; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.infraction (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    ref text NOT NULL,
    user_id uuid NOT NULL,
    run_id uuid,
    course_id uuid,
    org_id uuid,
    report_id uuid,
    reason text NOT NULL,
    body text NOT NULL,
    recorded_by uuid NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    overturned_by uuid,
    overturned_at timestamp with time zone,
    meta jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT infraction_body_check CHECK (((char_length(body) >= 1) AND (char_length(body) <= 10000))),
    CONSTRAINT infraction_meta_check CHECK ((jsonb_typeof(meta) = 'object'::text)),
    CONSTRAINT infraction_not_own CHECK ((recorded_by <> user_id)),
    CONSTRAINT infraction_overturned CHECK ((((status = 'overturned'::text) = (overturned_at IS NOT NULL)) AND (overturned_by IS DISTINCT FROM recorded_by))),
    CONSTRAINT infraction_reason_check CHECK ((reason = ANY (ARRAY['abuse'::text, 'copyright'::text, 'privacy'::text, 'other'::text]))),
    CONSTRAINT infraction_scope CHECK ((((run_id IS NULL) OR (course_id IS NOT NULL)) AND ((course_id IS NULL) OR (org_id IS NOT NULL)))),
    CONSTRAINT infraction_status_check CHECK ((status = ANY (ARRAY['active'::text, 'overturned'::text])))
);


--
-- Name: reply; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.reply (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    thread_id uuid NOT NULL,
    author_id uuid NOT NULL,
    internal boolean DEFAULT false NOT NULL,
    status text DEFAULT 'visible'::text NOT NULL,
    body text NOT NULL,
    edited_at timestamp with time zone,
    meta jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT reply_body_check CHECK (((char_length(body) >= 1) AND (char_length(body) <= 10000))),
    CONSTRAINT reply_meta_check CHECK ((jsonb_typeof(meta) = 'object'::text)),
    CONSTRAINT reply_status_check CHECK ((status = ANY (ARRAY['visible'::text, 'hidden'::text, 'removed'::text])))
);


--
-- Name: reported_post; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.reported_post (
    report_id uuid NOT NULL,
    author_id uuid NOT NULL,
    title text,
    body text NOT NULL,
    posted_at timestamp with time zone NOT NULL,
    edited_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: schema_migrations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.schema_migrations (
    version character varying NOT NULL
);


--
-- Name: thread_event; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.thread_event (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    thread_id uuid NOT NULL,
    reply_id uuid,
    actor_id uuid,
    action text NOT NULL,
    detail jsonb DEFAULT '{}'::jsonb NOT NULL,
    at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    CONSTRAINT thread_event_action_check CHECK ((action = ANY (ARRAY['create'::text, 'status'::text, 'assign'::text, 'participants'::text, 'reply_status'::text]))),
    CONSTRAINT thread_event_reply CHECK (((action = 'reply_status'::text) = (reply_id IS NOT NULL)))
);


--
-- Name: thread_ref_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.thread_ref_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: thread_type; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.thread_type (
    type text NOT NULL,
    title text NOT NULL,
    ref_prefix text NOT NULL,
    run_required boolean NOT NULL,
    visibility text DEFAULT 'private'::text NOT NULL,
    statuses text[] NOT NULL,
    edit_minutes integer,
    ack_hours integer,
    due_days integer,
    retention_days integer,
    CONSTRAINT thread_type_ack_hours_check CHECK ((ack_hours > 0)),
    CONSTRAINT thread_type_due_days_check CHECK ((due_days > 0)),
    CONSTRAINT thread_type_edit_minutes_check CHECK ((edit_minutes >= 0)),
    CONSTRAINT thread_type_ref_prefix_check CHECK ((ref_prefix ~ '^[A-Z]{2,5}$'::text)),
    CONSTRAINT thread_type_retention_days_check CHECK ((retention_days > 0)),
    CONSTRAINT thread_type_statuses_check CHECK ((statuses <> '{}'::text[])),
    CONSTRAINT thread_type_type_check CHECK ((type ~ '^[a-z][a-z_]*$'::text)),
    CONSTRAINT thread_type_visibility_check CHECK ((visibility = ANY (ARRAY['private'::text, 'run_members'::text])))
);


--
-- Name: attachment attachment_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.attachment
    ADD CONSTRAINT attachment_pkey PRIMARY KEY (id);


--
-- Name: attachment attachment_storage_key_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.attachment
    ADD CONSTRAINT attachment_storage_key_key UNIQUE (storage_key);


--
-- Name: forum_user forum_user_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.forum_user
    ADD CONSTRAINT forum_user_pkey PRIMARY KEY (user_id);


--
-- Name: idempotency_key idempotency_key_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.idempotency_key
    ADD CONSTRAINT idempotency_key_pkey PRIMARY KEY (user_id, key);


--
-- Name: infraction infraction_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.infraction
    ADD CONSTRAINT infraction_pkey PRIMARY KEY (id);


--
-- Name: infraction infraction_ref_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.infraction
    ADD CONSTRAINT infraction_ref_key UNIQUE (ref);


--
-- Name: outbox outbox_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.outbox
    ADD CONSTRAINT outbox_pkey PRIMARY KEY (id);


--
-- Name: reply reply_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reply
    ADD CONSTRAINT reply_pkey PRIMARY KEY (id);


--
-- Name: reply reply_thread_id_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reply
    ADD CONSTRAINT reply_thread_id_id_key UNIQUE (thread_id, id);


--
-- Name: reported_post reported_post_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reported_post
    ADD CONSTRAINT reported_post_pkey PRIMARY KEY (report_id);


--
-- Name: schema_migrations schema_migrations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.schema_migrations
    ADD CONSTRAINT schema_migrations_pkey PRIMARY KEY (version);


--
-- Name: thread_event thread_event_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.thread_event
    ADD CONSTRAINT thread_event_pkey PRIMARY KEY (id);


--
-- Name: thread thread_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.thread
    ADD CONSTRAINT thread_pkey PRIMARY KEY (id);


--
-- Name: thread thread_ref_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.thread
    ADD CONSTRAINT thread_ref_key UNIQUE (ref);


--
-- Name: thread_type thread_type_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.thread_type
    ADD CONSTRAINT thread_type_pkey PRIMARY KEY (type);


--
-- Name: thread_type thread_type_ref_prefix_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.thread_type
    ADD CONSTRAINT thread_type_ref_prefix_key UNIQUE (ref_prefix);


--
-- Name: attachment_meta_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX attachment_meta_idx ON public.attachment USING gin (meta);


--
-- Name: attachment_thread_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX attachment_thread_idx ON public.attachment USING btree (thread_id, reply_id);


--
-- Name: forum_user_meta_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX forum_user_meta_idx ON public.forum_user USING gin (meta);


--
-- Name: idempotency_key_expires_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idempotency_key_expires_idx ON public.idempotency_key USING btree (expires_at);


--
-- Name: infraction_meta_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX infraction_meta_idx ON public.infraction USING gin (meta);


--
-- Name: infraction_report_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX infraction_report_idx ON public.infraction USING btree (report_id) WHERE (report_id IS NOT NULL);


--
-- Name: infraction_run_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX infraction_run_idx ON public.infraction USING btree (run_id) WHERE (run_id IS NOT NULL);


--
-- Name: infraction_user_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX infraction_user_idx ON public.infraction USING btree (user_id, created_at DESC);


--
-- Name: outbox_pending_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX outbox_pending_idx ON public.outbox USING btree (next_attempt_at) WHERE ((sent_at IS NULL) AND (failed_at IS NULL));


--
-- Name: outbox_user_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX outbox_user_idx ON public.outbox USING btree (user_id) WHERE (sent_at IS NULL);


--
-- Name: reply_meta_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX reply_meta_idx ON public.reply USING gin (meta);


--
-- Name: reply_thread_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX reply_thread_idx ON public.reply USING btree (thread_id, created_at);


--
-- Name: thread_assignee_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX thread_assignee_idx ON public.thread USING btree (assignee_id) WHERE (assignee_id IS NOT NULL);


--
-- Name: thread_author_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX thread_author_idx ON public.thread USING btree (author_id, last_activity_at DESC);


--
-- Name: thread_closed_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX thread_closed_idx ON public.thread USING btree (type, closed_at) WHERE (closed_at IS NOT NULL);


--
-- Name: thread_due_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX thread_due_idx ON public.thread USING btree (due_at) WHERE ((closed_at IS NULL) AND (due_at IS NOT NULL));


--
-- Name: thread_event_reply_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX thread_event_reply_idx ON public.thread_event USING btree (reply_id) WHERE (reply_id IS NOT NULL);


--
-- Name: thread_event_thread_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX thread_event_thread_idx ON public.thread_event USING btree (thread_id, at);


--
-- Name: thread_meta_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX thread_meta_idx ON public.thread USING gin (meta);


--
-- Name: thread_one_appeal_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX thread_one_appeal_idx ON public.thread USING btree (infraction_id) WHERE ((infraction_id IS NOT NULL) AND (status <> 'withdrawn'::text));


--
-- Name: thread_org_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX thread_org_idx ON public.thread USING btree (org_id, type, last_activity_at DESC) WHERE (org_id IS NOT NULL);


--
-- Name: thread_run_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX thread_run_idx ON public.thread USING btree (run_id, type, last_activity_at DESC) WHERE (run_id IS NOT NULL);


--
-- Name: thread_target_reply_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX thread_target_reply_idx ON public.thread USING btree (target_reply_id) WHERE (target_reply_id IS NOT NULL);


--
-- Name: thread_target_thread_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX thread_target_thread_idx ON public.thread USING btree (target_thread_id) WHERE (target_thread_id IS NOT NULL);


--
-- Name: thread_type_activity_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX thread_type_activity_idx ON public.thread USING btree (type, last_activity_at DESC);


--
-- Name: forum_user forum_user_stays_erased; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER forum_user_stays_erased BEFORE UPDATE ON public.forum_user FOR EACH ROW WHEN ((old.erased_at IS NOT NULL)) EXECUTE FUNCTION public.forum_user_stays_erased();


--
-- Name: forum_user forum_user_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER forum_user_updated_at BEFORE UPDATE ON public.forum_user FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: infraction infraction_after_write; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER infraction_after_write AFTER INSERT OR UPDATE ON public.infraction FOR EACH ROW EXECUTE FUNCTION public.infraction_after_write();


--
-- Name: infraction infraction_before_write; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER infraction_before_write BEFORE INSERT OR UPDATE ON public.infraction FOR EACH ROW EXECUTE FUNCTION public.infraction_before_write();


--
-- Name: infraction infraction_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER infraction_updated_at BEFORE UPDATE ON public.infraction FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: reply reply_after_insert; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER reply_after_insert AFTER INSERT ON public.reply FOR EACH ROW EXECUTE FUNCTION public.reply_after_insert();


--
-- Name: reply reply_after_update; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER reply_after_update AFTER UPDATE ON public.reply FOR EACH ROW WHEN ((new.status <> old.status)) EXECUTE FUNCTION public.reply_after_update();


--
-- Name: reply reply_before_update; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER reply_before_update BEFORE UPDATE ON public.reply FOR EACH ROW EXECUTE FUNCTION public.reply_before_update();


--
-- Name: reply reply_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER reply_updated_at BEFORE UPDATE ON public.reply FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: reported_post reported_post_no_change; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER reported_post_no_change BEFORE DELETE OR UPDATE ON public.reported_post FOR EACH ROW WHEN ((current_setting('forum.cleanup'::text, true) IS DISTINCT FROM 'on'::text)) EXECUTE FUNCTION public.forbid_change();


--
-- Name: thread thread_after_insert; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER thread_after_insert AFTER INSERT ON public.thread FOR EACH ROW EXECUTE FUNCTION public.thread_after_insert();


--
-- Name: thread thread_after_update; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER thread_after_update AFTER UPDATE ON public.thread FOR EACH ROW EXECUTE FUNCTION public.thread_after_update();


--
-- Name: thread thread_before_insert; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER thread_before_insert BEFORE INSERT ON public.thread FOR EACH ROW EXECUTE FUNCTION public.thread_before_insert();


--
-- Name: thread thread_before_update; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER thread_before_update BEFORE UPDATE ON public.thread FOR EACH ROW EXECUTE FUNCTION public.thread_before_update();


--
-- Name: thread_event thread_event_no_change; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER thread_event_no_change BEFORE DELETE OR UPDATE ON public.thread_event FOR EACH ROW WHEN ((current_setting('forum.cleanup'::text, true) IS DISTINCT FROM 'on'::text)) EXECUTE FUNCTION public.forbid_change();


--
-- Name: thread thread_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER thread_updated_at BEFORE UPDATE ON public.thread FOR EACH ROW WHEN ((new.last_activity_at = old.last_activity_at)) EXECUTE FUNCTION public.set_updated_at();


--
-- Name: attachment attachment_thread_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.attachment
    ADD CONSTRAINT attachment_thread_id_fkey FOREIGN KEY (thread_id) REFERENCES public.thread(id) ON DELETE CASCADE;


--
-- Name: attachment attachment_thread_id_reply_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.attachment
    ADD CONSTRAINT attachment_thread_id_reply_id_fkey FOREIGN KEY (thread_id, reply_id) REFERENCES public.reply(thread_id, id) ON DELETE CASCADE;


--
-- Name: infraction infraction_report_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.infraction
    ADD CONSTRAINT infraction_report_id_fkey FOREIGN KEY (report_id) REFERENCES public.thread(id) ON DELETE SET NULL;


--
-- Name: reply reply_thread_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reply
    ADD CONSTRAINT reply_thread_id_fkey FOREIGN KEY (thread_id) REFERENCES public.thread(id) ON DELETE CASCADE;


--
-- Name: reported_post reported_post_report_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reported_post
    ADD CONSTRAINT reported_post_report_id_fkey FOREIGN KEY (report_id) REFERENCES public.thread(id) ON DELETE CASCADE;


--
-- Name: thread_event thread_event_reply_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.thread_event
    ADD CONSTRAINT thread_event_reply_id_fkey FOREIGN KEY (reply_id) REFERENCES public.reply(id) ON DELETE CASCADE;


--
-- Name: thread_event thread_event_thread_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.thread_event
    ADD CONSTRAINT thread_event_thread_id_fkey FOREIGN KEY (thread_id) REFERENCES public.thread(id) ON DELETE CASCADE;


--
-- Name: thread thread_infraction_fk; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.thread
    ADD CONSTRAINT thread_infraction_fk FOREIGN KEY (infraction_id) REFERENCES public.infraction(id);


--
-- Name: thread thread_target_reply_fk; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.thread
    ADD CONSTRAINT thread_target_reply_fk FOREIGN KEY (target_reply_id) REFERENCES public.reply(id) ON DELETE SET NULL;


--
-- Name: thread thread_target_thread_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.thread
    ADD CONSTRAINT thread_target_thread_id_fkey FOREIGN KEY (target_thread_id) REFERENCES public.thread(id) ON DELETE SET NULL;


--
-- Name: thread thread_type_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.thread
    ADD CONSTRAINT thread_type_fkey FOREIGN KEY (type) REFERENCES public.thread_type(type);


--
-- Name: attachment; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.attachment ENABLE ROW LEVEL SECURITY;

--
-- Name: attachment attachment_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY attachment_insert ON public.attachment FOR INSERT TO forum_app WITH CHECK (((uploaded_by = public.forum_uid()) AND
CASE
    WHEN (reply_id IS NULL) THEN (EXISTS ( SELECT 1
       FROM public.thread t
      WHERE ((t.id = attachment.thread_id) AND (t.status = ANY (ARRAY['open'::text, 'in_progress'::text])) AND public.forum_can_create(t.*))))
    ELSE (EXISTS ( SELECT 1
       FROM (public.reply r
         JOIN public.thread t ON ((t.id = r.thread_id)))
      WHERE ((r.id = attachment.reply_id) AND (r.author_id = public.forum_uid()) AND (r.status = 'visible'::text) AND public.forum_can_reply(t.*))))
END));


--
-- Name: attachment attachment_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY attachment_select ON public.attachment FOR SELECT TO forum_app USING (
CASE
    WHEN (reply_id IS NULL) THEN (EXISTS ( SELECT 1
       FROM public.thread t
      WHERE (t.id = attachment.thread_id)))
    ELSE (EXISTS ( SELECT 1
       FROM public.reply r
      WHERE (r.id = attachment.reply_id)))
END);


--
-- Name: attachment attachment_worker; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY attachment_worker ON public.attachment TO forum_worker USING (true) WITH CHECK (true);


--
-- Name: forum_user; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.forum_user ENABLE ROW LEVEL SECURITY;

--
-- Name: forum_user forum_user_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY forum_user_insert ON public.forum_user FOR INSERT TO forum_app WITH CHECK ((user_id = public.forum_uid()));


--
-- Name: forum_user forum_user_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY forum_user_select ON public.forum_user FOR SELECT TO forum_app USING ((public.forum_uid() IS NOT NULL));


--
-- Name: forum_user forum_user_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY forum_user_update ON public.forum_user FOR UPDATE TO forum_app USING ((user_id = public.forum_uid()));


--
-- Name: forum_user forum_user_worker; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY forum_user_worker ON public.forum_user TO forum_worker USING (true) WITH CHECK (true);


--
-- Name: idempotency_key; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.idempotency_key ENABLE ROW LEVEL SECURITY;

--
-- Name: idempotency_key idempotency_key_own; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY idempotency_key_own ON public.idempotency_key TO forum_app USING ((user_id = public.forum_uid())) WITH CHECK ((user_id = public.forum_uid()));


--
-- Name: infraction; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.infraction ENABLE ROW LEVEL SECURITY;

--
-- Name: infraction infraction_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY infraction_insert ON public.infraction FOR INSERT TO forum_app WITH CHECK (((recorded_by = public.forum_uid()) AND public.forum_has('infraction.record'::text, run_id, course_id, org_id)));


--
-- Name: infraction infraction_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY infraction_select ON public.infraction FOR SELECT TO forum_app USING (((user_id = public.forum_uid()) OR public.forum_has('infraction.record'::text, run_id, course_id, org_id) OR (EXISTS ( SELECT 1
   FROM public.thread t
  WHERE ((t.infraction_id = infraction.id) AND public.forum_is_handler(t.*))))));


--
-- Name: infraction infraction_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY infraction_update ON public.infraction FOR UPDATE TO forum_app USING ((EXISTS ( SELECT 1
   FROM public.thread t
  WHERE ((t.infraction_id = infraction.id) AND (t.status = ANY (ARRAY['open'::text, 'in_progress'::text])) AND public.forum_is_handler(t.*)))));


--
-- Name: outbox; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.outbox ENABLE ROW LEVEL SECURITY;

--
-- Name: outbox outbox_worker; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY outbox_worker ON public.outbox TO forum_worker USING (true) WITH CHECK (true);


--
-- Name: reply; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.reply ENABLE ROW LEVEL SECURITY;

--
-- Name: reply reply_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY reply_insert ON public.reply FOR INSERT TO forum_app WITH CHECK (((author_id = public.forum_uid()) AND (EXISTS ( SELECT 1
   FROM public.thread t
  WHERE ((t.id = reply.thread_id) AND public.forum_can_reply(t.*) AND ((NOT reply.internal) OR ((t.type <> 'staff_note'::text) AND public.forum_is_handler(t.*))))))));


--
-- Name: reply reply_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY reply_select ON public.reply FOR SELECT TO forum_app USING ((EXISTS ( SELECT 1
   FROM public.thread t
  WHERE ((t.id = reply.thread_id) AND (((NOT reply.internal) AND ((reply.status = 'visible'::text) OR (reply.author_id = public.forum_uid()))) OR public.forum_is_handler(t.*))))));


--
-- Name: reply reply_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY reply_update ON public.reply FOR UPDATE TO forum_app USING ((EXISTS ( SELECT 1
   FROM public.thread t
  WHERE ((t.id = reply.thread_id) AND ((reply.author_id = public.forum_uid()) OR public.forum_is_handler(t.*))))));


--
-- Name: reported_post; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.reported_post ENABLE ROW LEVEL SECURITY;

--
-- Name: reported_post reported_post_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY reported_post_select ON public.reported_post FOR SELECT TO forum_app USING ((EXISTS ( SELECT 1
   FROM public.thread t
  WHERE ((t.id = reported_post.report_id) AND public.forum_is_handler(t.*)))));


--
-- Name: thread; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.thread ENABLE ROW LEVEL SECURITY;

--
-- Name: thread_event; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.thread_event ENABLE ROW LEVEL SECURITY;

--
-- Name: thread_event thread_event_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY thread_event_select ON public.thread_event FOR SELECT TO forum_app USING ((EXISTS ( SELECT 1
   FROM public.thread t
  WHERE ((t.id = thread_event.thread_id) AND public.forum_is_handler(t.*)))));


--
-- Name: thread thread_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY thread_insert ON public.thread FOR INSERT TO forum_app WITH CHECK (public.forum_can_create(thread.*));


--
-- Name: thread thread_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY thread_select ON public.thread FOR SELECT TO forum_app USING (public.forum_can_see(thread.*));


--
-- Name: thread thread_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY thread_update ON public.thread FOR UPDATE TO forum_app USING (((author_id = public.forum_uid()) OR public.forum_is_handler(thread.*))) WITH CHECK (public.forum_can_see(thread.*));


--
-- Name: thread thread_worker; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY thread_worker ON public.thread FOR SELECT TO forum_worker USING (true);


--
-- PostgreSQL database dump complete
--

\unrestrict dbmate


--
-- Dbmate schema migrations
--

INSERT INTO public.schema_migrations (version) VALUES
    ('20261227100000'),
    ('20261227100100'),
    ('20261227100200'),
    ('20261227100300'),
    ('20261227100400'),
    ('20261227100500'),
    ('20261228160000');
