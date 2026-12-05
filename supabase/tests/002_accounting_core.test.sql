-- Wizple Phase 2, Batch 2a: accounting core tests (written BEFORE the migration).
-- Expected: these FAIL until 002_accounting_core.sql is added.
begin;

create extension if not exists pgtap with schema extensions;
select * from no_plan();

-- ---------------------------------------------------------------------------
-- SETUP (runs as postgres). If CI fails in this block, mirror the setup used in
-- 001_foundation_rls.test.sql (users, profiles, businesses, business_members).
-- ---------------------------------------------------------------------------
insert into auth.users (id, email) values
  ('11111111-1111-1111-1111-111111111111', 'owner-a@test.local'),
  ('22222222-2222-2222-2222-222222222222', 'accountant-a@test.local'),
  ('33333333-3333-3333-3333-333333333333', 'staff-a@test.local'),
  ('44444444-4444-4444-4444-444444444444', 'owner-b@test.local');

-- If a trigger already creates profiles from auth.users, these rows are skipped.
insert into public.profiles (id, sme_id, email, full_name) values
  ('11111111-1111-1111-1111-111111111111', 'TEST-0001', 'owner-a@test.local', 'Owner A'),
  ('22222222-2222-2222-2222-222222222222', 'TEST-0002', 'accountant-a@test.local', 'Accountant A'),
  ('33333333-3333-3333-3333-333333333333', 'TEST-0003', 'staff-a@test.local', 'Staff A'),
  ('44444444-4444-4444-4444-444444444444', 'TEST-0004', 'owner-b@test.local', 'Owner B')
on conflict do nothing;

insert into public.businesses (id, name, created_by) values
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'Test Business A', '11111111-1111-1111-1111-111111111111'),
  ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'Test Business B', '44444444-4444-4444-4444-444444444444');

-- "on conflict do nothing" in case a foundation trigger already adds the creator as owner
insert into public.business_members (business_id, user_id, role, status) values
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '11111111-1111-1111-1111-111111111111', 'owner', 'active'),
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '22222222-2222-2222-2222-222222222222', 'accountant', 'active'),
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '33333333-3333-3333-3333-333333333333', 'staff', 'active'),
  ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', '44444444-4444-4444-4444-444444444444', 'owner', 'active')
on conflict do nothing;

-- ---------------------------------------------------------------------------
-- STRUCTURE
-- ---------------------------------------------------------------------------
select has_table('public', 'accounts', 'accounts table exists');
select has_table('public', 'journals', 'journals table exists');
select has_table('public', 'journal_lines', 'journal_lines table exists');

select ok(
  (select bool_and(c.relrowsecurity)
   from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public' and c.relname in ('accounts', 'journals', 'journal_lines')),
  'RLS is enabled on all three accounting tables');

select col_type_is('public', 'journal_lines', 'debit_kobo', 'bigint', 'debit is integer kobo');
select col_type_is('public', 'journal_lines', 'credit_kobo', 'bigint', 'credit is integer kobo');

-- ---------------------------------------------------------------------------
-- STARTER CHART
-- ---------------------------------------------------------------------------
select ok(
  (select count(*) from public.accounts where business_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa') >= 20,
  'new business gets a starter chart of accounts');

select ok(
  exists (select 1 from public.accounts
          where business_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' and code = '2100' and type = 'liability'),
  'starter chart includes VAT Payable (2100)');

select throws_ok(
  $$ insert into public.accounts (business_id, code, name, type)
     values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '1000', 'Duplicate cash', 'asset') $$,
  '23505', null, 'duplicate account code in one business is rejected');

-- Cross-business integrity (as postgres): a line cannot use another business's account
insert into public.journals (id, business_id, entry_date, memo) values
  ('a0000000-0000-0000-0000-000000000004', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', current_date, 'cross test');

select throws_ok(
  $$ insert into public.journal_lines (journal_id, business_id, account_id, debit_kobo, credit_kobo)
     select 'a0000000-0000-0000-0000-000000000004', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', id, 5000, 0
     from public.accounts where business_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb' and code = '1000' $$,
  '23503', null, 'line cannot reference an account from another business');

-- ---------------------------------------------------------------------------
-- POSTING (as accountant of business A)
-- ---------------------------------------------------------------------------
reset role;
do $$ begin
  perform set_config('request.jwt.claims', '{"sub":"22222222-2222-2222-2222-222222222222","role":"authenticated"}', true);
  perform set_config('request.jwt.claim.sub', '22222222-2222-2222-2222-222222222222', true);
end $$;
set local role authenticated;

-- J1: balanced, 1,000.00 naira = 100000 kobo
select lives_ok(
  $$ insert into public.journals (id, business_id, entry_date, memo)
     values ('a0000000-0000-0000-0000-000000000001', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', current_date, 'Cash sale') $$,
  'accountant can create a draft journal');

select lives_ok(
  $$ insert into public.journal_lines (journal_id, business_id, account_id, debit_kobo, credit_kobo)
     select 'a0000000-0000-0000-0000-000000000001', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', id, 100000, 0
       from public.accounts where business_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' and code = '1000'
     union all
     select 'a0000000-0000-0000-0000-000000000001', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', id, 0, 100000
       from public.accounts where business_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' and code = '4000' $$,
  'accountant can add balanced lines to a draft');

select lives_ok(
  $$ select public.post_journal('a0000000-0000-0000-0000-000000000001') $$,
  'balanced journal posts');

select is(
  (select status from public.journals where id = 'a0000000-0000-0000-0000-000000000001'),
  'posted', 'journal status is posted');

-- J2: unbalanced (100000 vs 90000)
select lives_ok(
  $$ insert into public.journals (id, business_id, entry_date, memo)
     values ('a0000000-0000-0000-0000-000000000002', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', current_date, 'Unbalanced') $$,
  'draft for unbalanced test created');

select lives_ok(
  $$ insert into public.journal_lines (journal_id, business_id, account_id, debit_kobo, credit_kobo)
     select 'a0000000-0000-0000-0000-000000000002', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', id, 100000, 0
       from public.accounts where business_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' and code = '1000'
     union all
     select 'a0000000-0000-0000-0000-000000000002', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', id, 0, 90000
       from public.accounts where business_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' and code = '4000' $$,
  'unbalanced lines can exist while still a draft');

select throws_ilike(
  $$ select public.post_journal('a0000000-0000-0000-0000-000000000002') $$,
  '%unbalanced%', 'unbalanced journal cannot be posted');

select is(
  (select status from public.journals where id = 'a0000000-0000-0000-0000-000000000002'),
  'draft', 'rejected journal stays draft');

select throws_ilike(
  $$ update public.journals set status = 'posted' where id = 'a0000000-0000-0000-0000-000000000002' $$,
  '%unbalanced%', 'cannot bypass balance check by updating status directly');

-- J3: single line
select lives_ok(
  $$ insert into public.journals (id, business_id, entry_date, memo)
     values ('a0000000-0000-0000-0000-000000000003', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', current_date, 'One line') $$,
  'draft for single-line test created');

select lives_ok(
  $$ insert into public.journal_lines (journal_id, business_id, account_id, debit_kobo, credit_kobo)
     select 'a0000000-0000-0000-0000-000000000003', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', id, 5000, 0
     from public.accounts where business_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' and code = '1000' $$,
  'single line added to draft');

select throws_ilike(
  $$ select public.post_journal('a0000000-0000-0000-0000-000000000003') $$,
  '%at least two lines%', 'journal with fewer than two lines cannot be posted');

-- Line-level constraints
select throws_ok(
  $$ insert into public.journal_lines (journal_id, business_id, account_id, debit_kobo, credit_kobo)
     select 'a0000000-0000-0000-0000-000000000002', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', id, 100, 100
     from public.accounts where business_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' and code = '1000' $$,
  '23514', null, 'a line cannot have both debit and credit');

select throws_ok(
  $$ insert into public.journal_lines (journal_id, business_id, account_id, debit_kobo, credit_kobo)
     select 'a0000000-0000-0000-0000-000000000002', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', id, -5, 0
     from public.accounts where business_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' and code = '1000' $$,
  '23514', null, 'negative amounts are rejected');

select throws_ok(
  $$ insert into public.journal_lines (journal_id, business_id, account_id, debit_kobo, credit_kobo)
     select 'a0000000-0000-0000-0000-000000000002', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', id, 0, 0
     from public.accounts where business_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' and code = '1000' $$,
  '23514', null, 'a zero-amount line is rejected');

-- ---------------------------------------------------------------------------
-- IMMUTABILITY of posted journal J1
-- ---------------------------------------------------------------------------
select throws_ilike(
  $$ update public.journals set memo = 'edited' where id = 'a0000000-0000-0000-0000-000000000001' $$,
  '%immutable%', 'posted journal cannot be edited');

select throws_ilike(
  $$ update public.journals set status = 'draft' where id = 'a0000000-0000-0000-0000-000000000001' $$,
  '%immutable%', 'posted journal cannot go back to draft');

select throws_ilike(
  $$ delete from public.journals where id = 'a0000000-0000-0000-0000-000000000001' $$,
  '%immutable%', 'posted journal cannot be deleted');

select throws_ilike(
  $$ insert into public.journal_lines (journal_id, business_id, account_id, debit_kobo, credit_kobo)
     select 'a0000000-0000-0000-0000-000000000001', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', id, 100, 0
     from public.accounts where business_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' and code = '1000' $$,
  '%immutable%', 'lines cannot be added to a posted journal');

select throws_ilike(
  $$ update public.journal_lines set debit_kobo = debit_kobo + 1
     where journal_id = 'a0000000-0000-0000-0000-000000000001' and debit_kobo > 0 $$,
  '%immutable%', 'lines of a posted journal cannot be updated');

select throws_ilike(
  $$ delete from public.journal_lines where journal_id = 'a0000000-0000-0000-0000-000000000001' $$,
  '%immutable%', 'lines of a posted journal cannot be deleted');

-- Even the database owner cannot edit posted journals
reset role;
select throws_ilike(
  $$ update public.journals set memo = 'edited by superuser' where id = 'a0000000-0000-0000-0000-000000000001' $$,
  '%immutable%', 'immutability also applies to the postgres role');

-- ---------------------------------------------------------------------------
-- REVERSALS (back to accountant)
-- ---------------------------------------------------------------------------
do $$ begin
  perform set_config('request.jwt.claims', '{"sub":"22222222-2222-2222-2222-222222222222","role":"authenticated"}', true);
  perform set_config('request.jwt.claim.sub', '22222222-2222-2222-2222-222222222222', true);
end $$;
set local role authenticated;

select lives_ok(
  $$ select public.reverse_journal('a0000000-0000-0000-0000-000000000001') $$,
  'posted journal can be reversed');

select is(
  (select status from public.journals where reverses_journal_id = 'a0000000-0000-0000-0000-000000000001'),
  'posted', 'reversal journal is posted and linked to the original');

select is(
  (select sum(l.credit_kobo) from public.journal_lines l
     join public.journals j on j.id = l.journal_id
     join public.accounts a on a.id = l.account_id
    where j.reverses_journal_id = 'a0000000-0000-0000-0000-000000000001' and a.code = '1000'),
  100000::numeric, 'reversal credits cash by the original debit');

select is(
  (select sum(l.debit_kobo) from public.journal_lines l
     join public.journals j on j.id = l.journal_id
     join public.accounts a on a.id = l.account_id
    where j.reverses_journal_id = 'a0000000-0000-0000-0000-000000000001' and a.code = '4000'),
  100000::numeric, 'reversal debits sales by the original credit');

select is(
  (select coalesce(sum(l.debit_kobo), 0) - coalesce(sum(l.credit_kobo), 0)
     from public.journal_lines l join public.journals j on j.id = l.journal_id
    where j.business_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' and j.status = 'posted'),
  0::numeric, 'all posted lines in the business net to zero');

select throws_ilike(
  $$ select public.reverse_journal('a0000000-0000-0000-0000-000000000001') $$,
  '%already reversed%', 'a journal cannot be reversed twice');

select throws_ilike(
  $$ select public.reverse_journal('a0000000-0000-0000-0000-000000000002') $$,
  '%only posted%', 'a draft journal cannot be reversed');

-- ---------------------------------------------------------------------------
-- RLS ISOLATION: owner of business B looking at business A
-- ---------------------------------------------------------------------------
reset role;
do $$ begin
  perform set_config('request.jwt.claims', '{"sub":"44444444-4444-4444-4444-444444444444","role":"authenticated"}', true);
  perform set_config('request.jwt.claim.sub', '44444444-4444-4444-4444-444444444444', true);
end $$;
set local role authenticated;

select is((select count(*) from public.journals where business_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'),
  0::bigint, 'outsider sees no journals of business A');
select is((select count(*) from public.accounts where business_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'),
  0::bigint, 'outsider sees no accounts of business A');
select is((select count(*) from public.journal_lines where business_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'),
  0::bigint, 'outsider sees no journal lines of business A');

select throws_ok(
  $$ insert into public.journals (business_id, entry_date, memo)
     values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', current_date, 'intrusion') $$,
  '42501', null, 'outsider cannot create a journal in business A');

select throws_ok(
  $$ insert into public.accounts (business_id, code, name, type)
     values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '9999', 'Intrusion', 'asset') $$,
  '42501', null, 'outsider cannot create an account in business A');

select throws_ilike(
  $$ select public.post_journal('a0000000-0000-0000-0000-000000000002') $$,
  '%not found%', 'outsider cannot post a journal of business A');

select throws_ilike(
  $$ select public.reverse_journal('a0000000-0000-0000-0000-000000000001') $$,
  '%not found%', 'outsider cannot reverse a journal of business A');

select ok((select count(*) from public.accounts where business_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb') > 0,
  'owner of B sees B''s own chart of accounts');

select lives_ok(
  $$ insert into public.journals (business_id, entry_date, memo)
     values ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', current_date, 'B own journal') $$,
  'owner of B can create a journal in B');

-- ---------------------------------------------------------------------------
-- ROLES: staff of A can read but not write accounting records (2a)
-- ---------------------------------------------------------------------------
reset role;
do $$ begin
  perform set_config('request.jwt.claims', '{"sub":"33333333-3333-3333-3333-333333333333","role":"authenticated"}', true);
  perform set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true);
end $$;
set local role authenticated;

select ok((select count(*) from public.journals where business_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa') >= 1,
  'staff can read journals of their own business');

select throws_ok(
  $$ insert into public.journals (business_id, entry_date, memo)
     values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', current_date, 'staff write') $$,
  '42501', null, 'staff cannot create journals');

select throws_ok(
  $$ insert into public.accounts (business_id, code, name, type)
     values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '9998', 'Staff account', 'asset') $$,
  '42501', null, 'staff cannot create accounts');

-- ---------------------------------------------------------------------------
-- ANON: no access at all
-- ---------------------------------------------------------------------------
reset role;
do $$ begin
  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.jwt.claim.sub', '', true);
end $$;
set local role anon;

select throws_ok($$ select * from public.accounts $$, '42501', null, 'anon cannot read accounts');
select throws_ok($$ select * from public.journals $$, '42501', null, 'anon cannot read journals');

reset role;
select * from finish();
rollback;
