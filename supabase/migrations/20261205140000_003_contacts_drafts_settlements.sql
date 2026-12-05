-- Wizple Phase 2, Batch 2b: contacts, transaction drafts, settlements
-- Builds on 002_accounting_core.sql (accounts, journals, post_journal, reverse_journal,
-- acct_role, acct_can_write). Additive only.
-- Amounts are integer kobo. VAT is entered manually on the draft (no automatic 7.5% yet).

-- ---------------------------------------------------------------------------
-- 1. Tables
-- ---------------------------------------------------------------------------
create table public.contacts (
  id          uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id) on delete cascade,
  name        text not null check (length(btrim(name)) > 0),
  phone       text,
  email       text,
  is_customer boolean not null default false,
  is_supplier boolean not null default false,
  is_active   boolean not null default true,
  created_by  uuid default auth.uid(),
  created_at  timestamptz not null default now(),
  check (is_customer or is_supplier),
  unique (id, business_id)
);
create index contacts_business_name_idx on public.contacts (business_id, lower(name));

create table public.transaction_drafts (
  id                  uuid primary key default gen_random_uuid(),
  business_id         uuid not null references public.businesses(id) on delete cascade,
  kind                text not null check (kind in ('sale', 'purchase', 'expense', 'payment_received', 'payment_made')),
  status              text not null default 'pending' check (status in ('pending', 'confirmed', 'discarded', 'voided')),
  source              text not null default 'manual' check (source in ('telegram', 'web', 'manual')),
  entry_date          date not null default ((now() at time zone 'Africa/Lagos')::date),
  amount_kobo         bigint not null check (amount_kobo > 0),       -- total, VAT included
  vat_kobo            bigint not null default 0 check (vat_kobo >= 0),
  on_credit           boolean not null default false,
  contact_id          uuid,
  category_account_id uuid,   -- income (sale) or expense/asset (purchase, expense)
  money_account_id    uuid,   -- cash / bank / wallet used when not on credit
  memo                text,
  journal_id          uuid,
  created_by          uuid default auth.uid(),
  created_at          timestamptz not null default now(),
  confirmed_by        uuid,
  confirmed_at        timestamptz,
  voided_at           timestamptz,
  unique (id, business_id),
  check (vat_kobo < amount_kobo),
  check (kind in ('sale', 'purchase', 'expense') or vat_kobo = 0),
  check ((status in ('confirmed', 'voided')) = (journal_id is not null)),
  foreign key (contact_id, business_id)          references public.contacts (id, business_id),
  foreign key (category_account_id, business_id) references public.accounts (id, business_id),
  foreign key (money_account_id, business_id)    references public.accounts (id, business_id),
  foreign key (journal_id, business_id)          references public.journals (id, business_id)
);
create unique index transaction_drafts_journal_idx on public.transaction_drafts (journal_id) where journal_id is not null;
create index transaction_drafts_business_status_idx on public.transaction_drafts (business_id, status, entry_date);
create index transaction_drafts_contact_idx on public.transaction_drafts (contact_id);

create table public.settlements (
  id               uuid primary key default gen_random_uuid(),
  business_id      uuid not null references public.businesses(id) on delete cascade,
  invoice_draft_id uuid not null,
  payment_draft_id uuid not null,
  amount_kobo      bigint not null check (amount_kobo > 0),
  settled_on       date not null default ((now() at time zone 'Africa/Lagos')::date),
  created_by       uuid default auth.uid(),
  created_at       timestamptz not null default now(),
  unique (invoice_draft_id, payment_draft_id),
  foreign key (invoice_draft_id, business_id) references public.transaction_drafts (id, business_id),
  foreign key (payment_draft_id, business_id) references public.transaction_drafts (id, business_id)
);
create index settlements_payment_idx on public.settlements (payment_draft_id);

-- ---------------------------------------------------------------------------
-- 2. Helpers used when confirming a draft
-- ---------------------------------------------------------------------------
create or replace function public.draft_system_account(p_business_id uuid, p_code text)
returns uuid
language plpgsql stable
set search_path = public
as $$
declare
  v uuid;
begin
  select id into v from public.accounts
   where business_id = p_business_id and code = p_code and is_active;
  if v is null then
    raise exception 'required account % is missing or inactive', p_code;
  end if;
  return v;
end;
$$;

create or replace function public.draft_assert_postable(p public.transaction_drafts)
returns void
language plpgsql stable
set search_path = public
as $$
declare
  v_cat public.accounts;
  v_mon public.accounts;
  v_con public.contacts;
begin
  if p.kind in ('sale', 'purchase', 'expense') then
    if p.category_account_id is null then
      raise exception 'draft needs a category account before it can be confirmed';
    end if;
    select * into v_cat from public.accounts
     where id = p.category_account_id and business_id = p.business_id and is_active;
    if not found then
      raise exception 'category account not found or inactive';
    end if;
    if p.kind = 'sale' and v_cat.type <> 'income' then
      raise exception 'a sale needs an income category account';
    end if;
    if p.kind = 'purchase' and v_cat.type not in ('expense', 'asset') then
      raise exception 'a purchase needs an expense or asset category account';
    end if;
    if p.kind = 'expense' and v_cat.type <> 'expense' then
      raise exception 'an expense needs an expense category account';
    end if;
  elsif p.category_account_id is not null then
    raise exception 'payments do not take a category account';
  end if;

  if p.kind in ('expense', 'payment_received', 'payment_made') and p.on_credit then
    raise exception '% drafts cannot be on credit', p.kind;
  end if;

  if p.on_credit then
    if p.money_account_id is not null then
      raise exception 'a credit draft cannot also name a money account';
    end if;
  else
    if p.money_account_id is null then
      raise exception 'draft needs a money account (cash, bank or wallet)';
    end if;
    select * into v_mon from public.accounts
     where id = p.money_account_id and business_id = p.business_id and is_active;
    if not found then
      raise exception 'money account not found or inactive';
    end if;
    if v_mon.type <> 'asset' then
      raise exception 'money account must be an asset account';
    end if;
  end if;

  if (p.kind in ('payment_received', 'payment_made') or p.on_credit) and p.contact_id is null then
    raise exception 'draft needs a contact';
  end if;

  if p.contact_id is not null then
    select * into v_con from public.contacts
     where id = p.contact_id and business_id = p.business_id and is_active;
    if not found then
      raise exception 'contact not found or inactive';
    end if;
    if p.kind in ('sale', 'payment_received') and not v_con.is_customer then
      raise exception 'contact is not a customer';
    end if;
    if p.kind in ('purchase', 'payment_made') and not v_con.is_supplier then
      raise exception 'contact is not a supplier';
    end if;
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- 3. Guard triggers
-- ---------------------------------------------------------------------------
create or replace function public.transaction_drafts_guard()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if tg_op = 'INSERT' then
    if new.status <> 'pending' then
      raise exception 'drafts must be created as pending';
    end if;
    return new;
  end if;

  if tg_op = 'DELETE' then
    if old.status <> 'pending' then
      raise exception 'only pending drafts can be deleted';
    end if;
    return old;
  end if;

  -- UPDATE
  if new.business_id <> old.business_id then
    raise exception 'a draft cannot be moved to another business';
  end if;

  if old.status = 'pending' then
    if new.status in ('pending', 'discarded') then
      return new;
    elsif new.status = 'confirmed' then
      if new.journal_id is null
         or not exists (select 1 from public.journals j
                         where j.id = new.journal_id and j.business_id = new.business_id and j.status = 'posted') then
        raise exception 'a draft can only be confirmed with a posted journal (use confirm_draft)';
      end if;
      perform public.draft_assert_postable(new);
      new.confirmed_at := now();
      new.confirmed_by := auth.uid();
      return new;
    end if;
    raise exception 'invalid draft status change: pending to %', new.status;
  end if;

  if old.status = 'confirmed' and new.status = 'voided' then
    if (to_jsonb(new) - 'status' - 'voided_at') <> (to_jsonb(old) - 'status' - 'voided_at') then
      raise exception 'confirmed drafts are immutable: only voiding is allowed';
    end if;
    if exists (select 1 from public.settlements s
                where s.invoice_draft_id = old.id or s.payment_draft_id = old.id) then
      raise exception 'draft has settlements; remove them before voiding';
    end if;
    new.voided_at := now();
    return new;
  end if;

  raise exception 'confirmed, voided and discarded drafts are immutable';
end;
$$;

create trigger transaction_drafts_guard_trg
  before insert or update or delete on public.transaction_drafts
  for each row execute function public.transaction_drafts_guard();

-- security definer so row locks work whatever the caller's RLS rights
create or replace function public.settlements_guard()
returns trigger
language plpgsql security definer
set search_path = public
as $$
declare
  inv public.transaction_drafts;
  pay public.transaction_drafts;
  v_used_inv numeric;
  v_used_pay numeric;
begin
  if tg_op = 'UPDATE' and (new.invoice_draft_id <> old.invoice_draft_id
                        or new.payment_draft_id <> old.payment_draft_id
                        or new.business_id <> old.business_id) then
    raise exception 'a settlement cannot be re-pointed; delete it and create a new one';
  end if;

  -- lock both drafts in a fixed order so concurrent settlements cannot over-allocate
  perform 1 from public.transaction_drafts
   where id in (new.invoice_draft_id, new.payment_draft_id)
   order by id for update;

  select * into inv from public.transaction_drafts where id = new.invoice_draft_id;
  select * into pay from public.transaction_drafts where id = new.payment_draft_id;

  if inv.id is null or pay.id is null then
    raise exception 'invoice or payment draft not found';
  end if;
  if inv.status <> 'confirmed' or pay.status <> 'confirmed' then
    raise exception 'both the invoice and the payment must be confirmed';
  end if;
  if inv.kind not in ('sale', 'purchase') or not inv.on_credit then
    raise exception 'the invoice must be a confirmed credit sale or credit purchase';
  end if;
  if pay.kind not in ('payment_received', 'payment_made') then
    raise exception 'the payment must be a payment draft';
  end if;
  if (inv.kind = 'sale') <> (pay.kind = 'payment_received') then
    raise exception 'payment kind does not match invoice kind';
  end if;
  if inv.contact_id is distinct from pay.contact_id then
    raise exception 'payment and invoice are for different contacts';
  end if;

  select coalesce(sum(amount_kobo), 0) into v_used_inv
    from public.settlements where invoice_draft_id = inv.id and id <> new.id;
  if v_used_inv + new.amount_kobo > inv.amount_kobo then
    raise exception 'settlement exceeds the outstanding invoice balance (% kobo left)', inv.amount_kobo - v_used_inv;
  end if;

  select coalesce(sum(amount_kobo), 0) into v_used_pay
    from public.settlements where payment_draft_id = pay.id and id <> new.id;
  if v_used_pay + new.amount_kobo > pay.amount_kobo then
    raise exception 'settlement exceeds the unallocated payment amount (% kobo left)', pay.amount_kobo - v_used_pay;
  end if;

  return new;
end;
$$;

create trigger settlements_guard_trg
  before insert or update on public.settlements
  for each row execute function public.settlements_guard();

revoke all on function public.transaction_drafts_guard() from public, anon, authenticated;
revoke all on function public.settlements_guard() from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 4. confirm_draft and void_draft (security invoker: RLS applies to the caller)
-- ---------------------------------------------------------------------------
create or replace function public.confirm_draft(p_draft_id uuid)
returns uuid
language plpgsql
set search_path = public
as $$
declare
  d public.transaction_drafts;
  v_j uuid;
  v_net bigint;
begin
  select * into d from public.transaction_drafts where id = p_draft_id for update;
  if not found then
    raise exception 'draft not found';
  end if;
  if not public.acct_can_write(d.business_id) then
    raise exception 'only owners, administrators and accountants can confirm drafts';
  end if;
  if d.status <> 'pending' then
    raise exception 'only pending drafts can be confirmed';
  end if;

  perform public.draft_assert_postable(d);
  v_net := d.amount_kobo - d.vat_kobo;

  insert into public.journals (business_id, entry_date, memo)
  values (d.business_id, d.entry_date,
          coalesce(d.memo, initcap(replace(d.kind, '_', ' ')) || ' (from draft)'))
  returning id into v_j;

  if d.kind = 'sale' then
    insert into public.journal_lines (journal_id, business_id, account_id, debit_kobo, credit_kobo, description)
    values
      (v_j, d.business_id,
       case when d.on_credit then public.draft_system_account(d.business_id, '1100') else d.money_account_id end,
       d.amount_kobo, 0, d.memo),
      (v_j, d.business_id, d.category_account_id, 0, v_net, d.memo);
    if d.vat_kobo > 0 then
      insert into public.journal_lines (journal_id, business_id, account_id, debit_kobo, credit_kobo, description)
      values (v_j, d.business_id, public.draft_system_account(d.business_id, '2100'), 0, d.vat_kobo, 'VAT on sale');
    end if;

  elsif d.kind in ('purchase', 'expense') then
    insert into public.journal_lines (journal_id, business_id, account_id, debit_kobo, credit_kobo, description)
    values
      (v_j, d.business_id, d.category_account_id, v_net, 0, d.memo),
      (v_j, d.business_id,
       case when d.on_credit then public.draft_system_account(d.business_id, '2000') else d.money_account_id end,
       0, d.amount_kobo, d.memo);
    if d.vat_kobo > 0 then
      insert into public.journal_lines (journal_id, business_id, account_id, debit_kobo, credit_kobo, description)
      values (v_j, d.business_id, public.draft_system_account(d.business_id, '1300'), d.vat_kobo, 0, 'Input VAT');
    end if;

  elsif d.kind = 'payment_received' then
    insert into public.journal_lines (journal_id, business_id, account_id, debit_kobo, credit_kobo, description)
    values
      (v_j, d.business_id, d.money_account_id, d.amount_kobo, 0, d.memo),
      (v_j, d.business_id, public.draft_system_account(d.business_id, '1100'), 0, d.amount_kobo, d.memo);

  else -- payment_made
    insert into public.journal_lines (journal_id, business_id, account_id, debit_kobo, credit_kobo, description)
    values
      (v_j, d.business_id, public.draft_system_account(d.business_id, '2000'), d.amount_kobo, 0, d.memo),
      (v_j, d.business_id, d.money_account_id, 0, d.amount_kobo, d.memo);
  end if;

  perform public.post_journal(v_j);

  update public.transaction_drafts
     set status = 'confirmed', journal_id = v_j
   where id = d.id;

  return v_j;
end;
$$;

create or replace function public.void_draft(
  p_draft_id uuid,
  p_entry_date date default ((now() at time zone 'Africa/Lagos')::date)
)
returns uuid
language plpgsql
set search_path = public
as $$
declare
  d public.transaction_drafts;
  v_rev uuid;
begin
  select * into d from public.transaction_drafts where id = p_draft_id for update;
  if not found then
    raise exception 'draft not found';
  end if;
  if not public.acct_can_write(d.business_id) then
    raise exception 'only owners, administrators and accountants can void drafts';
  end if;
  if d.status <> 'confirmed' then
    raise exception 'only confirmed drafts can be voided';
  end if;
  if exists (select 1 from public.settlements s
              where s.invoice_draft_id = d.id or s.payment_draft_id = d.id) then
    raise exception 'draft has settlements; remove them before voiding';
  end if;

  v_rev := public.reverse_journal(d.journal_id, p_entry_date, 'Void of ' || coalesce(d.memo, d.kind));

  update public.transaction_drafts set status = 'voided' where id = d.id;
  return v_rev;
end;
$$;

revoke all on function public.draft_system_account(uuid, text) from public, anon;
revoke all on function public.draft_assert_postable(public.transaction_drafts) from public, anon;
revoke all on function public.confirm_draft(uuid) from public, anon;
revoke all on function public.void_draft(uuid, date) from public, anon;
grant execute on function public.draft_system_account(uuid, text) to authenticated;
grant execute on function public.draft_assert_postable(public.transaction_drafts) to authenticated;
grant execute on function public.confirm_draft(uuid) to authenticated;
grant execute on function public.void_draft(uuid, date) to authenticated;

-- ---------------------------------------------------------------------------
-- 5. Open balances view (what is still owed, what payment is still unallocated)
-- ---------------------------------------------------------------------------
create view public.draft_balances with (security_invoker = true) as
select d.id as draft_id, d.business_id, d.kind, d.contact_id, d.entry_date, d.amount_kobo,
       coalesce(s.settled_kobo, 0)::bigint as settled_kobo,
       (d.amount_kobo - coalesce(s.settled_kobo, 0))::bigint as outstanding_kobo
  from public.transaction_drafts d
  left join (select invoice_draft_id as draft_id, sum(amount_kobo) as settled_kobo
               from public.settlements group by invoice_draft_id) s on s.draft_id = d.id
 where d.status = 'confirmed' and d.on_credit and d.kind in ('sale', 'purchase')
union all
select d.id, d.business_id, d.kind, d.contact_id, d.entry_date, d.amount_kobo,
       coalesce(s.settled_kobo, 0)::bigint,
       (d.amount_kobo - coalesce(s.settled_kobo, 0))::bigint
  from public.transaction_drafts d
  left join (select payment_draft_id as draft_id, sum(amount_kobo) as settled_kobo
               from public.settlements group by payment_draft_id) s on s.draft_id = d.id
 where d.status = 'confirmed' and d.kind in ('payment_received', 'payment_made');

-- ---------------------------------------------------------------------------
-- 6. Row Level Security
-- ---------------------------------------------------------------------------
alter table public.contacts           enable row level security;
alter table public.transaction_drafts enable row level security;
alter table public.settlements        enable row level security;

revoke all on public.contacts, public.transaction_drafts, public.settlements, public.draft_balances from public, anon;
grant select, insert, update on public.contacts to authenticated;               -- no delete: deactivate instead
grant select, insert, update, delete on public.transaction_drafts to authenticated;
grant select, insert, update, delete on public.settlements to authenticated;
grant select on public.draft_balances to authenticated;

-- Contacts: any active member reads and adds; owner / administrator / accountant edit.
create policy contacts_select on public.contacts
  for select to authenticated using (public.acct_role(business_id) is not null);
create policy contacts_insert on public.contacts
  for insert to authenticated with check (public.acct_role(business_id) is not null);
create policy contacts_update on public.contacts
  for update to authenticated
  using (public.acct_can_write(business_id)) with check (public.acct_can_write(business_id));

-- Drafts: any active member reads and captures drafts; staff edit only their own pending drafts;
-- writers can edit, discard and (through confirm_draft) confirm.
create policy drafts_select on public.transaction_drafts
  for select to authenticated using (public.acct_role(business_id) is not null);
create policy drafts_insert on public.transaction_drafts
  for insert to authenticated
  with check (public.acct_role(business_id) is not null and created_by = auth.uid());
create policy drafts_update_writer on public.transaction_drafts
  for update to authenticated
  using (public.acct_can_write(business_id)) with check (public.acct_can_write(business_id));
create policy drafts_update_own on public.transaction_drafts
  for update to authenticated
  using (public.acct_role(business_id) is not null and created_by = auth.uid() and status = 'pending')
  with check (public.acct_role(business_id) is not null and created_by = auth.uid() and status = 'pending');
-- the trigger limits deletes to pending drafts
create policy drafts_delete on public.transaction_drafts
  for delete to authenticated
  using (public.acct_role(business_id) is not null
         and (public.acct_can_write(business_id) or created_by = auth.uid()));

-- Settlements: read for members, write for owner / administrator / accountant.
create policy settlements_select on public.settlements
  for select to authenticated using (public.acct_role(business_id) is not null);
create policy settlements_insert on public.settlements
  for insert to authenticated with check (public.acct_can_write(business_id));
create policy settlements_update on public.settlements
  for update to authenticated
  using (public.acct_can_write(business_id)) with check (public.acct_can_write(business_id));
create policy settlements_delete on public.settlements
  for delete to authenticated using (public.acct_can_write(business_id));
