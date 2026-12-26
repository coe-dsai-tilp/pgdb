-- The five thread types with the rules that differ between them, and the forum's copy
-- of a User's display name.

-- migrate:up
SET LOCAL lock_timeout = '5s';

CREATE TABLE thread_type (
  type           text PRIMARY KEY CHECK (type ~ '^[a-z][a-z_]*$'),
  title          text NOT NULL,
  ref_prefix     text NOT NULL UNIQUE CHECK (ref_prefix ~ '^[A-Z]{2,5}$'),
  run_required   boolean NOT NULL,
  visibility     text NOT NULL DEFAULT 'private' CHECK (visibility IN ('private', 'run_members')),
  statuses       text[] NOT NULL CHECK (statuses <> '{}'),
  -- How long an author may edit their own thread and replies. Null is as long as the
  -- thread is open. 0 is never, because it is a record.
  edit_minutes   int CHECK (edit_minutes >= 0),
  ack_hours      int CHECK (ack_hours > 0),
  due_days       int CHECK (due_days > 0),
  -- Days after closing until a thread is deleted. Null keeps it.
  retention_days int CHECK (retention_days > 0)
);
GRANT SELECT ON thread_type TO forum_app, forum_worker;

-- The deadlines of a grievance are the periods of the IT Rules 2021 _(assumed; legal to
-- confirm)_. No retention is confirmed, so nothing is deleted.
INSERT INTO thread_type (type, title, ref_prefix, run_required, visibility, statuses, edit_minutes, ack_hours, due_days) VALUES
  ('discussion',     'Discussion',             'DIS', true,  'run_members', '{open,locked,hidden,removed}', NULL, NULL, NULL),
  ('post_report',    'Report on a post',       'RPT', true,  'private', '{open,in_progress,resolved,dismissed,withdrawn}', 0, NULL, NULL),
  ('content_report', 'Content problem report', 'CPR', true,  'private', '{open,in_progress,resolved,dismissed,withdrawn}', 0, NULL, NULL),
  ('grievance',      'Grievance',              'GRV', false, 'private', '{open,in_progress,resolved,dismissed,withdrawn}', 0, 24, 15),
  ('staff_note',     'Internal note',          'NOT', false, 'private', '{open,closed}', 5, NULL, NULL);

-- Names come from Core. A legal name is never stored.
CREATE TABLE forum_user (
  user_id      uuid PRIMARY KEY,
  display_name text NOT NULL CHECK (char_length(display_name) BETWEEN 1 AND 64),
  erased_at    timestamptz,
  synced_at    timestamptz NOT NULL DEFAULT now(),
  meta         jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(meta) = 'object'),
  created_at   timestamptz NOT NULL DEFAULT now(),
  updated_at   timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX forum_user_meta_idx ON forum_user USING gin (meta);
GRANT SELECT, INSERT (user_id, display_name), UPDATE (display_name, synced_at) ON forum_user TO forum_app, forum_worker;

CREATE TRIGGER forum_user_updated_at BEFORE UPDATE ON forum_user
  FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- A late answer from Core must not bring back the name of someone who was erased.
CREATE FUNCTION forum_user_stays_erased() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'user-erased' USING ERRCODE = '23514';
END $$;
CREATE TRIGGER forum_user_stays_erased BEFORE UPDATE ON forum_user
  FOR EACH ROW WHEN (OLD.erased_at IS NOT NULL) EXECUTE FUNCTION forum_user_stays_erased();

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP TABLE forum_user;
DROP FUNCTION forum_user_stays_erased();
DROP TABLE thread_type;
