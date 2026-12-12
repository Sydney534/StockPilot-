-- Paystack test-mode checkout ledger and atomic subscription activation.

create table if not exists public.payment_transactions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  reference text not null unique,
  plan_key text not null references public.subscription_plans(plan_key),
  customer_email text not null,
  amount_kobo integer not null check (amount_kobo > 0),
  currency text not null default 'NGN' check (currency = 'NGN'),
  status text not null default 'pending'
    check (status in ('pending', 'success', 'failed')),
  paystack_transaction_id bigint,
  created_at timestamptz not null default now(),
  paid_at timestamptz
);

create index if not exists payment_transactions_user_created_idx
  on public.payment_transactions(user_id, created_at desc);

alter table public.payment_transactions enable row level security;
revoke all on public.payment_transactions from anon, authenticated;
grant all on public.payment_transactions to service_role;

create or replace function public.complete_stockpilot_payment(
  p_reference text,
  p_paystack_transaction_id bigint
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $fn$
declare
  v_payment public.payment_transactions%rowtype;
begin
  select *
  into v_payment
  from public.payment_transactions
  where reference = p_reference
  for update;

  if not found then
    return false;
  end if;

  if v_payment.status = 'success' then
    return true;
  end if;

  if v_payment.status <> 'pending' then
    return false;
  end if;

  update public.payment_transactions
  set status = 'success',
      paystack_transaction_id = p_paystack_transaction_id,
      paid_at = now()
  where id = v_payment.id;

  update public.account_subscriptions
  set plan_key = v_payment.plan_key,
      subscription_status = 'active',
      trial_started_at = null,
      trial_ends_at = null,
      current_period_starts_at = now(),
      current_period_ends_at = now() + interval '1 month',
      updated_at = now()
  where user_id = v_payment.user_id;

  if not found then
    raise exception 'Subscription record not found for payment owner';
  end if;

  return true;
end;
$fn$;

revoke all on function public.complete_stockpilot_payment(text, bigint)
  from public, anon, authenticated;
grant execute on function public.complete_stockpilot_payment(text, bigint)
  to service_role;
