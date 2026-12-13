-- Consolidate business staff read access and optimize profile ownership policies.
-- The combined staff policy preserves the previous owner/member/email visibility rules.

drop policy if exists business_staff_member_read on public.business_staff;
drop policy if exists business_staff_owner_read on public.business_staff;
drop policy if exists business_staff_read on public.business_staff;
create policy business_staff_read
on public.business_staff
for select
to authenticated
using (
  owner_user_id = (select auth.uid())
  or member_user_id = (select auth.uid())
  or lower(email) = lower(coalesce((select auth.jwt()) ->> 'email', ''))
);

drop policy if exists "Users can create their own business profile" on public.business_profiles;
create policy "Users can create their own business profile"
on public.business_profiles
for insert
to authenticated
with check ((select auth.uid()) = user_id);

drop policy if exists "Users can update their own business profile" on public.business_profiles;
create policy "Users can update their own business profile"
on public.business_profiles
for update
to authenticated
using ((select auth.uid()) = user_id)
with check ((select auth.uid()) = user_id);
