-- Basic plan subscription expiry and active-product limit enforcement.
-- This mirrors the migration applied to the connected Supabase project.

create or replace function public.can_create_stockpilot_product()
returns boolean
language plpgsql
volatile
set search_path = ''
as $function$
declare
  v_user_id uuid := (select auth.uid());
  v_effective_plan text := 'basic';
  v_active_count bigint := 0;
begin
  if v_user_id is null then return false; end if;

  select case
    when s.subscription_status = 'trialing' and s.trial_ends_at > now() then s.plan_key
    when s.subscription_status = 'active'
      and (s.current_period_ends_at is null or s.current_period_ends_at > now()) then s.plan_key
    else 'basic'
  end
  into v_effective_plan
  from public.account_subscriptions s
  where s.user_id = v_user_id
  limit 1;

  if v_effective_plan in ('business', 'professional') then return true; end if;

  select count(*) into v_active_count
  from public."Product" p
  where p.user_id = v_user_id
    and p.is_active is distinct from false;

  return v_active_count < 50;
end;
$function$;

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
set search_path = ''
as $function$
  select
    s.plan_key,
    case
      when s.subscription_status = 'trialing' and s.trial_ends_at <= now() then 'expired'
      when s.subscription_status = 'active'
        and s.current_period_ends_at is not null
        and s.current_period_ends_at <= now() then 'expired'
      else s.subscription_status
    end,
    case
      when s.subscription_status = 'trialing' and s.trial_ends_at > now() then s.plan_key
      when s.subscription_status = 'active'
        and (s.current_period_ends_at is null or s.current_period_ends_at > now()) then s.plan_key
      else 'basic'
    end,
    s.trial_ends_at,
    case
      when s.subscription_status = 'trialing' and s.trial_ends_at > now()
        then greatest(0, ceil(extract(epoch from (s.trial_ends_at - now())) / 86400.0)::integer)
      else 0
    end,
    p.monthly_price_ngn
  from public.account_subscriptions s
  join public.subscription_plans p
    on p.plan_key = case
      when s.subscription_status = 'trialing' and s.trial_ends_at > now() then s.plan_key
      when s.subscription_status = 'active'
        and (s.current_period_ends_at is null or s.current_period_ends_at > now()) then s.plan_key
      else 'basic'
    end
  where s.user_id = (select auth.uid())
  limit 1;
$function$;

create or replace function public.enforce_stockpilot_active_product_limit()
returns trigger
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_effective_plan text := 'basic';
  v_active_count bigint := 0;
begin
  if new.user_id is null or new.is_active is false then return new; end if;

  if tg_op = 'UPDATE'
    and old.user_id is not distinct from new.user_id
    and old.is_active is distinct from false then
    return new;
  end if;

  perform pg_advisory_xact_lock(hashtextextended(new.user_id::text, 0));

  select case
    when s.subscription_status = 'trialing' and s.trial_ends_at > now() then s.plan_key
    when s.subscription_status = 'active'
      and (s.current_period_ends_at is null or s.current_period_ends_at > now()) then s.plan_key
    else 'basic'
  end
  into v_effective_plan
  from public.account_subscriptions s
  where s.user_id = new.user_id
  limit 1;

  if v_effective_plan in ('business', 'professional') then return new; end if;

  select count(*) into v_active_count
  from public."Product" p
  where p.user_id = new.user_id
    and p.is_active is distinct from false
    and (tg_op = 'INSERT' or p.id <> new.id);

  if v_active_count >= 50 then
    raise exception 'Basic plan allows up to 50 active products. Upgrade your plan or archive an active product before restoring another.'
      using errcode = '23514';
  end if;

  return new;
end;
$function$;

revoke all on function public.enforce_stockpilot_active_product_limit() from public, anon, authenticated;

drop trigger if exists enforce_stockpilot_active_product_limit on public."Product";

create trigger enforce_stockpilot_active_product_limit
before insert or update of is_active, user_id
on public."Product"
for each row
execute function public.enforce_stockpilot_active_product_limit();
