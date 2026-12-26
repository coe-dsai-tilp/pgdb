-- Enrolment, attempt, progress and certificate. See docs/data-model.md.

-- migrate:up
SET LOCAL lock_timeout = '5s';

CREATE TABLE enrolment (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id     uuid NOT NULL REFERENCES app_user (id),
  run_id      uuid NOT NULL REFERENCES run (id),
  joined_rev  int CHECK (joined_rev >= 1),
  status      text NOT NULL DEFAULT 'enrolled'
              CHECK (status IN ('enrolled', 'completed', 'withdrawn', 'removed')),
  enrolled_at timestamptz NOT NULL DEFAULT now(),
  source      text NOT NULL CHECK (source IN ('self', 'hei', 'admin')),
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now(),
  UNIQUE (user_id, run_id)
);
CREATE INDEX enrolment_run_id_idx ON enrolment (run_id);

-- Quizzes are out of scope. attempt is the intended shape, and the revision
-- integrity check reads it.
CREATE TABLE attempt (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  enrolment_id uuid NOT NULL REFERENCES enrolment (id),
  item_id      text NOT NULL,
  rev_no       int NOT NULL CHECK (rev_no >= 1),
  generated    jsonb,
  submitted_at timestamptz,
  answers      jsonb,
  score        numeric,
  graded_by    uuid REFERENCES app_user (id),
  created_at   timestamptz NOT NULL DEFAULT now(),
  updated_at   timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX attempt_enrolment_item_idx ON attempt (enrolment_id, item_id);

CREATE TABLE progress (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  enrolment_id  uuid NOT NULL REFERENCES enrolment (id),
  item_id       text NOT NULL,
  state         text NOT NULL DEFAULT 'not_started'
                CHECK (state IN ('not_started', 'in_progress', 'done')),
  last_position int CHECK (last_position >= 0),
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now(),
  UNIQUE (enrolment_id, item_id)
);

CREATE TABLE certificate (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  enrolment_id uuid NOT NULL UNIQUE REFERENCES enrolment (id),
  issued_at    timestamptz NOT NULL DEFAULT now(),
  serial       text NOT NULL UNIQUE,
  signature    text NOT NULL,
  storage_key  text NOT NULL,
  status       text NOT NULL DEFAULT 'valid' CHECK (status IN ('valid', 'revoked')),
  created_at   timestamptz NOT NULL DEFAULT now(),
  updated_at   timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER enrolment_updated_at BEFORE UPDATE ON enrolment
  FOR EACH ROW EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER attempt_updated_at BEFORE UPDATE ON attempt
  FOR EACH ROW EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER progress_updated_at BEFORE UPDATE ON progress
  FOR EACH ROW EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER certificate_updated_at BEFORE UPDATE ON certificate
  FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP TABLE certificate;
DROP TABLE progress;
DROP TABLE attempt;
DROP TABLE enrolment;
