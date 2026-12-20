#!/bin/sh
# Apply, roll back and re-apply every migration on a throwaway PostgreSQL,
# then run the checks in this folder. See docs/conduct-migrations.md.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
mig=$(dirname "$here")
tmp=$(mktemp -d)
trap 'pg_ctl -D "$tmp/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$tmp"' EXIT

initdb -D "$tmp/data" -U postgres -A trust >/dev/null
pg_ctl -D "$tmp/data" -l "$tmp/log" -o "-k $tmp -c listen_addresses=" -w start >/dev/null
export PGHOST="$tmp" PGUSER=postgres PGDATABASE=pgdb
createdb pgdb
export DATABASE_URL="postgres://postgres@/pgdb?host=$tmp"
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
dbmate up

for f in "$here"/*.sql; do
  [ -e "$f" ] || continue
  psql -q -v ON_ERROR_STOP=1 -f "$f"
done

echo "OK: $total migrations"
