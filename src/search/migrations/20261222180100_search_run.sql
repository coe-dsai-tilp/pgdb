-- The copy of each Run's access settings. Core owns them. Search keeps them so
-- that it can answer without reading Core's tables, and can still return public
-- results while Core is down. It holds no permissions and no personal data.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- status, access_mode and access_audience are Core's values and have no CHECK
-- here. A value that search does not know must be stored, and it hides the Run.
CREATE TABLE search_run (
  run_id          uuid PRIMARY KEY,
  course_id       uuid NOT NULL,
  org_id          uuid NOT NULL,
  status          text NOT NULL,
  access_mode     text NOT NULL,
  access_audience text,
  starts_at       timestamptz,
  current_rev     integer CHECK (current_rev >= 1),
  -- When the worker asked Core for these values.
  checked_at      timestamptz NOT NULL,
  meta            jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(meta) = 'object'),
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX search_run_meta_idx ON search_run USING gin (meta);
CREATE TRIGGER search_run_set_updated_at BEFORE UPDATE ON search_run
  FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- Stores Core's answer about one Run. An answer to an earlier question than the
-- one stored is ignored, so a late reply cannot undo a newer one. Returns
-- whether the answer was stored. This is the only way to write the table.
CREATE FUNCTION search_run_put(
  p_run uuid, p_course uuid, p_org uuid, p_status text, p_access_mode text,
  p_access_audience text, p_starts_at timestamptz, p_current_rev integer,
  p_checked_at timestamptz)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  -- A time in the future would block every later answer.
  IF p_checked_at > now() + interval '1 minute' THEN
    RAISE EXCEPTION 'checked_at is in the future' USING ERRCODE = '23514';
  END IF;
  INSERT INTO search_run AS r (run_id, course_id, org_id, status, access_mode,
                               access_audience, starts_at, current_rev, checked_at)
  VALUES (p_run, p_course, p_org, p_status, p_access_mode,
          p_access_audience, p_starts_at, p_current_rev, p_checked_at)
  ON CONFLICT (run_id) DO UPDATE
    SET course_id = excluded.course_id, org_id = excluded.org_id,
        status = excluded.status, access_mode = excluded.access_mode,
        access_audience = excluded.access_audience, starts_at = excluded.starts_at,
        current_rev = excluded.current_rev, checked_at = excluded.checked_at
    WHERE r.checked_at <= excluded.checked_at;
  RETURN FOUND;
END $$;

GRANT SELECT ON search_run TO search_worker;
REVOKE EXECUTE ON FUNCTION search_run_put(uuid, uuid, uuid, text, text, text, timestamptz, integer, timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION search_run_put(uuid, uuid, uuid, text, text, text, timestamptz, integer, timestamptz) TO search_worker;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP FUNCTION search_run_put(uuid, uuid, uuid, text, text, text, timestamptz, integer, timestamptz);
DROP TABLE search_run;
