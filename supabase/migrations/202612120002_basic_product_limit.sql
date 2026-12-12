-- Enforce the Basic plan's 50-active-product limit in the database.
-- Business and Professional subscriptions (including an unexpired Business trial) are not capped.

create or replace function public.can_create_stockpilot_product()
returns boolean
language sql
stable
security invoker
set search_path = ''
as $fn$
  select
    case
      when coalesce((
        select case
          when s.subscription_status = 'trialing' and s.trial_ends_at <= now() then 'basic'
          else s.plan_key
        end
        from public.account_subscriptions s
        where s.user_id = (select auth.uid())
        limit 1
      ), 'basic') in ('business', 'professional')
      then true
      else (
        select count(*) < 50
        from public."Product" p
        where p.user_id = (select auth.uid())
          and p.is_active is distinct from false
      )
    end;
$fn$;

revoke all on function public.can_create_stockpilot_product() from public, anon;
grant execute on function public.can_create_stockpilot_product() to authenticated;

drop policy if exists "Vendors can add own products" on public."Product";
create policy "Vendors can add own products"
on public."Product"
for insert
to authenticated
with check (
  user_id = (select auth.uid())
  and (select public.can_create_stockpilot_product())
);
