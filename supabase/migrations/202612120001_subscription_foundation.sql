-- StockPilot subscription foundation
-- New accounts receive a 7-day Business trial. Existing accounts are kept on Basic.
-- Run this migration in the Supabase SQL Editor.

create table if not exists public.subscription_plans (
  plan_key text primary key check (plan_key in ('basic', 'business', 'professional')),
  monthly_price_ngn integer not null check (monthly_price_ngn >= 0),
  display_name text not null,
  created_at timestamptz not null default now()
);

insert into public.subscription_plans (plan_key, monthly_price_ngn, display_name)
values
  ('basic', 5000, 'Basic'),
  ('business', 10000, 'Business'),
  ('professional', 18000, 'Professional')
on conflict (plan_key) do update
set monthly_price_ngn = excluded.monthly_price_ngn,
    display_name = excluded.display_name;

create table if not exists public.account_subscriptions (
  user_id uuid primary key references auth.users(id) on delete cascade,
  plan_key text not null references public.subscription_plans(plan_key),
  subscription_status text not null
    check (subscription_status in ('trialing', 'active', 'past_due', 'cancelled')),
  trial_started_at timestamptz,
  trial_ends_at timestamptz,
  current_period_starts_at timestamptz,
  current_period_ends_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint valid_trial_window check (
    trial_ends_at is null or trial_started_at is null or trial_ends_at > trial_started_at
  )
);

-- Preserve existing customers on Basic; do not silently start their trial clock.
insert into public.account_subscriptions (user_id, plan_key, subscription_status)
select id, 'basic', 'active'
from auth.users
on conflict (user_id) do nothing;

create or replace function public.set_subscription_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $
begin
  new.updated_at = now();
  return new;
end;
$$;

drop trigger if exists account_subscriptions_updated_at on public.account_subscriptions;
create trigger account_subscriptions_updated_at
before update on public.account_subscriptions
for each row execute function public.set_subscription_updated_at();

-- This trigger runs only when Supabase Auth creates a new account.
create or replace function public.create_stockpilot_trial()
returns trigger
language plpgsql
security definer
set search_path = ''
as $
begin
  insert into public.account_subscriptions (
    user_id,
    plan_key,
    subscription_status,
    trial_started_at,
    trial_ends_at
  )
  values (
    new.id,
    'business',
    'trialing',
    now(),
    now() + interval '7 days'
  )
  on conflict (user_id) do nothing;

  -- Seed the existing business profile from the details collected at signup.
  insert into public.business_profiles (
    user_id,
    business_name,
    business_phone
  )
  values (
    new.id,
    nullif(trim(new.raw_user_meta_data ->> 'business_name'), ''),
    nullif(trim(new.raw_user_meta_data ->> 'phone'), '')
  )
  on conflict (user_id) do nothing;

  return new;
end;
$;

drop trigger if exists on_auth_user_created_stockpilot_trial on auth.users;
create trigger on_auth_user_created_stockpilot_trial
after insert on auth.users
for each row execute function public.create_stockpilot_trial();

alter table public.subscription_plans enable row level security;
alter table public.account_subscriptions enable row level security;

-- Plan prices are public read-only information.
drop policy if exists "Anyone can read subscription plans" on public.subscription_plans;
create policy "Anyone can read subscription plans"
on public.subscription_plans
for select
to anon, authenticated
using (true);

-- Customers can read only their own subscription. No browser-side writes.
drop policy if exists "Users can read their own subscription" on public.account_subscriptions;
create policy "Users can read their own subscription"
on public.account_subscriptions
for select
to authenticated
using (auth.uid() = user_id);

revoke insert, update, delete on public.account_subscriptions from anon, authenticated;
grant select on public.account_subscriptions to authenticated;
grant select on public.subscription_plans to anon, authenticated;

-- Returns the effective plan. An expired trial automatically falls back to Basic,
-- without deleting or changing the stored trial record or customer data.
create or replace function public.get_my_subscription_access()
returns table (
  plan_key text,
  subscription_status text,
  effective_plan text,
  trial_ends_at timestamptz,
  trial_days_remaining integer,
  monthly_price_ngn integer
)
language sql
stable
security definer
set search_path = ''
as $
  select
    s.plan_key,
    case
      when s.subscription_status = 'trialing' and s.trial_ends_at <= now()
        then 'expired'
      else s.subscription_status
    end as subscription_status,
    case
      when s.subscription_status = 'trialing' and s.trial_ends_at <= now()
        then 'basic'
      else s.plan_key
    end as effective_plan,
    s.trial_ends_at,
    case
      when s.subscription_status = 'trialing' and s.trial_ends_at > now()
        then greatest(0, ceil(extract(epoch from (s.trial_ends_at - now())) / 86400.0)::integer)
      else 0
    end as trial_days_remaining,
    p.monthly_price_ngn
  from public.account_subscriptions s
  join public.subscription_plans p on p.plan_key = s.plan_key
  where s.user_id = auth.uid()
  limit 1;
$$;

revoke all on function public.get_my_subscription_access() from public, anon;
grant execute on function public.get_my_subscription_access() to authenticated;

-- Trigger functions are invoked by their triggers, not directly through the API.
revoke all on function public.create_stockpilot_trial() from public, anon, authenticated;
revoke all on function public.set_subscription_updated_at() from public, anon, authenticated;
