-- Wizple foundation: profiles, businesses, business_members, SME ID, RLS.
-- Greenfield schema for a NEW Supabase project. Do not apply to the legacy project.

create extension if not exists pgcrypto with schema extensions;

-- ---------------------------------------------------------------------------
-- Shared helpers
-- ---------------------------------------------------------------------------
create or replace function public.set_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

-- SME ID: 'WZ-' + 6 chars from an unambiguous 31-char alphabet (no 0,O,1,I,L).
-- Must match lib/auth/sme-id.ts. Non-secret identifier, never a credential.
create or replace function public.generate_sme_id()
returns text
language plpgsql
volatile
set search_path = ''
as $$
declare
  alphabet constant text := '23456789ABCDEFGHJKMNPQRSTUVWXYZ';
  candidate text;
  bytes bytea;
  i int;
begin
  loop
    bytes := extensions.gen_random_bytes(6);
    candidate := 'WZ-';
    for i in 0..5 loop
      candidate := candidate || substr(alphabet, (get_byte(bytes, i) % 31) + 1, 1);
    end loop;
    exit when not exists (select 1 from public.profiles where sme_id = candidate);
  end loop;
  return candidate;
end;
$$;

-- ---------------------------------------------------------------------------
-- profiles
-- ---------------------------------------------------------------------------
create table public.profiles (
  id         uuid primary key references auth.users (id) on delete cascade,
  sme_id     text not null unique default public.generate_sme_id()
             check (sme_id ~ '^WZ-[23456789ABCDEFGHJKMNPQRSTUVWXYZ]{6}$'),
  email      text,
  full_name  text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create trigger profiles_set_updated_at
  before update on public.profiles
  for each row execute function public.set_updated_at();

-- Create a profile whenever an auth user is created; keep the email copy in sync.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.profiles (id, email)
  values (new.id, lower(new.email));
  return new;
end;
$$;

create or replace function public.handle_user_email_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.profiles set email = lower(new.email) where id = new.id;
  return new;
end;
$$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

create trigger on_auth_user_email_changed
  after update of email on auth.users
  for each row when (old.email is distinct from new.email)
  execute function public.handle_user_email_change();

-- ---------------------------------------------------------------------------
-- businesses
-- ---------------------------------------------------------------------------
create table public.businesses (
  id                         uuid primary key default gen_random_uuid(),
  name                       text not null check (char_length(btrim(name)) between 1 and 120),
  legal_name                 text,
  base_currency              char(3) not null default 'NGN' check (base_currency ~ '^[A-Z]{3}$'),
  timezone                   text not null default 'Africa/Lagos',
  financial_year_start_month int  not null default 1 check (financial_year_start_month between 1 and 12),
  created_by                 uuid not null references public.profiles (id),
  created_at                 timestamptz not null default now(),
  updated_at                 timestamptz not null default now()
);

create trigger businesses_set_updated_at
  before update on public.businesses
  for each row execute function public.set_updated_at();

-- ---------------------------------------------------------------------------
-- business_members
-- ---------------------------------------------------------------------------
create table public.business_members (
  id          uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses (id) on delete cascade,
  user_id     uuid not null references public.profiles (id) on delete cascade,
  role        text not null check (role in ('owner', 'admin', 'accountant', 'staff')),
  status      text not null default 'active' check (status in ('active', 'invited', 'suspended')),
  invited_by  uuid references public.profiles (id),
  created_at  timestamptz not null default now(),
  unique (business_id, user_id)
);

create index business_members_user_idx on public.business_members (user_id) where status = 'active';

-- ---------------------------------------------------------------------------
-- Membership helpers (SECURITY DEFINER so policies can call them without recursion)
-- ---------------------------------------------------------------------------
create or replace function public.is_business_member(p_business_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.business_members m
    where m.business_id = p_business_id
      and m.user_id = (select auth.uid())
      and m.status = 'active'
  );
$$;

create or replace function public.has_business_role(p_business_id uuid, p_roles text[])
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.business_members m
    where m.business_id = p_business_id
      and m.user_id = (select auth.uid())
      and m.status = 'active'
      and m.role = any (p_roles)
  );
$$;

-- ---------------------------------------------------------------------------
-- create_business: the only way for a client to create a business.
-- Creates the business and the caller's owner membership atomically.
-- Chart-of-accounts seeding is added in Phase 2.
-- ---------------------------------------------------------------------------
create or replace function public.create_business(
  p_name text,
  p_base_currency text default 'NGN',
  p_timezone text default 'Africa/Lagos',
  p_financial_year_start_month int default 1
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid := (select auth.uid());
  v_business uuid;
begin
  if v_user is null then
    raise exception 'not authenticated' using errcode = '28000';
  end if;
  if p_name is null or char_length(btrim(p_name)) = 0 then
    raise exception 'business name is required' using errcode = '22023';
  end if;
  if not exists (select 1 from pg_timezone_names where name = p_timezone) then
    raise exception 'unknown timezone' using errcode = '22023';
  end if;

  insert into public.businesses (name, base_currency, timezone, financial_year_start_month, created_by)
  values (btrim(p_name), upper(p_base_currency), p_timezone, p_financial_year_start_month, v_user)
  returning id into v_business;

  insert into public.business_members (business_id, user_id, role, status)
  values (v_business, v_user, 'owner', 'active');

  return v_business;
end;
$$;

-- ---------------------------------------------------------------------------
-- Privileges and RLS
-- ---------------------------------------------------------------------------
alter table public.profiles         enable row level security;
alter table public.businesses       enable row level security;
alter table public.business_members enable row level security;

revoke all on public.profiles, public.businesses, public.business_members from anon, authenticated;

grant select on public.profiles to authenticated;
grant update (full_name) on public.profiles to authenticated;   -- sme_id and email are not client-editable
grant select on public.businesses to authenticated;
grant update (name, legal_name, timezone, financial_year_start_month) on public.businesses to authenticated;
grant select on public.business_members to authenticated;       -- membership changes go through RPCs (later phase)

create policy profiles_select_own on public.profiles
  for select to authenticated using (id = (select auth.uid()));

create policy profiles_update_own on public.profiles
  for update to authenticated
  using (id = (select auth.uid())) with check (id = (select auth.uid()));

create policy businesses_select_member on public.businesses
  for select to authenticated using (public.is_business_member(id));

create policy businesses_update_admin on public.businesses
  for update to authenticated
  using (public.has_business_role(id, array['owner', 'admin']))
  with check (public.has_business_role(id, array['owner', 'admin']));

create policy members_select_same_business on public.business_members
  for select to authenticated using (public.is_business_member(business_id));

-- Functions: nothing is callable by anon; only what clients need is granted to authenticated.
revoke execute on function public.create_business(text, text, text, int) from public, anon;
grant  execute on function public.create_business(text, text, text, int) to authenticated;

revoke execute on function public.is_business_member(uuid)       from public, anon;
revoke execute on function public.has_business_role(uuid, text[]) from public, anon;
grant  execute on function public.is_business_member(uuid)       to authenticated;
grant  execute on function public.has_business_role(uuid, text[]) to authenticated;

revoke execute on function public.generate_sme_id()      from public, anon, authenticated;
revoke execute on function public.handle_new_user()      from public, anon, authenticated;
revoke execute on function public.handle_user_email_change() from public, anon, authenticated;
