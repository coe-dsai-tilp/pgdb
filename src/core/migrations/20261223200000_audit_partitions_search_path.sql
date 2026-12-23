-- audit_event_ensure_partitions() runs with the rights of the schema owner, and
-- the application may call it. Its search_path did not name pg_temp, so PostgreSQL
-- looked there first, for types too. A caller could make a temporary type named
-- text, and have code of their own run as the owner. pg_temp is now last.
--
-- It also makes at most 24 months at a time, because each month is a table.
-- CREATE OR REPLACE keeps who may call it.

-- migrate:up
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

-- migrate:down
SET LOCAL lock_timeout = '5s';

-- The function of 20261211000400_ops, without the fix.
CREATE OR REPLACE FUNCTION audit_event_ensure_partitions(months_ahead int DEFAULT 12)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public SET timezone = 'Asia/Kolkata' AS $$
DECLARE
  month timestamptz;
  part  text;
BEGIN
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
