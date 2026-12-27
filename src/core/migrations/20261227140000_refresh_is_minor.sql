-- is_minor follows the date of birth (docs/data-model.md, User), and is only worked out
-- when the row is written. On an 18th birthday nobody writes it, so the hourly task does,
-- with this function. The rights in the rbac repository let the worker read a User, and
-- not change one.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- Refreshes the Users who have turned 18, and returns how many. The trigger on app_user
-- works out the value, so the rule stays in one place. Safe to call again, and by two
-- workers at once: a User that someone else has locked is left for the next call.
CREATE FUNCTION refresh_is_minor() RETURNS bigint
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
  WITH due AS (
    SELECT u.id FROM app_user u
     WHERE u.is_minor
       AND u.date_of_birth <= ((now() AT TIME ZONE 'Asia/Kolkata')::date - interval '18 years')::date
       FOR NO KEY UPDATE SKIP LOCKED
  ), refreshed AS (
    UPDATE app_user u SET is_minor = false FROM due WHERE u.id = due.id
    RETURNING u.id
  )
  SELECT count(*) FROM refreshed;
$$;

REVOKE ALL ON FUNCTION refresh_is_minor() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION refresh_is_minor() TO commons_worker;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP FUNCTION refresh_is_minor();
