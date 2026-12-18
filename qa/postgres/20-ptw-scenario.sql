-- V9.0.0 PTW approval chain — executable scenario. Every step asserts the expected outcome.
\set ON_ERROR_STOP 1
\set QUIET 1
insert into auth.users(id) select ('00000000-0000-0000-0000-00000000000'||g)::uuid from generate_series(1,6) g;
insert into profiles(id,username,full_name) values
 ('00000000-0000-0000-0000-000000000001','ops','Omar Operations'),('00000000-0000-0000-0000-000000000002','mnt','Mohan Maintenance'),
 ('00000000-0000-0000-0000-000000000003','area','Ali AreaHead'),('00000000-0000-0000-0000-000000000004','hse','Hana HSE'),
 ('00000000-0000-0000-0000-000000000005','adm','Adam Admin'),('00000000-0000-0000-0000-000000000006','out','Olga Outsider');
insert into organizations(id,name,slug,join_code) values ('10000000-0000-0000-0000-000000000001','NUHAS','nuhas','J1'),('10000000-0000-0000-0000-000000000002','Other','other','J2');
insert into organization_memberships(organization_id,user_id,role,status,permissions) values
 ('10000000-0000-0000-0000-000000000001','00000000-0000-0000-0000-000000000001','supervisor','active',default_permissions_for_role('hse_engineer')),
 ('10000000-0000-0000-0000-000000000001','00000000-0000-0000-0000-000000000002','supervisor','active',default_permissions_for_role('supervisor')),
 ('10000000-0000-0000-0000-000000000001','00000000-0000-0000-0000-000000000003','management','active',default_permissions_for_role('management')),
 ('10000000-0000-0000-0000-000000000001','00000000-0000-0000-0000-000000000004','hse_engineer','active',default_permissions_for_role('hse_engineer')),
 ('10000000-0000-0000-0000-000000000001','00000000-0000-0000-0000-000000000005','super_admin','active',default_permissions_for_role('super_admin')),
 ('10000000-0000-0000-0000-000000000002','00000000-0000-0000-0000-000000000006','super_admin','active',default_permissions_for_role('super_admin'));
create function pg_temp.u(n int) returns void language sql as $$ select set_config('test.uid','00000000-0000-0000-0000-00000000000'||n,false) $$;
create function pg_temp.expect(label text, ok boolean, q text) returns void language plpgsql as $$
declare passed boolean := true; msg text := '';
begin
  begin execute q; exception when others then passed := false; msg := sqlerrm; end;
  if passed <> ok then raise exception 'FAIL: % (expected %, got %) %', label, case when ok then 'success' else 'blocked' end, case when passed then 'success' else 'blocked' end, msg; end if;
  raise notice 'PASS: %', label;
end $$;
create function pg_temp.tr(a text, c text default null, x jsonb default '{}') returns text language sql as
  $$ select format('select ptw_transition(%L,(select id from hse_records where summary=%L),%L,%L,%L)','10000000-0000-0000-0000-000000000001','Hot work on guard',a,c,x) $$;
create function pg_temp.stage() returns text language sql as $$ select status||'/'||(data->>'workflow_stage') from hse_records where summary='Hot work on guard' $$;

select pg_temp.u(1);
select create_hse_record('10000000-0000-0000-0000-000000000001','permits',current_date,'Rod Mill','Production','approved','Hot work on guard',
  jsonb_build_object('permit_type','hot_work','work_scope','Weld bracket','workflow_stage','Active','hse_approved_by','forged',
    'valid_from',to_char(now() at time zone 'Asia/Dubai','YYYY-MM-DD"T"HH24:MI'),'valid_until',to_char((now()+interval '6 hours') at time zone 'Asia/Dubai','YYYY-MM-DD"T"HH24:MI'))) is not null;
do $$ begin if pg_temp.stage()<>'draft/Draft' or (select data ? 'hse_approved_by' from hse_records where summary='Hot work on guard') then raise exception 'FAIL: new permit must be forced to Draft and forged approvals stripped'; end if; raise notice 'PASS: new permit forced to Draft, forged approval removed'; end $$;
select pg_temp.expect('submit blocked until routed', false, pg_temp.tr('submit'));
select pg_temp.expect('direct status change blocked', false, $q$update hse_records set status='approved' where summary='Hot work on guard'$q$);
update hse_records set data=data||'{"maintenance_approver_id":"00000000-0000-0000-0000-000000000002","area_incharge_id":"00000000-0000-0000-0000-000000000002","hse_engineer_id":"00000000-0000-0000-0000-000000000004"}' where summary='Hot work on guard';
select pg_temp.expect('same person as two approvers blocked', false, pg_temp.tr('submit'));
update hse_records set data=data||'{"area_incharge_id":"00000000-0000-0000-0000-000000000004","hse_engineer_id":"00000000-0000-0000-0000-000000000003"}' where summary='Hot work on guard';
select pg_temp.expect('non-HSE safety approver blocked', false, pg_temp.tr('submit'));
update hse_records set data=data||'{"area_incharge_id":"00000000-0000-0000-0000-000000000003","hse_engineer_id":"00000000-0000-0000-0000-000000000004"}' where summary='Hot work on guard';
select pg_temp.expect('issuer submits', true, pg_temp.tr('submit'));
select pg_temp.expect('submitted permit is locked', false, $q$update hse_records set summary='x' where summary='Hot work on guard'$q$);
select pg_temp.u(3); select pg_temp.expect('area in-charge cannot skip maintenance', false, pg_temp.tr('approve'));
select pg_temp.u(6); select pg_temp.expect('user of another company blocked', false, pg_temp.tr('approve'));
select pg_temp.u(2); select pg_temp.expect('maintenance approves', true, pg_temp.tr('approve'));
select pg_temp.u(3); select pg_temp.expect('area in-charge approves', true, pg_temp.tr('approve'));
select pg_temp.u(4); select pg_temp.expect('HSE blocked: hot-work controls missing', false, pg_temp.tr('approve'));
select pg_temp.expect('return needs a reason', false, pg_temp.tr('return',''));
select pg_temp.expect('HSE returns for correction', true, pg_temp.tr('return','Add fire watch, PPE, JSA ref'));
do $$ begin if pg_temp.stage()<>'draft/Returned' then raise exception 'FAIL: expected draft/Returned got %',pg_temp.stage(); end if; raise notice 'PASS: permit back with issuer as Returned'; end $$;
select pg_temp.u(1);
select pg_temp.expect('issuer corrects returned draft', true, $q$update hse_records set data=data||'{"responsible_person":"Raju","risk_reference":"JSA-07","hazards":"Fire","controls":"Screens","ppe":"Shield","combustible_removed":"Yes","fire_extinguisher":"Yes","fire_watch":"Yes","hse_approved_at":"2020-01-01"}' where summary='Hot work on guard'$q$);
do $$ begin if (select data ? 'hse_approved_at' from hse_records where summary='Hot work on guard') then raise exception 'FAIL: forged approval kept'; end if; raise notice 'PASS: workflow fields cannot be forged while editing a draft'; end $$;
select pg_temp.expect('re-submit', true, pg_temp.tr('submit'));
select pg_temp.u(2); select pg_temp.expect('maintenance approves again', true, pg_temp.tr('approve'));
select pg_temp.u(3); select pg_temp.expect('area approves again', true, pg_temp.tr('approve'));
select pg_temp.u(4); select pg_temp.expect('HSE safety approval', true, pg_temp.tr('approve'));
do $$ begin if pg_temp.stage()<>'approved/Active' then raise exception 'FAIL: expected approved/Active got %',pg_temp.stage(); end if; raise notice 'PASS: permit ACTIVE'; end $$;
select pg_temp.u(3); select pg_temp.expect('area in-charge suspends', true, pg_temp.tr('suspend','Gas alarm'));
select pg_temp.expect('area in-charge cannot resume', false, pg_temp.tr('resume'));
select pg_temp.u(4); select pg_temp.expect('HSE resumes', true, pg_temp.tr('resume'));
select pg_temp.u(1); select pg_temp.expect('shift handover', true, pg_temp.tr('handover','50% done','{"incoming":"Sam"}'));
select pg_temp.expect('close without checklist blocked', false, pg_temp.tr('close','done'));
select pg_temp.expect('issuer closes with checklist', true, pg_temp.tr('close','Complete, area clean','{"work_complete":true,"area_safe":true}'));
do $$ begin if pg_temp.stage()<>'closed/Closed' then raise exception 'FAIL: expected closed'; end if;
  if (select count(*) from ptw_approvals)<>12 then raise exception 'FAIL: expected 12 log rows, got %',(select count(*) from ptw_approvals); end if;
  raise notice 'PASS: closed with 12 approval-log entries'; end $$;
select pg_temp.expect('approval log is append-only', false, $q$update ptw_approvals set actor_name='x'$q$);
select pg_temp.expect('permit with history cannot be deleted', false, $q$delete from hse_records where summary='Hot work on guard'$q$);
-- auto-close
select create_hse_record('10000000-0000-0000-0000-000000000001','permits',current_date,'Upcast','Production','draft','Cleaning',
  jsonb_build_object('permit_type','general_work','work_scope','Cleaning','responsible_person','R','risk_reference','J','hazards','h','controls','c','ppe','p',
  'valid_from',to_char(now() at time zone 'Asia/Dubai','YYYY-MM-DD"T"HH24:MI'),'valid_until',to_char((now()+interval '30 minutes') at time zone 'Asia/Dubai','YYYY-MM-DD"T"HH24:MI'),
  'maintenance_approver_id','00000000-0000-0000-0000-000000000002','area_incharge_id','00000000-0000-0000-0000-000000000003','hse_engineer_id','00000000-0000-0000-0000-000000000004')) is not null;
create function pg_temp.tc(a text) returns void language plpgsql as $$ begin perform ptw_transition('10000000-0000-0000-0000-000000000001',(select id from hse_records where summary='Cleaning'),a); end $$;
select pg_temp.tc('submit'); select pg_temp.u(2); select pg_temp.tc('approve'); select pg_temp.u(3); select pg_temp.tc('approve'); select pg_temp.u(4); select pg_temp.tc('approve');
select set_config('hse360.ptw_rpc','on',false);
update hse_records set data=data||jsonb_build_object('valid_until',to_char((now()-interval '1 minute') at time zone 'Asia/Dubai','YYYY-MM-DD"T"HH24:MI')) where summary='Cleaning';
select set_config('hse360.ptw_rpc','off',false);
select pg_temp.u(6); select pg_temp.expect('other company cannot run sweep', false, $q$select ptw_sweep_expired('10000000-0000-0000-0000-000000000001')$q$);
select pg_temp.u(1); select ptw_sweep_expired('10000000-0000-0000-0000-000000000001');
do $$ begin if (select status||'/'||(data->>'workflow_stage') from hse_records where summary='Cleaning')<>'closed/Closed' then raise exception 'FAIL: auto-close'; end if; raise notice 'PASS: permit auto-closed at end of validity'; end $$;
\echo ALL PTW SCENARIO CHECKS PASSED
