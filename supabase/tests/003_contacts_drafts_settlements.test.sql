-- Wizple Phase 2, Batch 2b: contacts, transaction drafts, settlements (tests first).
-- Expected: these FAIL until 003_contacts_drafts_settlements.sql is added.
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

insert into public.contacts (id, business_id, name, is_customer, is_supplier) values
  ('c0000000-0000-0000-0000-000000000001', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'Mama Ngozi (customer)', true, false),
  ('c0000000-0000-0000-0000-000000000002', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'Alhaji Bello (supplier)', false, true),
  ('c0000000-0000-0000-0000-00000000000b', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'B Customer', true, false);

-- Test-only helpers (rolled back at the end)
create function public.t_acct(p_biz uuid, p_code text) returns uuid
language sql stable security definer set search_path = public as $$
  select id from public.accounts where business_id = p_biz and code = p_code
$$;
grant execute on function public.t_acct(uuid, text) to public;

create function public.t_line(p_draft uuid, p_code text, p_side text) returns bigint
language sql stable security definer set search_path = public as $$
  select coalesce(sum(case when p_side = 'dr' then l.debit_kobo else l.credit_kobo end), 0)::bigint
  from public.transaction_drafts d
  join public.journal_lines l on l.journal_id = d.journal_id
  join public.accounts a on a.id = l.account_id
  where d.id = p_draft and a.code = p_code
$$;
grant execute on function public.t_line(uuid, text, text) to public;

-- ---------------------------------------------------------------------------
-- STRUCTURE (as postgres)
-- ---------------------------------------------------------------------------
select has_table('public', 'contacts', 'contacts table exists');
select has_table('public', 'transaction_drafts', 'transaction_drafts table exists');
select has_table('public', 'settlements', 'settlements table exists');

select ok(
  (select bool_and(c.relrowsecurity)
   from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public' and c.relname in ('contacts', 'transaction_drafts', 'settlements')),
  'RLS is enabled on all three tables');

select col_type_is('public', 'transaction_drafts', 'amount_kobo', 'bigint', 'draft amount is integer kobo');
select col_type_is('public', 'transaction_drafts', 'vat_kobo', 'bigint', 'draft VAT is integer kobo');
select col_type_is('public', 'settlements', 'amount_kobo', 'bigint', 'settlement amount is integer kobo');

select throws_ok(
  $$ insert into public.contacts (business_id, name, is_customer, is_supplier)
     values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'Nobody', false, false) $$,
  '23514', null, 'a contact must be a customer or a supplier');

select throws_ok(
  $$ insert into public.transaction_drafts (business_id, kind, amount_kobo)
     values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'sale', 0) $$,
  '23514', null, 'a zero-amount draft is rejected');

select throws_ok(
  $$ insert into public.transaction_drafts (business_id, kind, amount_kobo, vat_kobo)
     values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'sale', 1000, 1000) $$,
  '23514', null, 'VAT must be smaller than the total');

select throws_ok(
  $$ insert into public.transaction_drafts (business_id, kind, amount_kobo, vat_kobo)
     values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'payment_received', 1000, 100) $$,
  '23514', null, 'payments cannot carry VAT');

select throws_ok(
  $$ insert into public.transaction_drafts (business_id, kind, amount_kobo, contact_id)
     values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'sale', 1000, 'c0000000-0000-0000-0000-00000000000b') $$,
  '23503', null, 'a draft cannot use a contact from another business');

-- ---------------------------------------------------------------------------
-- STAFF of A: captures drafts but cannot confirm
-- ---------------------------------------------------------------------------
reset role;
do $$ begin
  perform set_config('request.jwt.claims', '{"sub":"33333333-3333-3333-3333-333333333333","role":"authenticated"}', true);
  perform set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true);
end $$;
set local role authenticated;

select lives_ok(
  $$ insert into public.transaction_drafts
       (id, business_id, kind, entry_date, amount_kobo, vat_kobo, category_account_id, money_account_id, memo, source)
     values ('d0000000-0000-0000-0000-000000000001', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'sale', current_date,
             107500, 7500, public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '4000'),
             public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '1000'), 'Cash sale', 'telegram') $$,
  'staff can capture a pending draft');

select lives_ok(
  $$ update public.transaction_drafts set memo = 'Cash sale (edited by staff)'
     where id = 'd0000000-0000-0000-0000-000000000001' $$,
  'staff can edit their own pending draft');

select lives_ok(
  $$ insert into public.transaction_drafts (id, business_id, kind, amount_kobo)
     values ('d0000000-0000-0000-0000-00000000000f', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'expense', 5000) $$,
  'staff can capture a rough draft');

select lives_ok(
  $$ delete from public.transaction_drafts where id = 'd0000000-0000-0000-0000-00000000000f' $$,
  'staff can delete their own pending draft');

select lives_ok(
  $$ insert into public.contacts (id, business_id, name, is_customer)
     values ('c0000000-0000-0000-0000-0000000000a5', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'Walk-in customer', true) $$,
  'staff can add a contact');

select throws_ilike(
  $$ insert into public.transaction_drafts (business_id, kind, amount_kobo, status)
     values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'sale', 1000, 'confirmed') $$,
  '%pending%', 'drafts can only be created as pending');

select throws_ilike(
  $$ select public.confirm_draft('d0000000-0000-0000-0000-000000000001') $$,
  '%only owners%', 'staff cannot confirm drafts');

-- ---------------------------------------------------------------------------
-- ACCOUNTANT of A: confirm, validation, immutability
-- ---------------------------------------------------------------------------
reset role;
do $$ begin
  perform set_config('request.jwt.claims', '{"sub":"22222222-2222-2222-2222-222222222222","role":"authenticated"}', true);
  perform set_config('request.jwt.claim.sub', '22222222-2222-2222-2222-222222222222', true);
end $$;
set local role authenticated;

-- D1: cash sale 1,075.00 naira (incl. 75.00 VAT) captured by staff
select lives_ok(
  $$ select public.confirm_draft('d0000000-0000-0000-0000-000000000001') $$,
  'accountant can confirm the staff draft');
select is((select status from public.transaction_drafts where id = 'd0000000-0000-0000-0000-000000000001'),
  'confirmed', 'draft is confirmed');
select is(public.t_line('d0000000-0000-0000-0000-000000000001', '1000', 'dr'), 107500::bigint, 'cash debited in full');
select is(public.t_line('d0000000-0000-0000-0000-000000000001', '4000', 'cr'), 100000::bigint, 'sales credited net of VAT');
select is(public.t_line('d0000000-0000-0000-0000-000000000001', '2100', 'cr'), 7500::bigint, 'VAT payable credited');

select throws_ilike(
  $$ select public.confirm_draft('d0000000-0000-0000-0000-000000000001') $$,
  '%only pending%', 'a draft cannot be confirmed twice');

select throws_ilike(
  $$ update public.transaction_drafts set memo = 'tampered' where id = 'd0000000-0000-0000-0000-000000000001' $$,
  '%immutable%', 'confirmed draft cannot be edited');

select throws_ilike(
  $$ delete from public.transaction_drafts where id = 'd0000000-0000-0000-0000-000000000001' $$,
  '%only pending%', 'confirmed draft cannot be deleted');

-- D2: credit sale 1,075.00 naira to Mama Ngozi
select lives_ok(
  $$ insert into public.transaction_drafts
       (id, business_id, kind, amount_kobo, vat_kobo, on_credit, contact_id, category_account_id, memo)
     values ('d0000000-0000-0000-0000-000000000002', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'sale', 107500, 7500, true,
             'c0000000-0000-0000-0000-000000000001', public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '4000'), 'Credit sale') $$,
  'credit sale draft created');
select lives_ok($$ select public.confirm_draft('d0000000-0000-0000-0000-000000000002') $$, 'credit sale confirms');
select is(public.t_line('d0000000-0000-0000-0000-000000000002', '1100', 'dr'), 107500::bigint, 'receivable debited');

-- Validation at confirm time
select lives_ok(
  $$ insert into public.transaction_drafts (id, business_id, kind, amount_kobo, money_account_id, memo)
     values ('d0000000-0000-0000-0000-000000000003', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'sale', 5000,
             public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '1000'), 'No category yet') $$,
  'an incomplete pending draft can be saved');
select throws_ilike($$ select public.confirm_draft('d0000000-0000-0000-0000-000000000003') $$,
  '%category%', 'incomplete draft cannot be confirmed');

select lives_ok(
  $$ insert into public.transaction_drafts (id, business_id, kind, amount_kobo, category_account_id, money_account_id)
     values ('d0000000-0000-0000-0000-000000000004', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'sale', 5000,
             public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '6000'),
             public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '1000')) $$,
  'draft with a wrong category type can be saved');
select throws_ilike($$ select public.confirm_draft('d0000000-0000-0000-0000-000000000004') $$,
  '%income%', 'a sale must use an income account');

select lives_ok(
  $$ insert into public.transaction_drafts (id, business_id, kind, amount_kobo, on_credit, category_account_id, memo)
     values ('d0000000-0000-0000-0000-000000000005', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'sale', 5000, true,
             public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '4000'), 'Credit sale, no contact') $$,
  'credit draft without a contact can be saved');
select throws_ilike($$ select public.confirm_draft('d0000000-0000-0000-0000-000000000005') $$,
  '%contact%', 'a credit sale needs a contact');

-- D6: cash purchase 537.50 naira (incl. 37.50 VAT)
select lives_ok(
  $$ insert into public.transaction_drafts
       (id, business_id, kind, amount_kobo, vat_kobo, category_account_id, money_account_id)
     values ('d0000000-0000-0000-0000-000000000006', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'purchase', 53750, 3750,
             public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '5000'),
             public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '1000')) $$,
  'cash purchase draft created');
select lives_ok($$ select public.confirm_draft('d0000000-0000-0000-0000-000000000006') $$, 'cash purchase confirms');
select is(public.t_line('d0000000-0000-0000-0000-000000000006', '5000', 'dr'), 50000::bigint, 'cost of goods debited net');
select is(public.t_line('d0000000-0000-0000-0000-000000000006', '1300', 'dr'), 3750::bigint, 'input VAT debited');
select is(public.t_line('d0000000-0000-0000-0000-000000000006', '1000', 'cr'), 53750::bigint, 'cash credited in full');

-- Payments and a credit sale to settle against
select lives_ok(
  $$ insert into public.transaction_drafts (id, business_id, kind, amount_kobo, contact_id, money_account_id, memo)
     values ('d0000000-0000-0000-0000-000000000007', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'payment_received', 60000,
             'c0000000-0000-0000-0000-000000000001', public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '1000'), 'Part payment'),
            ('d0000000-0000-0000-0000-000000000008', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'payment_received', 100000,
             'c0000000-0000-0000-0000-000000000001', public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '1000'), 'Bigger payment') $$,
  'payment drafts created');
select lives_ok($$ select public.confirm_draft('d0000000-0000-0000-0000-000000000007') $$, 'payment 7 confirms');
select lives_ok($$ select public.confirm_draft('d0000000-0000-0000-0000-000000000008') $$, 'payment 8 confirms');
select is(public.t_line('d0000000-0000-0000-0000-000000000007', '1000', 'dr'), 60000::bigint, 'payment debits cash');
select is(public.t_line('d0000000-0000-0000-0000-000000000007', '1100', 'cr'), 60000::bigint, 'payment credits receivables');

select lives_ok(
  $$ insert into public.transaction_drafts
       (id, business_id, kind, amount_kobo, on_credit, contact_id, category_account_id, memo)
     values ('d0000000-0000-0000-0000-000000000009', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'sale', 200000, true,
             'c0000000-0000-0000-0000-000000000001', public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '4000'), 'Large credit sale') $$,
  'second credit sale draft created');
select lives_ok($$ select public.confirm_draft('d0000000-0000-0000-0000-000000000009') $$, 'second credit sale confirms');

select lives_ok(
  $$ insert into public.transaction_drafts (id, business_id, kind, amount_kobo, contact_id, money_account_id)
     values ('d0000000-0000-0000-0000-000000000010', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'payment_made', 10000,
             'c0000000-0000-0000-0000-000000000002', public.t_acct('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '1000')) $$,
  'supplier payment draft created');
select lives_ok($$ select public.confirm_draft('d0000000-0000-0000-0000-000000000010') $$, 'supplier payment confirms');
select is(public.t_line('d0000000-0000-0000-0000-000000000010', '2000', 'dr'), 10000::bigint, 'supplier payment debits payables');

-- ---------------------------------------------------------------------------
-- SETTLEMENTS
-- ---------------------------------------------------------------------------
select lives_ok(
  $$ insert into public.settlements (business_id, invoice_draft_id, payment_draft_id, amount_kobo)
     values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'd0000000-0000-0000-0000-000000000002', 'd0000000-0000-0000-0000-000000000007', 60000) $$,
  'payment 7 part-settles invoice 2');

select throws_ilike(
  $$ insert into public.settlements (business_id, invoice_draft_id, payment_draft_id, amount_kobo)
     values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'd0000000-0000-0000-0000-000000000002', 'd0000000-0000-0000-0000-000000000008', 50000) $$,
  '%invoice balance%', 'cannot settle more than the invoice still owes (47,500 left)');

select lives_ok(
  $$ insert into public.settlements (business_id, invoice_draft_id, payment_draft_id, amount_kobo)
     values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'd0000000-0000-0000-0000-000000000002', 'd0000000-0000-0000-0000-000000000008', 47500) $$,
  'exact remaining balance can be settled');

select is((select outstanding_kobo from public.draft_balances where draft_id = 'd0000000-0000-0000-0000-000000000002'),
  0::bigint, 'invoice 2 is fully settled');
select is((select outstanding_kobo from public.draft_balances where draft_id = 'd0000000-0000-0000-0000-000000000008'),
  52500::bigint, 'payment 8 has 52,500 kobo left to allocate');

select throws_ilike(
  $$ insert into public.settlements (business_id, invoice_draft_id, payment_draft_id, amount_kobo)
     values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'd0000000-0000-0000-0000-000000000009', 'd0000000-0000-0000-0000-000000000008', 60000) $$,
  '%unallocated payment%', 'cannot allocate more than the payment holds');

select throws_ilike(
  $$ insert into public.settlements (business_id, invoice_draft_id, payment_draft_id, amount_kobo)
     values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'd0000000-0000-0000-0000-000000000009', 'd0000000-0000-0000-0000-000000000010', 1000) $$,
  '%does not match%', 'a supplier payment cannot settle a customer invoice');

select throws_ilike(
  $$ insert into public.settlements (business_id, invoice_draft_id, payment_draft_id, amount_kobo)
     values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'd0000000-0000-0000-0000-000000000001', 'd0000000-0000-0000-0000-000000000008', 1000) $$,
  '%credit%', 'a cash sale cannot be settled');

-- Voiding
select throws_ilike(
  $$ select public.void_draft('d0000000-0000-0000-0000-000000000007') $$,
  '%settlements%', 'a draft with settlements cannot be voided');

select lives_ok(
  $$ delete from public.settlements
     where invoice_draft_id = 'd0000000-0000-0000-0000-000000000002'
       and payment_draft_id = 'd0000000-0000-0000-0000-000000000007' $$,
  'a settlement can be removed');

select lives_ok($$ select public.void_draft('d0000000-0000-0000-0000-000000000007') $$, 'unsettled payment can be voided');
select is((select status from public.transaction_drafts where id = 'd0000000-0000-0000-0000-000000000007'),
  'voided', 'draft is voided');
select is(
  (select count(*) from public.journals
    where reverses_journal_id = (select journal_id from public.transaction_drafts where id = 'd0000000-0000-0000-0000-000000000007')),
  1::bigint, 'voiding posted a reversal journal');
select throws_ilike(
  $$ update public.transaction_drafts set memo = 'tampered' where id = 'd0000000-0000-0000-0000-000000000007' $$,
  '%immutable%', 'voided draft cannot be edited');

-- ---------------------------------------------------------------------------
-- STAFF again: cannot touch others' drafts or create settlements
-- ---------------------------------------------------------------------------
reset role;
do $$ begin
  perform set_config('request.jwt.claims', '{"sub":"33333333-3333-3333-3333-333333333333","role":"authenticated"}', true);
  perform set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true);
end $$;
set local role authenticated;

select lives_ok(
  $$ update public.transaction_drafts set memo = 'staff hack' where id = 'd0000000-0000-0000-0000-000000000005' $$,
  'staff update of another person''s draft runs without error');
select is((select memo from public.transaction_drafts where id = 'd0000000-0000-0000-0000-000000000005'),
  'Credit sale, no contact', 'but it changed nothing');

select throws_ok(
  $$ insert into public.settlements (business_id, invoice_draft_id, payment_draft_id, amount_kobo)
     values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'd0000000-0000-0000-0000-000000000009', 'd0000000-0000-0000-0000-000000000008', 1000) $$,
  '42501', null, 'staff cannot create settlements');

-- ---------------------------------------------------------------------------
-- RLS ISOLATION: owner of B looking at A
-- ---------------------------------------------------------------------------
reset role;
do $$ begin
  perform set_config('request.jwt.claims', '{"sub":"44444444-4444-4444-4444-444444444444","role":"authenticated"}', true);
  perform set_config('request.jwt.claim.sub', '44444444-4444-4444-4444-444444444444', true);
end $$;
set local role authenticated;

select is((select count(*) from public.contacts where business_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'),
  0::bigint, 'outsider sees no contacts of A');
select is((select count(*) from public.transaction_drafts where business_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'),
  0::bigint, 'outsider sees no drafts of A');
select is((select count(*) from public.settlements where business_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'),
  0::bigint, 'outsider sees no settlements of A');
select is((select count(*) from public.draft_balances where business_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'),
  0::bigint, 'outsider sees no balances of A');

select throws_ok(
  $$ insert into public.transaction_drafts (business_id, kind, amount_kobo)
     values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'sale', 1000) $$,
  '42501', null, 'outsider cannot create a draft in A');
select throws_ok(
  $$ insert into public.contacts (business_id, name, is_customer)
     values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'Intruder', true) $$,
  '42501', null, 'outsider cannot create a contact in A');
select throws_ilike(
  $$ select public.confirm_draft('d0000000-0000-0000-0000-000000000005') $$,
  '%not found%', 'outsider cannot confirm a draft of A');

select lives_ok(
  $$ insert into public.contacts (business_id, name, is_customer)
     values ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'B walk-in', true) $$,
  'owner of B can create contacts in B');
select lives_ok(
  $$ insert into public.transaction_drafts (business_id, kind, amount_kobo)
     values ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'sale', 1000) $$,
  'owner of B can create drafts in B');

-- ---------------------------------------------------------------------------
-- ANON: no access
-- ---------------------------------------------------------------------------
reset role;
do $$ begin
  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.jwt.claim.sub', '', true);
end $$;
set local role anon;

select throws_ok($$ select * from public.contacts $$, '42501', null, 'anon cannot read contacts');
select throws_ok($$ select * from public.transaction_drafts $$, '42501', null, 'anon cannot read drafts');
select throws_ok($$ select * from public.draft_balances $$, '42501', null, 'anon cannot read balances');

reset role;
select * from finish();
rollback;
