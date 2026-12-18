-- =============================================================================
-- NUHAS HSE360 V9.1.0 — Locations visible to every active member
-- =============================================================================
-- Problem found in the V9.1 audit: 'locations' was missing from the default role
-- permissions, so row-level security hid the factory location list from HSE
-- engineers, supervisors and employees. Their permit / observation location
-- pickers were therefore empty unless an administrator granted it by hand.
--
-- This script (1) adds 'locations' to default_permissions_for_role() and
-- (2) back-fills existing memberships that have no 'locations' entry.
-- It does not overwrite a 'locations' permission an administrator already set.
-- Safe to re-run.
-- =============================================================================
begin;

create or replace function public.default_permissions_for_role(p_role text)
returns jsonb
language plpgsql
immutable
as $$
declare
  v jsonb := '{}'::jsonb;
  m text;
  mods text[] := array[
    'observations','incidents','near_miss','first_aid','accidents','inspections','actions',
    'training','tbt','drills','manhours','permits','risk','chemicals','waste','energy',
    'audit','ncr','documents','legal','objectives','employees','ppe','competencies',
    'licenses','fire_equipment','third_party'
  ];
  all_mod jsonb := jsonb_build_object('view',true,'create',true,'edit_own',true,'edit_all',true,'delete_own',true,'delete_all',true);
  standard_mod jsonb := jsonb_build_object('view',true,'create',true,'edit_own',true,'edit_all',false,'delete_own',false,'delete_all',false);
  view_mod jsonb := jsonb_build_object('view',true,'create',false,'edit_own',false,'edit_all',false,'delete_own',false,'delete_all',false);
  guest_mod jsonb := jsonb_build_object('view',false,'create',false,'edit_own',false,'edit_all',false,'delete_own',false,'delete_all',false);
begin
  if p_role in ('super_admin','hse_admin') then
    foreach m in array mods loop v := v || jsonb_build_object(m, all_mod); end loop;
  elsif p_role in ('hse_engineer','hse_officer') then
    foreach m in array mods loop v := v || jsonb_build_object(m, standard_mod); end loop;
    -- User management, organization settings and audit trail are admin-only UI areas.
  elsif p_role in ('supervisor','management','auditor') then
    foreach m in array mods loop v := v || jsonb_build_object(m, view_mod); end loop;
  elsif p_role = 'employee' then
    foreach m in array mods loop v := v || jsonb_build_object(m, guest_mod); end loop;
    v := v || jsonb_build_object(
      'observations', standard_mod,
      'near_miss', standard_mod
    );
  else
    foreach m in array mods loop v := v || jsonb_build_object(m, guest_mod); end loop;
  end if;
  -- V9.1: every active role can read the factory location list (permit / observation pickers);
  -- HSE roles maintain it, admins have full control.
  v := v || jsonb_build_object('locations',
    case when p_role in ('super_admin','hse_admin') then all_mod
         when p_role in ('hse_engineer','hse_officer') then standard_mod
         when p_role = 'guest' then guest_mod
         else view_mod end);
  return v;
end;
$$;

update public.organization_memberships m
   set permissions = coalesce(m.permissions, '{}'::jsonb)
                     || jsonb_build_object('locations', public.default_permissions_for_role(m.role)->'locations')
 where not (coalesce(m.permissions, '{}'::jsonb) ? 'locations');

commit;
