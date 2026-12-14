#!/usr/bin/env bash
# Local test for migrations 063-067 + 071-075 (Windex Cup betting + extras) on a throwaway Postgres 16.
# Never touches Supabase. Usage: bash windex-api/tests/cup_pool/run.sh
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MIG="$DIR/../../supabase/migrations"
BIN="${PG_BIN:-$(ls -d /usr/lib/postgresql/*/bin 2>/dev/null | sort -V | tail -1)}"
PORT="${CUP_PGPORT:-55432}"

if [ "$(id -u)" = "0" ]; then
  # initdb refuses to run as root; re-run as the postgres OS user.
  WORK="$(mktemp -d)"; chown postgres "$WORK"
  cp -r "$DIR" "$WORK/tests"; mkdir -p "$WORK/mig"
  cp "$MIG"/063_*.sql "$MIG"/064_*.sql "$MIG"/065_*.sql "$MIG"/066_*.sql "$MIG"/067_*.sql "$MIG"/071_*.sql "$MIG"/072_*.sql "$MIG"/073_*.sql "$MIG"/074_*.sql "$MIG"/075_*.sql "$WORK/mig/"
  chown -R postgres "$WORK"
  exec runuser -u postgres -- env PG_BIN="$BIN" CUP_PGPORT="$PORT" CUP_MIG="$WORK/mig" \
    bash "$WORK/tests/run.sh"
fi

MIG="${CUP_MIG:-$MIG}"
DATA="$(mktemp -d)/pg"
SOCK="$(dirname "$DATA")"
"$BIN/initdb" -D "$DATA" -U postgres -A trust >/dev/null
"$BIN/pg_ctl" -D "$DATA" -o "-p $PORT -k $SOCK -c listen_addresses=''" -l "$SOCK/pg.log" -w start >/dev/null
trap '"$BIN/pg_ctl" -D "$DATA" -m immediate stop >/dev/null 2>&1 || true' EXIT

PSQL=("$BIN/psql" -X -q -h "$SOCK" -p "$PORT" -U postgres -v ON_ERROR_STOP=1)
"${PSQL[@]}" -d postgres -c "CREATE DATABASE cup_test" >/dev/null

run() { echo "== $(basename "$1")"; "${PSQL[@]}" -d cup_test -f "$1"; }
run "$DIR/00_supabase_stub.sql"
for f in "$MIG"/063_*.sql "$MIG"/064_*.sql "$MIG"/065_*.sql "$MIG"/066_*.sql "$MIG"/067_*.sql "$MIG"/071_*.sql "$MIG"/072_*.sql "$MIG"/073_*.sql "$MIG"/074_*.sql "$MIG"/075_*.sql; do run "$f"; done
run "$DIR/09_legacy_postpaid_default.sql"
run "$DIR/10_cup_pool_tests.sql"
run "$DIR/20_cup_scratch_tests.sql"
run "$DIR/30_cup_pick_lock_tests.sql"
run "$DIR/40_cup_extras_tests.sql"
run "$DIR/50_cup_prepaid_tests.sql"
echo "== ALL CUP POOL TESTS PASSED"
