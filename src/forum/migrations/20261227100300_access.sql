-- Who may see and do what. The rules are four functions, used by the policies, the
-- triggers and the checks. See docs/forum/data-model.md, "Who may do what".
--
-- Row-level security is a safety net under the checks of the service: a forgotten filter
-- then shows no private thread. It does not stop a service that is broken into, which can
-- set any caller. The owner of the tables is not subject to it, and the triggers that
-- write history and the outbox run as the owner.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- Who works on this thread. A note has no handler but its author.
CREATE FUNCTION forum_is_handler(t thread) RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT coalesce(forum_uid() IS DISTINCT FROM t.excluded_id AND CASE t.type
    WHEN 'discussion'     THEN forum_has('post.moderate', t.run_id, t.course_id, t.org_id)
    WHEN 'post_report'    THEN forum_has('report.handle', t.run_id, t.course_id, t.org_id)
    WHEN 'content_report' THEN forum_has('run.write', t.run_id, t.course_id, t.org_id)
    WHEN 'grievance'      THEN t.author_id <> forum_uid()
                           AND forum_has('grievance.handle', t.run_id, t.course_id, t.org_id)
    WHEN 'staff_note'     THEN t.author_id = forum_uid()
  END, false)
$$;

-- note.read is the oversight of a platform admin. Whom a note is about never reads it.
CREATE FUNCTION forum_can_see(t thread) RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT coalesce(forum_uid() IS NOT NULL AND (t.author_id = forum_uid() OR forum_is_handler(t) OR CASE t.type
    WHEN 'discussion' THEN t.status IN ('open', 'locked') AND forum_has('post.read', t.run_id, t.course_id, t.org_id)
    WHEN 'staff_note' THEN (forum_uid() = ANY (t.audience) OR forum_has('note.read', t.run_id, t.course_id, t.org_id))
                       AND (t.subject_type = 'user' AND t.subject_ref = forum_uid()::text) IS NOT TRUE
    ELSE forum_uid() = ANY (t.participants)
  END), false)
$$;

-- Anyone signed in may file a grievance, also when suspended.
CREATE FUNCTION forum_can_create(t thread) RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT coalesce(t.author_id = forum_uid() AND CASE t.type
    WHEN 'discussion'     THEN forum_has('post.create', t.run_id, t.course_id, t.org_id)
    WHEN 'post_report'    THEN forum_has('post.read', t.run_id, t.course_id, t.org_id)
    WHEN 'content_report' THEN forum_has('content.read', t.run_id, t.course_id, t.org_id)
    WHEN 'grievance'      THEN true
    WHEN 'staff_note'     THEN forum_has('note.create', t.run_id, t.course_id, t.org_id)
  END, false)
$$;

-- For a thread the caller can see. Oversight reads a note, but does not reply.
CREATE FUNCTION forum_can_reply(t thread) RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT coalesce(forum_uid() IS NOT NULL AND t.status IN ('open', 'in_progress') AND CASE t.type
    WHEN 'discussion' THEN forum_has('post.create', t.run_id, t.course_id, t.org_id)
                        OR forum_has('post.moderate', t.run_id, t.course_id, t.org_id)
    WHEN 'staff_note' THEN t.author_id = forum_uid() OR forum_uid() = ANY (t.audience)
    ELSE true
  END, false)
$$;

ALTER TABLE thread          ENABLE ROW LEVEL SECURITY;
ALTER TABLE reply           ENABLE ROW LEVEL SECURITY;
ALTER TABLE attachment      ENABLE ROW LEVEL SECURITY;
ALTER TABLE reported_post   ENABLE ROW LEVEL SECURITY;
ALTER TABLE infraction      ENABLE ROW LEVEL SECURITY;
ALTER TABLE thread_event    ENABLE ROW LEVEL SECURITY;
ALTER TABLE outbox          ENABLE ROW LEVEL SECURITY;
ALTER TABLE forum_user      ENABLE ROW LEVEL SECURITY;
ALTER TABLE idempotency_key ENABLE ROW LEVEL SECURITY;

-- The worker sees every row of the tables it has rights on.
CREATE POLICY thread_worker     ON thread     FOR SELECT TO forum_worker USING (true);
CREATE POLICY attachment_worker ON attachment FOR ALL TO forum_worker USING (true) WITH CHECK (true);
CREATE POLICY outbox_worker     ON outbox     FOR ALL TO forum_worker USING (true) WITH CHECK (true);
CREATE POLICY forum_user_worker ON forum_user FOR ALL TO forum_worker USING (true) WITH CHECK (true);

CREATE POLICY thread_select ON thread FOR SELECT TO forum_app USING (forum_can_see(thread));
CREATE POLICY thread_insert ON thread FOR INSERT TO forum_app WITH CHECK (forum_can_create(thread));
CREATE POLICY thread_update ON thread FOR UPDATE TO forum_app
  USING (author_id = forum_uid() OR forum_is_handler(thread)) WITH CHECK (forum_can_see(thread));

-- The policies below read thread, which its own policy filters. So a reply, a file or a
-- line of history is never seen without its thread.
CREATE POLICY reply_select ON reply FOR SELECT TO forum_app
  USING (EXISTS (SELECT 1 FROM thread t WHERE t.id = reply.thread_id AND (
    (NOT reply.internal AND (reply.status = 'visible' OR reply.author_id = forum_uid())) OR forum_is_handler(t))));
CREATE POLICY reply_insert ON reply FOR INSERT TO forum_app
  WITH CHECK (author_id = forum_uid() AND EXISTS (
    SELECT 1 FROM thread t WHERE t.id = reply.thread_id AND forum_can_reply(t)
       AND (NOT reply.internal OR (t.type <> 'staff_note' AND forum_is_handler(t)))));
CREATE POLICY reply_update ON reply FOR UPDATE TO forum_app
  USING (EXISTS (SELECT 1 FROM thread t WHERE t.id = reply.thread_id AND (
    reply.author_id = forum_uid() OR forum_is_handler(t))));

-- The file of an internal reply is internal too. A file is added while the thread is open,
-- by who wrote the post and may still write one.
CREATE POLICY attachment_select ON attachment FOR SELECT TO forum_app
  USING (CASE WHEN reply_id IS NULL
         THEN EXISTS (SELECT 1 FROM thread t WHERE t.id = attachment.thread_id)
         ELSE EXISTS (SELECT 1 FROM reply r WHERE r.id = attachment.reply_id) END);
CREATE POLICY attachment_insert ON attachment FOR INSERT TO forum_app
  WITH CHECK (uploaded_by = forum_uid() AND
    CASE WHEN reply_id IS NULL
         THEN EXISTS (SELECT 1 FROM thread t WHERE t.id = attachment.thread_id
                        AND t.status IN ('open', 'in_progress') AND forum_can_create(t))
         ELSE EXISTS (SELECT 1 FROM reply r JOIN thread t ON t.id = r.thread_id WHERE r.id = attachment.reply_id
                        AND r.author_id = forum_uid() AND r.status = 'visible' AND forum_can_reply(t)) END);

CREATE POLICY reported_post_select ON reported_post FOR SELECT TO forum_app
  USING (EXISTS (SELECT 1 FROM thread t WHERE t.id = reported_post.report_id AND forum_is_handler(t)));
CREATE POLICY thread_event_select ON thread_event FOR SELECT TO forum_app
  USING (EXISTS (SELECT 1 FROM thread t WHERE t.id = thread_event.thread_id AND forum_is_handler(t)));

-- An infraction is seen by its User, by who may record one there, and by who handles the
-- appeal. Only the last may overturn it, while the appeal is open.
CREATE POLICY infraction_select ON infraction FOR SELECT TO forum_app
  USING (user_id = forum_uid() OR forum_has('infraction.record', run_id, course_id, org_id)
         OR EXISTS (SELECT 1 FROM thread t WHERE t.infraction_id = infraction.id AND forum_is_handler(t)));
CREATE POLICY infraction_insert ON infraction FOR INSERT TO forum_app
  WITH CHECK (recorded_by = forum_uid() AND forum_has('infraction.record', run_id, course_id, org_id));
CREATE POLICY infraction_update ON infraction FOR UPDATE TO forum_app
  USING (EXISTS (SELECT 1 FROM thread t WHERE t.infraction_id = infraction.id
                    AND t.status IN ('open', 'in_progress') AND forum_is_handler(t)));

-- Everyone signed in reads the names, and writes only their own.
CREATE POLICY forum_user_select ON forum_user FOR SELECT TO forum_app USING (forum_uid() IS NOT NULL);
CREATE POLICY forum_user_insert ON forum_user FOR INSERT TO forum_app WITH CHECK (user_id = forum_uid());
CREATE POLICY forum_user_update ON forum_user FOR UPDATE TO forum_app USING (user_id = forum_uid());

CREATE POLICY idempotency_key_own ON idempotency_key FOR ALL TO forum_app
  USING (user_id = forum_uid()) WITH CHECK (user_id = forum_uid());

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP POLICY idempotency_key_own ON idempotency_key;
DROP POLICY forum_user_update ON forum_user;
DROP POLICY forum_user_insert ON forum_user;
DROP POLICY forum_user_select ON forum_user;
DROP POLICY infraction_update ON infraction;
DROP POLICY infraction_insert ON infraction;
DROP POLICY infraction_select ON infraction;
DROP POLICY thread_event_select ON thread_event;
DROP POLICY reported_post_select ON reported_post;
DROP POLICY attachment_insert ON attachment;
DROP POLICY attachment_select ON attachment;
DROP POLICY reply_update ON reply;
DROP POLICY reply_insert ON reply;
DROP POLICY reply_select ON reply;
DROP POLICY thread_update ON thread;
DROP POLICY thread_insert ON thread;
DROP POLICY thread_select ON thread;
DROP POLICY forum_user_worker ON forum_user;
DROP POLICY outbox_worker ON outbox;
DROP POLICY attachment_worker ON attachment;
DROP POLICY thread_worker ON thread;
ALTER TABLE idempotency_key DISABLE ROW LEVEL SECURITY;
ALTER TABLE forum_user      DISABLE ROW LEVEL SECURITY;
ALTER TABLE outbox          DISABLE ROW LEVEL SECURITY;
ALTER TABLE thread_event    DISABLE ROW LEVEL SECURITY;
ALTER TABLE infraction      DISABLE ROW LEVEL SECURITY;
ALTER TABLE reported_post   DISABLE ROW LEVEL SECURITY;
ALTER TABLE attachment      DISABLE ROW LEVEL SECURITY;
ALTER TABLE reply           DISABLE ROW LEVEL SECURITY;
ALTER TABLE thread          DISABLE ROW LEVEL SECURITY;
DROP FUNCTION forum_can_reply(thread);
DROP FUNCTION forum_can_create(thread);
DROP FUNCTION forum_can_see(thread);
DROP FUNCTION forum_is_handler(thread);
