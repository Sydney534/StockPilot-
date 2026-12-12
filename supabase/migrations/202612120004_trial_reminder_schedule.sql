-- Schedule an in-app reminder approximately 48 hours before a Business trial ends.
-- pg_cron is enabled for the hourly job. The function is not callable by app users.

create extension if not exists pg_cron with schema pg_catalog;
grant usage on schema cron to postgres;
grant all privileges on all tables in schema cron to postgres;

alter table public.account_subscriptions
add column if not exists trial_reminder_sent_at timestamptz;

create or replace function public.send_stockpilot_trial_reminders()
returns integer
language plpgsql
security definer
set search_path = ''
as $fn$
declare
  v_user_id uuid;
  v_sent_count integer := 0;
begin
  for v_user_id in
    select s.user_id
    from public.account_subscriptions s
    where s.subscription_status = 'trialing'
      and s.trial_ends_at > now()
      and s.trial_ends_at <= now() + interval '48 hours'
      and s.trial_reminder_sent_at is null
    for update skip locked
  loop
    insert into public.notifications (
      user_id, category, title, message, is_read
    )
    values (
      v_user_id,
      'account',
      'Your free trial ends soon',
      'Your free trial ends in 2 days. Keep your staff access and backup features by upgrading to Business for ₦10,000/month.',
      false
    );

    update public.account_subscriptions
    set trial_reminder_sent_at = now()
    where user_id = v_user_id;

    v_sent_count := v_sent_count + 1;
  end loop;

  return v_sent_count;
end;
$fn$;

revoke all on function public.send_stockpilot_trial_reminders() from public, anon, authenticated;

do $block$
declare
  v_job_id bigint;
begin
  select jobid into v_job_id
  from cron.job
  where jobname = 'stockpilot-trial-reminders';

  if v_job_id is not null then
    perform cron.unschedule(v_job_id);
  end if;

  perform cron.schedule(
    'stockpilot-trial-reminders',
    '0 * * * *',
    'select public.send_stockpilot_trial_reminders();'
  );
end;
$block$;
