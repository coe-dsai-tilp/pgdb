#!/bin/sh
# Apply the Core migrations of commons, then apply, roll back and re-apply every
# migration here, on a throwaway PostgreSQL, and run the checks in this folder.
# See docs/conduct-migrations.md.
#
#   COMMONS_DIR   a clone of commons (default: ../commons, next to this repository)
#   COMMONS_REF   the commit of Core to build on (default: the one below)
#   EXTRA_MIGRATIONS  more migration folders to apply with Core, separated by
#                 commas, for example ../api/db/migrations. Their versions must
#                 come before the ones here.
#   SCHEMA_FILE   where to write the schema dump (default: a temporary file)
set -eu
here=$(cd "$(dirname "$0")" && pwd)
mig=$(dirname "$here")
root=$(dirname "$(dirname "$mig")")
commons=${COMMONS_DIR:-$root/../commons}
ref=${COMMONS_REF:-8ee6ee8}
tmp=$(mktemp -d)
trap 'pg_ctl -D "$tmp/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$tmp"' EXIT

mkdir "$tmp/commons"
git -C "$commons" archive "$ref" src/migrations | tar -x -C "$tmp/commons"
core="$tmp/commons/src/migrations"

initdb -D "$tmp/data" -U postgres -A trust >/dev/null
pg_ctl -D "$tmp/data" -l "$tmp/log" -o "-k $tmp -c listen_addresses=" -w start >/dev/null
export PGHOST="$tmp" PGUSER=postgres PGDATABASE=pgdb
createdb pgdb
export DATABASE_URL="postgres://postgres@/pgdb?host=$tmp"
export DBMATE_SCHEMA_FILE="${SCHEMA_FILE:-$tmp/schema.sql}"

base="-d $core"
for d in $(echo "${EXTRA_MIGRATIONS:-}" | tr ',' ' '); do
  base="$base -d $(cd "$d" && pwd)"
done
dbmate --no-dump-schema $base up >/dev/null
total=$(find "$mig" -maxdepth 1 -name '*.sql' | wc -l)
dbmate --no-dump-schema $base -d "$mig" up
i=0
while [ "$i" -lt "$total" ]; do
  dbmate --no-dump-schema $base -d "$mig" rollback >/dev/null
  i=$((i + 1))
done
left=$(psql -Atc "SELECT count(*) FROM pg_tables WHERE schemaname = 'public' AND tablename LIKE 'search\_%'")
[ "$left" = 0 ] || { echo "rollback left $left tables" >&2; exit 1; }
dbmate $base -d "$mig" up

for f in "$here"/*.sql; do
  [ -e "$f" ] || continue
  psql -q -v ON_ERROR_STOP=1 -f "$f"
done

echo "OK: $total migrations on Core at $ref${EXTRA_MIGRATIONS:+, with $EXTRA_MIGRATIONS}"
