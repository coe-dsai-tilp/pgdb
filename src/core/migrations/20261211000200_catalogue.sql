-- Course and Run. Revision and item id triggers are in later files.

-- migrate:up
SET LOCAL lock_timeout = '5s';

CREATE TABLE course (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  org_id     uuid NOT NULL REFERENCES org (id),
  code       text NOT NULL UNIQUE CHECK (code ~ '^[0-9a-f]{3}$'),
  -- The reserved list is a platform setting, checked by the application.
  slug       text NOT NULL UNIQUE
             CHECK (slug ~ '^[a-z][a-z0-9]*(-[a-z0-9]+)*$' AND length(slug) BETWEEN 3 AND 40),
  title      text NOT NULL,
  summary    text NOT NULL DEFAULT '',
  meta       jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(meta) = 'object'),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  -- Target for run (course_id, org_id).
  UNIQUE (id, org_id)
);
CREATE INDEX course_org_id_idx ON course (org_id);
CREATE INDEX course_meta_idx ON course USING gin (meta);
CREATE TRIGGER course_set_updated_at BEFORE UPDATE ON course
  FOR EACH ROW EXECUTE FUNCTION set_updated_at();

CREATE TABLE run (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  course_id         uuid NOT NULL,
  org_id            uuid NOT NULL REFERENCES org (id),
  code              text NOT NULL CHECK (code ~ '^[0-9a-f]{3}$'),
  name              text NOT NULL,
  starts_at         timestamptz,
  ends_at           timestamptz,
  enrol_opens_at    timestamptz,
  enrol_closes_at   timestamptz,
  capacity          integer CHECK (capacity > 0),
  certificate_rules jsonb,
  meta              jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(meta) = 'object'),
  revisions         jsonb NOT NULL DEFAULT '[]' CHECK (jsonb_typeof(revisions) = 'array'),
  current_rev       integer,
  status            text NOT NULL DEFAULT 'draft'
                    CHECK (status IN ('draft', 'submitted', 'scheduled', 'enrolling',
                                      'running', 'closed', 'archived', 'suspended')),
  access_mode       text NOT NULL DEFAULT 'closed'
                    CHECK (access_mode IN ('open', 'preview', 'closed')),
  access_audience   text CHECK (access_audience IN ('all', 'run_auditor')),
  approved_by       uuid REFERENCES app_user (id),
  approved_at       timestamptz,
  created_at        timestamptz NOT NULL DEFAULT now(),
  updated_at        timestamptz NOT NULL DEFAULT now(),
  -- A Run belongs to the Org of its Course.
  FOREIGN KEY (course_id, org_id) REFERENCES course (id, org_id),
  UNIQUE (course_id, code),
  CONSTRAINT run_audience_matches_mode
    CHECK ((access_mode = 'closed') = (access_audience IS NULL)),
  CONSTRAINT run_current_rev_exists
    CHECK (current_rev BETWEEN 1 AND jsonb_array_length(revisions)),
  CONSTRAINT run_ends_after_start CHECK (ends_at > starts_at),
  CONSTRAINT run_enrol_closes_after_opens CHECK (enrol_closes_at > enrol_opens_at),
  CONSTRAINT run_approval_complete CHECK ((approved_by IS NULL) = (approved_at IS NULL)),
  CONSTRAINT run_suspended_keeps_status
    CHECK (status <> 'suspended' OR meta ? 'suspended_from')
);
CREATE INDEX run_org_id_idx ON run (org_id);
CREATE INDEX run_status_idx ON run (status);
CREATE INDEX run_meta_idx ON run USING gin (meta);
CREATE TRIGGER run_set_updated_at BEFORE UPDATE ON run
  FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP TABLE run;
DROP TABLE course;
