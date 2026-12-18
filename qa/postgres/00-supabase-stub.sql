-- Minimal stand-in for Supabase auth/profiles/hse_records so the migrations can run on plain PostgreSQL 15+.
-- auth.uid() reads the session setting test.uid. NEVER run this on a real Supabase project.
do $$ begin if not exists (select 1 from pg_roles where rolname='anon') then create role anon nologin; end if; if not exists (select 1 from pg_roles where rolname='authenticated') then create role authenticated nologin; end if; end $$;
create schema auth;
create table auth.users(id uuid primary key, email text);
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('test.uid', true),'')::uuid $$;
create table public.profiles(id uuid primary key references auth.users(id), username text, full_name text, department text, email text, role text, active boolean default true, created_at timestamptz default now(), last_login_at timestamptz);
create table public.hse_records(id uuid primary key default gen_random_uuid(), module text not null, reference_no text, event_date date default current_date, location text, department text, status text, summary text, data jsonb default '{}'::jsonb, attachment jsonb, created_by uuid, created_by_name text, created_at timestamptz default now(), updated_at timestamptz default now());
create table public.audit_events(id bigserial primary key, actor_id uuid, action text, target_type text, target_id uuid, details jsonb, created_at timestamptz default now());
alter table public.profiles add column if not exists must_change_password boolean default false;
