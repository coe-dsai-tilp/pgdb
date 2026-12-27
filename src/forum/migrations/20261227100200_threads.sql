-- Threads, replies, files, the copy of a reported post, infractions, history, the
-- outbox and the idempotency keys. The rules are in the next two migrations.

-- migrate:up
SET LOCAL lock_timeout = '5s';

CREATE SEQUENCE thread_ref_seq;
GRANT USAGE ON SEQUENCE thread_ref_seq TO forum_app;

-- A readable reference, such as GRV-2026-000012. It gets longer after 999999.
CREATE FUNCTION forum_next_ref(p_prefix text) RETURNS text LANGUAGE sql AS $$
  SELECT p_prefix || '-' || to_char(now(), 'YYYY') || '-' || lpad(n::text, greatest(6, length(n::text)), '0')
    FROM nextval('thread_ref_seq') n
$$;

-- The ids of Users, Runs, Courses and Orgs belong to Core and have no foreign key. The
-- service gets the Course and Org of a Run from Core and stores all three.
CREATE TABLE thread (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  ref              text NOT NULL UNIQUE,
  type             text NOT NULL REFERENCES thread_type (type),
  run_id           uuid,
  course_id        uuid,
  org_id           uuid,
  subject_type     text CHECK (subject_type IN ('run', 'item', 'course', 'user', 'enrolment')),
  subject_ref      text CHECK (char_length(subject_ref) BETWEEN 1 AND 100),
  author_id        uuid NOT NULL,
  title            text NOT NULL CHECK (char_length(title) BETWEEN 1 AND 200),
  body             text NOT NULL CHECK (char_length(body) BETWEEN 1 AND 10000),
  -- Of a report on a post: why, and which post. The post may be deleted later, when its
  -- retention ends. What it said is in reported_post.
  reason           text CHECK (reason IN ('abuse', 'copyright', 'privacy', 'other')),
  target_thread_id uuid REFERENCES thread (id) ON DELETE SET NULL,
  target_reply_id  uuid,
  -- Of a grievance that is an appeal: the infraction.
  infraction_id    uuid,
  -- Who may read a note, besides its author. The author picks them _(assumed: people, not
  -- roles)_.
  audience         uuid[] NOT NULL DEFAULT '{}' CHECK (cardinality(audience) <= 50 AND array_position(audience, NULL) IS NULL),
  -- Invited by the handler of a report or a grievance.
  participants     uuid[] NOT NULL DEFAULT '{}' CHECK (cardinality(participants) <= 10 AND array_position(participants, NULL) IS NULL),
  -- Never the handler of this thread, whatever they hold: the writer of the reported
  -- post, who recorded the infraction, or the User a grievance is about.
  excluded_id      uuid,
  status           text NOT NULL DEFAULT 'open' CHECK (status IN (
    'open', 'in_progress', 'resolved', 'dismissed', 'withdrawn', 'locked', 'hidden', 'removed', 'closed')),
  assignee_id      uuid,
  ack_due_at       timestamptz,
  due_at           timestamptz,
  acknowledged_at  timestamptz,
  resolution       text CHECK (char_length(resolution) BETWEEN 1 AND 10000),
  resolved_by      uuid,
  resolved_at      timestamptz,
  closed_at        timestamptz,
  edited_at        timestamptz,
  last_activity_at timestamptz NOT NULL DEFAULT now(),
  search           tsvector GENERATED ALWAYS AS (to_tsvector('simple', title || ' ' || body)) STORED,
  meta             jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(meta) = 'object'),
  created_at       timestamptz NOT NULL DEFAULT now(),
  updated_at       timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT thread_scope CHECK (
    (run_id IS NULL OR course_id IS NOT NULL) AND (course_id IS NULL OR org_id IS NOT NULL)),
  CONSTRAINT thread_subject CHECK ((subject_type IS NULL) = (subject_ref IS NULL)),
  CONSTRAINT thread_subject_user CHECK (
    subject_type <> 'user' OR subject_ref ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'),
  CONSTRAINT thread_reason CHECK ((type = 'post_report') = (reason IS NOT NULL)),
  CONSTRAINT thread_target CHECK (
    num_nonnulls(target_thread_id, target_reply_id) <= CASE WHEN type = 'post_report' THEN 1 ELSE 0 END),
  CONSTRAINT thread_appeal CHECK (infraction_id IS NULL OR type = 'grievance'),
  CONSTRAINT thread_audience CHECK ((type = 'staff_note') = (audience <> '{}')),
  -- Whom a note is about cannot read it, so they are not picked either.
  CONSTRAINT thread_audience_subject CHECK (
    type <> 'staff_note' OR subject_type IS DISTINCT FROM 'user' OR subject_ref <> ALL (audience::text[])),
  -- An invited or assigned person sees the thread, or is told about it.
  CONSTRAINT thread_excluded CHECK (
    excluded_id IS NULL OR (excluded_id <> ALL (participants) AND assignee_id IS DISTINCT FROM excluded_id)),
  CONSTRAINT thread_worked CHECK (
    type NOT IN ('discussion', 'staff_note') OR (participants = '{}' AND assignee_id IS NULL)),
  CONSTRAINT thread_resolution CHECK ((status IN ('resolved', 'dismissed')) = (resolution IS NOT NULL)),
  CONSTRAINT thread_closed CHECK (
    (status IN ('resolved', 'dismissed', 'withdrawn', 'removed', 'closed')) = (closed_at IS NOT NULL))
);

CREATE TABLE reply (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  thread_id  uuid NOT NULL REFERENCES thread (id) ON DELETE CASCADE,
  author_id  uuid NOT NULL,
  -- Seen by handlers only, never by the person who complained.
  internal   boolean NOT NULL DEFAULT false,
  status     text NOT NULL DEFAULT 'visible' CHECK (status IN ('visible', 'hidden', 'removed')),
  body       text NOT NULL CHECK (char_length(body) BETWEEN 1 AND 10000),
  edited_at  timestamptz,
  meta       jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(meta) = 'object'),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (thread_id, id)
);

ALTER TABLE thread ADD CONSTRAINT thread_target_reply_fk
  FOREIGN KEY (target_reply_id) REFERENCES reply (id) ON DELETE SET NULL;

CREATE TABLE attachment (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  thread_id    uuid NOT NULL REFERENCES thread (id) ON DELETE CASCADE,
  reply_id     uuid,
  uploaded_by  uuid NOT NULL,
  name         text NOT NULL CHECK (char_length(name) BETWEEN 1 AND 255),
  content_type text NOT NULL,
  size_bytes   bigint NOT NULL CHECK (size_bytes > 0),
  storage_key  text NOT NULL UNIQUE,
  sha256       text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
  scan_status  text NOT NULL DEFAULT 'pending' CHECK (scan_status IN ('pending', 'clean', 'blocked')),
  meta         jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(meta) = 'object'),
  created_at   timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (thread_id, reply_id) REFERENCES reply (thread_id, id) ON DELETE CASCADE
);

-- What a reported post said when it was reported, so that an edit cannot hide it.
CREATE TABLE reported_post (
  report_id  uuid PRIMARY KEY REFERENCES thread (id) ON DELETE CASCADE,
  author_id  uuid NOT NULL,
  title      text,
  body       text NOT NULL,
  posted_at  timestamptz NOT NULL,
  edited_at  timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);

-- A warning that stays on record. The User may appeal it with a grievance.
CREATE TABLE infraction (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  ref           text NOT NULL UNIQUE,
  user_id       uuid NOT NULL,
  run_id        uuid,
  course_id     uuid,
  org_id        uuid,
  report_id     uuid REFERENCES thread (id) ON DELETE SET NULL,
  reason        text NOT NULL CHECK (reason IN ('abuse', 'copyright', 'privacy', 'other')),
  -- The User reads this, so it must not say who reported them.
  body          text NOT NULL CHECK (char_length(body) BETWEEN 1 AND 10000),
  recorded_by   uuid NOT NULL,
  status        text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'overturned')),
  overturned_by uuid,
  overturned_at timestamptz,
  meta          jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(meta) = 'object'),
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT infraction_scope CHECK (
    (run_id IS NULL OR course_id IS NOT NULL) AND (course_id IS NULL OR org_id IS NOT NULL)),
  CONSTRAINT infraction_not_own CHECK (recorded_by <> user_id),
  CONSTRAINT infraction_overturned CHECK (
    (status = 'overturned') = (overturned_at IS NOT NULL) AND overturned_by IS DISTINCT FROM recorded_by)
);

ALTER TABLE thread ADD CONSTRAINT thread_infraction_fk FOREIGN KEY (infraction_id) REFERENCES infraction (id);

-- History of a thread and of the moderation of its replies. Written by triggers only.
CREATE TABLE thread_event (
  id        uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  thread_id uuid NOT NULL REFERENCES thread (id) ON DELETE CASCADE,
  reply_id  uuid REFERENCES reply (id) ON DELETE CASCADE,
  actor_id  uuid,
  action    text NOT NULL CHECK (action IN ('create', 'status', 'assign', 'participants', 'reply_status')),
  detail    jsonb NOT NULL DEFAULT '{}',
  at        timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT thread_event_reply CHECK ((action = 'reply_status') = (reply_id IS NOT NULL))
);

-- What the worker still has to send: Notices to Core, and the names of files to delete.
-- One row is for one person. Without user_id the worker asks Core who holds
-- payload.permission there, and adds a row for each of them. The id of the row is the
-- Idempotency-Key, so a repeat makes no second Notice.
CREATE TABLE outbox (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  kind            text NOT NULL CHECK (kind IN (
    'thread.created', 'thread.status', 'thread.reply', 'thread.assigned', 'reply.status',
    'infraction.recorded', 'infraction.overturned', 'attachment.purge')),
  user_id         uuid,
  ref             text,
  payload         jsonb NOT NULL DEFAULT '{}',
  attempts        int NOT NULL DEFAULT 0,
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  last_error      text,
  sent_at         timestamptz,
  failed_at       timestamptz,
  created_at      timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT outbox_ended_once CHECK (num_nonnulls(sent_at, failed_at) <= 1)
);

-- The answers to requests that make something, as in Core.
CREATE TABLE idempotency_key (
  user_id          uuid NOT NULL,
  key              uuid NOT NULL,
  request_sha256   text NOT NULL,
  response_status  int,
  response_headers jsonb,
  response_body    jsonb,
  expires_at       timestamptz NOT NULL DEFAULT now() + interval '24 hours',
  created_at       timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, key)
);

CREATE INDEX thread_type_activity_idx ON thread (type, last_activity_at DESC);
CREATE INDEX thread_run_idx           ON thread (run_id, type, last_activity_at DESC) WHERE run_id IS NOT NULL;
CREATE INDEX thread_org_idx           ON thread (org_id, type, last_activity_at DESC) WHERE org_id IS NOT NULL;
CREATE INDEX thread_author_idx        ON thread (author_id, last_activity_at DESC);
CREATE INDEX thread_assignee_idx      ON thread (assignee_id) WHERE assignee_id IS NOT NULL;
CREATE INDEX thread_due_idx           ON thread (due_at) WHERE closed_at IS NULL AND due_at IS NOT NULL;
CREATE INDEX thread_target_thread_idx ON thread (target_thread_id) WHERE target_thread_id IS NOT NULL;
CREATE INDEX thread_target_reply_idx  ON thread (target_reply_id) WHERE target_reply_id IS NOT NULL;
CREATE INDEX thread_closed_idx        ON thread (type, closed_at) WHERE closed_at IS NOT NULL;
CREATE INDEX thread_meta_idx          ON thread USING gin (meta);
-- One appeal for each infraction. After withdrawing it the User may try again.
CREATE UNIQUE INDEX thread_one_appeal_idx ON thread (infraction_id) WHERE infraction_id IS NOT NULL AND status <> 'withdrawn';
CREATE INDEX reply_thread_idx         ON reply (thread_id, created_at);
CREATE INDEX reply_meta_idx           ON reply USING gin (meta);
CREATE INDEX attachment_thread_idx    ON attachment (thread_id, reply_id);
CREATE INDEX attachment_meta_idx      ON attachment USING gin (meta);
CREATE INDEX infraction_user_idx      ON infraction (user_id, created_at DESC);
CREATE INDEX infraction_run_idx       ON infraction (run_id) WHERE run_id IS NOT NULL;
CREATE INDEX infraction_report_idx    ON infraction (report_id) WHERE report_id IS NOT NULL;
CREATE INDEX infraction_meta_idx      ON infraction USING gin (meta);
CREATE INDEX thread_event_thread_idx  ON thread_event (thread_id, at);
CREATE INDEX thread_event_reply_idx   ON thread_event (reply_id) WHERE reply_id IS NOT NULL;
CREATE INDEX outbox_pending_idx       ON outbox (next_attempt_at) WHERE sent_at IS NULL AND failed_at IS NULL;
CREATE INDEX outbox_user_idx          ON outbox (user_id) WHERE sent_at IS NULL;
CREATE INDEX idempotency_key_expires_idx ON idempotency_key (expires_at);

-- The application writes only the columns that a caller may choose. Triggers set the
-- rest. Nobody may delete: forum_cleanup() does, as the owner. Only the key of a request
-- that failed or is expired is deleted by the application, so that it can be used again.
GRANT SELECT ON thread, reply, attachment, reported_post, infraction, thread_event TO forum_app;
GRANT INSERT (id, type, run_id, course_id, org_id, subject_type, subject_ref, author_id, title, body, reason,
              target_thread_id, target_reply_id, infraction_id, audience) ON thread TO forum_app;
GRANT UPDATE (title, body, status, resolution, assignee_id, participants) ON thread TO forum_app;
GRANT INSERT (id, thread_id, author_id, internal, body), UPDATE (body, status) ON reply TO forum_app;
GRANT INSERT (id, thread_id, reply_id, uploaded_by, name, content_type, size_bytes, storage_key, sha256) ON attachment TO forum_app;
GRANT INSERT (id, user_id, run_id, course_id, org_id, report_id, reason, body, recorded_by), UPDATE (status) ON infraction TO forum_app;
GRANT SELECT, INSERT (user_id, key, request_sha256), UPDATE (response_status, response_headers, response_body), DELETE
  ON idempotency_key TO forum_app;

GRANT SELECT ON thread, attachment, outbox TO forum_worker;
GRANT UPDATE (scan_status) ON attachment TO forum_worker;
GRANT INSERT (id, kind, user_id, ref, payload), UPDATE (attempts, next_attempt_at, last_error, sent_at, failed_at) ON outbox TO forum_worker;

-- A reply moves its thread up the list. That is no change of the thread, so its author
-- can still save an edit.
CREATE TRIGGER thread_updated_at BEFORE UPDATE ON thread
  FOR EACH ROW WHEN (NEW.last_activity_at = OLD.last_activity_at) EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER reply_updated_at BEFORE UPDATE ON reply
  FOR EACH ROW EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER infraction_updated_at BEFORE UPDATE ON infraction
  FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP TABLE idempotency_key;
DROP TABLE outbox;
DROP TABLE thread_event;
ALTER TABLE thread DROP CONSTRAINT thread_infraction_fk;
DROP TABLE infraction;
DROP TABLE reported_post;
DROP TABLE attachment;
ALTER TABLE thread DROP CONSTRAINT thread_target_reply_fk;
DROP TABLE reply;
DROP TABLE thread;
DROP FUNCTION forum_next_ref(text);
DROP SEQUENCE thread_ref_seq;
