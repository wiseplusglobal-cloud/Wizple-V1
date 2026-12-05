-- Wizple Phase 2, Batch 2c: reporting functions
-- trial_balance: per-account totals from POSTED journals up to a date.
-- account_ledger: posted lines of one account with a running balance.
-- Both are security invoker, so row level security applies to the caller.
-- Balances are debits minus credits (positive = debit balance).
-- Additive only: creates two functions, changes nothing that already exists.

create or replace function public.trial_balance(
  p_business_id uuid,
  p_as_of date default ((now() at time zone 'Africa/Lagos')::date)
)
returns table (
  account_id   uuid,
  code         text,
  name         text,
  type         text,
  debit_kobo   bigint,
  credit_kobo  bigint,
  balance_kobo bigint
)
language sql stable
set search_path = public
as $$
  select a.id,
         a.code,
         a.name,
         a.type,
         sum(l.debit_kobo)::bigint,
         sum(l.credit_kobo)::bigint,
         (sum(l.debit_kobo) - sum(l.credit_kobo))::bigint
    from public.journal_lines l
    join public.journals j on j.id = l.journal_id and j.business_id = l.business_id
    join public.accounts a on a.id = l.account_id and a.business_id = l.business_id
   where l.business_id = p_business_id
     and j.status = 'posted'
     and j.entry_date <= p_as_of
   group by a.id, a.code, a.name, a.type
   order by a.code;
$$;

create or replace function public.account_ledger(
  p_business_id uuid,
  p_account_id uuid,
  p_from date default null,
  p_to date default null
)
returns table (
  entry_date           date,
  journal_id           uuid,
  memo                 text,
  description          text,
  debit_kobo           bigint,
  credit_kobo          bigint,
  running_balance_kobo bigint
)
language sql stable
set search_path = public
as $$
  select x.entry_date, x.journal_id, x.memo, x.description,
         x.debit_kobo, x.credit_kobo, x.running_balance_kobo
    from (
      select j.entry_date,
             j.id as journal_id,
             j.memo,
             l.description,
             l.debit_kobo,
             l.credit_kobo,
             j.posted_at,
             j.created_at as journal_created_at,
             l.created_at as line_created_at,
             l.id as line_id,
             sum(l.debit_kobo - l.credit_kobo) over (
               order by j.entry_date, j.posted_at, j.created_at, j.id, l.created_at, l.id
               rows between unbounded preceding and current row
             )::bigint as running_balance_kobo
        from public.journal_lines l
        join public.journals j on j.id = l.journal_id and j.business_id = l.business_id
       where l.business_id = p_business_id
         and l.account_id = p_account_id
         and j.status = 'posted'
         and (p_to is null or j.entry_date <= p_to)
    ) x
   where p_from is null or x.entry_date >= p_from
   order by x.entry_date, x.posted_at, x.journal_created_at, x.journal_id, x.line_created_at, x.line_id;
$$;

revoke all on function public.trial_balance(uuid, date) from public, anon;
revoke all on function public.account_ledger(uuid, uuid, date, date) from public, anon;
grant execute on function public.trial_balance(uuid, date) to authenticated;
grant execute on function public.account_ledger(uuid, uuid, date, date) to authenticated;
