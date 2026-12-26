-- Time zone, application role, default privileges and shared trigger functions.
-- See docs/conduct-migrations.md.

-- migrate:up
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
  EXECUTE format('ALTER DATABASE %I SET timezone TO %L', current_database(), 'Asia/Kolkata');
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'commons_app') THEN
    CREATE ROLE commons_app NOLOGIN;
  END IF;
END $$;

GRANT USAGE ON SCHEMA public TO commons_app;
ALTER DEFAULT PRIVILEGES IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO commons_app;

CREATE FUNCTION set_updated_at() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END $$;

CREATE FUNCTION forbid_change() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION '% is append-only', TG_TABLE_NAME USING ERRCODE = '23514';
END $$;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP FUNCTION forbid_change();
DROP FUNCTION set_updated_at();
ALTER DEFAULT PRIVILEGES IN SCHEMA public
  REVOKE SELECT, INSERT, UPDATE, DELETE ON TABLES FROM commons_app;
REVOKE USAGE ON SCHEMA public FROM commons_app;
-- The commons_app role is cluster-wide and may be shared, so it stays.
DO $$
BEGIN
  EXECUTE format('ALTER DATABASE %I RESET timezone', current_database());
END $$;
