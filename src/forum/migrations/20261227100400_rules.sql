-- What the database does itself when a thread, a reply or an infraction is written: the
-- reference, the deadlines, the allowed changes, the copy of a reported post, the
-- history and the outbox.
--
-- A refusal is raised with a fixed message, the name of the problem in the API:
--   23514  target-not-found, invalid-transition, not-editable, thread-closed
--   42501  forbidden

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- True inside the functions that run as the owner of the tables.
CREATE FUNCTION forum_as_owner() RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT current_user = pg_get_userbyid(relowner) FROM pg_class WHERE oid = 'public.thread'::regclass
$$;

-- This one runs as the caller. So a post they cannot see counts as not there.
CREATE FUNCTION thread_before_insert() RETURNS trigger LANGUAGE plpgsql AS $$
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
CREATE TRIGGER thread_before_insert BEFORE INSERT ON thread
  FOR EACH ROW EXECUTE FUNCTION thread_before_insert();

-- May the author still change a text, by the clock of the database?
CREATE FUNCTION forum_in_edit_window(p_type text, p_created timestamptz) RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT edit_minutes IS NULL OR clock_timestamp() < p_created + make_interval(mins => edit_minutes)
    FROM thread_type WHERE type = p_type
$$;

CREATE FUNCTION thread_before_update() RETURNS trigger LANGUAGE plpgsql AS $$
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
CREATE TRIGGER thread_before_update BEFORE UPDATE ON thread
  FOR EACH ROW EXECUTE FUNCTION thread_before_update();

-- Only a handler changes the status of a reply, so nobody can show their own hidden reply
-- again. A note belongs to the people in it: nobody hides replies there.
CREATE FUNCTION reply_before_update() RETURNS trigger LANGUAGE plpgsql AS $$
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
CREATE TRIGGER reply_before_update BEFORE UPDATE ON reply
  FOR EACH ROW EXECUTE FUNCTION reply_before_update();

-- An infraction may come from a report. Then it is about the writer of that post, and
-- belongs to the same Run.
CREATE FUNCTION infraction_before_write() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  report thread%ROWTYPE;
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.report_id IS NOT NULL THEN
      SELECT * INTO report FROM thread WHERE id = NEW.report_id AND type = 'post_report';
      IF report.id IS NULL OR report.excluded_id <> NEW.user_id THEN
        RAISE EXCEPTION 'target-not-found' USING ERRCODE = '23514';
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
CREATE TRIGGER infraction_before_write BEFORE INSERT OR UPDATE ON infraction
  FOR EACH ROW EXECUTE FUNCTION infraction_before_write();

CREATE TRIGGER thread_event_no_change BEFORE UPDATE OR DELETE ON thread_event
  FOR EACH ROW WHEN (current_setting('forum.cleanup', true) IS DISTINCT FROM 'on')
  EXECUTE FUNCTION forbid_change();
CREATE TRIGGER reported_post_no_change BEFORE UPDATE OR DELETE ON reported_post
  FOR EACH ROW WHEN (current_setting('forum.cleanup', true) IS DISTINCT FROM 'on')
  EXECUTE FUNCTION forbid_change();

-- From here on the functions run as the owner, because the caller may write neither the
-- history nor the outbox.

-- One message for each of these people, but not for whoever did it or was erased.
CREATE FUNCTION forum_tell(p_kind text, p_ref text, p_users uuid[], p_payload jsonb DEFAULT '{}') RETURNS void
LANGUAGE sql AS $$
  INSERT INTO outbox (kind, ref, user_id, payload)
  SELECT DISTINCT p_kind, p_ref, u.id, p_payload FROM unnest(p_users) u(id)
   WHERE u.id IS NOT NULL AND u.id IS DISTINCT FROM forum_uid()
     AND NOT EXISTS (SELECT 1 FROM forum_user f WHERE f.user_id = u.id AND f.erased_at IS NOT NULL)
$$;

CREATE FUNCTION thread_after_insert() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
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
CREATE TRIGGER thread_after_insert AFTER INSERT ON thread
  FOR EACH ROW EXECUTE FUNCTION thread_after_insert();

CREATE FUNCTION thread_after_update() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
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
  END IF;
  RETURN NULL;
END $$;
CREATE TRIGGER thread_after_update AFTER UPDATE ON thread
  FOR EACH ROW EXECUTE FUNCTION thread_after_update();

-- The policy has let the reply in. The thread may have been closed at the same moment, so
-- look again with the thread locked. NO KEY, because the foreign key of each new reply
-- already holds a key lock on the thread. With FOR UPDATE, replies at once deadlock.
CREATE FUNCTION reply_after_insert() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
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
CREATE TRIGGER reply_after_insert AFTER INSERT ON reply
  FOR EACH ROW EXECUTE FUNCTION reply_after_insert();

CREATE FUNCTION reply_after_update() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
  INSERT INTO thread_event (thread_id, reply_id, actor_id, action, detail)
  VALUES (NEW.thread_id, NEW.id, forum_uid(), 'reply_status', jsonb_build_object('from', OLD.status, 'to', NEW.status));
  IF NOT NEW.internal THEN
    PERFORM forum_tell('reply.status', (SELECT ref FROM thread WHERE id = NEW.thread_id), ARRAY[NEW.author_id],
      jsonb_build_object('reply_id', NEW.id, 'from', OLD.status, 'to', NEW.status));
  END IF;
  RETURN NULL;
END $$;
CREATE TRIGGER reply_after_update AFTER UPDATE ON reply
  FOR EACH ROW WHEN (NEW.status <> OLD.status) EXECUTE FUNCTION reply_after_update();

CREATE FUNCTION infraction_after_write() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    PERFORM forum_tell('infraction.recorded', NEW.ref, ARRAY[NEW.user_id]);
  ELSIF NEW.status <> OLD.status THEN
    PERFORM forum_tell('infraction.overturned', NEW.ref, ARRAY[NEW.user_id, NEW.recorded_by]);
  END IF;
  RETURN NULL;
END $$;
CREATE TRIGGER infraction_after_write AFTER INSERT OR UPDATE ON infraction
  FOR EACH ROW EXECUTE FUNCTION infraction_after_write();

REVOKE ALL ON FUNCTION forum_tell(text, text, uuid[], jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION thread_after_insert() FROM PUBLIC;
REVOKE ALL ON FUNCTION thread_after_update() FROM PUBLIC;
REVOKE ALL ON FUNCTION reply_after_insert() FROM PUBLIC;
REVOKE ALL ON FUNCTION reply_after_update() FROM PUBLIC;
REVOKE ALL ON FUNCTION infraction_after_write() FROM PUBLIC;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP TRIGGER infraction_after_write ON infraction;
DROP TRIGGER reply_after_update ON reply;
DROP TRIGGER reply_after_insert ON reply;
DROP TRIGGER thread_after_update ON thread;
DROP TRIGGER thread_after_insert ON thread;
DROP TRIGGER reported_post_no_change ON reported_post;
DROP TRIGGER thread_event_no_change ON thread_event;
DROP TRIGGER infraction_before_write ON infraction;
DROP TRIGGER reply_before_update ON reply;
DROP TRIGGER thread_before_update ON thread;
DROP TRIGGER thread_before_insert ON thread;
DROP FUNCTION infraction_after_write();
DROP FUNCTION reply_after_update();
DROP FUNCTION reply_after_insert();
DROP FUNCTION thread_after_update();
DROP FUNCTION thread_after_insert();
DROP FUNCTION forum_tell(text, text, uuid[], jsonb);
DROP FUNCTION infraction_before_write();
DROP FUNCTION reply_before_update();
DROP FUNCTION thread_before_update();
DROP FUNCTION forum_in_edit_window(text, timestamptz);
DROP FUNCTION thread_before_insert();
DROP FUNCTION forum_as_owner();
