-- Wizple Phase 2, Batch 2c: reporting functions (tests first).
-- Expected: these FAIL until 004_reporting.sql is added.
begin;

create extension if not exists pgtap with schema extensions;
select * from no_plan();

-- ---------------------------------------------------------------------------
-- SETUP (runs as postgres)
-- ---------------------------------------------------------------------------
insert into auth.users (id, email) values
  ('11111111-1111-1111-1111-111111111111', 'owner-a@test.local'),
  ('22222222-2222-2222-2222-222222222222', 'accountant-a@test.local'),
  ('33333333-3333-3333-3333-333333333333', 'staff-a@test.local'),
  ('44444444-4444-4444-4444-444444444444', 'owner-b@test.local');

insert into public.businesses (id, name, created_by) values
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'Test Business A', '11111111-1111-1111-1111-111111111111'),
  ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'Test Business B', '44444444-4444-4444-4444-444444444444');

insert into public.business_members (business_id, user_id, role, status) values
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '11111111-1111-1111-1111-111111111111', 'owner', 'active'),
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '22222222-2222-2222-2222-222222222222', 'accountant', 'active'),
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '33333333-3333-3333-3333-333333333333', 'staff', 'active'),
  ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', '44444444-4444-4444-4444-444444444444', 'owner', 'active')
on conflict do nothing;

-- Test-only helper (rolled back at the end)
create function public.t_acct(p_biz uuid, p_code text) returns uuid
language sql stable security definer set search_path = public as $$
  select id from public.accounts where business_id = p_biz and code = p_code
$$;
grant execute on function public.t_acct(uuid, text) to public;

-- An UNPOSTED journal in A. It must never show up in any report.
insert into public.journals (id, business_id, entry_date, memo) values
  ('f0000000-0000-0000-0000-000000000001', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
   '2026-01-05', 'Unposted journal (must never appear in reports)');
insert into public.journal_lines (journal_id, business_id, account_id, debit_kobo, credit_kobo) values
  ('f0000000-0000-0000-0000-000000000001', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
   public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '1000'), 77700, 0),
  ('f0000000-0000-0000-0000-000000000001', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
   public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '4000'), 0, 77700);

-- ---------------------------------------------------------------------------
-- STRUCTURE (as postgres)
-- ---------------------------------------------------------------------------
select has_function('public', 'trial_balance', array['uuid', 'date'], 'trial_balance(uuid, date) exists');
select has_function('public', 'account_ledger', array['uuid', 'uuid', 'date', 'date'],
  'account_ledger(uuid, uuid, date, date) exists');

select ok(
  coalesce((select bool_and(not p.prosecdef)
              from pg_proc p join pg_namespace n on n.oid = p.pronamespace
             where n.nspname = 'public' and p.proname = 'trial_balance'), false),
  'trial_balance is security invoker (RLS applies to the caller)');
select ok(
  coalesce((select bool_and(not p.prosecdef)
              from pg_proc p join pg_namespace n on n.oid = p.pronamespace
             where n.nspname = 'public' and p.proname = 'account_ledger'), false),
  'account_ledger is security invoker (RLS applies to the caller)');

-- ---------------------------------------------------------------------------
-- ACCOUNTANT of A: post real transactions through the real flow
-- ---------------------------------------------------------------------------
reset role;
do $$ begin
  perform set_config('request.jwt.claims', '{"sub":"22222222-2222-2222-2222-222222222222","role":"authenticated"}', true);
  perform set_config('request.jwt.claim.sub', '22222222-2222-2222-2222-222222222222', true);
end $$;
set local role authenticated;

select is((select count(*) from public.trial_balance('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa')),
  0::bigint, 'a business with no posted journals has an empty trial balance');

select is((select count(*) from public.journals
            where business_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' and status = 'draft'),
  1::bigint, 'sanity: one unposted journal exists in A');

-- T1 (10 Jan): cash sale 1,075.00 naira incl. 75.00 VAT
select lives_ok(
  $$ insert into public.transaction_drafts
       (id, business_id, kind, entry_date, amount_kobo, vat_kobo, category_account_id, money_account_id, memo)
     values ('e0000000-0000-0000-0000-000000000001', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'sale', date '2026-01-10',
             107500, 7500, public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '4000'),
             public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '1000'), 'Cash sale Jan') $$,
  'T1 draft created');
select lives_ok($$ select public.confirm_draft('e0000000-0000-0000-0000-000000000001') $$, 'T1 confirmed');

-- A trial balance cut off at 31 Jan sees only T1
select results_eq(
  $$ select code, debit_kobo, credit_kobo, balance_kobo
       from public.trial_balance('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', date '2026-01-31') order by code $$,
  $$ values ('1000'::text, 107500::bigint, 0::bigint, 107500::bigint),
            ('2100'::text, 0::bigint, 7500::bigint, -7500::bigint),
            ('4000'::text, 0::bigint, 100000::bigint, -100000::bigint) $$,
  'trial balance after the sale: cash, VAT payable and sales, unposted journal ignored');

select is((select name from public.trial_balance('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', date '2026-01-31') where code = '2100'),
  'VAT Payable'::text, 'rows carry the account name');
select is((select type from public.trial_balance('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', date '2026-01-31') where code = '2100'),
  'liability'::text, 'rows carry the account type');

-- T2 (15 Feb): cash purchase 537.50 naira incl. 37.50 input VAT
select lives_ok(
  $$ insert into public.transaction_drafts
       (id, business_id, kind, entry_date, amount_kobo, vat_kobo, category_account_id, money_account_id, memo)
     values ('e0000000-0000-0000-0000-000000000002', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'purchase', date '2026-02-15',
             53750, 3750, public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '5000'),
             public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '1000'), 'Stock purchase Feb') $$,
  'T2 draft created');
select lives_ok($$ select public.confirm_draft('e0000000-0000-0000-0000-000000000002') $$, 'T2 confirmed');

select results_eq(
  $$ select code, debit_kobo, credit_kobo, balance_kobo
       from public.trial_balance('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', date '2026-02-28') order by code $$,
  $$ values ('1000'::text, 107500::bigint, 53750::bigint, 53750::bigint),
            ('1300'::text, 3750::bigint, 0::bigint, 3750::bigint),
            ('2100'::text, 0::bigint, 7500::bigint, -7500::bigint),
            ('4000'::text, 0::bigint, 100000::bigint, -100000::bigint),
            ('5000'::text, 50000::bigint, 0::bigint, 50000::bigint) $$,
  'trial balance at 28 Feb includes the purchase and input VAT but not later entries');

-- T3 (20 Mar): cash expense 200.00 naira, no VAT
select lives_ok(
  $$ insert into public.transaction_drafts
       (id, business_id, kind, entry_date, amount_kobo, category_account_id, money_account_id, memo)
     values ('e0000000-0000-0000-0000-000000000003', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'expense', date '2026-03-20',
             20000, public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '6000'),
             public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '1000'), 'Rent part payment') $$,
  'T3 draft created');
select lives_ok($$ select public.confirm_draft('e0000000-0000-0000-0000-000000000003') $$, 'T3 confirmed');

-- T4 (25 Mar): cash sale 300.00 naira, then voided on 26 Mar
select lives_ok(
  $$ insert into public.transaction_drafts
       (id, business_id, kind, entry_date, amount_kobo, category_account_id, money_account_id, memo)
     values ('e0000000-0000-0000-0000-000000000004', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'sale', date '2026-03-25',
             30000, public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '4000'),
             public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '1000'), 'Sale to be voided') $$,
  'T4 draft created');
select lives_ok($$ select public.confirm_draft('e0000000-0000-0000-0000-000000000004') $$, 'T4 confirmed');
select lives_ok($$ select public.void_draft('e0000000-0000-0000-0000-000000000004', date '2026-03-26') $$, 'T4 voided');

-- A pending draft has no journal and must not appear anywhere
select lives_ok(
  $$ insert into public.transaction_drafts
       (id, business_id, kind, entry_date, amount_kobo, category_account_id, money_account_id, memo)
     values ('e0000000-0000-0000-0000-000000000005', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'sale', date '2026-03-30',
             999999, public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '4000'),
             public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '1000'), 'Still pending') $$,
  'a pending draft is created and left unconfirmed');

-- Full trial balance. The voided sale and its reversal are both posted and net to zero.
select results_eq(
  $$ select code, debit_kobo, credit_kobo, balance_kobo
       from public.trial_balance('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', date '2026-12-31') order by code $$,
  $$ values ('1000'::text, 137500::bigint, 103750::bigint, 33750::bigint),
            ('1300'::text, 3750::bigint, 0::bigint, 3750::bigint),
            ('2100'::text, 0::bigint, 7500::bigint, -7500::bigint),
            ('4000'::text, 30000::bigint, 130000::bigint, -100000::bigint),
            ('5000'::text, 50000::bigint, 0::bigint, 50000::bigint),
            ('6000'::text, 20000::bigint, 0::bigint, 20000::bigint) $$,
  'full trial balance: voided sale nets to zero, pending draft and unposted journal ignored');

select is((select count(*) from public.trial_balance('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa')),
  6::bigint, 'default as-of date (today) includes all 2026 entries');

select is((select sum(debit_kobo)::bigint from public.trial_balance('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa')),
  241250::bigint, 'total debits are 241,250 kobo');
select is((select sum(credit_kobo)::bigint from public.trial_balance('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa')),
  241250::bigint, 'total credits equal total debits');
select is((select sum(balance_kobo)::bigint from public.trial_balance('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa')),
  0::bigint, 'signed balances always sum to zero');

-- Account ledger for cash (1000)
select results_eq(
  $$ select entry_date, debit_kobo, credit_kobo, running_balance_kobo
       from public.account_ledger('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
                                  public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '1000')) $$,
  $$ values (date '2026-01-10', 107500::bigint, 0::bigint, 107500::bigint),
            (date '2026-02-15', 0::bigint, 53750::bigint, 53750::bigint),
            (date '2026-03-20', 0::bigint, 20000::bigint, 33750::bigint),
            (date '2026-03-25', 30000::bigint, 0::bigint, 63750::bigint),
            (date '2026-03-26', 0::bigint, 30000::bigint, 33750::bigint) $$,
  'cash ledger lists posted lines in date order with a running balance');

select is((select memo from public.account_ledger('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
            public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '1000')) where entry_date = date '2026-01-10'),
  'Cash sale Jan'::text, 'ledger rows carry the journal memo');

select ok(
  (select journal_id from public.account_ledger('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
     public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '1000')) where entry_date = date '2026-01-10')
  = (select journal_id from public.transaction_drafts where id = 'e0000000-0000-0000-0000-000000000001'),
  'ledger rows point at the journal behind the draft');

-- Date filter: the running balance still includes everything before the start date
select results_eq(
  $$ select entry_date, running_balance_kobo
       from public.account_ledger('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
                                  public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '1000'),
                                  date '2026-03-01', date '2026-03-31') $$,
  $$ values (date '2026-03-20', 33750::bigint),
            (date '2026-03-25', 63750::bigint),
            (date '2026-03-26', 33750::bigint) $$,
  'filtered ledger keeps the opening balance (53,750) in its running balance');

select results_eq(
  $$ select entry_date, running_balance_kobo
       from public.account_ledger('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
                                  public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '1000'),
                                  null, date '2026-02-28') $$,
  $$ values (date '2026-01-10', 107500::bigint),
            (date '2026-02-15', 53750::bigint) $$,
  'ledger with only an end date stops there');

select is((select running_balance_kobo
             from public.account_ledger('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
                                        public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '4000'))
            where entry_date = date '2026-03-26'),
  -100000::bigint, 'credit-side accounts show a negative running balance (debits minus credits)');

select is((select count(*) from public.account_ledger('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
            public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '1100'))),
  0::bigint, 'an account with no posted lines has an empty ledger');

-- ---------------------------------------------------------------------------
-- STAFF of A: can read the reports
-- ---------------------------------------------------------------------------
reset role;
do $$ begin
  perform set_config('request.jwt.claims', '{"sub":"33333333-3333-3333-3333-333333333333","role":"authenticated"}', true);
  perform set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true);
end $$;
set local role authenticated;

select is((select count(*) from public.trial_balance('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa')),
  6::bigint, 'staff can read the trial balance');
select is((select count(*) from public.account_ledger('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
            public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '1000'))),
  5::bigint, 'staff can read the ledger');
select is((select count(*) from public.trial_balance('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb')),
  0::bigint, 'staff of A sees nothing for business B');

-- ---------------------------------------------------------------------------
-- OWNER of B: own numbers only, nothing from A
-- ---------------------------------------------------------------------------
reset role;
do $$ begin
  perform set_config('request.jwt.claims', '{"sub":"44444444-4444-4444-4444-444444444444","role":"authenticated"}', true);
  perform set_config('request.jwt.claim.sub', '44444444-4444-4444-4444-444444444444', true);
end $$;
set local role authenticated;

select lives_ok(
  $$ insert into public.transaction_drafts
       (id, business_id, kind, entry_date, amount_kobo, category_account_id, money_account_id, memo)
     values ('e0000000-0000-0000-0000-0000000000b1', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'sale', date '2026-02-01',
             5000, public.t_acct('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', '4000'),
             public.t_acct('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', '1000'), 'B cash sale') $$,
  'owner of B creates a draft');
select lives_ok($$ select public.confirm_draft('e0000000-0000-0000-0000-0000000000b1') $$, 'owner of B confirms it');

select results_eq(
  $$ select code, debit_kobo, credit_kobo, balance_kobo
       from public.trial_balance('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb') order by code $$,
  $$ values ('1000'::text, 5000::bigint, 0::bigint, 5000::bigint),
            ('4000'::text, 0::bigint, 5000::bigint, -5000::bigint) $$,
  'B sees only its own trial balance');

select is((select count(*) from public.trial_balance('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa')),
  0::bigint, 'owner of B sees no trial balance rows for A');
select is((select count(*) from public.account_ledger('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
            public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '1000'))),
  0::bigint, 'owner of B sees no ledger rows for A');
select is((select count(*) from public.account_ledger('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb',
            public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '1000'))),
  0::bigint, 'asking for another business''s account under your own business returns nothing');

-- ---------------------------------------------------------------------------
-- ANON: no access
-- ---------------------------------------------------------------------------
reset role;
do $$ begin
  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.jwt.claim.sub', '', true);
end $$;
set local role anon;

select throws_ok(
  $$ select * from public.trial_balance('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa') $$,
  '42501', null, 'anon cannot run trial_balance');
select throws_ok(
  $$ select * from public.account_ledger('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa') $$,
  '42501', null, 'anon cannot run account_ledger');

reset role;
select * from finish();
rollback;
