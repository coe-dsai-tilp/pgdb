-- Constraint checks for the lock reason. Run with ON_ERROR_STOP.
\o /dev/null
BEGIN;

CREATE FUNCTION pg_temp.refused(stmt text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE stmt;
  EXCEPTION WHEN check_violation THEN
    RETURN;
  END;
  RAISE EXCEPTION 'accepted a bad write: %', stmt;
END $$;

INSERT INTO users (sub, display_name) VALUES ('u1', 'Creator');
INSERT INTO content_items (content_id, owner_id, title, mime_type, visibility, status)
  VALUES ('c1', 'u1', 'Notes', 'application/pdf', 'public', 'published');

-- A lock needs a reason that is not blank.
SELECT pg_temp.refused($q$UPDATE content_items SET status = 'locked'$q$);
SELECT pg_temp.refused($q$UPDATE content_items SET status = 'locked', lock_reason = ''$q$);
SELECT pg_temp.refused($q$UPDATE content_items SET status = 'locked', lock_reason = '  '$q$);
UPDATE content_items SET status = 'locked', lock_reason = 'Copyright claim';
SELECT pg_temp.refused($q$UPDATE content_items SET lock_reason = NULL$q$);

-- Unlocking may clear it.
UPDATE content_items SET status = 'published', lock_reason = NULL;

ROLLBACK;
