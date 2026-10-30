-- Pulsebreak (LZ APPs) — social: amigos, bloqueios, privacidade, presença online, notificações no app, mensagens
-- privadas e histórico de atividade. Tudo por RPC com sessão conferida; bloqueio vale nos dois sentidos para
-- mensagens, pedidos de amizade, seguir, presença e atividade. Denúncia de mensagem entra na fila de moderação.
-- Aditiva: tabelas/funções novas, amplia o CHECK de denúncias e redefine report_content e mod_list_reports (os
-- casos antigos iguais, mais "message").

-- ------------------------------------------------------------------------------------------------------------
-- Privacidade, bloqueios, presença

create table public.user_privacy (
  user_id        uuid primary key references public.profiles (id) on delete cascade,
  show_online    text not null default 'friends' check (show_online in ('everyone', 'friends', 'nobody')),
  allow_messages text not null default 'friends' check (allow_messages in ('everyone', 'friends', 'nobody')),
  allow_requests boolean not null default true,
  show_activity  text not null default 'everyone' check (show_activity in ('everyone', 'friends', 'nobody')),
  updated_at     timestamptz not null default now()
);
alter table public.user_privacy enable row level security;
revoke all on public.user_privacy from public, anon, authenticated;

create table public.blocks (
  blocker_id uuid not null references public.profiles (id) on delete cascade,
  blocked_id uuid not null references public.profiles (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker_id, blocked_id),
  check (blocker_id <> blocked_id)
);
create index blocks_blocked on public.blocks (blocked_id);
alter table public.blocks enable row level security;
revoke all on public.blocks from public, anon, authenticated;

create table public.presence (
  user_id   uuid primary key references public.profiles (id) on delete cascade,
  last_seen timestamptz not null default now(),
  activity  text not null default 'menu' check (activity in ('menu', 'playing', 'editing', 'community'))
);
alter table public.presence enable row level security;
revoke all on public.presence from public, anon, authenticated;

create function pb_private.blocked_between(a uuid, b uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.blocks where (blocker_id = a and blocked_id = b) or (blocker_id = b and blocked_id = a));
$$;

create function pb_private.privacy(p_uid uuid) returns public.user_privacy
language sql stable security definer set search_path = '' as $$
  select coalesce((select x from public.user_privacy x where x.user_id = p_uid),
                  row(p_uid, 'friends', 'friends', true, 'everyone', now())::public.user_privacy);
$$;

-- ------------------------------------------------------------------------------------------------------------
-- Amizade

create table public.friend_requests (
  from_id    uuid not null references public.profiles (id) on delete cascade,
  to_id      uuid not null references public.profiles (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (from_id, to_id),
  check (from_id <> to_id)
);
create index friend_requests_to on public.friend_requests (to_id, created_at desc);
alter table public.friend_requests enable row level security;
revoke all on public.friend_requests from public, anon, authenticated;

create table public.friendships (
  user_a     uuid not null references public.profiles (id) on delete cascade,
  user_b     uuid not null references public.profiles (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_a, user_b),
  check (user_a < user_b)
);
create index friendships_b on public.friendships (user_b);
alter table public.friendships enable row level security;
revoke all on public.friendships from public, anon, authenticated;

create function pb_private.are_friends(a uuid, b uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.friendships where user_a = least(a, b) and user_b = greatest(a, b));
$$;

-- quem pode ver algo de p_owner segundo a regra ('everyone' | 'friends' | 'nobody')
create function pb_private.visible_to(p_rule text, p_owner uuid, p_viewer uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  -- sempre true/false (sem login, p_viewer é null: comparação com null não pode virar "visível")
  select coalesce(p_owner = p_viewer, false) or (
    not coalesce(pb_private.blocked_between(p_owner, p_viewer), false) and (
      p_rule = 'everyone' or (p_rule = 'friends' and p_viewer is not null and pb_private.are_friends(p_owner, p_viewer))));
$$;

-- presença que p_viewer pode ver (null = escondida)
create function pb_private.presence_of(p_uid uuid, p_viewer uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select case when pb_private.visible_to((pb_private.privacy(p_uid)).show_online, p_uid, p_viewer) then
    (select jsonb_build_object('online', pr.last_seen > now() - interval '2 minutes', 'last_seen', pr.last_seen, 'activity', pr.activity)
     from public.presence pr where pr.user_id = p_uid)
  end;
$$;

-- ------------------------------------------------------------------------------------------------------------
-- Notificações (no app) e mensagens privadas

create table public.notifications (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references public.profiles (id) on delete cascade,
  kind       text not null check (kind in ('friend_request', 'friend_accept', 'follow', 'comment', 'reply', 'graded', 'featured', 'message')),
  actor_id   uuid references public.profiles (id) on delete cascade,
  ref        jsonb not null default '{}',
  created_at timestamptz not null default now(),
  read_at    timestamptz
);
create index notifications_user on public.notifications (user_id, id desc);
create index notifications_unread on public.notifications (user_id) where read_at is null;
alter table public.notifications enable row level security;
revoke all on public.notifications from public, anon, authenticated;

create function pb_private.notify(p_user uuid, p_kind text, p_actor uuid, p_ref jsonb default '{}') returns void
language plpgsql security definer set search_path = '' as $$
begin
  if p_user is null or p_user = p_actor then return; end if;
  if p_actor is not null and pb_private.blocked_between(p_user, p_actor) then return; end if;
  -- mensagens: uma notificação não lida por conversa (não enche a lista)
  if p_kind = 'message' and exists (select 1 from public.notifications where user_id = p_user and kind = 'message' and actor_id = p_actor and read_at is null) then
    return;
  end if;
  insert into public.notifications (user_id, kind, actor_id, ref) values (p_user, p_kind, p_actor, coalesce(p_ref, '{}'));
  -- guarda só as 200 mais recentes por jogador
  if random() < 0.05 then
    delete from public.notifications where user_id = p_user and id < (select min(id) from (select id from public.notifications where user_id = p_user order by id desc limit 200) k);
  end if;
end $$;

create table public.messages (
  id           bigint generated always as identity primary key,
  sender_id    uuid not null references public.profiles (id) on delete cascade,
  recipient_id uuid not null references public.profiles (id) on delete cascade,
  body         text not null check (char_length(btrim(body)) between 1 and 500 and body !~ '[‪-‮⁦-⁩]'),
  created_at   timestamptz not null default now(),
  read_at      timestamptz,
  check (sender_id <> recipient_id)
);
create index messages_pair on public.messages (least(sender_id, recipient_id), greatest(sender_id, recipient_id), id desc);
create index messages_unread on public.messages (recipient_id) where read_at is null;
alter table public.messages enable row level security;
revoke all on public.messages from public, anon, authenticated;

-- ------------------------------------------------------------------------------------------------------------
-- Gatilhos: seguir respeita bloqueio; notificações de seguir, comentário, resposta, Grade, destaque

create function pb_private.on_follow() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if pb_private.blocked_between(new.follower_id, new.followee_id) then raise exception 'pb:blocked'; end if;
  -- já seguia (insert com "on conflict do nothing" também passa por aqui): sem notificação repetida
  if not exists (select 1 from public.follows where follower_id = new.follower_id and followee_id = new.followee_id) then
    perform pb_private.notify(new.followee_id, 'follow', new.follower_id);
  end if;
  return new;
end $$;
create trigger follows_notify before insert on public.follows for each row execute function pb_private.on_follow();

create function pb_private.on_comment() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v_creator uuid; v_parent_author uuid; v_title text;
begin
  select creator_id, title into v_creator, v_title from public.levels where id = new.level_id;
  if new.parent_id is not null then
    select user_id into v_parent_author from public.level_comments where id = new.parent_id;
    perform pb_private.notify(v_parent_author, 'reply', new.user_id, jsonb_build_object('level_id', new.level_id, 'title', v_title, 'comment_id', new.id));
  end if;
  if v_creator is distinct from v_parent_author then
    perform pb_private.notify(v_creator, 'comment', new.user_id, jsonb_build_object('level_id', new.level_id, 'title', v_title, 'comment_id', new.id));
  end if;
  return new;
end $$;
create trigger comments_notify after insert on public.level_comments for each row execute function pb_private.on_comment();

create function pb_private.on_level_graded() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.grade is not null and new.grade is distinct from old.grade then
    perform pb_private.notify(new.creator_id, 'graded', null, jsonb_build_object('level_id', new.id, 'title', new.title, 'grade', new.grade, 'tier', new.rated_tier));
  end if;
  return new;
end $$;
create trigger levels_graded_notify after update of grade on public.levels for each row execute function pb_private.on_level_graded();

create function pb_private.on_featured() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  perform pb_private.notify((select creator_id from public.levels where id = new.level_id), 'featured', null,
    jsonb_build_object('level_id', new.level_id, 'kind', new.kind, 'title', (select title from public.levels where id = new.level_id)));
  return new;
end $$;
create trigger featured_notify after insert on public.featured_levels for each row execute function pb_private.on_featured();

-- ------------------------------------------------------------------------------------------------------------
-- RPCs

create function pb_private.user_brief(p_uid uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('public_id', p.public_id, 'username', p.username, 'display_name', p.display_name)
  from public.profiles p where p.id = p_uid;
$$;

create function pb_private.target_user(p_public_id bigint, p_me uuid) returns uuid
language plpgsql stable security definer set search_path = '' as $$
declare v uuid := pb_private.profile_by_public_id(p_public_id);
begin
  if v is null then raise exception 'pb:user_not_found'; end if;
  if v = p_me then raise exception 'pb:no_self'; end if;
  return v;
end $$;

create function public.my_social() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_user(false); v_p public.user_privacy := pb_private.privacy(v_uid);
begin
  return jsonb_build_object(
    'privacy', jsonb_build_object('show_online', v_p.show_online, 'allow_messages', v_p.allow_messages, 'allow_requests', v_p.allow_requests, 'show_activity', v_p.show_activity),
    'unread_notifications', (select count(*) from public.notifications where user_id = v_uid and read_at is null),
    'unread_messages', (select count(*) from public.messages m where m.recipient_id = v_uid and m.read_at is null
                          and not pb_private.blocked_between(m.sender_id, v_uid)),
    'incoming_requests', (select count(*) from public.friend_requests where to_id = v_uid));
end $$;

create function public.set_privacy(p_show_online text, p_allow_messages text, p_allow_requests boolean, p_show_activity text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_user(true);
begin
  insert into public.user_privacy (user_id, show_online, allow_messages, allow_requests, show_activity)
  values (v_uid, p_show_online, p_allow_messages, coalesce(p_allow_requests, true), p_show_activity)
  on conflict (user_id) do update set show_online = excluded.show_online, allow_messages = excluded.allow_messages,
    allow_requests = excluded.allow_requests, show_activity = excluded.show_activity, updated_at = now();
  return public.my_social();
end $$;

create function public.touch_presence(p_activity text default 'menu') returns void
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_user(false);
begin
  insert into public.presence (user_id, last_seen, activity) values (v_uid, now(), coalesce(p_activity, 'menu'))
  on conflict (user_id) do update set last_seen = now(), activity = excluded.activity
  where public.presence.last_seen < now() - interval '20 seconds' or public.presence.activity <> excluded.activity;
end $$;

-- relação comigo, presença e o que posso fazer (para o perfil público)
create function public.profile_social(p_public_id bigint) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_me uuid := auth.uid(); v_t uuid := pb_private.profile_by_public_id(p_public_id); v_p public.user_privacy;
begin
  if v_t is null then raise exception 'pb:user_not_found'; end if;
  v_p := pb_private.privacy(v_t);
  return jsonb_build_object(
    'presence', pb_private.presence_of(v_t, v_me),
    'friend', case
      when v_me is null or v_me = v_t then 'none'
      when pb_private.are_friends(v_me, v_t) then 'friends'
      when exists (select 1 from public.friend_requests where from_id = v_me and to_id = v_t) then 'requested'
      when exists (select 1 from public.friend_requests where from_id = v_t and to_id = v_me) then 'incoming'
      else 'none' end,
    'blocked_by_me', v_me is not null and exists (select 1 from public.blocks where blocker_id = v_me and blocked_id = v_t),
    'can_message', v_me is not null and v_me <> v_t and not pb_private.blocked_between(v_me, v_t)
      and pb_private.visible_to(v_p.allow_messages, v_t, v_me),
    'can_request', v_me is not null and v_me <> v_t and v_p.allow_requests and not pb_private.blocked_between(v_me, v_t),
    'friends', (select count(*) from public.friendships where user_a = v_t or user_b = v_t));
end $$;

create function public.send_friend_request(p_public_id bigint) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_user(true); v_t uuid := pb_private.target_user(p_public_id, v_uid);
begin
  if pb_private.blocked_between(v_uid, v_t) then raise exception 'pb:blocked'; end if;
  if pb_private.are_friends(v_uid, v_t) then return public.profile_social(p_public_id); end if;
  -- o outro já tinha pedido: vira amizade
  if exists (select 1 from public.friend_requests where from_id = v_t and to_id = v_uid) then
    delete from public.friend_requests where from_id = v_t and to_id = v_uid;
    insert into public.friendships (user_a, user_b) values (least(v_uid, v_t), greatest(v_uid, v_t)) on conflict do nothing;
    perform pb_private.notify(v_t, 'friend_accept', v_uid);
    return public.profile_social(p_public_id);
  end if;
  if not (pb_private.privacy(v_t)).allow_requests then raise exception 'pb:requests_closed'; end if;
  perform pb_private.rate_limit(v_uid, 'friend_request', 30, interval '1 hour');
  if (select count(*) from public.friend_requests where from_id = v_uid) >= 100 then raise exception 'pb:too_many_requests'; end if;
  insert into public.friend_requests (from_id, to_id) values (v_uid, v_t) on conflict do nothing;
  if found then perform pb_private.notify(v_t, 'friend_request', v_uid); end if;
  return public.profile_social(p_public_id);
end $$;

create function public.respond_friend_request(p_public_id bigint, p_accept boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_user(true); v_t uuid := pb_private.target_user(p_public_id, v_uid);
begin
  delete from public.friend_requests where from_id = v_t and to_id = v_uid;
  if not found then raise exception 'pb:request_not_found'; end if;
  if p_accept then
    if pb_private.blocked_between(v_uid, v_t) then raise exception 'pb:blocked'; end if;
    insert into public.friendships (user_a, user_b) values (least(v_uid, v_t), greatest(v_uid, v_t)) on conflict do nothing;
    perform pb_private.notify(v_t, 'friend_accept', v_uid);
  end if;
  delete from public.notifications where user_id = v_uid and kind = 'friend_request' and actor_id = v_t;
  return public.profile_social(p_public_id);
end $$;

-- desfaz amizade ou cancela o pedido que eu fiz
create function public.remove_friend(p_public_id bigint) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_user(true); v_t uuid := pb_private.target_user(p_public_id, v_uid);
begin
  delete from public.friendships where user_a = least(v_uid, v_t) and user_b = greatest(v_uid, v_t);
  delete from public.friend_requests where from_id = v_uid and to_id = v_t;
  return public.profile_social(p_public_id);
end $$;

create function public.list_friends() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_user(false);
begin
  return jsonb_build_object(
    'friends', coalesce((select jsonb_agg(pb_private.user_brief(f.other) || jsonb_build_object('since', f.created_at, 'presence', pb_private.presence_of(f.other, v_uid))
                          order by (select last_seen from public.presence where user_id = f.other) desc nulls last)
                        from (select case when user_a = v_uid then user_b else user_a end as other, created_at from public.friendships
                              where user_a = v_uid or user_b = v_uid) f), '[]'::jsonb),
    'incoming', coalesce((select jsonb_agg(pb_private.user_brief(r.from_id) || jsonb_build_object('at', r.created_at) order by r.created_at desc)
                         from public.friend_requests r where r.to_id = v_uid), '[]'::jsonb),
    'outgoing', coalesce((select jsonb_agg(pb_private.user_brief(r.to_id) || jsonb_build_object('at', r.created_at) order by r.created_at desc)
                         from public.friend_requests r where r.from_id = v_uid), '[]'::jsonb));
end $$;

-- bloquear: desfaz amizade, pedidos e "seguir" nos dois sentidos; esconde presença, atividade e mensagens
create function public.block_user(p_public_id bigint) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_user(true); v_t uuid := pb_private.target_user(p_public_id, v_uid);
begin
  perform pb_private.rate_limit(v_uid, 'block', 60, interval '1 hour');
  insert into public.blocks (blocker_id, blocked_id) values (v_uid, v_t) on conflict do nothing;
  delete from public.friendships where user_a = least(v_uid, v_t) and user_b = greatest(v_uid, v_t);
  delete from public.friend_requests where (from_id = v_uid and to_id = v_t) or (from_id = v_t and to_id = v_uid);
  delete from public.follows where (follower_id = v_uid and followee_id = v_t) or (follower_id = v_t and followee_id = v_uid);
  delete from public.notifications where user_id = v_uid and actor_id = v_t;
  return public.profile_social(p_public_id);
end $$;

create function public.unblock_user(p_public_id bigint) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_user(true); v_t uuid := pb_private.target_user(p_public_id, v_uid);
begin
  delete from public.blocks where blocker_id = v_uid and blocked_id = v_t;
  return public.profile_social(p_public_id);
end $$;

create function public.list_blocks() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_user(false);
begin
  return coalesce((select jsonb_agg(pb_private.user_brief(b.blocked_id) || jsonb_build_object('at', b.created_at) order by b.created_at desc)
                   from public.blocks b where b.blocker_id = v_uid), '[]'::jsonb);
end $$;

create function public.list_notifications(p_offset int default 0, p_limit int default 30) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_user(false);
begin
  return coalesce((select jsonb_agg(jsonb_build_object('id', n.id, 'kind', n.kind, 'ref', n.ref, 'created_at', n.created_at, 'read', n.read_at is not null,
                     'actor', case when n.actor_id is null then null else pb_private.user_brief(n.actor_id) end) order by n.id desc)
                   from (select * from public.notifications where user_id = v_uid order by id desc offset greatest(0, p_offset) limit least(greatest(1, p_limit), 100)) n), '[]'::jsonb);
end $$;

create function public.mark_notifications_read(p_ids bigint[] default null) returns int
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_user(false); v_n int;
begin
  update public.notifications set read_at = now() where user_id = v_uid and read_at is null and (p_ids is null or id = any (p_ids));
  get diagnostics v_n = row_count;
  return v_n;
end $$;

create function public.send_message(p_public_id bigint, p_body text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_user(true); v_t uuid := pb_private.target_user(p_public_id, v_uid); v_id bigint;
begin
  if pb_private.blocked_between(v_uid, v_t) then raise exception 'pb:blocked'; end if;
  if not pb_private.visible_to((pb_private.privacy(v_t)).allow_messages, v_t, v_uid) then raise exception 'pb:messages_closed'; end if;
  perform pb_private.rate_limit(v_uid, 'message', 30, interval '1 minute');
  perform pb_private.rate_limit(v_uid, 'message_day', 500, interval '1 day');
  insert into public.messages (sender_id, recipient_id, body) values (v_uid, v_t, btrim(p_body)) returning id into v_id;
  perform pb_private.notify(v_t, 'message', v_uid);
  return jsonb_build_object('id', v_id, 'created_at', now());
end $$;

create function public.list_conversations() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_user(false);
begin
  return coalesce((
    select jsonb_agg(pb_private.user_brief(c.other) || jsonb_build_object('last', jsonb_build_object('body', left(m.body, 120), 'mine', m.sender_id = v_uid, 'at', m.created_at),
             'unread', (select count(*) from public.messages u where u.sender_id = c.other and u.recipient_id = v_uid and u.read_at is null))
           order by m.id desc)
    from (select case when sender_id = v_uid then recipient_id else sender_id end as other, max(id) as last_id
          from public.messages where sender_id = v_uid or recipient_id = v_uid group by 1) c
    join public.messages m on m.id = c.last_id
    where not exists (select 1 from public.blocks b where b.blocker_id = v_uid and b.blocked_id = c.other)), '[]'::jsonb);
end $$;

create function public.get_messages(p_public_id bigint, p_before bigint default null, p_limit int default 40) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_user(false); v_t uuid := pb_private.target_user(p_public_id, v_uid);
begin
  return coalesce((
    select jsonb_agg(jsonb_build_object('id', m.id, 'mine', m.sender_id = v_uid, 'body', m.body, 'at', m.created_at, 'read', m.read_at is not null) order by m.id)
    from (select * from public.messages
          where ((sender_id = v_uid and recipient_id = v_t) or (sender_id = v_t and recipient_id = v_uid)) and (p_before is null or id < p_before)
          order by id desc limit least(greatest(1, p_limit), 100)) m), '[]'::jsonb);
end $$;

create function public.mark_conversation_read(p_public_id bigint) returns int
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_user(false); v_t uuid := pb_private.target_user(p_public_id, v_uid); v_n int;
begin
  update public.messages set read_at = now() where sender_id = v_t and recipient_id = v_uid and read_at is null;
  get diagnostics v_n = row_count;
  update public.notifications set read_at = now() where user_id = v_uid and kind = 'message' and actor_id = v_t and read_at is null;
  return v_n;
end $$;

-- histórico de atividade público (conclusões verificadas, fases publicadas, conquistas), conforme a privacidade
create function public.user_activity(p_public_id bigint, p_offset int default 0, p_limit int default 30) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_me uuid := auth.uid(); v_t uuid := pb_private.profile_by_public_id(p_public_id);
begin
  if v_t is null then raise exception 'pb:user_not_found'; end if;
  if not pb_private.visible_to((pb_private.privacy(v_t)).show_activity, v_t, v_me) then return jsonb_build_object('hidden', true, 'items', '[]'::jsonb); end if;
  return jsonb_build_object('hidden', false, 'items', coalesce((select jsonb_agg(a order by (a ->> 'at') desc) from (
    select x.a from (
      select jsonb_build_object('kind', 'completed', 'at', c.verified_at, 'level_key', c.level_key, 'accuracy', c.accuracy,
               'title', coalesce((select o.title from public.official_levels o where o.id = c.official_id), (select l.title from public.levels l where l.id = c.level_id))) a
      from public.completions c where c.user_id = v_t
        and (c.level_id is null or exists (select 1 from public.levels l where l.id = c.level_id and l.status = 'public'))
      union all
      select jsonb_build_object('kind', 'published', 'at', l.created_at, 'level_id', l.id, 'title', l.title) from public.levels l where l.creator_id = v_t and l.status = 'public'
      union all
      select jsonb_build_object('kind', 'achievement', 'at', a.unlocked_at, 'achievement_id', a.achievement_id) from public.user_achievements a where a.user_id = v_t
    ) x order by (x.a ->> 'at') desc offset greatest(0, p_offset) limit least(greatest(1, p_limit), 60)) y(a)), '[]'::jsonb));
end $$;

-- feed: atividade recente de quem eu sigo e dos meus amigos (respeita privacidade e bloqueio de cada um)
create function public.following_feed(p_limit int default 40) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_user(false);
begin
  return coalesce((select jsonb_agg(f.a || jsonb_build_object('user', pb_private.user_brief(f.uid)) order by (f.a ->> 'at') desc) from (
    select p.uid, x.a from (
      select distinct followee_id as uid from public.follows where follower_id = v_uid
      union select case when user_a = v_uid then user_b else user_a end from public.friendships where user_a = v_uid or user_b = v_uid) p
    cross join lateral (
      select jsonb_build_object('kind', 'completed', 'at', c.verified_at, 'level_key', c.level_key, 'accuracy', c.accuracy, 'level_id', c.level_id,
               'title', coalesce((select o.title from public.official_levels o where o.id = c.official_id), (select l.title from public.levels l where l.id = c.level_id))) a
      from public.completions c where c.user_id = p.uid and c.verified_at > now() - interval '30 days'
        and (c.level_id is null or exists (select 1 from public.levels l where l.id = c.level_id and l.status = 'public'))
      union all
      select jsonb_build_object('kind', 'published', 'at', l.created_at, 'level_id', l.id, 'title', l.title) from public.levels l
      where l.creator_id = p.uid and l.status = 'public' and l.created_at > now() - interval '30 days'
    ) x
    where pb_private.visible_to((pb_private.privacy(p.uid)).show_activity, p.uid, v_uid)
    order by (x.a ->> 'at') desc limit least(greatest(1, p_limit), 100)) f), '[]'::jsonb);
end $$;

-- busca de jogador por @username (começo do nome) ou ID público; sem banidos; quem eu bloqueei não aparece
create function public.search_users(p_query text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_me uuid := auth.uid(); v_q text := lower(btrim(coalesce(p_query, '')));
begin
  if char_length(v_q) < 2 then return '[]'::jsonb; end if;
  v_q := regexp_replace(v_q, '^@', '');
  return coalesce((select jsonb_agg(pb_private.user_brief(p.id) order by (p.username_canon = v_q) desc, p.username_canon) from (
    select pr.id, pr.username_canon from public.profiles pr
    where (pr.username_canon like replace(replace(v_q, '%', ''), '_', '\_') || '%' or pr.public_id::text = v_q)
      and (pr.banned_until is null or pr.banned_until <= now())
      and (v_me is null or not exists (select 1 from public.blocks b where b.blocker_id = v_me and b.blocked_id = pr.id))
    order by (pr.username_canon = v_q) desc, pr.username_canon limit 20) p), '[]'::jsonb);
end $$;

-- ------------------------------------------------------------------------------------------------------------
-- Denúncia de mensagem (só quem participa da conversa) e prévia para a moderação

alter table public.reports drop constraint if exists reports_target_type_check;
alter table public.reports add constraint reports_target_type_check check (target_type in ('level', 'comment', 'user', 'message'));

create or replace function public.report_content(p_type text, p_target text, p_reason text, p_details text default '') returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_user(true); v_id bigint;
begin
  if p_type not in ('level', 'comment', 'user', 'message') then raise exception 'pb:bad_value'; end if;
  if p_type = 'level' and not exists (select 1 from public.levels where id::text = p_target) then raise exception 'pb:level_not_found'; end if;
  if p_type = 'comment' and not exists (select 1 from public.level_comments where id::text = p_target) then raise exception 'pb:comment_not_found'; end if;
  if p_type = 'user' and not exists (select 1 from public.profiles where public_id::text = p_target) then raise exception 'pb:user_not_found'; end if;
  if p_type = 'message' and not exists (select 1 from public.messages where id::text = p_target and recipient_id = v_uid) then raise exception 'pb:message_not_found'; end if;
  perform pb_private.rate_limit(v_uid, 'report', 10, interval '1 hour');
  insert into public.reports (reporter_id, target_type, target_id, reason, details) values (v_uid, p_type, p_target, p_reason, left(coalesce(p_details, ''), 500))
  on conflict do nothing returning id into v_id;
  return jsonb_build_object('ok', true, 'id', v_id);
end $$;

create or replace function public.mod_list_reports(p_status text default 'open', p_offset int default 0, p_limit int default 30) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_perm('reports.handle');
begin
  return coalesce((
    select jsonb_agg(jsonb_build_object('id', r.id, 'target_type', r.target_type, 'target_id', r.target_id, 'reason', r.reason,
      'details', r.details, 'status', r.status, 'created_at', r.created_at, 'resolution', r.resolution,
      'reporter', (select jsonb_build_object('public_id', p.public_id, 'username', p.username) from public.profiles p where p.id = r.reporter_id),
      'preview', case r.target_type
        when 'level' then (select jsonb_build_object('title', l.title, 'status', l.status) from public.levels l where l.id::text = r.target_id)
        when 'comment' then (select jsonb_build_object('body', c.body, 'status', c.status, 'level_id', c.level_id) from public.level_comments c where c.id::text = r.target_id)
        when 'message' then (select jsonb_build_object('body', m.body, 'at', m.created_at, 'sender', pb_private.user_brief(m.sender_id)) from public.messages m where m.id::text = r.target_id)
        else (select jsonb_build_object('username', p.username, 'display_name', p.display_name) from public.profiles p where p.public_id::text = r.target_id) end)
      order by r.created_at)
    from (select * from public.reports where status = coalesce(p_status, status) order by created_at offset greatest(0, p_offset) limit least(greatest(1, p_limit), 100)) r), '[]'::jsonb);
end $$;

-- ------------------------------------------------------------------------------------------------------------
-- Execução

do $$
declare f record;
begin
  for f in
    select p.oid::regprocedure as sig, p.proname, n.nspname
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where (n.nspname = 'public' and p.proname in ('my_social', 'set_privacy', 'touch_presence', 'profile_social', 'send_friend_request',
             'respond_friend_request', 'remove_friend', 'list_friends', 'block_user', 'unblock_user', 'list_blocks', 'list_notifications',
             'mark_notifications_read', 'send_message', 'list_conversations', 'get_messages', 'mark_conversation_read', 'user_activity',
             'following_feed', 'report_content', 'mod_list_reports', 'search_users'))
       or (n.nspname = 'pb_private' and p.proname in ('blocked_between', 'privacy', 'are_friends', 'visible_to', 'presence_of', 'notify',
             'on_follow', 'on_comment', 'on_level_graded', 'on_featured', 'user_brief', 'target_user'))
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    execute format('grant execute on function %s to service_role', f.sig);
    if f.nspname = 'public' then
      if f.proname in ('profile_social', 'user_activity', 'search_users') then
        execute format('grant execute on function %s to anon, authenticated', f.sig);
      else
        execute format('grant execute on function %s to authenticated', f.sig);
      end if;
    end if;
  end loop;
end $$;
revoke all on all tables in schema pb_private from public, anon, authenticated;
