-- StockPilot referral programme: private attribution, commission ledger and owner-only payout controls.

create table if not exists public.referral_promoters (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  referral_code text not null unique,
  commission_rate numeric(5,4) not null default 0.3000 check (commission_rate > 0 and commission_rate <= 1),
  email text,
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.referral_attributions (
  referred_user_id uuid primary key references auth.users(id) on delete cascade,
  promoter_id uuid not null references public.referral_promoters(id) on delete restrict,
  referral_code text not null,
  attributed_at timestamptz not null default now()
);

create table if not exists public.referral_payouts (
  id uuid primary key default gen_random_uuid(),
  promoter_id uuid not null references public.referral_promoters(id) on delete restrict,
  amount_kobo bigint not null check (amount_kobo > 0),
  payout_reference text not null,
  payment_method text not null default 'bank_transfer' check (payment_method = 'bank_transfer'),
  notes text,
  paid_by uuid not null references auth.users(id),
  paid_at timestamptz not null default now(),
  created_at timestamptz not null default now()
);

create unique index if not exists referral_payouts_payout_reference_uidx on public.referral_payouts (payout_reference);

create table if not exists public.referral_commissions (
  id uuid primary key default gen_random_uuid(),
  payment_reference text not null unique references public.payment_transactions(reference) on delete restrict,
  promoter_id uuid not null references public.referral_promoters(id) on delete restrict,
  referred_user_id uuid not null references auth.users(id) on delete restrict,
  payment_amount_kobo bigint not null check (payment_amount_kobo > 0),
  paystack_fee_kobo bigint not null default 0 check (paystack_fee_kobo >= 0),
  net_amount_kobo bigint not null check (net_amount_kobo >= 0),
  commission_rate numeric(5,4) not null check (commission_rate > 0 and commission_rate <= 1),
  commission_amount_kobo bigint not null check (commission_amount_kobo >= 0),
  status text not null default 'pending' check (status in ('pending','paid','void')),
  payout_id uuid references public.referral_payouts(id) on delete restrict,
  created_at timestamptz not null default now(),
  paid_at timestamptz
);

alter table public.payment_transactions
  add column if not exists paystack_fee_kobo integer not null default 0
  check (paystack_fee_kobo >= 0);

alter table public.referral_promoters enable row level security;
alter table public.referral_attributions enable row level security;
alter table public.referral_payouts enable row level security;
alter table public.referral_commissions enable row level security;

revoke all on public.referral_promoters, public.referral_attributions,
  public.referral_payouts, public.referral_commissions from anon, authenticated;
grant all on public.referral_promoters, public.referral_attributions,
  public.referral_payouts, public.referral_commissions to service_role;

create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

create or replace function private.capture_stockpilot_referral()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_code text;
  v_promoter_id uuid;
begin
  v_code := upper(trim(coalesce(new.raw_user_meta_data ->> 'referral_code', '')));
  if v_code = '' then return new; end if;

  select p.id into v_promoter_id
  from public.referral_promoters p
  where upper(p.referral_code) = v_code and p.is_active = true
  limit 1;

  if v_promoter_id is not null then
    insert into public.referral_attributions (referred_user_id, promoter_id, referral_code)
    values (new.id, v_promoter_id, v_code)
    on conflict (referred_user_id) do nothing;
  end if;
  return new;
end;
$$;

revoke all on function private.capture_stockpilot_referral() from public, anon, authenticated;
drop trigger if exists on_auth_user_created_stockpilot_referral on auth.users;
create trigger on_auth_user_created_stockpilot_referral
after insert on auth.users
for each row execute function private.capture_stockpilot_referral();

create or replace function private.create_stockpilot_referral_commission()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_attribution public.referral_attributions%rowtype;
  v_promoter public.referral_promoters%rowtype;
  v_net bigint;
begin
  if old.status is distinct from 'success' and new.status = 'success' then
    select * into v_attribution
    from public.referral_attributions where referred_user_id = new.user_id;
    if not found then return new; end if;

    select * into v_promoter
    from public.referral_promoters
    where id = v_attribution.promoter_id and is_active = true;
    if not found then return new; end if;

    v_net := greatest(0, new.amount_kobo::bigint - new.paystack_fee_kobo::bigint);

    insert into public.referral_commissions (
      payment_reference, promoter_id, referred_user_id,
      payment_amount_kobo, paystack_fee_kobo, net_amount_kobo,
      commission_rate, commission_amount_kobo
    ) values (
      new.reference, v_promoter.id, new.user_id,
      new.amount_kobo, new.paystack_fee_kobo, v_net,
      v_promoter.commission_rate,
      round(v_net * v_promoter.commission_rate)::bigint
    )
    on conflict (payment_reference) do nothing;
  end if;
  return new;
end;
$$;

revoke all on function private.create_stockpilot_referral_commission() from public, anon, authenticated;
drop trigger if exists on_stockpilot_payment_success_referral on public.payment_transactions;
create trigger on_stockpilot_payment_success_referral
after update of status on public.payment_transactions
for each row execute function private.create_stockpilot_referral_commission();

insert into public.referral_promoters (name, referral_code, commission_rate)
values ('Prince', 'PRINCE', 0.3000)
on conflict (referral_code) do update
set name = excluded.name, commission_rate = excluded.commission_rate, is_active = true;

create or replace function public.get_stockpilot_referral_admin_data()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_owner constant uuid := '34b706cb-0eef-4f09-ac31-1bdf7ab49ab7'::uuid;
  v_result jsonb;
begin
  if (select auth.uid()) is distinct from v_owner then
    raise exception 'Not authorized' using errcode = '42501';
  end if;

  select jsonb_build_object(
    'promoters', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', p.id, 'name', p.name, 'referral_code', p.referral_code,
        'commission_rate', p.commission_rate, 'email', p.email, 'is_active', p.is_active,
        'referral_count', (select count(*) from public.referral_attributions a where a.promoter_id = p.id),
        'pending_kobo', coalesce((select sum(c.commission_amount_kobo) from public.referral_commissions c where c.promoter_id = p.id and c.status = 'pending'), 0),
        'paid_kobo', coalesce((select sum(c.commission_amount_kobo) from public.referral_commissions c where c.promoter_id = p.id and c.status = 'paid'), 0)
      ) order by p.created_at) from public.referral_promoters p
    ), '[]'::jsonb),
    'commissions', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', c.id, 'promoter_id', c.promoter_id, 'promoter_name', p.name,
        'customer_email', u.email, 'payment_reference', c.payment_reference,
        'payment_amount_kobo', c.payment_amount_kobo, 'paystack_fee_kobo', c.paystack_fee_kobo,
        'net_amount_kobo', c.net_amount_kobo, 'commission_amount_kobo', c.commission_amount_kobo,
        'status', c.status, 'created_at', c.created_at, 'paid_at', c.paid_at, 'payout_id', c.payout_id
      ) order by c.created_at desc)
      from public.referral_commissions c
      join public.referral_promoters p on p.id = c.promoter_id
      join auth.users u on u.id = c.referred_user_id
    ), '[]'::jsonb),
    'payouts', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', po.id, 'promoter_id', po.promoter_id, 'promoter_name', p.name,
        'amount_kobo', po.amount_kobo, 'payout_reference', po.payout_reference,
        'payment_method', po.payment_method, 'notes', po.notes, 'paid_at', po.paid_at
      ) order by po.paid_at desc)
      from public.referral_payouts po
      join public.referral_promoters p on p.id = po.promoter_id
    ), '[]'::jsonb)
  ) into v_result;
  return v_result;
end;
$$;

revoke all on function public.get_stockpilot_referral_admin_data() from public, anon, authenticated;
grant execute on function public.get_stockpilot_referral_admin_data() to authenticated;

create or replace function public.record_stockpilot_referral_payout(
  p_commission_ids uuid[], p_payout_reference text, p_notes text default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_owner constant uuid := '34b706cb-0eef-4f09-ac31-1bdf7ab49ab7'::uuid;
  v_count integer;
  v_expected integer;
  v_promoter_id uuid;
  v_amount bigint;
  v_payout_id uuid;
begin
  if (select auth.uid()) is distinct from v_owner then
    raise exception 'Not authorized' using errcode = '42501';
  end if;
  if p_commission_ids is null or cardinality(p_commission_ids) < 1 or cardinality(p_commission_ids) > 100 then
    raise exception 'Select between 1 and 100 commissions.' using errcode = '22023';
  end if;
  if coalesce(trim(p_payout_reference), '') = '' then
    raise exception 'A bank transfer reference is required.' using errcode = '22023';
  end if;
  if (select count(distinct x) from unnest(p_commission_ids) x) <> cardinality(p_commission_ids) then
    raise exception 'Duplicate commission selection.' using errcode = '22023';
  end if;

  perform 1 from public.referral_commissions c
  where c.id = any(p_commission_ids) order by c.id for update;

  select count(*), count(distinct c.promoter_id), min(c.promoter_id::text)::uuid,
         coalesce(sum(c.commission_amount_kobo), 0)
  into v_count, v_expected, v_promoter_id, v_amount
  from public.referral_commissions c
  where c.id = any(p_commission_ids) and c.status = 'pending' and c.payout_id is null;

  if v_count <> cardinality(p_commission_ids) then
    raise exception 'One or more selected commissions are no longer pending.' using errcode = '22023';
  end if;
  if v_expected <> 1 then
    raise exception 'A payout can include commissions for only one promoter.' using errcode = '22023';
  end if;
  if v_amount <= 0 then
    raise exception 'Payout amount must be greater than zero.' using errcode = '22023';
  end if;

  insert into public.referral_payouts (promoter_id, amount_kobo, payout_reference, notes, paid_by)
  values (v_promoter_id, v_amount, trim(p_payout_reference), nullif(trim(coalesce(p_notes, '')), ''), v_owner)
  returning id into v_payout_id;

  update public.referral_commissions
  set status = 'paid', payout_id = v_payout_id, paid_at = now()
  where id = any(p_commission_ids) and status = 'pending' and payout_id is null;

  get diagnostics v_count = row_count;
  if v_count <> cardinality(p_commission_ids) then
    raise exception 'Payout could not be recorded safely.' using errcode = '40001';
  end if;
  return v_payout_id;
end;
$$;

revoke all on function public.record_stockpilot_referral_payout(uuid[], text, text) from public, anon, authenticated;
grant execute on function public.record_stockpilot_referral_payout(uuid[], text, text) to authenticated;
