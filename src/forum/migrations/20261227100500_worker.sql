-- For the worker: sending the outbox, deleting what is past its retention, and erasure.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- Takes up to p_limit messages that are due. Two workers never get the same one. A taken
-- message comes back later by itself, after 1, 2, 4, ... minutes, at most 6 hours. So one
-- that the worker lost in a crash is tried again.
CREATE FUNCTION forum_outbox_take(p_limit int) RETURNS SETOF outbox
LANGUAGE sql SET search_path = pg_catalog, public, pg_temp AS $$
  UPDATE outbox o SET attempts = o.attempts + 1,
         next_attempt_at = now() + least(interval '1 minute' * power(2, least(o.attempts, 20)), interval '6 hours')
   WHERE o.id IN (SELECT id FROM outbox
                   WHERE sent_at IS NULL AND failed_at IS NULL AND next_attempt_at <= now()
                   ORDER BY next_attempt_at LIMIT p_limit FOR UPDATE SKIP LOCKED)
  RETURNING o.*
$$;

-- How it went. Without an error the message is sent. With one it is tried again, unless
-- p_give_up says that it is of no use, or this was the tenth time. Returns false if the
-- message had ended before. A worker that was slow, so that another one took the message
-- too, then rolls back what it wrote for it.
CREATE FUNCTION forum_outbox_done(p_id uuid, p_error text DEFAULT NULL, p_give_up boolean DEFAULT false) RETURNS boolean
LANGUAGE sql SET search_path = pg_catalog, public, pg_temp AS $$
  WITH done AS (
    UPDATE outbox SET last_error = p_error,
           sent_at = CASE WHEN p_error IS NULL THEN now() END,
           failed_at = CASE WHEN p_error IS NOT NULL AND (p_give_up OR attempts >= 10) THEN now() END
     WHERE id = p_id AND sent_at IS NULL AND failed_at IS NULL
    RETURNING id
  )
  SELECT EXISTS (SELECT FROM done)
$$;

-- Deletes closed threads past the retention of their type, and puts their files in the
-- outbox to be deleted. Also sent messages after 30 days, and old idempotency keys.
-- Returns the number of threads. For the hourly task.
CREATE FUNCTION forum_cleanup() RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  old_threads uuid[] := ARRAY(
    SELECT t.id FROM thread t JOIN thread_type y ON y.type = t.type
     WHERE t.closed_at < now() - make_interval(days => y.retention_days) FOR UPDATE OF t);
BEGIN
  INSERT INTO outbox (kind, payload)
  SELECT 'attachment.purge', jsonb_build_object('storage_key', a.storage_key)
    FROM attachment a WHERE a.thread_id = ANY (old_threads);
  PERFORM set_config('forum.cleanup', 'on', true);
  DELETE FROM thread WHERE id = ANY (old_threads);
  PERFORM set_config('forum.cleanup', '', true);
  DELETE FROM outbox WHERE sent_at < now() - interval '30 days';
  DELETE FROM idempotency_key WHERE expires_at < now();
  RETURN cardinality(old_threads);
END $$;

-- Core says that a User is erased. The name goes, and with it their waiting messages.
-- Threads they worked on are free again. Their posts stay, under the new name, and so do
-- reports and grievances until their retention ends _(assumed)_. May be repeated.
--
-- The call comes from Core with a credential that the API checks and the database cannot.
-- The API sets no User then, so a call made for a User is refused.
CREATE FUNCTION forum_erase_user(p_user uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
  IF forum_uid() IS NOT NULL THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  INSERT INTO forum_user AS f (user_id, display_name, erased_at) VALUES (p_user, 'Deleted user', now())
  ON CONFLICT (user_id) DO UPDATE SET display_name = 'Deleted user', erased_at = now() WHERE f.erased_at IS NULL;
  UPDATE thread SET assignee_id = NULL WHERE assignee_id = p_user AND closed_at IS NULL;
  DELETE FROM outbox WHERE user_id = p_user AND sent_at IS NULL;
  DELETE FROM idempotency_key WHERE user_id = p_user;
END $$;

REVOKE ALL ON FUNCTION forum_outbox_take(int) FROM PUBLIC;
REVOKE ALL ON FUNCTION forum_outbox_done(uuid, text, boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION forum_cleanup() FROM PUBLIC;
REVOKE ALL ON FUNCTION forum_erase_user(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION forum_outbox_take(int) TO forum_worker;
GRANT EXECUTE ON FUNCTION forum_outbox_done(uuid, text, boolean) TO forum_worker;
GRANT EXECUTE ON FUNCTION forum_cleanup() TO forum_worker;
GRANT EXECUTE ON FUNCTION forum_erase_user(uuid) TO forum_app, forum_worker;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP FUNCTION forum_erase_user(uuid);
DROP FUNCTION forum_cleanup();
DROP FUNCTION forum_outbox_done(uuid, text, boolean);
DROP FUNCTION forum_outbox_take(int);
