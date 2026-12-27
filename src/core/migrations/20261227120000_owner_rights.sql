-- Core functions that must see every row, also when the row-level policies of rbac
-- hide some from the caller. And the audit log is read through audit_event only,
-- because the policy is there and not on the partitions.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- The hourly cleanup has no User, so with a policy it would delete nothing.
ALTER FUNCTION cleanup_expired() SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp;
REVOKE ALL ON FUNCTION cleanup_expired() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION cleanup_expired() TO commons_app, commons_worker;

-- Someone who may append a revision, but not see the learners, could drop an item
-- that the learners have used.
ALTER FUNCTION run_revisions_guard() SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp;

DO $$
DECLARE
  part regclass;
BEGIN
  FOR part IN SELECT inhrelid::regclass FROM pg_inherits WHERE inhparent = 'audit_event'::regclass LOOP
    EXECUTE format('REVOKE ALL ON %s FROM commons_app', part);
  END LOOP;
END $$;

-- As before, but new partitions are closed to the application too.
CREATE OR REPLACE FUNCTION audit_event_ensure_partitions(months_ahead int DEFAULT 12)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp SET timezone = 'Asia/Kolkata' AS $$
DECLARE
  month timestamptz;
  part  text;
BEGIN
  IF months_ahead IS NULL OR months_ahead NOT BETWEEN 0 AND 24 THEN
    RAISE EXCEPTION 'months_ahead must be from 0 to 24' USING ERRCODE = '22023';
  END IF;
  FOR i IN 0 .. months_ahead LOOP
    month := date_trunc('month', now()) + make_interval(months => i);
    part := 'audit_event_' || to_char(month, 'YYYY_MM');
    IF to_regclass('public.' || part) IS NULL THEN
      EXECUTE format('CREATE TABLE public.%I PARTITION OF public.audit_event FOR VALUES FROM (%L) TO (%L)',
                     part, month, month + interval '1 month');
      EXECUTE format('REVOKE ALL ON public.%I FROM commons_app', part);
    END IF;
  END LOOP;
END $$;

-- migrate:down
SET LOCAL lock_timeout = '5s';

CREATE OR REPLACE FUNCTION audit_event_ensure_partitions(months_ahead int DEFAULT 12)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp SET timezone = 'Asia/Kolkata' AS $$
DECLARE
  month timestamptz;
  part  text;
BEGIN
  IF months_ahead IS NULL OR months_ahead NOT BETWEEN 0 AND 24 THEN
    RAISE EXCEPTION 'months_ahead must be from 0 to 24' USING ERRCODE = '22023';
  END IF;
  FOR i IN 0 .. months_ahead LOOP
    month := date_trunc('month', now()) + make_interval(months => i);
    part := 'audit_event_' || to_char(month, 'YYYY_MM');
    IF to_regclass('public.' || part) IS NULL THEN
      EXECUTE format('CREATE TABLE public.%I PARTITION OF public.audit_event FOR VALUES FROM (%L) TO (%L)',
                     part, month, month + interval '1 month');
      EXECUTE format('REVOKE UPDATE, DELETE ON public.%I FROM commons_app', part);
    END IF;
  END LOOP;
END $$;

DO $$
DECLARE
  part regclass;
BEGIN
  FOR part IN SELECT inhrelid::regclass FROM pg_inherits WHERE inhparent = 'audit_event'::regclass LOOP
    EXECUTE format('GRANT SELECT, INSERT ON %s TO commons_app', part);
  END LOOP;
END $$;

ALTER FUNCTION run_revisions_guard() SECURITY INVOKER RESET search_path;
ALTER FUNCTION cleanup_expired() SECURITY INVOKER RESET search_path;
REVOKE ALL ON FUNCTION cleanup_expired() FROM commons_app, commons_worker;
GRANT EXECUTE ON FUNCTION cleanup_expired() TO PUBLIC;
