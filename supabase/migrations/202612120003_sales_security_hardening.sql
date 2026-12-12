-- Harden the existing sale RPC and ensure sale rows reference a variant
-- belonging to the same product owned by the signed-in vendor.

alter function public.record_stockpilot_sale(bigint, integer, numeric)
set search_path = '';

revoke all on function public.record_stockpilot_sale(bigint, integer, numeric)
from public, anon;
grant execute on function public.record_stockpilot_sale(bigint, integer, numeric)
to authenticated;

drop policy if exists "Users can insert their own sales" on public.sales;
create policy "Users can insert their own sales"
on public.sales
for insert
to authenticated
with check (
  user_id = (select auth.uid())
  and exists (
    select 1
    from public."Product" p
    where p.id = sales.product_id
      and p.user_id = (select auth.uid())
  )
  and exists (
    select 1
    from public.product_variants v
    where v.id = sales.variant_id
      and v.product_id = sales.product_id
  )
);
