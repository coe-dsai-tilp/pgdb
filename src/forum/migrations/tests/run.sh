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
export PGHOST="$tmp" PGUSER=postgres PGDATABASE=forum
psql -q -d postgres -c "CREATE ROLE forum_owner LOGIN CREATEROLE"
createdb -O forum_owner forum
export DATABASE_URL="postgres://forum_owner@/forum?host=$tmp"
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
fn=$(psql -Atc "SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'public'")
[ "$fn" = 0 ] || { echo "rollback left $fn functions" >&2; exit 1; }
dbmate --no-dump-schema up >/dev/null
# The last migration alone, in a session of its own.
dbmate --no-dump-schema rollback >/dev/null
dbmate up

for f in "$here"/*.sql; do
  [ -e "$f" ] || continue
  psql -q -v ON_ERROR_STOP=1 -f "$f"
done

# Replies to one thread at the same moment. None may fail, for example in a deadlock.
psql -q -v ON_ERROR_STOP=1 -c "INSERT INTO thread (id, type, run_id, course_id, org_id, author_id, title, body)
  SELECT i, 'discussion', i, i, i, i, 't', 'b' FROM (SELECT '00000000-0000-0000-0000-000000000001'::uuid) v (i)"
pgbench -n -c 10 -j 2 -t 5 -f "$here/replies.pgbench" >/dev/null
saved=$(psql -Atc "SELECT count(*) FROM reply")
[ "$saved" = 50 ] || { echo "of 50 replies at once, $saved were saved" >&2; exit 1; }

echo "OK: $total migrations"
