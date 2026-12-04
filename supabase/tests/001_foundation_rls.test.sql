-- pgTAP tests: tenant isolation, SME ID, and write restrictions.
-- Run with: supabase test db   (requires a local Supabase stack)
begin;
select plan(12);

-- Two users in two separate businesses (setup runs as the privileged test role).
insert into auth.users (id, email) values
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'ada@example.com'),
  ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'bola@example.com');

select ok(
  (select sme_id ~ '^WZ-[23456789ABCDEFGHJKMNPQRSTUVWXYZ]{6}$' from public.profiles
     where id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'),
  'profile is created automatically with a well-formed SME ID');

select isnt(
  (select sme_id from public.profiles where id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'),
  (select sme_id from public.profiles where id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'),
  'SME IDs are unique per user');

-- Act as Ada.
set local role authenticated;
select set_config('request.jwt.claims',
  '{"sub":"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa","role":"authenticated"}', true);

create temp table _ada_biz as select public.create_business('Ada Traders') as id;

select is((select count(*) from public.businesses), 1::bigint, 'Ada sees her own business');
select is((select count(*) from public.business_members where role = 'owner'), 1::bigint,
          'create_business made Ada the owner');
select is((select count(*) from public.profiles), 1::bigint, 'Ada sees only her own profile');

select throws_ok(
  $$update public.profiles set sme_id = 'WZ-222222'$$,
  '42501', null, 'users cannot change their SME ID');

select throws_ok(
  $$insert into public.business_members (business_id, user_id, role)
    select id, 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'staff' from _ada_biz$$,
  '42501', null, 'clients cannot write memberships directly');

select throws_ok(
  $$select public.create_business('   ')$$,
  '22023', null, 'blank business names are rejected');

-- Act as Bola (different tenant).
select set_config('request.jwt.claims',
  '{"sub":"bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb","role":"authenticated"}', true);

select is((select count(*) from public.businesses), 0::bigint, 'Bola cannot see Ada''s business');
select is((select count(*) from public.business_members), 0::bigint, 'Bola cannot see Ada''s memberships');

create temp table _bola_update as
  with u as (update public.businesses set name = 'Hijacked' returning 1)
  select count(*) as n from u;

select is((select n from _bola_update), 0::bigint, 'Bola cannot update Ada''s business');

-- Anonymous callers get nothing.
reset role;
set local role anon;
select throws_ok(
  $$select count(*) from public.businesses$$,
  '42501', null, 'anon has no access to businesses');

select * from finish();
rollback;
