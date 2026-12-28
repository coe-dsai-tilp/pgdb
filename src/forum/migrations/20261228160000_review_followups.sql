-- What the review of the forum's database (pull request 25) left for later:
--
-- 1. Who files a report on a post does not decide on it. Someone else does.
-- 2. A note is for the team. Who leaves it reads the note no longer, also its author.
-- 3. Who is invited to a report or a grievance is told.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- Is the caller still in the team that this note is for? The database knows only what the
-- caller holds now, so: do they hold a permission of staff there? A note without a Run is
-- for people of any of its Runs, and the forum cannot tell which those are. Then it is
-- enough to hold one anywhere.
CREATE FUNCTION forum_is_staff(t thread) RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT EXISTS (
    SELECT 1
      FROM jsonb_to_recordset(
             coalesce(nullif(current_setting('forum.grants', true), '')::jsonb, '[]'::jsonb)
           ) AS g(permission text)
     WHERE g.permission IN ('note.create', 'note.read', 'run.write', 'post.moderate', 'report.handle',
                            'grievance.handle', 'infraction.record')
       AND (t.run_id IS NULL OR forum_has(g.permission, t.run_id, t.course_id, t.org_id)))
$$;

-- As before, but not who filed the report, and the author of a note only while in the team.
CREATE OR REPLACE FUNCTION forum_is_handler(t thread) RETURNS boolean LANGUAGE sql STABLE AS $$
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

-- As before, but the author and the readers of a note only while in the team. Who does not
-- see a thread cannot reply either.
CREATE OR REPLACE FUNCTION forum_can_see(t thread) RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT coalesce(forum_uid() IS NOT NULL AND ((t.author_id = forum_uid() AND t.type <> 'staff_note') OR forum_is_handler(t) OR CASE t.type
    WHEN 'discussion' THEN t.status IN ('open', 'locked') AND forum_has('post.read', t.run_id, t.course_id, t.org_id)
    WHEN 'staff_note' THEN ((forum_uid() = ANY (t.audience) AND forum_is_staff(t)) OR forum_has('note.read', t.run_id, t.course_id, t.org_id))
                       AND (t.subject_type = 'user' AND t.subject_ref = forum_uid()::text) IS NOT TRUE
    ELSE forum_uid() = ANY (t.participants)
  END), false)
$$;

-- Who filed a report or a grievance is not its handler, so it is not assigned to them. A
-- report on content is: an author may note a fault in their own Run, and mend it.
ALTER TABLE thread ADD CONSTRAINT thread_assignee_not_author CHECK (
  type NOT IN ('post_report', 'grievance') OR assignee_id IS DISTINCT FROM author_id);

-- As before, and who filed the report does not record the infraction from it.
CREATE OR REPLACE FUNCTION infraction_before_write() RETURNS trigger LANGUAGE plpgsql AS $$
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

ALTER TABLE outbox DROP CONSTRAINT outbox_kind_check;
ALTER TABLE outbox ADD CONSTRAINT outbox_kind_check CHECK (kind IN (
  'thread.created', 'thread.status', 'thread.reply', 'thread.assigned', 'reply.status', 'thread.invited',
  'infraction.recorded', 'infraction.overturned', 'attachment.purge'));

-- As before, and new participants are told.
CREATE OR REPLACE FUNCTION thread_after_update() RETURNS trigger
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
    PERFORM forum_tell('thread.invited', NEW.ref,
      ARRAY(SELECT unnest(NEW.participants) EXCEPT SELECT unnest(OLD.participants)));
  END IF;
  RETURN NULL;
END $$;

-- migrate:down
SET LOCAL lock_timeout = '5s';

CREATE OR REPLACE FUNCTION thread_after_update() RETURNS trigger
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

-- Fails while there are messages of the kind thread.invited.
ALTER TABLE outbox DROP CONSTRAINT outbox_kind_check;
ALTER TABLE outbox ADD CONSTRAINT outbox_kind_check CHECK (kind IN (
  'thread.created', 'thread.status', 'thread.reply', 'thread.assigned', 'reply.status', 'infraction.recorded', 'infraction.overturned', 'attachment.purge'));

CREATE OR REPLACE FUNCTION infraction_before_write() RETURNS trigger LANGUAGE plpgsql AS $$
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

ALTER TABLE thread DROP CONSTRAINT thread_assignee_not_author;

CREATE OR REPLACE FUNCTION forum_can_see(t thread) RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT coalesce(forum_uid() IS NOT NULL AND (t.author_id = forum_uid() OR forum_is_handler(t) OR CASE t.type
    WHEN 'discussion' THEN t.status IN ('open', 'locked') AND forum_has('post.read', t.run_id, t.course_id, t.org_id)
    WHEN 'staff_note' THEN (forum_uid() = ANY (t.audience) OR forum_has('note.read', t.run_id, t.course_id, t.org_id))
                       AND (t.subject_type = 'user' AND t.subject_ref = forum_uid()::text) IS NOT TRUE
    ELSE forum_uid() = ANY (t.participants)
  END), false)
$$;

CREATE OR REPLACE FUNCTION forum_is_handler(t thread) RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT coalesce(forum_uid() IS DISTINCT FROM t.excluded_id AND CASE t.type
    WHEN 'discussion'     THEN forum_has('post.moderate', t.run_id, t.course_id, t.org_id)
    WHEN 'post_report'    THEN forum_has('report.handle', t.run_id, t.course_id, t.org_id)
    WHEN 'content_report' THEN forum_has('run.write', t.run_id, t.course_id, t.org_id)
    WHEN 'grievance'      THEN t.author_id <> forum_uid()
                           AND forum_has('grievance.handle', t.run_id, t.course_id, t.org_id)
    WHEN 'staff_note'     THEN t.author_id = forum_uid()
  END, false)
$$;

DROP FUNCTION forum_is_staff(thread);
