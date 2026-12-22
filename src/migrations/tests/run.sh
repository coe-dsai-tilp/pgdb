#!/bin/sh
# Apply, roll back and re-apply every migration on a throwaway PostgreSQL, then
# run the checks in this folder. See docs/conduct-migrations.md. The migrations
# run as a role that is not a superuser, as they should in production. It writes
# nothing into the repository unless SCHEMA_FILE says so.
#
#   SCHEMA_FILE   where to write the schema dump (default: a temporary file)
set -eu
here=$(cd "$(dirname "$0")" && pwd)
mig=$(dirname "$here")
tmp=$(mktemp -d)
trap 'pg_ctl -D "$tmp/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$tmp"' EXIT

initdb -D "$tmp/data" -U postgres -A trust >/dev/null
pg_ctl -D "$tmp/data" -l "$tmp/log" -o "-k $tmp -c listen_addresses=" -w start >/dev/null
export PGHOST="$tmp" PGUSER=postgres PGDATABASE=search
psql -q -d postgres -c "CREATE ROLE search_owner LOGIN CREATEROLE"
createdb -O search_owner search
psql -q -c "CREATE EXTENSION vector"
export DATABASE_URL="postgres://search_owner@/search?host=$tmp"
export DBMATE_MIGRATIONS_DIR="$mig"
export DBMATE_SCHEMA_FILE="${SCHEMA_FILE:-$tmp/schema.sql}"

total=$(find "$mig" -maxdepth 1 -name '*.sql' | wc -l)
dbmate --no-dump-schema up
i=0
while [ "$i" -lt "$total" ]; do
  dbmate --no-dump-schema rollback >/dev/null
  i=$((i + 1))
done
left=$(psql -Atc "SELECT count(*) FROM pg_tables WHERE schemaname = 'public' AND tablename <> 'schema_migrations'")
[ "$left" = 0 ] || { echo "rollback left $left tables" >&2; exit 1; }
fn=$(psql -Atc "SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'public' AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = p.oid AND d.deptype = 'e')")
[ "$fn" = 0 ] || { echo "rollback left $fn functions" >&2; exit 1; }
dbmate --no-dump-schema up >/dev/null
# The last migration alone, in a session of its own.
dbmate --no-dump-schema rollback >/dev/null
dbmate up

for f in "$here"/*.sql; do
  [ -e "$f" ] || continue
  psql -q -v ON_ERROR_STOP=1 -f "$f"
done

echo "OK: $total migrations"
