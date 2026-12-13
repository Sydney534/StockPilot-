-- Ensure every subscribed StockPilot business account has a default branch.
-- This is idempotent and only creates a branch for accounts with no branches.

insert into public.business_branches (owner_user_id, name, is_default)
select s.user_id, 'Main Branch', true
from public.account_subscriptions s
where not exists (
  select 1
  from public.business_branches b
  where b.owner_user_id = s.user_id
);
