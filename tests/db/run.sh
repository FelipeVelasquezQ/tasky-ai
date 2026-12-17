#!/usr/bin/env bash
# Runs the database checks: builds a throwaway database on a local PostgreSQL (15 or newer), applies a stub of
# Supabase and every migration in db/migrations/ in order, applies the newest migration a second time (every
# migration must be safe to run twice), loads seed.sql and runs each *.test.sql. A test fails by raising an error.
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

run -1 -f tests/db/seed.sql >/dev/null
failed=0
for t in tests/db/*.test.sql; do
  if out=$(run -f "$t" 2>&1); then echo "ok · $(basename "$t")"; else echo "FAIL · $(basename "$t")"; echo "$out" | grep -E 'ERROR|FAIL' | sed 's/^/    /'; failed=1; fi
done
exit $failed
