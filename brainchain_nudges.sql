begin;

create table public.bc_game_nudges (
  id bigint generated always as identity primary key,
  game_code text not null references public.brainchain_games(invite_code) on delete cascade,
  sender_id uuid not null references auth.users(id) on delete cascade,
  recipient_id uuid not null references auth.users(id) on delete cascade,
  word_number integer not null,
  created_at timestamptz not null default clock_timestamp(),
  read_at timestamptz,
  check (sender_id <> recipient_id)
);
create index bc_game_nudges_sender_idx
  on public.bc_game_nudges (game_code, sender_id, created_at desc);
create index bc_game_nudges_unread_idx
  on public.bc_game_nudges (recipient_id, game_code, word_number, id desc)
  where read_at is null;
alter table public.bc_game_nudges enable row level security;
revoke all on public.bc_game_nudges from public, anon, authenticated;

create function public.bc_nudge_send(p_code text) returns timestamptz
language plpgsql security definer set search_path = '' as $$
declare
  u uuid := auth.uid();
  g public.brainchain_games%rowtype;
  recipient uuid;
  last_sent timestamptz;
  sent timestamptz;
begin
  if u is null then raise exception 'Sign in first'; end if;
  select * into g from public.brainchain_games
    where invite_code = upper(trim(p_code)) for update;
  if not found or g.status <> 'active' or g.player_two_id is null
     or u not in (g.player_one_id, g.player_two_id) or g.player_one_id is null then
    raise exception 'Game unavailable';
  end if;
  recipient := case when g.current_player = 1 then g.player_one_id else g.player_two_id end;
  if recipient is null or recipient = u then raise exception 'It is not your opponent’s turn'; end if;
  select max(n.created_at) into last_sent from public.bc_game_nudges n
    where n.game_code = g.invite_code and n.sender_id = u
      and n.word_number = g.word_number and n.recipient_id = recipient;
  sent := clock_timestamp();
  if last_sent is not null and sent < last_sent + interval '24 hours' then
    raise exception 'You can nudge this friend again in 24 hours';
  end if;
  insert into public.bc_game_nudges(game_code, sender_id, recipient_id, word_number, created_at)
    values (g.invite_code, u, recipient, g.word_number, sent);
  return sent + interval '24 hours';
end;
$$;

create function public.bc_nudge_status(p_code text default null)
returns table(game_code text, next_allowed_at timestamptz, received_at timestamptz, sender_name text)
language sql stable security definer set search_path = '' as $$
  select g.invite_code, own.last_sent + interval '24 hours', incoming.created_at, incoming.screen_name
  from public.brainchain_games g
  left join lateral (
    select max(n.created_at) as last_sent from public.bc_game_nudges n
    where n.game_code = g.invite_code and n.sender_id = auth.uid()
      and n.word_number = g.word_number
      and n.recipient_id = (case when g.current_player = 1 then g.player_one_id else g.player_two_id end)
  ) own on true
  left join lateral (
    select n.created_at, p.screen_name from public.bc_game_nudges n
    left join public.brainchain_profiles p on p.user_id = n.sender_id
    where n.game_code = g.invite_code and n.recipient_id = auth.uid()
      and n.word_number = g.word_number and n.read_at is null
      and (case when g.current_player = 1 then g.player_one_id else g.player_two_id end) = auth.uid()
    order by n.id desc limit 1
  ) incoming on true
  where auth.uid() is not null and g.status = 'active'
    and auth.uid() in (g.player_one_id, g.player_two_id)
    and (p_code is null or g.invite_code = upper(trim(p_code)));
$$;

create function public.bc_nudge_read(p_code text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null then raise exception 'Sign in first'; end if;
  update public.bc_game_nudges set read_at = clock_timestamp()
    where game_code = upper(trim(p_code)) and recipient_id = auth.uid() and read_at is null;
end;
$$;
revoke all on function public.bc_nudge_send(text), public.bc_nudge_status(text), public.bc_nudge_read(text)
  from public, anon, authenticated;
grant execute on function public.bc_nudge_send(text), public.bc_nudge_status(text), public.bc_nudge_read(text)
  to authenticated;

create or replace function public.bc_push_items(u uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
 select coalesce(jsonb_object_agg(key,jsonb_build_array(version,n)), '{}'::jsonb) from (
 select 'turn:'||g.invite_code key, coalesce(c.started_at::text,g.word_number::text) version, 1::bigint n
 from public.brainchain_games g left join public.bc_turn_clock c on c.game_code=g.invite_code
 where g.status='active' and (g.current_player=1 and g.player_one_id=u or g.current_player=2 and g.player_two_id=u)
 union all
 select 'chat:'||m.game_code,max(m.id)::text,count(*) from public.brainchain_chat_messages m
 join public.brainchain_games g on g.invite_code=m.game_code
 left join public.bc_push_chat_state r on r.owner=u and r.code=m.game_code
 where u in (g.player_one_id,g.player_two_id) and m.sender_id<>u and m.id>coalesce(r.seen,0) and not coalesce(r.muted,false)
 group by m.game_code
 union all
 select 'nudge:'||n.game_code,max(n.id)::text,count(*) from public.bc_game_nudges n
 join public.brainchain_games g on g.invite_code=n.game_code
 where n.recipient_id=u and n.read_at is null and g.status='active'
   and n.word_number=g.word_number
   and (case when g.current_player=1 then g.player_one_id else g.player_two_id end)=u
 group by n.game_code
 union all
 select (case when m.from_admin then 'mail:' else 'admin:' end)||m.thread_id,max(m.id)::text,count(*)
 from public.bc_mail_messages m join public.bc_mail_threads t on t.id=m.thread_id
 left join public.bc_mail_reads r on r.thread_id=t.id and r.user_id=u and r.as_admin=(not m.from_admin)
 where m.id>coalesce(r.last_read,0) and (
 m.from_admin and (t.player_id=u or t.player_id is null) or
 not m.from_admin and exists(select 1 from public.bc_mail_admins a where a.user_id=u))
 group by m.from_admin,m.thread_id
 ) items
$$;

commit;
