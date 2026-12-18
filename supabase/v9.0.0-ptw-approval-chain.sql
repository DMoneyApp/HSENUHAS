-- =============================================================================
-- NUHAS HSE360 V9.0.0 — Online Permit-to-Work approval chain (server-enforced)
-- =============================================================================
-- Approval route (every step is a separate named user, recorded with server time):
--
--   Operations (permit issuer / requester)
--        │ submit
--        ▼
--   Maintenance  ── approve & accept ──►  Area In-charge (Operations Head)
--                                              │ approve
--                                              ▼
--                                         HSE Engineer ── safety approval ──► ACTIVE (valid)
--
--   ACTIVE ──► Suspended ──► resumed / closed
--   ACTIVE ──► Closed manually (closure checklist) or AUTO-CLOSED when "Valid until" passes.
--   Any approver can RETURN the permit to the issuer for correction (comment required).
--
-- What this migration installs
--   1. public.ptw_approvals           append-only approval log (who, what, when, comment)
--   2. public.ptw_list_approvers()    active company members a permit can be routed to
--   3. public.ptw_missing_controls()  hot-work / critical-work safety checklist validation
--   4. public.ptw_transition()        the ONLY way to move a permit through the workflow
--   5. trigger hse_records_ptw_guard  blocks status/stage changes made any other way and
--                                     locks a permit once it has been submitted
--   6. public.ptw_sweep_expired()     auto-close / expire permits whose validity has ended
--      + pg_cron job every 5 minutes (when the pg_cron extension is enabled)
--
-- Dependencies (from V8 migrations): public.hse_records, public.organization_memberships,
-- public.profiles, public.audit_events, public.is_org_member(), public.is_org_admin(),
-- public.has_module_permission().
--
-- It REPLACES the V8.8.2 candidate trigger hse_records_enforce_permit_lifecycle (that
-- trigger allowed only organisation admins to approve, which conflicts with this route).
--
-- Run in Supabase SQL Editor AFTER taking a backup, on staging first.
-- Safe to re-run (idempotent).
-- =============================================================================

begin;

-- -----------------------------------------------------------------------------
-- 1) Append-only approval log
-- -----------------------------------------------------------------------------
create table if not exists public.ptw_approvals (
  id            bigint generated always as identity primary key,
  organization_id uuid not null references public.organizations(id) on delete cascade,
  permit_id     uuid not null references public.hse_records(id) on delete cascade,
  reference_no  text,
  action        text not null,
  from_stage    text,
  to_stage      text not null,
  actor_id      uuid,
  actor_name    text not null default 'System',
  actor_role    text,
  comment       text,
  details       jsonb not null default '{}'::jsonb,
  created_at    timestamptz not null default clock_timestamp()
);
create index if not exists ptw_approvals_permit_idx on public.ptw_approvals(permit_id, created_at);
create index if not exists ptw_approvals_org_idx on public.ptw_approvals(organization_id, created_at desc);

alter table public.ptw_approvals enable row level security;
drop policy if exists ptw_approvals_select on public.ptw_approvals;
create policy ptw_approvals_select on public.ptw_approvals for select to authenticated
  using (public.is_org_member(auth.uid(), organization_id));
-- No insert/update/delete policies: rows are written only by security-definer functions.
revoke insert, update, delete, truncate on public.ptw_approvals from anon, authenticated;

create or replace function public.ptw_approvals_immutable()
returns trigger language plpgsql set search_path = pg_catalog, public as $$
begin
  -- Allow cascade clean-up when a whole organisation is deleted, nothing else.
  if tg_op = 'DELETE' and not exists (select 1 from public.organizations o where o.id = old.organization_id) then
    return old;
  end if;
  raise exception 'The permit approval log is append-only.' using errcode = '42501';
end $$;
drop trigger if exists ptw_approvals_no_update on public.ptw_approvals;
create trigger ptw_approvals_no_update before update on public.ptw_approvals
  for each row execute function public.ptw_approvals_immutable();

-- -----------------------------------------------------------------------------
-- 2) Helpers
-- -----------------------------------------------------------------------------
-- Keys inside hse_records.data that only ptw_transition() may write.
create or replace function public.ptw_protected_keys()
returns text[] language sql immutable as $$
  select array[
    'workflow_stage','approval_log','ptw_issuer_id','ptw_issuer_name','submitted_at',
    'maintenance_approved_by','maintenance_approved_by_id','maintenance_approved_at',
    'area_approved_by','area_approved_by_id','area_approved_at',
    'hse_approved_by','hse_approved_by_id','hse_approved_at','activated_at',
    'returned_by','returned_at','returned_reason',
    'suspended_by','suspended_at','suspension_reason','resumed_at',
    'closed_by','closed_by_id','closed_at','closed_reason','closure_remarks','closure_checklist',
    'handovers','approved_by_user_id','approved_by_name','approved_at'
  ]::text[]
$$;

create or replace function public.ptw_pick(p_data jsonb, p_keys text[])
returns jsonb language sql immutable as $$
  select coalesce(jsonb_object_agg(e.key, e.value), '{}'::jsonb)
  from jsonb_each(coalesce(p_data, '{}'::jsonb)) e where e.key = any(p_keys)
$$;

create or replace function public.ptw_uuid(p text)
returns uuid language plpgsql immutable as $$
begin
  if p is null or btrim(p) = '' then return null; end if;
  return p::uuid;
exception when others then return null;
end $$;

create or replace function public.ptw_ts(p text)
returns timestamptz language plpgsql stable as $$
begin
  if p is null or btrim(p) = '' then return null; end if;
  -- datetime-local values carry no zone; interpret them in Gulf Standard Time.
  if p ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2})?$' then
    return (p::timestamp) at time zone 'Asia/Dubai';
  end if;
  return p::timestamptz;
exception when others then return null;
end $$;

create or replace function public.ptw_member_name(p_user uuid)
returns text language sql stable security definer set search_path = public as $$
  select coalesce(nullif(btrim(full_name), ''), username, 'User') from public.profiles where id = p_user
$$;

create or replace function public.ptw_is_active_member(p_user uuid, p_org uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists(select 1 from public.organization_memberships m
                where m.user_id = p_user and m.organization_id = p_org and m.status = 'active')
$$;

create or replace function public.ptw_member_role(p_user uuid, p_org uuid)
returns text language sql stable security definer set search_path = public as $$
  select m.role from public.organization_memberships m
  where m.user_id = p_user and m.organization_id = p_org and m.status = 'active' limit 1
$$;

-- -----------------------------------------------------------------------------
-- 3) Approver directory for the routing drop-downs (any active member may read it)
-- -----------------------------------------------------------------------------
create or replace function public.ptw_list_approvers(p_org_id uuid)
returns table(user_id uuid, full_name text, role text, department text)
language plpgsql stable security definer set search_path = public as $$
begin
  if auth.uid() is null or not public.ptw_is_active_member(auth.uid(), p_org_id) then
    raise exception 'Access denied' using errcode = '42501';
  end if;
  return query
    select m.user_id, coalesce(nullif(btrim(p.full_name), ''), p.username, 'User')::text,
           m.role::text, coalesce(m.department, p.department)::text
    from public.organization_memberships m
    join public.profiles p on p.id = m.user_id
    where m.organization_id = p_org_id and m.status = 'active'
    order by lower(coalesce(nullif(btrim(p.full_name), ''), p.username));
end $$;
revoke all on function public.ptw_list_approvers(uuid) from public, anon;
grant execute on function public.ptw_list_approvers(uuid) to authenticated;

-- -----------------------------------------------------------------------------
-- 4) Safety checklist validation used at HSE approval
-- -----------------------------------------------------------------------------
create or replace function public.ptw_missing_controls(p_data jsonb)
returns text[] language plpgsql stable set search_path = pg_catalog, public as $$
declare
  d jsonb := coalesce(p_data, '{}'::jsonb);
  t text := lower(coalesce(d->>'permit_type', ''));
  ct text := lower(coalesce(d->>'critical_type', ''));
  missing text[] := array[]::text[];
  f record;
begin
  -- helper: blank text
  for f in select * from (values
      ('work_scope','work activity / scope'),
      ('responsible_person','work supervisor / responsible person'),
      ('risk_reference','risk assessment / JSA reference'),
      ('hazards','main hazards'),
      ('controls','required controls'),
      ('ppe','required PPE')) v(k, label)
  loop
    if nullif(btrim(coalesce(d->>f.k, '')), '') is null then missing := array_append(missing, f.label); end if;
  end loop;
  if coalesce(d->>'isolation_required', '') = 'Yes' and nullif(btrim(coalesce(d->>'isolation_details', '')), '') is null then
    missing := array_append(missing, 'isolation / LOTO details');
  end if;

  if t not in ('general_work','hot_work','critical_work') then
    missing := array_append(missing, 'permit class');
  elsif t = 'hot_work' then
    if coalesce(d->>'combustible_removed','') <> 'Yes' then missing := array_append(missing,'combustibles removed/protected'); end if;
    if coalesce(d->>'fire_extinguisher','') <> 'Yes' then missing := array_append(missing,'fire extinguisher available'); end if;
    if coalesce(d->>'fire_watch','') <> 'Yes' then missing := array_append(missing,'fire watch assigned'); end if;
  elsif t = 'critical_work' then
    if nullif(btrim(coalesce(d->>'competent_supervisor','')),'') is null then missing := array_append(missing,'competent supervisor'); end if;
    if ct = 'confined_space' then
      if coalesce(d->>'entry_monitoring','') <> 'Yes' then missing := array_append(missing,'continuous atmosphere monitoring'); end if;
      if nullif(btrim(coalesce(d->>'o2_required','')),'') is null then missing := array_append(missing,'oxygen test result'); end if;
      if nullif(btrim(coalesce(d->>'lel_required','')),'') is null then missing := array_append(missing,'LEL test result'); end if;
      if nullif(btrim(coalesce(d->>'attendant','')),'') is null then missing := array_append(missing,'confined-space attendant'); end if;
      if nullif(btrim(coalesce(d->>'rescue_equipment','')),'') is null then missing := array_append(missing,'rescue equipment / standby'); end if;
    elsif ct = 'work_at_height' then
      if nullif(btrim(coalesce(d->>'height_equipment','')),'') is null then missing := array_append(missing,'work-at-height equipment'); end if;
      if coalesce(d->>'harness','') <> 'Yes' then missing := array_append(missing,'fall protection'); end if;
      if nullif(btrim(coalesce(d->>'height_rescue','')),'') is null then missing := array_append(missing,'work-at-height rescue plan'); end if;
    elsif ct = 'electrical' then
      if nullif(btrim(coalesce(d->>'authorized_electrician','')),'') is null then missing := array_append(missing,'authorized electrician'); end if;
      if coalesce(d->>'electrical_isolation','') <> 'Yes' then missing := array_append(missing,'electrical isolation'); end if;
      if coalesce(d->>'test_before_touch','') <> 'Yes' then missing := array_append(missing,'test-before-touch'); end if;
    elsif ct = 'lifting' then
      if nullif(btrim(coalesce(d->>'lifting_plan','')),'') is null then missing := array_append(missing,'lifting plan'); end if;
      if nullif(btrim(coalesce(d->>'lifting_equipment','')),'') is null then missing := array_append(missing,'lifting equipment'); end if;
      if nullif(btrim(coalesce(d->>'lifting_swl','')),'') is null then missing := array_append(missing,'SWL / capacity'); end if;
      if nullif(btrim(coalesce(d->>'operator','')),'') is null then missing := array_append(missing,'competent operator'); end if;
      if nullif(btrim(coalesce(d->>'rigger','')),'') is null then missing := array_append(missing,'rigger / banksman'); end if;
    elsif ct = 'excavation' then
      if nullif(btrim(coalesce(d->>'excavation_depth','')),'') is null then missing := array_append(missing,'excavation depth'); end if;
      if coalesce(d->>'underground_services','') <> 'Yes' then missing := array_append(missing,'underground services identified'); end if;
      if nullif(btrim(coalesce(d->>'safe_access','')),'') is null then missing := array_append(missing,'safe access / egress'); end if;
    elsif ct = 'line_breaking' then
      if nullif(btrim(coalesce(d->>'process_isolation','')),'') is null then missing := array_append(missing,'process isolation'); end if;
      if coalesce(d->>'depressurized','') <> 'Yes' then missing := array_append(missing,'depressurised / drained'); end if;
      if nullif(btrim(coalesce(d->>'chemical_ppe','')),'') is null then missing := array_append(missing,'chemical-specific PPE'); end if;
    elsif ct = 'chemical_work' then
      if nullif(btrim(coalesce(d->>'chemical_name','')),'') is null then missing := array_append(missing,'chemical name'); end if;
      if nullif(btrim(coalesce(d->>'sds_reference','')),'') is null then missing := array_append(missing,'SDS reference'); end if;
      if nullif(btrim(coalesce(d->>'exposure_controls','')),'') is null then missing := array_append(missing,'exposure controls'); end if;
      if nullif(btrim(coalesce(d->>'spill_response','')),'') is null then missing := array_append(missing,'spill response'); end if;
    elsif ct = 'energy_isolation' then
      if nullif(btrim(coalesce(d->>'loto_points','')),'') is null then missing := array_append(missing,'isolation points'); end if;
      if coalesce(d->>'zero_energy','') <> 'Yes' then missing := array_append(missing,'zero-energy verification'); end if;
      if coalesce(d->>'try_test','') <> 'Yes' then missing := array_append(missing,'try / test result'); end if;
      if nullif(btrim(coalesce(d->>'isolated_by','')),'') is null then missing := array_append(missing,'person performing isolation'); end if;
    elsif ct = 'other' then
      if nullif(btrim(coalesce(d->>'critical_controls','')),'') is null then missing := array_append(missing,'specific critical controls'); end if;
    else
      missing := array_append(missing, 'critical-work subtype');
    end if;
  end if;
  return missing;
end $$;

-- -----------------------------------------------------------------------------
-- 5) The workflow engine
-- -----------------------------------------------------------------------------
-- p_action : submit | approve | return | reassign | cancel | suspend | resume | handover | close
-- p_comment: required for return, cancel, suspend, handover, close
-- p_extra  : close    -> {"work_complete":true,"area_safe":true,"isolation_removed":true}
--            handover -> {"incoming":"Name of incoming responsible person"}
--            reassign -> {"user_id":"<uuid of new approver for the current stage>"}
create or replace function public.ptw_transition(
  p_org_id uuid,
  p_permit_id uuid,
  p_action text,
  p_comment text default null,
  p_extra jsonb default '{}'::jsonb
)
returns public.hse_records
language plpgsql security definer set search_path = public as $$
declare
  r public.hse_records;
  d jsonb;
  me uuid := auth.uid();
  my_name text;
  my_role text;
  is_admin boolean;
  act text := lower(btrim(coalesce(p_action, '')));
  cmt text := nullif(btrim(coalesce(p_comment, '')), '');
  x jsonb := coalesce(p_extra, '{}'::jsonb);
  st text;          -- current status
  stage text;       -- current stage
  new_status text;
  new_stage text;
  now_ts timestamptz := clock_timestamp();
  issuer uuid;
  maint uuid; area uuid; hse uuid;
  vf timestamptz; vu timestamptz;
  missing text[];
  stage_user uuid;
  stage_key text;
  new_user uuid;
  log_entry jsonb;
begin
  if me is null then raise exception 'Not authenticated' using errcode = '42501'; end if;
  if not public.ptw_is_active_member(me, p_org_id) then raise exception 'Access denied' using errcode = '42501'; end if;

  select * into r from public.hse_records where id = p_permit_id and organization_id = p_org_id for update;
  if r.id is null or r.module <> 'permits' then raise exception 'Permit not found'; end if;

  my_name := public.ptw_member_name(me);
  my_role := public.ptw_member_role(me, p_org_id);
  is_admin := public.is_org_admin(me, p_org_id);

  d := coalesce(r.data, '{}'::jsonb);
  st := lower(coalesce(r.status, 'draft'));
  stage := coalesce(nullif(d->>'workflow_stage', ''), case st when 'draft' then 'Draft' when 'approved' then 'Active' else st end);
  if stage = 'Authorised' then stage := 'Active'; end if;          -- V8 legacy label
  issuer := coalesce(public.ptw_uuid(d->>'ptw_issuer_id'), r.created_by);
  maint := public.ptw_uuid(d->>'maintenance_approver_id');
  area  := public.ptw_uuid(d->>'area_incharge_id');
  hse   := public.ptw_uuid(d->>'hse_engineer_id');
  vf := public.ptw_ts(d->>'valid_from');
  vu := public.ptw_ts(d->>'valid_until');

  -- ------------------------------------------------------------------ submit
  if act = 'submit' then
    if st <> 'draft' then raise exception 'Only a Draft or Returned permit can be submitted.'; end if;
    if me is distinct from r.created_by and not is_admin then raise exception 'Only the permit issuer (the person who raised it) can submit it.' using errcode = '42501'; end if;
    if nullif(btrim(coalesce(d->>'work_scope', r.summary, '')), '') is null then raise exception 'Enter the work activity / scope before submitting.'; end if;
    if nullif(btrim(coalesce(r.location, '')), '') is null then raise exception 'Enter the work location / area before submitting.'; end if;
    if vf is null or vu is null then raise exception 'Enter valid "Valid from" and "Valid until" date/time.'; end if;
    if vu <= vf then raise exception '"Valid until" must be later than "Valid from".'; end if;
    if vu <= now_ts then raise exception 'The validity window has already ended. Change "Valid until".'; end if;
    if vu - vf > interval '24 hours' then raise exception 'A permit may be valid for at most 24 hours. Raise a new permit for the next shift/day.'; end if;
    if maint is null or area is null or hse is null then
      raise exception 'Route the permit first: select the Maintenance approver, the Area In-charge and the HSE Engineer.';
    end if;
    if not (public.ptw_is_active_member(maint, p_org_id) and public.ptw_is_active_member(area, p_org_id) and public.ptw_is_active_member(hse, p_org_id)) then
      raise exception 'Every selected approver must be an active member of this company.';
    end if;
    if public.ptw_member_role(hse, p_org_id) not in ('hse_engineer','hse_officer','hse_admin','super_admin') then
      raise exception 'The safety approver must hold an HSE role (HSE Engineer, HSE Officer or HSE Admin).';
    end if;
    if issuer in (maint, area, hse) or maint = area or maint = hse or area = hse then
      raise exception 'Issuer, Maintenance, Area In-charge and HSE Engineer must be four different people.';
    end if;
    new_status := 'pending_approval'; new_stage := 'Awaiting Maintenance';
    d := d || jsonb_build_object('ptw_issuer_id', issuer, 'ptw_issuer_name', public.ptw_member_name(issuer), 'submitted_at', now_ts,
                                 'maintenance_approver_name', public.ptw_member_name(maint),
                                 'area_incharge_name', public.ptw_member_name(area),
                                 'hse_engineer_name', public.ptw_member_name(hse))
           - 'returned_reason';

  -- ------------------------------------------------------------------ approve
  elsif act = 'approve' then
    if st <> 'pending_approval' then raise exception 'This permit is not awaiting approval.'; end if;
    if vu is not null and vu <= now_ts then raise exception 'The validity window has ended; this permit can no longer be approved.'; end if;
    if stage = 'Awaiting Maintenance' then
      if me is distinct from maint then raise exception 'Only the assigned Maintenance approver (%) can approve this step.', coalesce(d->>'maintenance_approver_name','not assigned') using errcode = '42501'; end if;
      new_status := 'pending_approval'; new_stage := 'Awaiting Area In-charge';
      d := d || jsonb_build_object('maintenance_approved_by', my_name, 'maintenance_approved_by_id', me, 'maintenance_approved_at', now_ts);
    elsif stage = 'Awaiting Area In-charge' then
      if me is distinct from area then raise exception 'Only the assigned Area In-charge (%) can approve this step.', coalesce(d->>'area_incharge_name','not assigned') using errcode = '42501'; end if;
      new_status := 'pending_approval'; new_stage := 'Awaiting HSE';
      d := d || jsonb_build_object('area_approved_by', my_name, 'area_approved_by_id', me, 'area_approved_at', now_ts);
    elsif stage = 'Awaiting HSE' then
      if me is distinct from hse then raise exception 'Only the assigned HSE Engineer (%) can give safety approval.', coalesce(d->>'hse_engineer_name','not assigned') using errcode = '42501'; end if;
      if coalesce(d->>'maintenance_approved_at','') = '' or coalesce(d->>'area_approved_at','') = '' then
        raise exception 'Maintenance and Area In-charge approvals must be complete before HSE approval.';
      end if;
      missing := public.ptw_missing_controls(d);
      if cardinality(missing) > 0 then
        raise exception 'Safety approval blocked. Complete/verify: %. Return the permit to the issuer if information is missing.', array_to_string(missing, ', ');
      end if;
      new_status := 'approved'; new_stage := 'Active';
      d := d || jsonb_build_object('hse_approved_by', my_name, 'hse_approved_by_id', me, 'hse_approved_at', now_ts, 'activated_at', now_ts,
                                   'approved_by_user_id', me, 'approved_by_name', my_name, 'approved_at', now_ts);
    else
      raise exception 'This permit is at a legacy approval stage (%). Return it to the issuer so it can be re-routed.', stage;
    end if;

  -- ------------------------------------------------------------------ return for correction
  elsif act = 'return' then
    if st <> 'pending_approval' then raise exception 'Only a permit awaiting approval can be returned.'; end if;
    stage_user := case stage when 'Awaiting Maintenance' then maint when 'Awaiting Area In-charge' then area when 'Awaiting HSE' then hse else null end;
    if me is distinct from stage_user and not (is_admin and stage_user is null) then
      raise exception 'Only the approver of the current step can return this permit.' using errcode = '42501';
    end if;
    if cmt is null then raise exception 'Give the reason for returning the permit so the issuer can correct it.'; end if;
    new_status := 'draft'; new_stage := 'Returned';
    d := d || jsonb_build_object('returned_by', my_name, 'returned_at', now_ts, 'returned_reason', cmt)
           - 'maintenance_approved_by' - 'maintenance_approved_by_id' - 'maintenance_approved_at'
           - 'area_approved_by' - 'area_approved_by_id' - 'area_approved_at';

  -- ------------------------------------------------------------------ reassign current approver
  elsif act = 'reassign' then
    if st <> 'pending_approval' then raise exception 'Only a pending step can be reassigned.'; end if;
    if me is distinct from issuer and not is_admin then raise exception 'Only the issuer or a company administrator can reassign an approver.' using errcode = '42501'; end if;
    new_user := public.ptw_uuid(x->>'user_id');
    if new_user is null or not public.ptw_is_active_member(new_user, p_org_id) then raise exception 'Choose an active company member.'; end if;
    stage_key := case stage when 'Awaiting Maintenance' then 'maintenance_approver' when 'Awaiting Area In-charge' then 'area_incharge' when 'Awaiting HSE' then 'hse_engineer' else null end;
    if stage_key is null then raise exception 'This stage cannot be reassigned.'; end if;
    if stage_key = 'hse_engineer' and public.ptw_member_role(new_user, p_org_id) not in ('hse_engineer','hse_officer','hse_admin','super_admin') then
      raise exception 'The safety approver must hold an HSE role.';
    end if;
    if new_user = issuer or (stage_key <> 'maintenance_approver' and new_user = maint) or (stage_key <> 'area_incharge' and new_user = area) or (stage_key <> 'hse_engineer' and new_user = hse) then
      raise exception 'The new approver must be different from the issuer and the other approvers.';
    end if;
    if cmt is null then cmt := 'Approver reassigned'; end if;
    new_status := st; new_stage := stage;
    d := d || jsonb_build_object(stage_key || '_id', new_user, stage_key || '_name', public.ptw_member_name(new_user));

  -- ------------------------------------------------------------------ cancel (withdraw)
  elsif act = 'cancel' then
    if st not in ('draft','pending_approval') then raise exception 'Only a Draft, Returned or pending permit can be cancelled. Close an active permit instead.'; end if;
    if me is distinct from r.created_by and not is_admin then raise exception 'Only the issuer or a company administrator can cancel this permit.' using errcode = '42501'; end if;
    if cmt is null then raise exception 'Give the reason for cancelling.'; end if;
    new_status := 'closed'; new_stage := 'Cancelled';
    d := d || jsonb_build_object('closed_by', my_name, 'closed_by_id', me, 'closed_at', now_ts, 'closed_reason', 'Cancelled: ' || cmt);

  -- ------------------------------------------------------------------ suspend
  elsif act = 'suspend' then
    if st <> 'approved' then raise exception 'Only an active permit can be suspended.'; end if;
    if me is distinct from hse and me is distinct from area and not (is_admin and my_role in ('hse_admin','super_admin')) then
      raise exception 'Only the HSE Engineer or the Area In-charge on this permit can suspend it.' using errcode = '42501';
    end if;
    if cmt is null then raise exception 'Give the reason for suspending the work (e.g. gas alarm, unsafe condition, emergency).'; end if;
    new_status := 'suspended'; new_stage := 'Suspended';
    d := d || jsonb_build_object('suspended_by', my_name, 'suspended_at', now_ts, 'suspension_reason', cmt);

  -- ------------------------------------------------------------------ resume
  elsif act = 'resume' then
    if st <> 'suspended' then raise exception 'Only a suspended permit can be resumed.'; end if;
    if me is distinct from hse then raise exception 'Only the assigned HSE Engineer can resume a suspended permit.' using errcode = '42501'; end if;
    if vu is null or vu <= now_ts then raise exception 'The validity window has ended. Close this permit and raise a new one.'; end if;
    new_status := 'approved'; new_stage := 'Active';
    d := d || jsonb_build_object('resumed_at', now_ts);

  -- ------------------------------------------------------------------ shift handover
  elsif act = 'handover' then
    if st <> 'approved' then raise exception 'Only an active permit can be handed over.'; end if;
    if me is distinct from issuer and me is distinct from area and me is distinct from hse then
      raise exception 'Only the issuer, Area In-charge or HSE Engineer can record a handover.' using errcode = '42501';
    end if;
    if nullif(btrim(coalesce(x->>'incoming', '')), '') is null then raise exception 'Enter the incoming responsible person.'; end if;
    if cmt is null then raise exception 'Record the handover status (work progress, open hazards, isolations still in place).'; end if;
    new_status := st; new_stage := stage;
    d := d || jsonb_build_object(
      'responsible_person', btrim(x->>'incoming'),
      'handovers', coalesce(d->'handovers', '[]'::jsonb) || jsonb_build_array(jsonb_build_object(
          'outgoing', coalesce(d->>'responsible_person', ''), 'incoming', btrim(x->>'incoming'),
          'notes', cmt, 'recorded_by', my_name, 'recorded_at', now_ts)));

  -- ------------------------------------------------------------------ close
  elsif act = 'close' then
    if st not in ('approved','suspended') then raise exception 'Only an active or suspended permit can be closed.'; end if;
    if me is distinct from issuer and me is distinct from area and me is distinct from hse and not is_admin then
      raise exception 'Only the issuer, Area In-charge or HSE Engineer can close this permit.' using errcode = '42501';
    end if;
    if coalesce((x->>'work_complete')::boolean, false) is not true then raise exception 'Confirm the work is complete (or stopped) before closing.'; end if;
    if coalesce((x->>'area_safe')::boolean, false) is not true then raise exception 'Confirm the area is left safe, clean and guards restored.'; end if;
    if coalesce(d->>'isolation_required', '') = 'Yes' and coalesce((x->>'isolation_removed')::boolean, false) is not true then
      raise exception 'This permit has isolations. Confirm all isolations/LOTO are removed and equipment handed back.';
    end if;
    if cmt is null then raise exception 'Closure remarks are required.'; end if;
    new_status := 'closed'; new_stage := 'Closed';
    d := d || jsonb_build_object('closed_by', my_name, 'closed_by_id', me, 'closed_at', now_ts, 'closed_reason', 'Closed manually',
                                 'closure_remarks', cmt,
                                 'closure_checklist', jsonb_build_object('work_complete', true, 'area_safe', true,
                                                                         'isolation_removed', coalesce((x->>'isolation_removed')::boolean, false)));
  else
    raise exception 'Unknown permit action: %', p_action;
  end if;

  log_entry := jsonb_build_object('action', act, 'from', stage, 'to', new_stage, 'by', my_name, 'by_id', me,
                                  'role', my_role, 'at', now_ts, 'comment', cmt);
  d := d || jsonb_build_object('workflow_stage', new_stage,
                               'approval_log', coalesce(d->'approval_log', '[]'::jsonb) || jsonb_build_array(log_entry));

  perform set_config('hse360.ptw_rpc', 'on', true);
  update public.hse_records set status = new_status, data = d, updated_at = now_ts
   where id = r.id returning * into r;
  perform set_config('hse360.ptw_rpc', 'off', true);

  insert into public.ptw_approvals(organization_id, permit_id, reference_no, action, from_stage, to_stage, actor_id, actor_name, actor_role, comment, details)
  values (p_org_id, r.id, r.reference_no, act, stage, new_stage, me, my_name, my_role, cmt, x);

  insert into public.audit_events(organization_id, actor_id, action, target_type, target_id, details)
  values (p_org_id, me, 'PTW_' || upper(act), 'hse_record', r.id,
          jsonb_build_object('reference_no', r.reference_no, 'module', 'permits', 'from_stage', stage, 'to_stage', new_stage));
  return r;
end $$;
revoke all on function public.ptw_transition(uuid, uuid, text, text, jsonb) from public, anon;
grant execute on function public.ptw_transition(uuid, uuid, text, text, jsonb) to authenticated;

-- -----------------------------------------------------------------------------
-- 6) Auto-close at end of validity
-- -----------------------------------------------------------------------------
-- Active / suspended permits past "Valid until" -> Closed (auto).
-- Pending permits past "Valid until"            -> Expired (never became valid).
create or replace function public.ptw_sweep_internal(p_org_id uuid default null)
returns integer language plpgsql security definer set search_path = public as $$
declare
  r record;
  n integer := 0;
  now_ts timestamptz := clock_timestamp();
  new_status text; new_stage text; d jsonb;
begin
  for r in
    select h.* from public.hse_records h
    where h.module = 'permits'
      and (p_org_id is null or h.organization_id = p_org_id)
      and lower(h.status) in ('approved','suspended','pending_approval')
      and public.ptw_ts(h.data->>'valid_until') is not null
      and public.ptw_ts(h.data->>'valid_until') <= now_ts
    for update skip locked
  loop
    d := coalesce(r.data, '{}'::jsonb);
    if lower(r.status) = 'pending_approval' then
      new_status := 'expired'; new_stage := 'Expired';
      d := d || jsonb_build_object('closed_reason', 'Validity ended before all approvals were given', 'closed_at', now_ts, 'closed_by', 'System');
    else
      new_status := 'closed'; new_stage := 'Closed';
      d := d || jsonb_build_object('closed_reason', 'Auto-closed at end of validity', 'closed_at', now_ts, 'closed_by', 'System');
    end if;
    d := d || jsonb_build_object('workflow_stage', new_stage,
      'approval_log', coalesce(d->'approval_log', '[]'::jsonb) || jsonb_build_array(jsonb_build_object(
          'action', 'auto_close', 'from', coalesce(d->>'workflow_stage', r.status), 'to', new_stage, 'by', 'System', 'at', now_ts,
          'comment', d->>'closed_reason')));
    perform set_config('hse360.ptw_rpc', 'on', true);
    update public.hse_records set status = new_status, data = d, updated_at = now_ts where id = r.id;
    perform set_config('hse360.ptw_rpc', 'off', true);
    insert into public.ptw_approvals(organization_id, permit_id, reference_no, action, from_stage, to_stage, actor_name, comment)
    values (r.organization_id, r.id, r.reference_no, 'auto_close', coalesce(r.data->>'workflow_stage', r.status), new_stage, 'System', d->>'closed_reason');
    n := n + 1;
  end loop;
  return n;
end $$;
revoke all on function public.ptw_sweep_internal(uuid) from public, anon, authenticated;

-- Called by the web app on load so expiry is applied even without pg_cron.
create or replace function public.ptw_sweep_expired(p_org_id uuid)
returns integer language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not public.ptw_is_active_member(auth.uid(), p_org_id) then
    raise exception 'Access denied' using errcode = '42501';
  end if;
  return public.ptw_sweep_internal(p_org_id);
end $$;
revoke all on function public.ptw_sweep_expired(uuid) from public, anon;
grant execute on function public.ptw_sweep_expired(uuid) to authenticated;

-- -----------------------------------------------------------------------------
-- 7) Guard: permits can only change status / stage through ptw_transition()
-- -----------------------------------------------------------------------------
create or replace function public.hse360_ptw_guard()
returns trigger language plpgsql security definer set search_path = pg_catalog, public as $$
declare
  via_rpc boolean := coalesce(current_setting('hse360.ptw_rpc', true), 'off') = 'on';
  keys text[] := public.ptw_protected_keys();
begin
  if tg_op = 'DELETE' then
    if old.module = 'permits' and lower(coalesce(old.status, 'draft')) <> 'draft' then
      raise exception 'Only Draft permits can be deleted. Cancel or close the permit instead so the record is kept.' using errcode = '42501';
    end if;
    if old.module = 'permits' and exists (select 1 from public.ptw_approvals a where a.permit_id = old.id) then
      raise exception 'This permit has an approval history and cannot be deleted. Cancel it instead.' using errcode = '42501';
    end if;
    return old;
  end if;

  if tg_op = 'INSERT' then
    if new.module <> 'permits' or via_rpc then return new; end if;
    new.status := 'draft';
    new.data := (coalesce(new.data, '{}'::jsonb) - keys) || jsonb_build_object('workflow_stage', 'Draft');
    return new;
  end if;

  -- UPDATE
  if (old.module = 'permits' or new.module = 'permits')
     and (new.module is distinct from old.module or new.organization_id is distinct from old.organization_id) then
    raise exception 'A work permit cannot change module or company.' using errcode = '23514';
  end if;
  if new.module <> 'permits' or via_rpc then return new; end if;

  if lower(coalesce(old.status, 'draft')) <> 'draft' then
    if new.status is distinct from old.status or new.data is distinct from old.data
       or new.summary is distinct from old.summary or new.location is distinct from old.location
       or new.department is distinct from old.department or new.event_date is distinct from old.event_date then
      raise exception 'This permit is % and is locked. Use the permit workflow (approve, return, suspend, close) — or return it to the issuer for changes.', old.data->>'workflow_stage'
        using errcode = '42501';
    end if;
    return new;
  end if;

  -- Draft / Returned: the issuer may edit the content, but not the workflow fields.
  if lower(coalesce(new.status, 'draft')) <> 'draft' then
    raise exception 'Use "Submit for approval" to send a permit; its status cannot be changed directly.' using errcode = '42501';
  end if;
  new.data := (coalesce(new.data, '{}'::jsonb) - keys) || public.ptw_pick(old.data, keys);
  return new;
end $$;
revoke all on function public.hse360_ptw_guard() from public, anon, authenticated;

-- Map V8 legacy stage labels before the guard is switched on.
update public.hse_records
   set data = data || jsonb_build_object('workflow_stage', 'Active')
 where module = 'permits' and lower(status) = 'approved' and coalesce(data->>'workflow_stage', '') in ('', 'Authorised');
update public.hse_records
   set data = data || jsonb_build_object('workflow_stage', initcap(lower(status)))
 where module = 'permits' and lower(status) in ('closed','expired','suspended') and coalesce(data->>'workflow_stage', '') = '';

drop trigger if exists hse_records_enforce_permit_lifecycle on public.hse_records;   -- V8.8.2 candidate, superseded
drop trigger if exists hse_records_ptw_guard on public.hse_records;
create trigger hse_records_ptw_guard
  before insert or update or delete on public.hse_records
  for each row execute function public.hse360_ptw_guard();

-- -----------------------------------------------------------------------------
-- 8) Realtime + scheduled auto-close (both optional, skipped if unavailable)
-- -----------------------------------------------------------------------------
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'ptw_approvals') then
    execute 'alter publication supabase_realtime add table public.ptw_approvals';
  end if;
exception when others then
  raise notice 'Realtime publication not updated: %', sqlerrm;
end $$;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'hse360-ptw-auto-close';
    perform cron.schedule('hse360-ptw-auto-close', '*/5 * * * *', 'select public.ptw_sweep_internal(null)');
  else
    raise notice 'pg_cron is not enabled: permits will auto-close when any user opens the app. Enable pg_cron (Database > Extensions) and re-run this script for unattended auto-close.';
  end if;
exception when others then
  raise notice 'Auto-close schedule not created: %', sqlerrm;
end $$;

commit;
