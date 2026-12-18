#!/usr/bin/env bash
# Executes the V9 PTW migration against a throw-away local PostgreSQL database.
# Usage: PGUSER=postgres ./qa/postgres/run.sh   (needs psql + a local server; creates/drops DB "hse360_ptw_qa")
set -euo pipefail
cd "$(dirname "$0")/../.."
DB=hse360_ptw_qa
dropdb --if-exists "$DB"; createdb "$DB"
psql -q -v ON_ERROR_STOP=1 "$DB" -f qa/postgres/00-supabase-stub.sql
python3 - <<'PY' > /tmp/hse360_v8parts.sql
s=open('supabase/v8-multitenant.sql').read()
a=s.index('-- 0) Core tenant tables'); b=s.index('-- 2) Backfill')
c=s.index('create or replace function public.next_hse_reference'); d=s.index('create or replace function public.touch_last_login')
print('begin;\n--'+s[a:b]+'\n'+s[c:d]+'\ncommit;')
PY
psql -q -v ON_ERROR_STOP=1 "$DB" -f /tmp/hse360_v8parts.sql 2>&1 | grep -v NOTICE || true
for f in supabase/v8.10.9-attachment-preservation.sql supabase/v8.11.0-hse-status-history.sql supabase/v8.8.2-permit-lifecycle-guard.sql supabase/v9.0.0-ptw-approval-chain.sql supabase/v9.0.0-ptw-approval-chain.sql; do
  psql -q -v ON_ERROR_STOP=1 "$DB" -f "$f" 2>&1 | grep -v NOTICE || true
done
psql -v ON_ERROR_STOP=1 "$DB" -f qa/postgres/20-ptw-scenario.sql 2>&1 | grep -E "PASS|FAIL|ERROR|ALL PTW"
dropdb "$DB"
