-- Wizple Phase 2, Batch 2a: accounting core
-- Chart of accounts, journals, journal lines (integer kobo), posting, reversals, RLS.
-- Assumes: public.businesses(id), public.business_members(business_id, user_id, role, status)
-- with role values owner / administrator / accountant / staff and status 'active'
-- meaning a live membership.
-- Additive only: creates new objects, changes nothing that already exists.

-- ---------------------------------------------------------------------------
-- 1. Role helpers (security definer so they work inside RLS policies)
-- ---------------------------------------------------------------------------
create or replace function public.acct_role(p_business_id uuid)
returns text
language sql stable security definer
set search_path = public
as $$
  select bm.role::text
  from public.business_members bm
  where bm.business_id = p_business_id
    and bm.user_id = auth.uid()
    and bm.status = 'active'
  limit 1;
$$;

create or replace function public.acct_can_write(p_business_id uuid)
returns boolean
language sql stable security definer
set search_path = public
as $$
  select coalesce(public.acct_role(p_business_id) in ('owner', 'administrator', 'accountant'), false);
$$;

revoke all on function public.acct_role(uuid) from public, anon;
revoke all on function public.acct_can_write(uuid) from public, anon;
grant execute on function public.acct_role(uuid) to authenticated;
grant execute on function public.acct_can_write(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- 2. Tables
-- ---------------------------------------------------------------------------
create table public.accounts (
  id          uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id) on delete cascade,
  code        text not null check (code ~ '^[0-9]{4,6}$'),
  name        text not null check (length(btrim(name)) > 0),
  type        text not null check (type in ('asset', 'liability', 'equity', 'income', 'expense')),
  is_system   boolean not null default false,
  is_active   boolean not null default true,
  created_at  timestamptz not null default now(),
  unique (business_id, code),
  unique (id, business_id)
);

create table public.journals (
  id                  uuid primary key default gen_random_uuid(),
  business_id         uuid not null references public.businesses(id) on delete cascade,
  entry_date          date not null,
  memo                text,
  status              text not null default 'draft' check (status in ('draft', 'posted')),
  reverses_journal_id uuid,
  created_by          uuid default auth.uid(),
  posted_by           uuid,
  posted_at           timestamptz,
  created_at          timestamptz not null default now(),
  unique (id, business_id),
  foreign key (reverses_journal_id, business_id) references public.journals (id, business_id),
  check ((status = 'posted') = (posted_at is not null))
);

-- A journal can be reversed at most once
create unique index journals_one_reversal_idx
  on public.journals (reverses_journal_id) where reverses_journal_id is not null;
create index journals_business_date_idx on public.journals (business_id, entry_date);

create table public.journal_lines (
  id          uuid primary key default gen_random_uuid(),
  journal_id  uuid not null,
  business_id uuid not null,
  account_id  uuid not null,
  debit_kobo  bigint not null default 0 check (debit_kobo >= 0),
  credit_kobo bigint not null default 0 check (credit_kobo >= 0),
  description text,
  created_at  timestamptz not null default now(),
  -- exactly one side, and it must be positive
  check ((debit_kobo > 0) <> (credit_kobo > 0)),
  -- composite FKs guarantee journal, line and account all belong to the same business
  foreign key (journal_id, business_id) references public.journals (id, business_id) on delete cascade,
  foreign key (account_id, business_id) references public.accounts (id, business_id)
);

create index journal_lines_journal_idx on public.journal_lines (journal_id);
create index journal_lines_account_idx on public.journal_lines (account_id);

-- ---------------------------------------------------------------------------
-- 3. Triggers: balance check, immutability
-- ---------------------------------------------------------------------------
create or replace function public.journals_guard()
returns trigger
language plpgsql
set search_path = public
as $$
declare
  v_lines int;
  v_debit numeric;
  v_credit numeric;
begin
  if tg_op = 'INSERT' then
    if new.status <> 'draft' then
      raise exception 'journals must be created as draft and then posted';
    end if;
    return new;
  end if;

  if tg_op = 'DELETE' then
    if old.status = 'posted' then
      raise exception 'posted journals are immutable: cannot delete (use reverse_journal)';
    end if;
    return old;
  end if;

  -- UPDATE
  if old.status = 'posted' then
    raise exception 'posted journals are immutable: cannot change (use reverse_journal)';
  end if;
  if new.business_id <> old.business_id then
    raise exception 'a journal cannot be moved to another business';
  end if;

  if new.status = 'posted' then
    select count(*), coalesce(sum(debit_kobo), 0), coalesce(sum(credit_kobo), 0)
      into v_lines, v_debit, v_credit
      from public.journal_lines where journal_id = new.id;

    if v_lines < 2 then
      raise exception 'journal needs at least two lines to post';
    end if;
    if v_debit <> v_credit then
      raise exception 'journal is unbalanced: debits % kobo, credits % kobo', v_debit, v_credit;
    end if;

    new.posted_at := now();
    new.posted_by := auth.uid();
  end if;
  return new;
end;
$$;

create trigger journals_guard_trg
  before insert or update or delete on public.journals
  for each row execute function public.journals_guard();

-- security definer so the row lock below works whatever the caller's RLS rights;
-- the lock makes "add a line" and "post" safe against running at the same moment.
create or replace function public.journal_lines_guard()
returns trigger
language plpgsql security definer
set search_path = public
as $$
declare
  v_status text;
begin
  if tg_op = 'UPDATE' and (new.journal_id <> old.journal_id or new.business_id <> old.business_id) then
    raise exception 'a journal line cannot be moved to another journal';
  end if;

  select status into v_status
    from public.journals
   where id = case when tg_op = 'DELETE' then old.journal_id else new.journal_id end
   for share;

  if v_status = 'posted' then
    raise exception 'posted journals are immutable: lines cannot be added, changed or removed';
  end if;

  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;

create trigger journal_lines_guard_trg
  before insert or update or delete on public.journal_lines
  for each row execute function public.journal_lines_guard();

revoke all on function public.journals_guard() from public, anon, authenticated;
revoke all on function public.journal_lines_guard() from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 4. Posting and reversal functions (security invoker: RLS applies to the caller)
-- ---------------------------------------------------------------------------
create or replace function public.post_journal(p_journal_id uuid)
returns uuid
language plpgsql
set search_path = public
as $$
declare
  v_status text;
begin
  select status into v_status from public.journals where id = p_journal_id for update;
  if not found then
    raise exception 'journal not found';
  end if;
  if v_status = 'posted' then
    raise exception 'journal is already posted';
  end if;

  -- The journals_guard trigger enforces: at least two lines, debits = credits.
  update public.journals set status = 'posted' where id = p_journal_id;
  return p_journal_id;
end;
$$;

create or replace function public.reverse_journal(
  p_journal_id uuid,
  p_entry_date date default ((now() at time zone 'Africa/Lagos')::date),
  p_memo text default null
)
returns uuid
language plpgsql
set search_path = public
as $$
declare
  j public.journals%rowtype;
  v_new uuid;
begin
  select * into j from public.journals where id = p_journal_id for update;
  if not found then
    raise exception 'journal not found';
  end if;
  if j.status <> 'posted' then
    raise exception 'only posted journals can be reversed';
  end if;
  if exists (select 1 from public.journals where reverses_journal_id = p_journal_id) then
    raise exception 'journal is already reversed';
  end if;

  insert into public.journals (business_id, entry_date, memo, reverses_journal_id)
  values (j.business_id, p_entry_date,
          coalesce(p_memo, 'Reversal of ' || coalesce(j.memo, j.id::text)),
          p_journal_id)
  returning id into v_new;

  insert into public.journal_lines (journal_id, business_id, account_id, debit_kobo, credit_kobo, description)
  select v_new, business_id, account_id, credit_kobo, debit_kobo, description
    from public.journal_lines
   where journal_id = p_journal_id;

  update public.journals set status = 'posted' where id = v_new;
  return v_new;
end;
$$;

revoke all on function public.post_journal(uuid) from public, anon;
revoke all on function public.reverse_journal(uuid, date, text) from public, anon;
grant execute on function public.post_journal(uuid) to authenticated;
grant execute on function public.reverse_journal(uuid, date, text) to authenticated;

-- ---------------------------------------------------------------------------
-- 5. Row Level Security
-- ---------------------------------------------------------------------------
alter table public.accounts      enable row level security;
alter table public.journals      enable row level security;
alter table public.journal_lines enable row level security;

revoke all on public.accounts, public.journals, public.journal_lines from public, anon;
grant select, insert, update on public.accounts to authenticated;           -- no delete: deactivate instead
grant select, insert, update, delete on public.journals to authenticated;   -- delete only works on drafts (trigger)
grant select, insert, update, delete on public.journal_lines to authenticated;

-- Any member can read; owner / administrator / accountant can write.
create policy accounts_select on public.accounts
  for select to authenticated using (public.acct_role(business_id) is not null);
create policy accounts_insert on public.accounts
  for insert to authenticated with check (public.acct_can_write(business_id));
create policy accounts_update on public.accounts
  for update to authenticated
  using (public.acct_can_write(business_id)) with check (public.acct_can_write(business_id));

create policy journals_select on public.journals
  for select to authenticated using (public.acct_role(business_id) is not null);
create policy journals_insert on public.journals
  for insert to authenticated with check (public.acct_can_write(business_id));
create policy journals_update on public.journals
  for update to authenticated
  using (public.acct_can_write(business_id)) with check (public.acct_can_write(business_id));
create policy journals_delete on public.journals
  for delete to authenticated using (public.acct_can_write(business_id));

create policy journal_lines_select on public.journal_lines
  for select to authenticated using (public.acct_role(business_id) is not null);
create policy journal_lines_insert on public.journal_lines
  for insert to authenticated with check (public.acct_can_write(business_id));
create policy journal_lines_update on public.journal_lines
  for update to authenticated
  using (public.acct_can_write(business_id)) with check (public.acct_can_write(business_id));
create policy journal_lines_delete on public.journal_lines
  for delete to authenticated using (public.acct_can_write(business_id));

-- ---------------------------------------------------------------------------
-- 6. Starter chart of accounts (seeded automatically for every new business)
-- ---------------------------------------------------------------------------
create or replace function public.seed_starter_chart(p_business_id uuid)
returns void
language sql security definer
set search_path = public
as $$
  insert into public.accounts (business_id, code, name, type, is_system)
  select p_business_id, v.code, v.name, v.type, true
  from (values
    ('1000', 'Cash on Hand',                 'asset'),
    ('1010', 'Bank Accounts',                'asset'),
    ('1020', 'Mobile Money and Wallets',     'asset'),
    ('1100', 'Accounts Receivable',          'asset'),
    ('1200', 'Inventory',                    'asset'),
    ('1300', 'VAT Receivable (Input VAT)',   'asset'),
    ('2000', 'Accounts Payable',             'liability'),
    ('2100', 'VAT Payable',                  'liability'),
    ('2200', 'Withholding Tax Payable',      'liability'),
    ('2300', 'Loans Payable',                'liability'),
    ('3000', 'Owner''s Capital',             'equity'),
    ('3100', 'Owner''s Drawings',            'equity'),
    ('3200', 'Retained Earnings',            'equity'),
    ('4000', 'Sales Revenue',                'income'),
    ('4100', 'Other Income',                 'income'),
    ('5000', 'Cost of Goods Sold',           'expense'),
    ('6000', 'Rent',                         'expense'),
    ('6100', 'Salaries and Wages',           'expense'),
    ('6200', 'Utilities, Power and Fuel',    'expense'),
    ('6300', 'Transport and Delivery',       'expense'),
    ('6400', 'Bank Charges',                 'expense'),
    ('6500', 'Marketing and Advertising',    'expense'),
    ('6600', 'Office Supplies',              'expense'),
    ('6900', 'Miscellaneous Expenses',       'expense')
  ) as v(code, name, type)
  on conflict (business_id, code) do nothing;
$$;

create or replace function public.businesses_seed_chart()
returns trigger
language plpgsql security definer
set search_path = public
as $$
begin
  perform public.seed_starter_chart(new.id);
  return new;
end;
$$;

revoke all on function public.seed_starter_chart(uuid) from public, anon, authenticated;
revoke all on function public.businesses_seed_chart() from public, anon, authenticated;

create trigger businesses_seed_chart_trg
  after insert on public.businesses
  for each row execute function public.businesses_seed_chart();

-- Backfill businesses that already exist (safe to re-run)
select public.seed_starter_chart(id) from public.businesses;
