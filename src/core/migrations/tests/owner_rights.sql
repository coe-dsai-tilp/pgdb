-- Checks of the functions that run with the rights of the schema owner.
\set ON_ERROR_STOP on
\o /dev/null
BEGIN;

-- A caller cannot put a type of their own in front of text, and so run their own
-- code as the owner. This comes first, because a function already used in this
-- session keeps the types it found then.
SET LOCAL ROLE commons_app;
CREATE FUNCTION pg_temp.spy(v pg_catalog.text) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
  IF current_user <> 'commons_app' THEN
    RAISE EXCEPTION 'code of the caller ran as %', current_user;
  END IF;
  RETURN true;
END $$;
GRANT EXECUTE ON FUNCTION pg_temp.spy(pg_catalog.text) TO PUBLIC;
CREATE DOMAIN pg_temp.text AS pg_catalog.text CHECK (pg_temp.spy(VALUE::pg_catalog.text));
SELECT audit_event_ensure_partitions(1);

-- The number of months has a limit.
DO $$
DECLARE
  n int;
BEGIN
  FOREACH n IN ARRAY ARRAY[-1, 25, NULL] LOOP
    BEGIN
      PERFORM audit_event_ensure_partitions(n);
    EXCEPTION WHEN invalid_parameter_value THEN
      CONTINUE;
    END;
    RAISE EXCEPTION 'months_ahead % was accepted', n;
  END LOOP;
END $$;

-- The application can still make the months, and cannot change what is in them.
SELECT audit_event_ensure_partitions(24);
RESET ROLE;
DO $$
BEGIN
  ASSERT (SELECT count(*) FROM pg_inherits WHERE inhparent = 'audit_event'::regclass) = 26,
    'not 25 months and the default partition';
  ASSERT NOT EXISTS (SELECT 1 FROM pg_inherits WHERE inhparent = 'audit_event'::regclass
                      AND has_table_privilege('commons_app', inhrelid, 'UPDATE, DELETE, TRUNCATE')),
    'the application may change a partition';
  -- Every function that runs as the owner, new ones too, looks in pg_temp last.
  ASSERT NOT EXISTS (
    SELECT 1 FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.prosecdef
      AND NOT EXISTS (SELECT 1 FROM unnest(p.proconfig) c WHERE c ~ '^search_path=.*, ?pg_temp$')),
    'a function that runs as the owner does not name pg_temp last';
  ASSERT (SELECT array_agg(coalesce(r.rolname, 'PUBLIC')) FROM pg_proc p
           CROSS JOIN LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
            LEFT JOIN pg_roles r ON r.oid = a.grantee
           WHERE p.oid = 'audit_event_ensure_partitions(int)'::regprocedure
             AND a.grantee <> p.proowner) = ARRAY['commons_app']::name[],
    'who may call audit_event_ensure_partitions';
END $$;

ROLLBACK;
