-- run.revisions is append-only, and no item id that an attempt or a progress row
-- uses may be dropped. See docs/data-model.md, Run revisions.
-- Relies on READ COMMITTED: each statement after a lock wait sees new rows.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- The UPDATE already holds the row lock on the Run.
CREATE FUNCTION run_revisions_guard() RETURNS trigger LANGUAGE plpgsql AS $$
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

CREATE TRIGGER run_revisions_guard BEFORE UPDATE OF revisions ON run
  FOR EACH ROW EXECUTE FUNCTION run_revisions_guard();

-- A shared lock on the Run row, then a check against the latest revision, so a
-- concurrent append cannot orphan the new row.
CREATE FUNCTION item_use_guard() RETURNS trigger LANGUAGE plpgsql AS $$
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

CREATE TRIGGER attempt_item_use BEFORE INSERT OR UPDATE OF enrolment_id, item_id, rev_no
  ON attempt FOR EACH ROW EXECUTE FUNCTION item_use_guard();
CREATE TRIGGER progress_item_use BEFORE INSERT ON progress
  FOR EACH ROW EXECUTE FUNCTION item_use_guard();
-- An upsert that keeps the same item must not be refused, so updates are checked
-- only when the item or enrolment really changes.
CREATE TRIGGER progress_item_move BEFORE UPDATE OF enrolment_id, item_id ON progress
  FOR EACH ROW
  WHEN (OLD.item_id IS DISTINCT FROM NEW.item_id
        OR OLD.enrolment_id IS DISTINCT FROM NEW.enrolment_id)
  EXECUTE FUNCTION item_use_guard();

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP TRIGGER progress_item_move ON progress;
DROP TRIGGER progress_item_use ON progress;
DROP TRIGGER attempt_item_use ON attempt;
DROP TRIGGER run_revisions_guard ON run;
DROP FUNCTION item_use_guard();
DROP FUNCTION run_revisions_guard();
