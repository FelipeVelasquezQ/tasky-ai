#!/usr/bin/env bash
# Runs the database checks: builds a throwaway database on a local PostgreSQL (15 or newer), applies a stub of
# Supabase and every migration in db/migrations/ in order, applies the newest migration a second time (every
# migration must be safe to run twice), checks that the one-file setup (scripts/setup-sql.mjs) builds the same schema,
# loads seed.sql and runs each *.test.sql. A test fails by raising an error.
#
# Usage: bash tests/db/run.sh
# Connects with the usual PG* variables (PGHOST, PGPORT, PGUSER, PGPASSWORD); the role must be able to create
# databases and roles. The database is called tasky_test (or $TASKY_TEST_DB) and is dropped at the end.
set -euo pipefail
cd "$(dirname "$0")/../.."
DB="${TASKY_TEST_DB:-tasky_test}"
admin() { psql -X -q -v ON_ERROR_STOP=1 -d postgres "$@"; }
run() { psql -X -q -v ON_ERROR_STOP=1 -d "$DB" "$@"; }

admin -c "drop database if exists $DB" -c "create database $DB"
trap 'admin -c "drop database if exists $DB" >/dev/null 2>&1 || true' EXIT

run -f tests/db/supabase-stub.sql >/dev/null 2>&1
migrations=(db/migrations/[0-9]*.sql)
for f in "${migrations[@]}"; do
  run -1 -f "$f" >/dev/null 2>&1 || { echo "FAIL applying $f"; run -1 -f "$f" >/dev/null; exit 1; }
done
newest="${migrations[-1]}"
run -1 -f "$newest" >/dev/null 2>&1 || { echo "FAIL applying $newest a second time"; exit 1; }
echo "ok · ${#migrations[@]} migrations applied, $(basename "$newest") twice"

# The one-file setup for new projects must build the same schema, in a single transaction.
fresh="${DB}_setup"
setup="$(mktemp)"
admin -c "drop database if exists $fresh" -c "create database $fresh"
trap 'rm -f "$setup"; admin -c "drop database if exists $DB" -c "drop database if exists $fresh" >/dev/null 2>&1 || true' EXIT
node scripts/setup-sql.mjs --out="$setup" >/dev/null
psql -X -q -v ON_ERROR_STOP=1 -d "$fresh" -f tests/db/supabase-stub.sql >/dev/null 2>&1
psql -X -q -v ON_ERROR_STOP=1 -d "$fresh" -1 -f "$setup" >/dev/null 2>&1 || { echo "FAIL applying the setup file"; exit 1; }
# pg_dump 17.6+ wraps the dump in \restrict lines with a random key; they are not part of the schema.
schema() { pg_dump -s -d "$1" | grep -v '^\\\(un\)\?restrict '; }
diff <(schema "$DB") <(schema "$fresh") >/dev/null || { echo "FAIL the setup file builds a different schema"; exit 1; }
echo "ok · setup file builds the same schema"

run -1 -f tests/db/seed.sql >/dev/null
failed=0
for t in tests/db/*.test.sql; do
  if out=$(run -f "$t" 2>&1); then echo "ok · $(basename "$t")"; else echo "FAIL · $(basename "$t")"; echo "$out" | grep -E 'ERROR|FAIL' | sed 's/^/    /'; failed=1; fi
done
exit $failed
