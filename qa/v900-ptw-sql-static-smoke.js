'use strict';
// Static checks on the V9 migration. Execution is covered by qa/v900-ptw-postgres-scenario.sql.
const fs=require('fs'),path=require('path');
const s=fs.readFileSync(path.join(__dirname,'..','supabase','v9.0.0-ptw-approval-chain.sql'),'utf8');
const checks=[
['wrapped in a transaction',/^begin;/m.test(s)&&/^commit;/m.test(s)],
['append-only approval log with RLS and no client write grants',/create table if not exists public\.ptw_approvals/.test(s)&&/enable row level security/.test(s)&&/revoke insert, update, delete, truncate on public\.ptw_approvals/.test(s)],
['four-stage route: Maintenance → Area In-charge → HSE → Active',/'Awaiting Maintenance'/.test(s)&&/'Awaiting Area In-charge'/.test(s)&&/'Awaiting HSE'/.test(s)&&/new_stage := 'Active'/.test(s)],
['approver identity checked by auth.uid() against assigned user IDs',/me is distinct from maint/.test(s)&&/me is distinct from area/.test(s)&&/me is distinct from hse/.test(s)],
['four different people required',/must be four different people/.test(s)],
['HSE approver must hold an HSE role',/not in \('hse_engineer','hse_officer','hse_admin','super_admin'\)/.test(s)],
['safety controls validated at HSE approval',/public\.ptw_missing_controls\(d\)/.test(s)],
['return / suspend / close require a comment',(s.match(/if cmt is null then raise exception/g)||[]).length>=4],
['closure checklist incl. isolation removal',/isolation_removed/.test(s)&&/area_safe/.test(s)&&/work_complete/.test(s)],
['auto-close sweep + pg_cron schedule',/ptw_sweep_internal/.test(s)&&/cron\.schedule\('hse360-ptw-auto-close'/.test(s)],
['guard trigger blocks direct status/stage edits and locks submitted permits',/create trigger hse_records_ptw_guard/.test(s)&&/is locked/.test(s)&&/ptw_protected_keys\(\)/.test(s)],
['supersedes V8.8.2 admin-only lifecycle trigger',/drop trigger if exists hse_records_enforce_permit_lifecycle/.test(s)],
['functions not executable by anon',/revoke all on function public\.ptw_transition\(uuid, uuid, text, text, jsonb\) from public, anon/.test(s)],
['security definer functions pin search_path',!(/security definer\s*\n?\s*as \$\$/.test(s))],
];
let f=0;for(const [l,ok] of checks){console.log(`${ok?'PASS':'FAIL'} - ${l}`);if(!ok)f++}
console.log(`V9.0.0 PTW SQL STATIC: ${checks.length-f}/${checks.length} passed`);process.exitCode=f?1:0;
