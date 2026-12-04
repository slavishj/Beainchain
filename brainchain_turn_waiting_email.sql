begin;

-- Expose elapsed time for a game's current turn only to its two players.
create or replace function public.bc_turn_waiting(p_code text default null)
returns table(game_code text, waiting_seconds bigint)
language sql stable security definer set search_path = '' as $$
  select g.invite_code,
    greatest(0, floor(extract(epoch from (clock_timestamp() - c.started_at)))::bigint)
  from public.brainchain_games g
  join public.bc_turn_clock c on c.game_code = g.invite_code
  where g.status = 'active'
    and (p_code is null or g.invite_code = upper(trim(p_code)))
    and auth.uid() is not null
    and auth.uid() in (g.player_one_id, g.player_two_id)
$$;
revoke all on function public.bc_turn_waiting(text) from public, anon;
grant execute on function public.bc_turn_waiting(text) to authenticated;

-- Players can opt in to email alerts for turns that begin after they opt in.
create table if not exists public.bc_turn_email_preferences (
  owner uuid primary key references auth.users(id) on delete cascade,
  enabled boolean not null default false,
  enabled_at timestamptz
);
create table if not exists public.bc_turn_email_config (
  id boolean primary key default true check (id),
  configured boolean not null default false
);
insert into public.bc_turn_email_config(id) values (true) on conflict (id) do nothing;
create table if not exists public.bc_turn_email_jobs (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null references auth.users(id) on delete cascade,
  game_code text not null references public.brainchain_games(invite_code) on delete cascade,
  turn_started_at timestamptz not null,
  status text not null default 'pending' check (status in ('pending', 'sending', 'sent')),
  due timestamptz not null default clock_timestamp(),
  lease uuid,
  sent_at timestamptz,
  unique (owner, game_code, turn_started_at)
);
create index if not exists bc_turn_email_jobs_due on public.bc_turn_email_jobs (due) where status <> 'sent';
alter table public.bc_turn_email_preferences enable row level security;
alter table public.bc_turn_email_config enable row level security;
alter table public.bc_turn_email_jobs enable row level security;
revoke all on public.bc_turn_email_preferences, public.bc_turn_email_config, public.bc_turn_email_jobs from public, anon, authenticated;
grant select, insert, update, delete on public.bc_turn_email_preferences, public.bc_turn_email_jobs to service_role;
grant select, update on public.bc_turn_email_config to service_role;

create or replace function public.bc_turn_email_status()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  viewer uuid := auth.uid();
  account auth.users%rowtype;
  enabled_value boolean;
  ready_value boolean;
begin
  if viewer is null then raise exception 'Sign in to manage email alerts'; end if;
  select * into account from auth.users where id = viewer;
  select coalesce(p.enabled, false) into enabled_value
    from public.bc_turn_email_preferences p where p.owner = viewer;
  select c.configured into ready_value from public.bc_turn_email_config c where c.id = true;
  return jsonb_build_object(
    'enabled', coalesce(enabled_value, false),
    'emailConfirmed', account.email_confirmed_at is not null,
    'email', case when account.email_confirmed_at is not null then account.email else null end,
    'ready', coalesce(ready_value, false)
  );
end;
$$;
revoke all on function public.bc_turn_email_status() from public, anon;
grant execute on function public.bc_turn_email_status() to authenticated;

create or replace function public.bc_turn_email_set(p_enabled boolean)
returns void language plpgsql security definer set search_path = '' as $$
declare viewer uuid := auth.uid();
begin
  if viewer is null then raise exception 'Sign in to manage email alerts'; end if;
  if coalesce(p_enabled, false) and not exists (
    select 1 from auth.users u where u.id = viewer and u.email_confirmed_at is not null and u.email is not null
  ) then raise exception 'Add and verify your email in Profile → Account details first'; end if;
  insert into public.bc_turn_email_preferences(owner, enabled, enabled_at)
  values (viewer, coalesce(p_enabled, false), case when p_enabled then clock_timestamp() else null end)
  on conflict (owner) do update set enabled = excluded.enabled, enabled_at = excluded.enabled_at;
end;
$$;
revoke all on function public.bc_turn_email_set(boolean) from public, anon;
grant execute on function public.bc_turn_email_set(boolean) to authenticated;

-- Called only by the existing service-role push dispatcher.
create or replace function public.bc_turn_email_claim()
returns table(job_id uuid, lease uuid, recipient_email text, game_code text)
language plpgsql security definer set search_path = '' as $$
begin
  insert into public.bc_turn_email_jobs(owner, game_code, turn_started_at)
  select p.owner, g.invite_code, c.started_at
  from public.bc_turn_email_preferences p
  join auth.users u on u.id = p.owner and u.email_confirmed_at is not null and u.email is not null
  join public.brainchain_games g on g.status = 'active' and (
    (g.current_player = 1 and g.player_one_id = p.owner) or
    (g.current_player = 2 and g.player_two_id = p.owner)
  )
  join public.bc_turn_clock c on c.game_code = g.invite_code
  where p.enabled and p.enabled_at is not null and c.started_at >= p.enabled_at
  on conflict (owner, game_code, turn_started_at) do nothing;

  return query
  with batch as (
    select j.id, j.owner, j.game_code
    from public.bc_turn_email_jobs j
    join public.bc_turn_email_preferences p on p.owner = j.owner and p.enabled
    join public.brainchain_games g on g.invite_code = j.game_code and g.status = 'active' and (
      (g.current_player = 1 and g.player_one_id = j.owner) or
      (g.current_player = 2 and g.player_two_id = j.owner)
    )
    join public.bc_turn_clock c on c.game_code = j.game_code and c.started_at = j.turn_started_at
    where j.status <> 'sent' and j.due <= clock_timestamp()
    order by j.due
    limit 25
    for update of j skip locked
  )
  update public.bc_turn_email_jobs j
    set status = 'sending', lease = gen_random_uuid(), due = clock_timestamp() + interval '2 minutes'
  from batch b, auth.users u
  where j.id = b.id and u.id = j.owner and u.email_confirmed_at is not null
  returning j.id, j.lease, u.email::text, j.game_code;
end;
$$;

create or replace function public.bc_turn_email_finish(p_job uuid, p_lease uuid, p_success boolean)
returns void language sql security definer set search_path = '' as $$
  update public.bc_turn_email_jobs
  set status = case when p_success then 'sent' else 'pending' end,
      sent_at = case when p_success then clock_timestamp() else null end,
      due = case when p_success then due else clock_timestamp() + interval '10 minutes' end,
      lease = null
  where id = p_job and lease = p_lease and status = 'sending'
$$;
revoke all on function public.bc_turn_email_claim(), public.bc_turn_email_finish(uuid, uuid, boolean) from public, anon, authenticated;
grant execute on function public.bc_turn_email_claim(), public.bc_turn_email_finish(uuid, uuid, boolean) to service_role;

-- The dispatcher validates its private UUID in x-bc-dispatch itself. Keep JWT
-- verification off for this server-to-server call and send the publishable key
-- only as the apikey header (publishable keys are not JWT bearer tokens).
create extension if not exists pg_cron;
create extension if not exists pg_net;
do $$
declare old_job bigint;
begin
  for old_job in select jobid from cron.job where jobname = 'brainchain-email-turns' loop
    perform cron.unschedule(old_job);
  end loop;
  for old_job in select jobid from cron.job where jobname = 'brainchain-push' loop
    perform cron.unschedule(old_job);
  end loop;
  perform cron.schedule('brainchain-push', '* * * * *', $job$
    select net.http_post(
      url := 'https://hsdvkdvimzyyyjdhbtzb.supabase.co/functions/v1/brainchain-push',
      headers := jsonb_build_object(
        'Content-Type', 'application/json',
        'apikey', 'sb_publishable_r5S0XJMRaDBOXIhiXzslFA_tUYSHuAR',
        'x-bc-dispatch', dispatcher::text
      ),
      body := '{}'::jsonb,
      timeout_milliseconds := 35000
    ) from public.bc_push_config
    where public_key is null or exists(
      select 1 from public.bc_push_devices d
      where d.due <= now() and d.baseline <> public.bc_push_items(d.owner)
    );
  $job$);
  perform cron.schedule('brainchain-email-turns', '* * * * *', $job$
    select net.http_post(
      url := 'https://hsdvkdvimzyyyjdhbtzb.supabase.co/functions/v1/brainchain-push',
      headers := jsonb_build_object(
        'Content-Type', 'application/json',
        'apikey', 'sb_publishable_r5S0XJMRaDBOXIhiXzslFA_tUYSHuAR',
        'x-bc-dispatch', dispatcher::text
      ),
      body := '{}'::jsonb,
      timeout_milliseconds := 35000
    ) from public.bc_push_config where id = true;
  $job$);
end;
$$;

commit;
