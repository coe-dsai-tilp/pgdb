-- Search service: time zone, roles and shared trigger functions. Search has its
-- own database and shares no table with Core. See docs/search/data-model.md.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- search_app is for the search API: it may only call the search functions.
-- search_worker is for the indexing worker, which writes the tables. Each table
-- grants what the worker needs, so there are no default privileges.
DO $$
BEGIN
  EXECUTE format('ALTER DATABASE %I SET timezone TO %L', current_database(), 'Asia/Kolkata');
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'search_app') THEN
    CREATE ROLE search_app NOLOGIN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'search_worker') THEN
    CREATE ROLE search_worker NOLOGIN;
  END IF;
END $$;

GRANT USAGE ON SCHEMA public TO search_app, search_worker;

CREATE FUNCTION set_updated_at() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END $$;

CREATE FUNCTION forbid_change() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION '% rows never change', TG_TABLE_NAME USING ERRCODE = '23514';
END $$;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP FUNCTION forbid_change();
DROP FUNCTION set_updated_at();
REVOKE USAGE ON SCHEMA public FROM search_app, search_worker;
-- The roles are cluster-wide and may be shared, so they stay.
DO $$
BEGIN
  EXECUTE format('ALTER DATABASE %I RESET timezone', current_database());
END $$;
