-- Pulsebreak (LZ APPs) — economia: Tokens, loja, estilos de perfil, produtos pagos (Google Play), promoções,
-- Starter Pulse, passes (assinatura), passe da temporada (XP, níveis, missões).
--
-- Regras (decididas com o dono):
--  * Saldo e histórico de Tokens só no servidor. Ganho: primeira conclusão que conta para o RATE (mesma regra, por
--    dificuldade), níveis do passe, compras. Gasto: só itens visuais. Nada compra progresso, RATE ou ranking.
--  * Compra real só depois que a Edge Function "billing" confere a compra na API do Google Play (svc_grant_purchase).
--    Reembolso/chargeback retira o crédito: os Tokens podem ficar negativos e a loja fica bloqueada até compensar.
--  * Preços em Tokens, pacotes, promoções e a janela do Starter são editados no painel (permissão economy.manage,
--    só Owner e Dev Owner) e tudo vai para a auditoria. O preço cobrado em dinheiro é o do produto na Play Console;
--    o rótulo de preço daqui é o que o app mostra quando a Play não informa.
-- Aditiva: cria tabelas/funções novas; amplia dois CHECKs (tipos de desbloqueio e de tag) e redefine, sem mudar o
-- comportamento existente, refresh_player_stats (crédito de Tokens), unlocked_cosmetics (itens possuídos) e
-- get_profile (estilo e assinatura).

-- ------------------------------------------------------------------------------------------------------------
-- Permissão e catálogos existentes

insert into pb_private.permissions (id, description)
values ('economy.manage', 'Editar loja, pacotes, promoções, Starter, temporadas do passe e conceder Tokens')
on conflict (id) do nothing;
update public.roles set permissions = array_append(permissions, 'economy.manage')
where id in ('owner', 'dev_owner') and not ('economy.manage' = any (permissions));

alter table public.cosmetics drop constraint if exists cosmetics_unlock_type_check;
alter table public.cosmetics add constraint cosmetics_unlock_type_check check (unlock_type in ('default', 'level', 'section', 'achievement', 'owned'));

alter table public.tag_catalog drop constraint if exists tag_catalog_kind_check;
alter table public.tag_catalog add constraint tag_catalog_kind_check check (kind in ('competitive', 'milestone', 'creation', 'event', 'supporter', 'shop'));

insert into public.tag_catalog (id, kind, name_en, name_pt, color, sort, manual) values
  ('starter',     'supporter', 'Starter', 'Starter', '#ffb020', 60, false),
  ('pass_pulse',  'supporter', 'Pulse',   'Pulse',   '#3d6bff', 61, false),
  ('pass_break',  'supporter', 'Break',   'Break',   '#b026ff', 62, false),
  ('pass_pb',     'supporter', 'PB',      'PB',      '#ffcf4a', 63, false),
  ('shop_rhythm', 'shop',      'In Rhythm', 'No Ritmo', '#5cf0c8', 80, false),
  ('shop_night',  'shop',      'Night Owl', 'Coruja',   '#7cc7ff', 81, false),
  ('shop_spark',  'shop',      'Spark',     'Faísca',   '#ff7ad9', 82, false)
on conflict (id) do nothing;

-- cosméticos da loja/passe/Starter (o catálogo gerado do jogo também os traz)
insert into public.cosmetics (kind, id, unlock_type, unlock_ref) values
  ('skin', 'starter_spark', 'owned', null), ('skin', 'neon_rose', 'owned', null), ('skin', 'frost_quartz', 'owned', null),
  ('skin', 'sunset_prism', 'owned', null), ('skin', 'crimson_void', 'owned', null), ('skin', 'mint_orbit', 'owned', null),
  ('skin', 'pulse_core', 'owned', null), ('skin', 'break_shard', 'owned', null), ('skin', 'pb_crown', 'owned', null),
  ('skin', 'season_comet', 'owned', null),
  ('trail', 'starlight', 'owned', null), ('trail', 'pulse_wave', 'owned', null), ('trail', 'neon_dash', 'owned', null),
  ('trail', 'golden', 'owned', null),
  ('deathfx', 'nova', 'owned', null), ('deathfx', 'confetti', 'owned', null), ('deathfx', 'glitch_out', 'owned', null)
on conflict (kind, id) do nothing;

-- ------------------------------------------------------------------------------------------------------------
-- Tokens

create table public.token_rewards (
  tier   text primary key check (pb_private.valid_tier(tier)),
  tokens int not null check (tokens between 0 and 100000)
);
alter table public.token_rewards enable row level security;
revoke all on public.token_rewards from public, anon, authenticated;
grant select on public.token_rewards to anon, authenticated;
create policy token_rewards_public_read on public.token_rewards for select to anon, authenticated using (true);
insert into public.token_rewards (tier, tokens) values
  ('beginner', 5), ('easy', 10), ('normal', 20), ('hard', 35), ('expert', 60), ('insane', 90), ('abyss', 150);

create table public.token_balances (
  user_id    uuid primary key references public.profiles (id) on delete cascade,
  balance    int not null default 0,
  updated_at timestamptz not null default now()
);
alter table public.token_balances enable row level security;
revoke all on public.token_balances from public, anon, authenticated;

create table public.token_ledger (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references public.profiles (id) on delete cascade,
  delta      int not null check (delta <> 0),
  reason     text not null check (reason in ('level', 'pass', 'mission', 'purchase', 'store', 'refund', 'admin')),
  -- referência única por motivo: impede crédito em dobro (mesma fase, mesmo nível do passe, mesma compra)
  ref        text not null check (char_length(ref) between 1 and 120),
  note       text check (char_length(note) <= 200),
  created_at timestamptz not null default now(),
  unique (user_id, reason, ref)
);
create index token_ledger_user on public.token_ledger (user_id, id desc);
alter table public.token_ledger enable row level security;
revoke all on public.token_ledger from public, anon, authenticated;

-- lança no histórico e no saldo; false = essa referência já foi lançada (nada muda)
create function pb_private.add_tokens(p_uid uuid, p_delta int, p_reason text, p_ref text, p_note text default null) returns boolean
language plpgsql security definer set search_path = '' as $$
begin
  if p_delta = 0 then return false; end if;
  insert into public.token_ledger (user_id, delta, reason, ref, note) values (p_uid, p_delta, p_reason, p_ref, p_note)
  on conflict (user_id, reason, ref) do nothing;
  if not found then return false; end if;
  insert into public.token_balances (user_id, balance) values (p_uid, p_delta)
  on conflict (user_id) do update set balance = public.token_balances.balance + excluded.balance, updated_at = now();
  return true;
end $$;

create function pb_private.token_balance(p_uid uuid) returns int
language sql stable security definer set search_path = '' as $$
  select coalesce((select balance from public.token_balances where user_id = p_uid), 0);
$$;

-- Tokens pela primeira conclusão que conta para o RATE (oficial, ou comunidade com Grade na versão avaliada)
create function pb_private.grant_level_tokens(p_uid uuid) returns int
language plpgsql security definer set search_path = '' as $$
declare v_total int := 0; r record;
begin
  for r in
    select e.level_key, tr.tokens from pb_private.eligible_completions(p_uid) e
    join public.token_rewards tr on tr.tier = e.tier
    where tr.tokens > 0
      and not exists (select 1 from public.token_ledger l where l.user_id = p_uid and l.reason = 'level' and l.ref = e.level_key)
  loop
    if pb_private.add_tokens(p_uid, r.tokens, 'level', r.level_key) then v_total := v_total + r.tokens; end if;
  end loop;
  return v_total;
end $$;

-- mesma função de antes + crédito de Tokens no fim (é chamada sempre que o RATE de alguém pode mudar)
create or replace function pb_private.refresh_player_stats(p_uid uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_rate int; v_rate_at timestamptz;
  v_elig int; v_elig_at timestamptz;
  v_abyss int; v_abyss_at timestamptz;
  v_cp int; v_cp_at timestamptz;
  v_pub int; v_graded int; v_best text;
begin
  select coalesce(sum(pb_private.rate_points(e.tier)), 0), max(e.first_at), count(*), max(e.first_at),
         count(*) filter (where e.tier = 'abyss'), max(e.first_at) filter (where e.tier = 'abyss')
  into v_rate, v_rate_at, v_elig, v_elig_at, v_abyss, v_abyss_at
  from pb_private.eligible_completions(p_uid) e;
  -- só fases públicas contam para o criador (ocultas não dão pontos)
  select count(*) filter (where l.status = 'public'),
         count(*) filter (where l.status = 'public' and l.grade is not null),
         max(l.grade) filter (where l.status = 'public' and l.grade is not null),
         coalesce(sum(pb_private.grade_points(l.grade)) filter (where l.status = 'public' and l.grade is not null), 0),
         max(l.graded_at) filter (where l.status = 'public' and l.grade is not null)
  into v_pub, v_graded, v_best, v_cp, v_cp_at
  from public.levels l where l.creator_id = p_uid;
  insert into public.player_stats as ps (user_id, rate, rate_at, eligible_completed, eligible_at, abyss_completed, abyss_at,
    creator_points, creator_at, levels_published, graded_levels, best_grade, updated_at)
  values (p_uid, v_rate, v_rate_at, v_elig, v_elig_at, v_abyss, v_abyss_at, v_cp, v_cp_at, v_pub, v_graded, v_best, now())
  on conflict (user_id) do update set rate = excluded.rate, rate_at = excluded.rate_at, eligible_completed = excluded.eligible_completed,
    eligible_at = excluded.eligible_at, abyss_completed = excluded.abyss_completed, abyss_at = excluded.abyss_at,
    creator_points = excluded.creator_points, creator_at = excluded.creator_at, levels_published = excluded.levels_published,
    graded_levels = excluded.graded_levels, best_grade = excluded.best_grade, updated_at = now();
  perform pb_private.grant_level_tokens(p_uid);
end $$;

-- ------------------------------------------------------------------------------------------------------------
-- Loja (itens visuais) e posse

create table public.store_items (
  id         text primary key check (id ~ '^[a-z_]{3,12}\.[a-z0-9_]{2,40}$'),
  kind       text not null check (kind in ('skin', 'trail', 'deathfx', 'frame', 'name_color', 'theme', 'tag')),
  ref        text not null check (ref ~ '^[a-z0-9_]{2,40}$'),
  name_en    text not null check (char_length(name_en) between 1 and 40),
  name_pt    text not null check (char_length(name_pt) between 1 and 40),
  -- null = não se compra com Tokens (vem do passe ou do Starter)
  price      int check (price between 0 and 100000),
  active     boolean not null default true,
  sort       int not null default 100,
  updated_at timestamptz not null default now(),
  unique (kind, ref),
  check (id = kind || '.' || ref)
);
alter table public.store_items enable row level security;
revoke all on public.store_items from public, anon, authenticated;

insert into public.store_items (id, kind, ref, name_en, name_pt, price, sort) values
  ('skin.neon_rose', 'skin', 'neon_rose', 'Neon Rose', 'Neon Rosa', 300, 10),
  ('skin.frost_quartz', 'skin', 'frost_quartz', 'Frost Quartz', 'Quartzo Gelo', 300, 11),
  ('skin.mint_orbit', 'skin', 'mint_orbit', 'Mint Orbit', 'Órbita Menta', 250, 12),
  ('skin.sunset_prism', 'skin', 'sunset_prism', 'Sunset Prism', 'Prisma Poente', 450, 13),
  ('skin.crimson_void', 'skin', 'crimson_void', 'Crimson Void', 'Vazio Carmesim', 450, 14),
  ('skin.starter_spark', 'skin', 'starter_spark', 'Starter Spark', 'Faísca Inicial', null, 15),
  ('skin.pulse_core', 'skin', 'pulse_core', 'Pulse Core', 'Núcleo Pulse', null, 16),
  ('skin.break_shard', 'skin', 'break_shard', 'Break Shard', 'Fragmento Break', null, 17),
  ('skin.pb_crown', 'skin', 'pb_crown', 'PB Crown', 'Coroa PB', null, 18),
  ('skin.season_comet', 'skin', 'season_comet', 'Season Comet', 'Cometa da Temporada', null, 19),
  ('trail.neon_dash', 'trail', 'neon_dash', 'Neon Dash', 'Traço Neon', 250, 20),
  ('trail.starlight', 'trail', 'starlight', 'Starlight', 'Luz de Estrelas', null, 21),
  ('trail.pulse_wave', 'trail', 'pulse_wave', 'Pulse Wave', 'Onda de Pulso', null, 22),
  ('trail.golden', 'trail', 'golden', 'Golden', 'Dourado', null, 23),
  ('deathfx.confetti', 'deathfx', 'confetti', 'Confetti', 'Confete', 200, 30),
  ('deathfx.nova', 'deathfx', 'nova', 'Nova', 'Nova', null, 31),
  ('deathfx.glitch_out', 'deathfx', 'glitch_out', 'Glitch Out', 'Pane', null, 32),
  ('frame.neon', 'frame', 'neon', 'Neon frame', 'Moldura Neon', 200, 40),
  ('frame.crystal', 'frame', 'crystal', 'Crystal frame', 'Moldura Cristal', 200, 41),
  ('frame.gold', 'frame', 'gold', 'Gold frame', 'Moldura Ouro', 350, 42),
  ('frame.season1', 'frame', 'season1', 'Season 1 frame', 'Moldura Temporada 1', null, 43),
  ('frame.pulse', 'frame', 'pulse', 'Pulse frame', 'Moldura Pulse', null, 44),
  ('frame.break', 'frame', 'break', 'Break frame', 'Moldura Break', null, 45),
  ('frame.pb', 'frame', 'pb', 'PB frame', 'Moldura PB', null, 46),
  ('name_color.mint', 'name_color', 'mint', 'Mint name', 'Nome Menta', 120, 50),
  ('name_color.rose', 'name_color', 'rose', 'Rose name', 'Nome Rosa', 120, 51),
  ('name_color.violet', 'name_color', 'violet', 'Violet name', 'Nome Violeta', 150, 52),
  ('name_color.gold', 'name_color', 'gold', 'Gold name', 'Nome Ouro', 200, 53),
  ('name_color.ice', 'name_color', 'ice', 'Ice name', 'Nome Gelo', null, 54),
  ('name_color.rainbow', 'name_color', 'rainbow', 'Rainbow name', 'Nome Arco-íris', null, 55),
  ('theme.cave', 'theme', 'cave', 'Cave theme', 'Tema Caverna', 200, 60),
  ('theme.grove', 'theme', 'grove', 'Grove theme', 'Tema Bosque', 200, 61),
  ('theme.core', 'theme', 'core', 'Core theme', 'Tema Núcleo', 200, 62),
  ('theme.night', 'theme', 'night', 'Night theme', 'Tema Noite', 250, 63),
  ('theme.sunset', 'theme', 'sunset', 'Sunset theme', 'Tema Poente', 300, 64),
  ('tag.shop_rhythm', 'tag', 'shop_rhythm', 'Tag "In Rhythm"', 'Tag "No Ritmo"', 100, 70),
  ('tag.shop_night', 'tag', 'shop_night', 'Tag "Night Owl"', 'Tag "Coruja"', 150, 71),
  ('tag.shop_spark', 'tag', 'shop_spark', 'Tag "Spark"', 'Tag "Faísca"', 150, 72);

create table public.user_items (
  user_id     uuid not null references public.profiles (id) on delete cascade,
  item_id     text not null references public.store_items (id) on update cascade,
  source      text not null check (source in ('store', 'purchase', 'pass', 'admin')),
  purchase_id bigint,
  acquired_at timestamptz not null default now(),
  primary key (user_id, item_id)
);
alter table public.user_items enable row level security;
revoke all on public.user_items from public, anon, authenticated;

create table public.user_profile_style (
  user_id    uuid primary key references public.profiles (id) on delete cascade,
  frame      text not null default 'none',
  name_color text not null default 'none',
  theme      text not null default 'none',
  updated_at timestamptz not null default now()
);
alter table public.user_profile_style enable row level security;
revoke all on public.user_profile_style from public, anon, authenticated;

create function pb_private.owns_item(p_uid uuid, p_item text) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.user_items where user_id = p_uid and item_id = p_item);
$$;

-- dá um item (e a tag correspondente, se for tag); false = já tinha
create function pb_private.give_item(p_uid uuid, p_item text, p_source text, p_purchase bigint default null) returns boolean
language plpgsql security definer set search_path = '' as $$
declare v_kind text; v_ref text;
begin
  select kind, ref into v_kind, v_ref from public.store_items where id = p_item;
  if not found then raise exception 'pb:item_not_found'; end if;
  insert into public.user_items (user_id, item_id, source, purchase_id) values (p_uid, p_item, p_source, p_purchase)
  on conflict do nothing;
  if not found then return false; end if;
  if v_kind = 'tag' then
    insert into public.user_event_tags (user_id, tag_id) values (p_uid, v_ref) on conflict do nothing;
  end if;
  return true;
end $$;

-- desbloqueios calculados pelo servidor: os de antes + o que a conta possui (loja/passe/Starter)
create or replace function pb_private.unlocked_cosmetics(p_uid uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  with secs as (select pb_private.completed_sections(p_uid) as s)
  select coalesce(jsonb_object_agg(k.kind, k.ids), '{}'::jsonb) from (
    select c.kind, jsonb_agg(c.id order by c.id) as ids from public.cosmetics c, secs
    where c.unlock_type = 'default'
       or (c.unlock_type = 'level' and exists (select 1 from public.user_level_records r where r.user_id = p_uid and r.official_id = c.unlock_ref))
       or (c.unlock_type = 'section' and c.unlock_ref = any (secs.s))
       or (c.unlock_type = 'achievement' and exists (select 1 from public.user_achievements a where a.user_id = p_uid and a.achievement_id = c.unlock_ref))
       or (c.unlock_type = 'owned' and exists (select 1 from public.user_items ui where ui.user_id = p_uid and ui.item_id = c.kind || '.' || c.id))
    group by c.kind) k;
$$;

-- ------------------------------------------------------------------------------------------------------------
-- Produtos pagos (Google Play), promoções, compras e assinaturas

create table public.products (
  id              text primary key check (id ~ '^[a-z0-9][a-z0-9_.]{1,99}$'),
  kind            text not null check (kind in ('tokens', 'starter', 'pass')),
  play_type       text not null check (play_type in ('inapp', 'subs')),
  name_en         text not null check (char_length(name_en) between 1 and 60),
  name_pt         text not null check (char_length(name_pt) between 1 and 60),
  price_label     text not null default '' check (char_length(price_label) <= 30),
  tokens          int not null default 0 check (tokens between 0 and 1000000),
  items           text[] not null default '{}',
  tag             text references public.tag_catalog (id),
  pass_tier       text check (pass_tier in ('pulse', 'break', 'pb')),
  pass_days       int not null default 0 check (pass_days between 0 and 366),
  once_per_account boolean not null default false,
  -- com janela: só aparece/vende entre available_from e available_until (Starter: o dono inicia/reinicia)
  windowed        boolean not null default false,
  available_from  timestamptz,
  available_until timestamptz,
  active          boolean not null default true,
  sort            int not null default 100,
  updated_at      timestamptz not null default now(),
  check ((kind = 'pass') = (play_type = 'subs')),
  check (kind <> 'pass' or pass_tier is not null)
);
alter table public.products enable row level security;
revoke all on public.products from public, anon, authenticated;

insert into public.products (id, kind, play_type, name_en, name_pt, price_label, tokens, items, tag, pass_tier, pass_days, once_per_account, windowed, active, sort) values
  ('tokens_100', 'tokens', 'inapp', '100 Tokens', '100 Tokens', 'R$ 4,99', 100, '{}', null, null, 0, false, false, true, 1),
  ('tokens_500', 'tokens', 'inapp', '500 Tokens', '500 Tokens', 'R$ 19,99', 500, '{}', null, null, 0, false, false, true, 2),
  ('tokens_1200', 'tokens', 'inapp', '1,200 Tokens', '1.200 Tokens', 'R$ 39,99', 1200, '{}', null, null, 0, false, false, true, 3),
  ('starter_pulse', 'starter', 'inapp', 'Starter Pulse', 'Starter Pulse', 'R$ 9,99', 500,
   array['skin.starter_spark', 'trail.starlight', 'trail.pulse_wave', 'deathfx.nova'], 'starter', 'pulse', 7, true, true, true, 0),
  ('pass_pulse', 'pass', 'subs', 'Pulse Pass', 'Pulse Pass', 'R$ 7,99/mês', 0, '{}', 'pass_pulse', 'pulse', 0, false, false, true, 10),
  ('pass_break', 'pass', 'subs', 'Break Pass', 'Break Pass', 'R$ 14,99/mês', 0, '{}', 'pass_break', 'break', 0, false, false, true, 11),
  ('pass_pb', 'pass', 'subs', 'PB PASS', 'PB PASS', 'R$ 29,99/mês', 0, '{}', 'pass_pb', 'pb', 0, false, false, true, 12);

create table public.promotions (
  id              bigint generated always as identity primary key,
  target_kind     text not null check (target_kind in ('store_item', 'product')),
  target_id       text not null,
  title_en        text not null check (char_length(title_en) between 1 and 60),
  title_pt        text not null check (char_length(title_pt) between 1 and 60),
  -- item da loja: preço em Tokens durante a promoção
  price           int check (price between 0 and 100000),
  -- produto pago: outro produto da Play Console com o preço promocional
  play_product_id text check (play_product_id ~ '^[a-z0-9][a-z0-9_.]{1,99}$'),
  price_label     text check (char_length(price_label) <= 30),
  starts_at       timestamptz not null,
  ends_at         timestamptz not null,
  ended_at        timestamptz,
  created_by      uuid references public.profiles (id) on delete set null,
  created_at      timestamptz not null default now(),
  check (ends_at > starts_at),
  check ((target_kind = 'store_item') = (price is not null)),
  check ((target_kind = 'product') = (play_product_id is not null))
);
create index promotions_target on public.promotions (target_kind, target_id, starts_at desc);
alter table public.promotions enable row level security;
revoke all on public.promotions from public, anon, authenticated;

create function pb_private.active_promo(p_kind text, p_target text) returns public.promotions
language sql stable security definer set search_path = '' as $$
  select * from public.promotions p
  where p.target_kind = p_kind and p.target_id = p_target and p.starts_at <= now() and now() < least(p.ends_at, coalesce(p.ended_at, 'infinity'))
  order by p.starts_at desc, p.id desc limit 1;
$$;

create table public.purchases (
  id              bigint generated always as identity primary key,
  user_id         uuid not null references public.profiles (id) on delete cascade,
  product_id      text not null references public.products (id),
  play_product_id text not null,
  purchase_token  text not null unique check (char_length(purchase_token) between 10 and 2000),
  order_id        text check (char_length(order_id) <= 200),
  state           text not null default 'granted' check (state in ('granted', 'refunded')),
  granted         jsonb not null default '{}',
  purchased_at    timestamptz not null default now(),
  expires_at      timestamptz,
  refunded_at     timestamptz,
  created_at      timestamptz not null default now()
);
create index purchases_user on public.purchases (user_id, id desc);
alter table public.purchases enable row level security;
revoke all on public.purchases from public, anon, authenticated;

create table public.pass_subscriptions (
  id          bigint generated always as identity primary key,
  user_id     uuid not null references public.profiles (id) on delete cascade,
  tier        text not null check (tier in ('pulse', 'break', 'pb')),
  source      text not null check (source in ('play', 'starter', 'admin')),
  purchase_id bigint references public.purchases (id) on delete set null,
  starts_at   timestamptz not null default now(),
  expires_at  timestamptz not null
);
create index pass_subscriptions_user on public.pass_subscriptions (user_id, expires_at desc);
alter table public.pass_subscriptions enable row level security;
revoke all on public.pass_subscriptions from public, anon, authenticated;

create function pb_private.tier_rank(p_tier text) returns int
language sql immutable set search_path = '' as $$
  select case p_tier when 'pulse' then 1 when 'break' then 2 when 'pb' then 3 else 0 end;
$$;

-- assinatura ativa de maior nível (null = nenhuma)
create function pb_private.pass_tier(p_uid uuid) returns text
language sql stable security definer set search_path = '' as $$
  select s.tier from public.pass_subscriptions s where s.user_id = p_uid and s.starts_at <= now() and s.expires_at > now()
  order by pb_private.tier_rank(s.tier) desc limit 1;
$$;

create function pb_private.pass_expiry(p_uid uuid) returns timestamptz
language sql stable security definer set search_path = '' as $$
  select max(s.expires_at) from public.pass_subscriptions s where s.user_id = p_uid and s.expires_at > now()
    and s.tier = pb_private.pass_tier(p_uid);
$$;

-- ------------------------------------------------------------------------------------------------------------
-- Passe da temporada: XP (conclusões verificadas e missões), níveis e prêmios por trilha

create table public.pass_seasons (
  id         text primary key check (id ~ '^[a-z0-9_]{2,32}$'),
  name_en    text not null check (char_length(name_en) between 1 and 60),
  name_pt    text not null check (char_length(name_pt) between 1 and 60),
  starts_at  timestamptz not null,
  ends_at    timestamptz not null,
  created_at timestamptz not null default now(),
  check (ends_at > starts_at)
);
alter table public.pass_seasons enable row level security;
revoke all on public.pass_seasons from public, anon, authenticated;

create table public.pass_rewards (
  season_id text not null references public.pass_seasons (id) on delete cascade,
  level     int not null check (level between 1 and 100),
  track     text not null check (track in ('free', 'pulse', 'break', 'pb')),
  tokens    int not null default 0 check (tokens between 0 and 100000),
  item_id   text references public.store_items (id) on update cascade,
  primary key (season_id, level, track),
  check (tokens > 0 or item_id is not null)
);
alter table public.pass_rewards enable row level security;
revoke all on public.pass_rewards from public, anon, authenticated;

create table public.user_pass (
  user_id    uuid not null references public.profiles (id) on delete cascade,
  season_id  text not null references public.pass_seasons (id) on delete cascade,
  xp         int not null default 0 check (xp >= 0),
  updated_at timestamptz not null default now(),
  primary key (user_id, season_id)
);
alter table public.user_pass enable row level security;
revoke all on public.user_pass from public, anon, authenticated;

create table public.pass_xp_events (
  user_id   uuid not null references public.profiles (id) on delete cascade,
  season_id text not null references public.pass_seasons (id) on delete cascade,
  source    text not null check (source in ('level', 'mission')),
  ref       text not null,
  xp        int not null check (xp > 0),
  at        timestamptz not null default now(),
  primary key (user_id, season_id, source, ref)
);
alter table public.pass_xp_events enable row level security;
revoke all on public.pass_xp_events from public, anon, authenticated;

create table public.pass_claims (
  user_id   uuid not null references public.profiles (id) on delete cascade,
  season_id text not null references public.pass_seasons (id) on delete cascade,
  level     int not null,
  track     text not null,
  at        timestamptz not null default now(),
  primary key (user_id, season_id, level, track)
);
alter table public.pass_claims enable row level security;
revoke all on public.pass_claims from public, anon, authenticated;

create table public.mission_catalog (
  id      text primary key check (id ~ '^[a-z0-9_]{2,40}$'),
  period  text not null check (period in ('daily', 'weekly')),
  kind    text not null check (kind in ('complete', 'complete_distinct', 'complete_official', 'complete_community', 'complete_hard', 'accuracy95')),
  target  int not null check (target between 1 and 1000),
  xp      int not null check (xp between 1 and 10000),
  name_en text not null,
  name_pt text not null,
  active  boolean not null default true,
  sort    int not null default 100
);
alter table public.mission_catalog enable row level security;
revoke all on public.mission_catalog from public, anon, authenticated;

-- sem missões de "spam" (curtir/comentar muito): só jogar e concluir com verificação do servidor
insert into public.mission_catalog (id, period, kind, target, xp, name_en, name_pt, sort) values
  ('d_complete_2', 'daily', 'complete', 2, 50, 'Complete {n} levels', 'Conclua {n} fases', 1),
  ('d_distinct_2', 'daily', 'complete_distinct', 2, 60, 'Complete {n} different levels', 'Conclua {n} fases diferentes', 2),
  ('d_official_1', 'daily', 'complete_official', 1, 40, 'Complete {n} campaign level', 'Conclua {n} fase da campanha', 3),
  ('d_community_1', 'daily', 'complete_community', 1, 50, 'Complete {n} community level', 'Conclua {n} fase da comunidade', 4),
  ('d_accuracy_1', 'daily', 'accuracy95', 1, 70, 'Finish {n} level with 95% accuracy', 'Termine {n} fase com 95% de precisão', 5),
  ('d_hard_1', 'daily', 'complete_hard', 1, 80, 'Complete {n} Hard or harder level', 'Conclua {n} fase Hard ou mais difícil', 6),
  ('w_complete_10', 'weekly', 'complete', 10, 150, 'Complete {n} levels', 'Conclua {n} fases', 1),
  ('w_distinct_6', 'weekly', 'complete_distinct', 6, 160, 'Complete {n} different levels', 'Conclua {n} fases diferentes', 2),
  ('w_community_4', 'weekly', 'complete_community', 4, 150, 'Complete {n} community levels', 'Conclua {n} fases da comunidade', 3),
  ('w_accuracy_3', 'weekly', 'accuracy95', 3, 180, 'Finish {n} levels with 95% accuracy', 'Termine {n} fases com 95% de precisão', 4),
  ('w_hard_3', 'weekly', 'complete_hard', 3, 200, 'Complete {n} Hard or harder levels', 'Conclua {n} fases Hard ou mais difíceis', 5),
  ('w_official_3', 'weekly', 'complete_official', 3, 120, 'Complete {n} campaign levels', 'Conclua {n} fases da campanha', 6);

create table public.mission_claims (
  user_id    uuid not null references public.profiles (id) on delete cascade,
  mission_id text not null references public.mission_catalog (id) on delete cascade,
  period_key text not null,
  at         timestamptz not null default now(),
  primary key (user_id, mission_id, period_key)
);
alter table public.mission_claims enable row level security;
revoke all on public.mission_claims from public, anon, authenticated;

-- primeira temporada: começa agora, 30 dias; prêmios por trilha (as pagas exigem a assinatura ATIVA ao resgatar)
insert into public.pass_seasons (id, name_en, name_pt, starts_at, ends_at)
values ('s1', 'Season 1: First Echo', 'Temporada 1: Primeiro Eco', now(), now() + interval '30 days');

insert into public.pass_rewards (season_id, level, track, tokens, item_id)
select 's1', lv, 'free', case when lv % 2 = 0 then 10 else 0 end,
       case lv when 15 then 'frame.season1' when 30 then 'skin.season_comet' end
from generate_series(1, 30) lv where lv % 2 = 0 or lv in (15);
insert into public.pass_rewards (season_id, level, track, tokens, item_id)
select 's1', lv, 'pulse', case when lv % 2 = 0 then 20 else 0 end,
       case lv when 10 then 'skin.pulse_core' when 20 then 'frame.pulse' when 29 then 'name_color.ice' end
from generate_series(1, 30) lv where lv % 2 = 0 or lv in (29);
insert into public.pass_rewards (season_id, level, track, tokens, item_id)
select 's1', lv, 'break', case when lv % 2 = 0 then 30 else 0 end,
       case lv when 9 then 'skin.break_shard' when 19 then 'deathfx.glitch_out' when 27 then 'frame.break' end
from generate_series(1, 30) lv where lv % 2 = 0 or lv in (9, 19, 27);
insert into public.pass_rewards (season_id, level, track, tokens, item_id)
select 's1', lv, 'pb', case when lv % 2 = 0 then 40 else 0 end,
       case lv when 5 then 'skin.pb_crown' when 13 then 'trail.golden' when 21 then 'name_color.rainbow' when 25 then 'frame.pb' end
from generate_series(1, 30) lv where lv % 2 = 0 or lv in (5, 13, 21, 25);

create function pb_private.current_season() returns public.pass_seasons
language sql stable security definer set search_path = '' as $$
  select * from public.pass_seasons where starts_at <= now() and now() < ends_at order by starts_at desc limit 1;
$$;

create function pb_private.add_pass_xp(p_uid uuid, p_season text, p_source text, p_ref text, p_xp int) returns boolean
language plpgsql security definer set search_path = '' as $$
begin
  if p_season is null or p_xp <= 0 then return false; end if;
  insert into public.pass_xp_events (user_id, season_id, source, ref, xp) values (p_uid, p_season, p_source, p_ref, p_xp)
  on conflict do nothing;
  if not found then return false; end if;
  insert into public.user_pass (user_id, season_id, xp) values (p_uid, p_season, p_xp)
  on conflict (user_id, season_id) do update set xp = public.user_pass.xp + excluded.xp, updated_at = now();
  return true;
end $$;

create function pb_private.tier_xp(p_tier text) returns int
language sql immutable set search_path = '' as $$
  select case p_tier when 'beginner' then 20 when 'easy' then 30 when 'normal' then 40 when 'hard' then 60
                     when 'expert' then 80 when 'insane' then 100 when 'abyss' then 150 else 0 end;
$$;

-- dificuldade que vale para o passe/missões: oficial pela fase; comunidade só com Grade (mesma regra do RATE)
create function pb_private.completion_tier(c public.completions) returns text
language sql stable security definer set search_path = '' as $$
  select case
    when c.official_id is not null then (select o.tier from public.official_levels o where o.id = c.official_id)
    else (select l.rated_tier from public.levels l where l.id = c.level_id and l.grade is not null and l.graded_hash = c.level_hash
            and l.creator_id <> c.user_id)
  end;
$$;

-- XP do passe: primeira conclusão verificada de cada fase na temporada
create function pb_private.on_completion_xp() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v_season public.pass_seasons := pb_private.current_season(); v_tier text;
begin
  if v_season.id is null then return new; end if;
  v_tier := pb_private.completion_tier(new);
  if v_tier is not null then
    perform pb_private.add_pass_xp(new.user_id, v_season.id, 'level', new.level_key, pb_private.tier_xp(v_tier));
  end if;
  return new;
end $$;
create trigger completions_pass_xp after insert on public.completions
for each row execute function pb_private.on_completion_xp();

create function pb_private.period_key(p_period text) returns text
language sql stable set search_path = '' as $$
  select case p_period when 'daily' then to_char(now() at time zone 'utc', 'YYYY-MM-DD')
                       else to_char(now() at time zone 'utc', 'IYYY-"W"IW') end;
$$;

create function pb_private.period_start(p_period text) returns timestamptz
language sql stable set search_path = '' as $$
  select (date_trunc(case p_period when 'daily' then 'day' else 'week' end, now() at time zone 'utc')) at time zone 'utc';
$$;

-- missões do período: escolha fixa por dia/semana (igual para todos), 3 diárias e 5 semanais
create function pb_private.missions_of(p_period text) returns setof public.mission_catalog
language sql stable security definer set search_path = '' as $$
  select * from public.mission_catalog m where m.period = p_period and m.active
  order by md5(m.id || ':' || pb_private.period_key(p_period)) limit (case p_period when 'daily' then 3 else 5 end);
$$;

create function pb_private.mission_progress(p_uid uuid, m public.mission_catalog) returns int
language sql stable security definer set search_path = '' as $$
  with c as (
    select c.*, pb_private.completion_tier(c) as tier from public.completions c
    where c.user_id = p_uid and c.verified_at >= pb_private.period_start(m.period)
      -- fase da comunidade do próprio jogador não conta
      and (c.level_id is null or not exists (select 1 from public.levels l where l.id = c.level_id and l.creator_id = p_uid)))
  select case m.kind
    when 'complete' then (select count(*) from c)
    when 'complete_distinct' then (select count(distinct level_key) from c)
    when 'complete_official' then (select count(*) from c where official_id is not null)
    when 'complete_community' then (select count(*) from c where level_id is not null)
    when 'complete_hard' then (select count(*) from c where pb_private.valid_tier(tier) and tier in ('hard', 'expert', 'insane', 'abyss'))
    when 'accuracy95' then (select count(*) from c where accuracy >= 95)
    else 0 end::int;
$$;

-- ------------------------------------------------------------------------------------------------------------
-- Leituras para o app

-- vitrine: itens à venda com o preço atual (promoções) e produtos pagos disponíveis agora
create function public.store_catalog() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'items', coalesce((
      select jsonb_agg(jsonb_build_object('id', i.id, 'kind', i.kind, 'ref', i.ref, 'name_en', i.name_en, 'name_pt', i.name_pt,
               'price', coalesce(p.price, i.price), 'base_price', i.price,
               'promo', case when p.id is null then null else jsonb_build_object('id', p.id, 'title_en', p.title_en, 'title_pt', p.title_pt, 'ends_at', least(p.ends_at, coalesce(p.ended_at, 'infinity'))) end)
             order by i.sort, i.id)
      from public.store_items i left join lateral pb_private.active_promo('store_item', i.id) p on true
      where i.active and i.price is not null), '[]'::jsonb),
    'products', coalesce((
      select jsonb_agg(jsonb_build_object('id', pr.id, 'kind', pr.kind, 'play_type', pr.play_type,
               'play_product_id', coalesce(p.play_product_id, pr.id), 'name_en', pr.name_en, 'name_pt', pr.name_pt,
               'price_label', coalesce(nullif(p.price_label, ''), pr.price_label), 'base_price_label', pr.price_label,
               'tokens', pr.tokens, 'items', to_jsonb(pr.items), 'tag', pr.tag, 'pass_tier', pr.pass_tier, 'pass_days', pr.pass_days,
               'once_per_account', pr.once_per_account, 'available_until', case when pr.windowed then pr.available_until end,
               'promo', case when p.id is null then null else jsonb_build_object('id', p.id, 'title_en', p.title_en, 'title_pt', p.title_pt, 'ends_at', least(p.ends_at, coalesce(p.ended_at, 'infinity'))) end)
             order by pr.sort, pr.id)
      from public.products pr left join lateral pb_private.active_promo('product', pr.id) p on true
      where pr.active and (not pr.windowed or (pr.available_from <= now() and now() < pr.available_until))), '[]'::jsonb),
    'all_items', coalesce((select jsonb_agg(jsonb_build_object('id', i.id, 'kind', i.kind, 'ref', i.ref, 'name_en', i.name_en, 'name_pt', i.name_pt) order by i.sort, i.id)
                           from public.store_items i), '[]'::jsonb),
    'token_rewards', (select jsonb_object_agg(tier, tokens) from public.token_rewards),
    'server_time', now());
$$;

create function pb_private.wallet(p_uid uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'balance', pb_private.token_balance(p_uid),
    'ledger', coalesce((select jsonb_agg(jsonb_build_object('id', l.id, 'delta', l.delta, 'reason', l.reason, 'ref', l.ref, 'note', l.note, 'at', l.created_at) order by l.id desc)
                        from (select * from public.token_ledger where user_id = p_uid order by id desc limit 40) l), '[]'::jsonb),
    'items', coalesce((select jsonb_agg(item_id order by acquired_at) from public.user_items where user_id = p_uid), '[]'::jsonb),
    'style', coalesce((select jsonb_build_object('frame', s.frame, 'name_color', s.name_color, 'theme', s.theme) from public.user_profile_style s where s.user_id = p_uid),
                      jsonb_build_object('frame', 'none', 'name_color', 'none', 'theme', 'none')),
    'pass', jsonb_build_object('tier', pb_private.pass_tier(p_uid), 'expires_at', pb_private.pass_expiry(p_uid)),
    'bought', coalesce((select jsonb_agg(distinct product_id) from public.purchases where user_id = p_uid and state = 'granted'), '[]'::jsonb),
    'purchases', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'product_id', p.product_id, 'state', p.state, 'purchased_at', p.purchased_at,
                                   'expires_at', p.expires_at, 'refunded_at', p.refunded_at) order by p.id desc)
                           from (select * from public.purchases where user_id = p_uid order by id desc limit 20) p), '[]'::jsonb),
    'account_hash', encode(extensions.digest(p_uid::text, 'sha256'), 'hex'));
$$;

create function public.my_wallet() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_user(false);
begin
  return pb_private.wallet(v_uid);
end $$;

-- comprar um item com Tokens
create function public.buy_store_item(p_item text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := pb_private.require_user(true);
  v_item public.store_items;
  v_price int;
  v_bal int;
begin
  perform pb_private.rate_limit(v_uid, 'store.buy', 30, interval '10 minutes');
  select * into v_item from public.store_items where id = p_item and active;
  if not found then raise exception 'pb:item_not_found'; end if;
  v_price := coalesce((pb_private.active_promo('store_item', v_item.id)).price, v_item.price);
  if v_price is null then raise exception 'pb:not_for_sale'; end if;
  if pb_private.owns_item(v_uid, v_item.id) then raise exception 'pb:already_owned'; end if;
  insert into public.token_balances (user_id, balance) values (v_uid, 0) on conflict do nothing;
  select balance into v_bal from public.token_balances where user_id = v_uid for update;
  if v_bal < 0 then raise exception 'pb:negative_balance'; end if;
  if v_bal < v_price then raise exception 'pb:not_enough_tokens'; end if;
  if v_price > 0 then perform pb_private.add_tokens(v_uid, -v_price, 'store', v_item.id); end if;
  perform pb_private.give_item(v_uid, v_item.id, 'store');
  return pb_private.wallet(v_uid);
end $$;

create function public.set_profile_style(p_frame text, p_name_color text, p_theme text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_user(true);
begin
  if coalesce(p_frame, 'none') <> 'none' and not pb_private.owns_item(v_uid, 'frame.' || p_frame) then raise exception 'pb:item_not_owned'; end if;
  if coalesce(p_name_color, 'none') <> 'none' and not pb_private.owns_item(v_uid, 'name_color.' || p_name_color) then raise exception 'pb:item_not_owned'; end if;
  if coalesce(p_theme, 'none') <> 'none' and not pb_private.owns_item(v_uid, 'theme.' || p_theme) then raise exception 'pb:item_not_owned'; end if;
  insert into public.user_profile_style (user_id, frame, name_color, theme) values (v_uid, coalesce(p_frame, 'none'), coalesce(p_name_color, 'none'), coalesce(p_theme, 'none'))
  on conflict (user_id) do update set frame = excluded.frame, name_color = excluded.name_color, theme = excluded.theme, updated_at = now();
  return pb_private.wallet(v_uid);
end $$;

-- estilo público: só o que a conta ainda possui (item reembolsado some sozinho)
create function pb_private.public_style(p_uid uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'frame', case when s.frame <> 'none' and pb_private.owns_item(p_uid, 'frame.' || s.frame) then s.frame else 'none' end,
    'name_color', case when s.name_color <> 'none' and pb_private.owns_item(p_uid, 'name_color.' || s.name_color) then s.name_color else 'none' end,
    'theme', case when s.theme <> 'none' and pb_private.owns_item(p_uid, 'theme.' || s.theme) then s.theme else 'none' end)
  from (select coalesce(x.frame, 'none') frame, coalesce(x.name_color, 'none') name_color, coalesce(x.theme, 'none') theme
        from (select 1) one left join public.user_profile_style x on x.user_id = p_uid) s;
$$;

-- passe da temporada: XP, nível, prêmios e missões do dia/semana
create function public.my_pass() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_uid uuid := pb_private.require_user(false);
  v_season public.pass_seasons := pb_private.current_season();
  v_xp int;
begin
  if v_season.id is null then
    return jsonb_build_object('season', null, 'tier', pb_private.pass_tier(v_uid), 'expires_at', pb_private.pass_expiry(v_uid));
  end if;
  select coalesce((select xp from public.user_pass where user_id = v_uid and season_id = v_season.id), 0) into v_xp;
  return jsonb_build_object(
    'season', jsonb_build_object('id', v_season.id, 'name_en', v_season.name_en, 'name_pt', v_season.name_pt, 'starts_at', v_season.starts_at, 'ends_at', v_season.ends_at,
                                 'max_level', (select max(level) from public.pass_rewards where season_id = v_season.id)),
    'xp', v_xp, 'xp_per_level', 100, 'level', v_xp / 100,
    'tier', pb_private.pass_tier(v_uid), 'expires_at', pb_private.pass_expiry(v_uid),
    'rewards', coalesce((select jsonb_agg(jsonb_build_object('level', r.level, 'track', r.track, 'tokens', r.tokens, 'item', r.item_id,
                           'claimed', exists (select 1 from public.pass_claims c where c.user_id = v_uid and c.season_id = r.season_id and c.level = r.level and c.track = r.track))
                         order by r.level, pb_private.tier_rank(r.track))
                         from public.pass_rewards r where r.season_id = v_season.id), '[]'::jsonb),
    'missions', jsonb_build_object(
      'daily', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'kind', m.kind, 'target', m.target, 'xp', m.xp, 'name_en', m.name_en, 'name_pt', m.name_pt,
                         'progress', least(m.target, pb_private.mission_progress(v_uid, m)), 'period_key', pb_private.period_key('daily'),
                         'claimed', exists (select 1 from public.mission_claims c where c.user_id = v_uid and c.mission_id = m.id and c.period_key = pb_private.period_key('daily'))) order by m.sort)
                         from pb_private.missions_of('daily') m), '[]'::jsonb),
      'weekly', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'kind', m.kind, 'target', m.target, 'xp', m.xp, 'name_en', m.name_en, 'name_pt', m.name_pt,
                         'progress', least(m.target, pb_private.mission_progress(v_uid, m)), 'period_key', pb_private.period_key('weekly'),
                         'claimed', exists (select 1 from public.mission_claims c where c.user_id = v_uid and c.mission_id = m.id and c.period_key = pb_private.period_key('weekly'))) order by m.sort)
                         from pb_private.missions_of('weekly') m), '[]'::jsonb)));
end $$;

create function public.claim_mission(p_mission text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := pb_private.require_user(true);
  v_season public.pass_seasons := pb_private.current_season();
  v_m public.mission_catalog;
  v_key text;
begin
  if v_season.id is null then raise exception 'pb:no_season'; end if;
  select * into v_m from public.mission_catalog where id = p_mission;
  if not found or not exists (select 1 from pb_private.missions_of(v_m.period) x where x.id = v_m.id) then raise exception 'pb:mission_not_available'; end if;
  v_key := pb_private.period_key(v_m.period);
  if pb_private.mission_progress(v_uid, v_m) < v_m.target then raise exception 'pb:mission_incomplete'; end if;
  insert into public.mission_claims (user_id, mission_id, period_key) values (v_uid, v_m.id, v_key) on conflict do nothing;
  if not found then raise exception 'pb:already_claimed'; end if;
  perform pb_private.add_pass_xp(v_uid, v_season.id, 'mission', v_m.id || ':' || v_key, v_m.xp);
  return public.my_pass();
end $$;

create function public.claim_pass_reward(p_level int, p_track text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := pb_private.require_user(true);
  v_season public.pass_seasons := pb_private.current_season();
  v_r public.pass_rewards;
  v_xp int;
begin
  if v_season.id is null then raise exception 'pb:no_season'; end if;
  select * into v_r from public.pass_rewards where season_id = v_season.id and level = p_level and track = p_track;
  if not found then raise exception 'pb:reward_not_found'; end if;
  select coalesce((select xp from public.user_pass where user_id = v_uid and season_id = v_season.id), 0) into v_xp;
  if v_xp / 100 < p_level then raise exception 'pb:level_not_reached'; end if;
  -- trilha paga: precisa da assinatura desse nível (ou maior) ATIVA agora
  if p_track <> 'free' and pb_private.tier_rank(pb_private.pass_tier(v_uid)) < pb_private.tier_rank(p_track) then raise exception 'pb:pass_required'; end if;
  insert into public.pass_claims (user_id, season_id, level, track) values (v_uid, v_season.id, p_level, p_track) on conflict do nothing;
  if not found then raise exception 'pb:already_claimed'; end if;
  if v_r.tokens > 0 then perform pb_private.add_tokens(v_uid, v_r.tokens, 'pass', v_season.id || ':' || p_level || ':' || p_track); end if;
  if v_r.item_id is not null then perform pb_private.give_item(v_uid, v_r.item_id, 'pass'); end if;
  return public.my_pass();
end $$;

-- perfil público: o mesmo de antes + estilo (moldura, cor do nome, tema) e assinatura ativa
create or replace function public.get_profile(p_public_id bigint default null, p_username text default null) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_viewer uuid := auth.uid(); v_p public.profiles; v_unlocked jsonb; v_load public.user_loadout;
begin
  if p_public_id is not null then
    select * into v_p from public.profiles where public_id = p_public_id;
  else
    select * into v_p from public.profiles where username_canon = lower(btrim(coalesce(p_username, '')));
  end if;
  if not found then raise exception 'pb:user_not_found'; end if;
  v_unlocked := pb_private.unlocked_cosmetics(v_p.id);
  select * into v_load from public.user_loadout where user_id = v_p.id;
  return jsonb_build_object(
    'public_id', v_p.public_id, 'username', v_p.username, 'display_name', v_p.display_name, 'bio', v_p.bio, 'created_at', v_p.created_at,
    'banned', v_p.banned_until is not null and v_p.banned_until > now(),
    'roles', pb_private.role_brief(v_p.id),
    'tags', pb_private.displayed_tags(v_p.id),
    'stats', (select to_jsonb(ps) - 'user_id' - 'updated_at' from public.player_stats ps where ps.user_id = v_p.id),
    'ranks', jsonb_build_object('rate', pb_private.rank_of(v_p.id, 'rate'), 'creator', pb_private.rank_of(v_p.id, 'creator'),
                                'abyss', pb_private.rank_of(v_p.id, 'abyss'), 'eligible', pb_private.rank_of(v_p.id, 'eligible')),
    'followers', (select count(*) from public.follows where followee_id = v_p.id),
    'following', (select count(*) from public.follows where follower_id = v_p.id),
    'is_following', v_viewer is not null and exists (select 1 from public.follows where follower_id = v_viewer and followee_id = v_p.id),
    'is_me', v_viewer = v_p.id,
    'achievements', (select count(*) from public.user_achievements where user_id = v_p.id),
    'official_completed', (select count(*) from public.user_level_records where user_id = v_p.id and official_id is not null),
    -- visual: só o que o servidor confirma como desbloqueado
    'loadout', jsonb_build_object(
      'skin', case when coalesce(v_unlocked -> 'skin', '[]'::jsonb) ? v_load.skin then v_load.skin else 'classic' end,
      'trail', case when coalesce(v_unlocked -> 'trail', '[]'::jsonb) ? v_load.trail then v_load.trail else 'fade' end,
      'deathfx', case when coalesce(v_unlocked -> 'deathfx', '[]'::jsonb) ? v_load.deathfx then v_load.deathfx else 'burst' end,
      'colors', coalesce(v_load.colors, '{}'::jsonb)),
    'style', pb_private.public_style(v_p.id),
    'supporter', pb_private.pass_tier(v_p.id),
    'levels', coalesce((select jsonb_agg(pb_private.level_card(l, v_viewer) order by l.created_at desc)
                        from public.levels l where l.id in (select id from public.levels where creator_id = v_p.id and status = 'public' order by created_at desc limit 6)), '[]'::jsonb),
    'recent_completions', coalesce((select jsonb_agg(jsonb_build_object('level_key', r.level_key, 'best_accuracy', r.best_accuracy, 'last_completed_at', r.last_completed_at) order by r.last_completed_at desc)
                        from (select * from public.user_level_records where user_id = v_p.id order by last_completed_at desc limit 10) r), '[]'::jsonb));
end $$;

-- ------------------------------------------------------------------------------------------------------------
-- Compras reais: SÓ a Edge Function "billing" chama, depois de conferir a compra na API do Google Play

-- produto pelo id da Play (o próprio ou o de uma promoção, mesmo encerrada: a compra pode terminar depois)
create function pb_private.product_by_play_id(p_play text) returns public.products
language sql stable security definer set search_path = '' as $$
  select * from public.products where id = p_play
  union all
  select pr.* from public.promotions p join public.products pr on pr.id = p.target_id
  where p.target_kind = 'product' and p.play_product_id = p_play and not exists (select 1 from public.products where id = p_play)
  limit 1;
$$;

create function public.svc_product_for_play(p_play text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select to_jsonb(p) from pb_private.product_by_play_id(p_play) p where p.id is not null;
$$;

create function public.svc_grant_purchase(p_uid uuid, p_play_product text, p_token text, p_order_id text, p_purchased_at timestamptz,
  p_expires_at timestamptz default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_pr public.products := pb_private.product_by_play_id(p_play_product);
  v_old public.purchases;
  v_id bigint;
  v_item text;
  v_items text[] := '{}';
  v_base timestamptz;
begin
  if v_pr.id is null then raise exception 'pb:product_not_found'; end if;
  if pb_private.is_banned(p_uid) then raise exception 'pb:banned'; end if;
  select * into v_old from public.purchases where purchase_token = p_token for update;
  if found then
    if v_old.user_id <> p_uid then raise exception 'pb:purchase_other_account'; end if;
    -- assinatura renovada: estende a validade (mesmo token)
    if v_pr.kind = 'pass' and v_old.state = 'granted' and p_expires_at is not null and p_expires_at > coalesce(v_old.expires_at, '-infinity') then
      update public.purchases set expires_at = p_expires_at, order_id = coalesce(p_order_id, order_id) where id = v_old.id;
      update public.pass_subscriptions set expires_at = p_expires_at where purchase_id = v_old.id;
      return jsonb_build_object('status', 'renewed', 'purchase_id', v_old.id, 'wallet', pb_private.wallet(p_uid));
    end if;
    return jsonb_build_object('status', case when v_old.state = 'granted' then 'already_granted' else 'refunded' end, 'purchase_id', v_old.id, 'wallet', pb_private.wallet(p_uid));
  end if;
  if v_pr.once_per_account and exists (select 1 from public.purchases where user_id = p_uid and product_id = v_pr.id and state = 'granted') then
    raise exception 'pb:already_purchased';
  end if;
  if v_pr.kind = 'pass' and p_expires_at is null then raise exception 'pb:bad_value'; end if;
  insert into public.purchases (user_id, product_id, play_product_id, purchase_token, order_id, purchased_at, expires_at)
  values (p_uid, v_pr.id, p_play_product, p_token, p_order_id, coalesce(p_purchased_at, now()), case when v_pr.kind = 'pass' then p_expires_at end)
  returning id into v_id;
  if v_pr.tokens > 0 then perform pb_private.add_tokens(p_uid, v_pr.tokens, 'purchase', 'purchase:' || v_id); end if;
  foreach v_item in array v_pr.items loop
    if pb_private.give_item(p_uid, v_item, 'purchase', v_id) then v_items := v_items || v_item; end if;
  end loop;
  if v_pr.tag is not null then
    insert into public.user_event_tags (user_id, tag_id) values (p_uid, v_pr.tag) on conflict do nothing;
  end if;
  if v_pr.kind = 'pass' then
    insert into public.pass_subscriptions (user_id, tier, source, purchase_id, starts_at, expires_at)
    values (p_uid, v_pr.pass_tier, 'play', v_id, now(), p_expires_at);
  elsif v_pr.pass_tier is not null and v_pr.pass_days > 0 then
    -- dias de passe do Starter: somam a partir do fim da assinatura igual que já existir
    select greatest(now(), coalesce(max(expires_at), now())) into v_base from public.pass_subscriptions
    where user_id = p_uid and tier = v_pr.pass_tier and expires_at > now();
    insert into public.pass_subscriptions (user_id, tier, source, purchase_id, starts_at, expires_at)
    values (p_uid, v_pr.pass_tier, 'starter', v_id, now(), v_base + make_interval(days => v_pr.pass_days));
  end if;
  update public.purchases set granted = jsonb_build_object('tokens', v_pr.tokens, 'items', to_jsonb(v_items), 'tag', v_pr.tag,
    'pass_tier', v_pr.pass_tier, 'pass_days', v_pr.pass_days) where id = v_id;
  perform pb_private.audit(null, 'purchase.granted', 'user', p_uid::text, jsonb_build_object('purchase_id', v_id, 'product', v_pr.id, 'play_product', p_play_product, 'order_id', p_order_id));
  return jsonb_build_object('status', 'granted', 'purchase_id', v_id, 'wallet', pb_private.wallet(p_uid));
end $$;

-- reembolso/estorno/cancelamento pela Google: retira o que a compra deu (Tokens podem ficar negativos)
create function public.svc_revoke_purchase(p_token text, p_reason text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_p public.purchases; v_tokens int; v_tag text;
begin
  select * into v_p from public.purchases where purchase_token = p_token for update;
  if not found then return jsonb_build_object('status', 'unknown'); end if;
  if v_p.state = 'refunded' then return jsonb_build_object('status', 'already_refunded', 'purchase_id', v_p.id); end if;
  update public.purchases set state = 'refunded', refunded_at = now() where id = v_p.id;
  v_tokens := coalesce((v_p.granted ->> 'tokens')::int, 0);
  if v_tokens > 0 then perform pb_private.add_tokens(v_p.user_id, -v_tokens, 'refund', 'refund:' || v_p.id, left(coalesce(p_reason, ''), 200)); end if;
  delete from public.user_event_tags t using public.store_items i, public.user_items u
  where u.purchase_id = v_p.id and u.user_id = v_p.user_id and i.id = u.item_id and i.kind = 'tag' and t.user_id = v_p.user_id and t.tag_id = i.ref;
  delete from public.user_items where purchase_id = v_p.id and user_id = v_p.user_id;
  update public.pass_subscriptions set expires_at = least(expires_at, now()) where purchase_id = v_p.id;
  -- a tag de apoiador só sai se nenhuma outra compra válida a deu
  v_tag := v_p.granted ->> 'tag';
  if v_tag is not null and not exists (
      select 1 from public.purchases p2 join public.products pr on pr.id = p2.product_id
      where p2.user_id = v_p.user_id and p2.state = 'granted' and pr.tag = v_tag) then
    delete from public.user_event_tags where user_id = v_p.user_id and tag_id = v_tag;
  end if;
  perform pb_private.audit(null, 'purchase.refunded', 'user', v_p.user_id::text, jsonb_build_object('purchase_id', v_p.id, 'product', v_p.product_id, 'reason', left(coalesce(p_reason, ''), 200)));
  return jsonb_build_object('status', 'refunded', 'purchase_id', v_p.id, 'user_id', v_p.user_id);
end $$;

-- assinatura que a Google informou como expirada/cancelada antes da data guardada
create function public.svc_expire_subscription(p_token text, p_expires_at timestamptz) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_p public.purchases;
begin
  select * into v_p from public.purchases where purchase_token = p_token for update;
  if not found then return jsonb_build_object('status', 'unknown'); end if;
  update public.purchases set expires_at = p_expires_at where id = v_p.id;
  update public.pass_subscriptions set expires_at = p_expires_at where purchase_id = v_p.id;
  return jsonb_build_object('status', 'updated', 'purchase_id', v_p.id);
end $$;

-- quem é o dono de uma compra já registrada (notificações da Google trazem só o token)
create function public.svc_purchase_by_token(p_token text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('id', p.id, 'user_id', p.user_id, 'product_id', p.product_id, 'play_product_id', p.play_product_id, 'state', p.state, 'expires_at', p.expires_at)
  from public.purchases p where p.purchase_token = p_token;
$$;

-- conta a partir do identificador que o app manda à Google na compra (sha256 do id; não revela o id)
create function public.svc_user_by_account_hash(p_hash text) returns uuid
language sql stable security definer set search_path = '' as $$
  select p.id from public.profiles p where encode(extensions.digest(p.id::text, 'sha256'), 'hex') = lower(p_hash) limit 1;
$$;

create function public.svc_has_perm(p_uid uuid, p_perm text) returns boolean
language sql stable security definer set search_path = '' as $$
  select pb_private.has_perm(p_uid, p_perm);
$$;

-- ------------------------------------------------------------------------------------------------------------
-- Painel (economy.manage)

create function public.admin_economy() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_perm('economy.manage');
begin
  return jsonb_build_object(
    'items', coalesce((select jsonb_agg(to_jsonb(i) order by i.sort, i.id) from public.store_items i), '[]'::jsonb),
    'products', coalesce((select jsonb_agg(to_jsonb(p) order by p.sort, p.id) from public.products p), '[]'::jsonb),
    'promotions', coalesce((select jsonb_agg(to_jsonb(p) || jsonb_build_object('active', p.starts_at <= now() and now() < least(p.ends_at, coalesce(p.ended_at, 'infinity'))) order by p.id desc)
                           from (select * from public.promotions order by id desc limit 50) p), '[]'::jsonb),
    'seasons', coalesce((select jsonb_agg(to_jsonb(s) order by s.starts_at desc) from public.pass_seasons s), '[]'::jsonb),
    'token_rewards', (select jsonb_object_agg(tier, tokens) from public.token_rewards),
    'server_time', now());
end $$;

create function public.admin_upsert_store_item(p_id text, p_name_en text, p_name_pt text, p_price int, p_active boolean, p_sort int) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_perm('economy.manage'); v_old public.store_items; v_new public.store_items;
begin
  select * into v_old from public.store_items where id = p_id for update;
  if not found then raise exception 'pb:item_not_found'; end if; -- itens novos precisam existir no jogo (vêm por migração)
  if p_price is not null and (p_price < 0 or p_price > 100000) then raise exception 'pb:bad_value'; end if;
  update public.store_items set name_en = btrim(p_name_en), name_pt = btrim(p_name_pt), price = p_price, active = coalesce(p_active, active),
    sort = coalesce(p_sort, sort), updated_at = now() where id = p_id returning * into v_new;
  perform pb_private.audit(v_uid, 'store.item_saved', 'store_item', p_id, jsonb_build_object('old', to_jsonb(v_old), 'new', to_jsonb(v_new)));
  return to_jsonb(v_new);
end $$;

create function public.admin_upsert_product(p_id text, p_kind text, p_play_type text, p_name_en text, p_name_pt text, p_price_label text,
  p_tokens int, p_items text[], p_tag text, p_pass_tier text, p_pass_days int, p_once boolean, p_windowed boolean, p_active boolean, p_sort int) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_perm('economy.manage'); v_old public.products; v_new public.products; v_missing text;
begin
  select x into v_missing from unnest(coalesce(p_items, '{}')) x where not exists (select 1 from public.store_items i where i.id = x) limit 1;
  if v_missing is not null then raise exception 'pb:item_not_found'; end if;
  if p_tag is not null and not exists (select 1 from public.tag_catalog where id = p_tag and kind = 'supporter') then raise exception 'pb:tag_not_found'; end if;
  select * into v_old from public.products where id = p_id for update;
  if found then
    -- tipo e modo de cobrança ficam fixos: mudar quebraria compras antigas
    if v_old.kind <> p_kind or v_old.play_type <> p_play_type then raise exception 'pb:product_locked'; end if;
    update public.products set name_en = btrim(p_name_en), name_pt = btrim(p_name_pt), price_label = btrim(coalesce(p_price_label, '')),
      tokens = coalesce(p_tokens, 0), items = coalesce(p_items, '{}'), tag = p_tag, pass_tier = p_pass_tier, pass_days = coalesce(p_pass_days, 0),
      once_per_account = coalesce(p_once, false), windowed = coalesce(p_windowed, false), active = coalesce(p_active, true),
      sort = coalesce(p_sort, sort), updated_at = now()
    where id = p_id returning * into v_new;
  else
    insert into public.products (id, kind, play_type, name_en, name_pt, price_label, tokens, items, tag, pass_tier, pass_days, once_per_account, windowed, active, sort)
    values (p_id, p_kind, p_play_type, btrim(p_name_en), btrim(p_name_pt), btrim(coalesce(p_price_label, '')), coalesce(p_tokens, 0), coalesce(p_items, '{}'),
            p_tag, p_pass_tier, coalesce(p_pass_days, 0), coalesce(p_once, false), coalesce(p_windowed, false), coalesce(p_active, true), coalesce(p_sort, 100))
    returning * into v_new;
  end if;
  perform pb_private.audit(v_uid, 'product.saved', 'product', p_id, jsonb_build_object('old', to_jsonb(v_old), 'new', to_jsonb(v_new)));
  return to_jsonb(v_new);
end $$;

-- janela de venda (Starter): iniciar/reiniciar por N dias (padrão 30) ou encerrar agora
create function public.admin_product_window(p_id text, p_action text, p_days int default 30) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_perm('economy.manage'); v_new public.products;
begin
  if p_action not in ('start', 'end') then raise exception 'pb:bad_value'; end if;
  if p_action = 'start' and (p_days is null or p_days < 1 or p_days > 366) then raise exception 'pb:bad_value'; end if;
  update public.products set windowed = true,
    available_from = case when p_action = 'start' then now() else available_from end,
    available_until = case when p_action = 'start' then now() + make_interval(days => p_days) else now() end,
    updated_at = now()
  where id = p_id returning * into v_new;
  if v_new.id is null then raise exception 'pb:product_not_found'; end if;
  perform pb_private.audit(v_uid, 'product.window', 'product', p_id, jsonb_build_object('action', p_action, 'days', p_days, 'from', v_new.available_from, 'until', v_new.available_until));
  return to_jsonb(v_new);
end $$;

create function public.admin_create_promotion(p_target_kind text, p_target_id text, p_title_en text, p_title_pt text, p_price int,
  p_play_product_id text, p_price_label text, p_starts_at timestamptz, p_days int) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_perm('economy.manage'); v_new public.promotions; v_start timestamptz := coalesce(p_starts_at, now());
begin
  if p_days is null or p_days < 1 or p_days > 90 then raise exception 'pb:bad_value'; end if;
  if p_target_kind = 'store_item' then
    if not exists (select 1 from public.store_items where id = p_target_id) then raise exception 'pb:item_not_found'; end if;
  elsif p_target_kind = 'product' then
    if not exists (select 1 from public.products where id = p_target_id) then raise exception 'pb:product_not_found'; end if;
    if exists (select 1 from public.products where id = p_play_product_id) then raise exception 'pb:bad_value'; end if;
  else
    raise exception 'pb:bad_value';
  end if;
  insert into public.promotions (target_kind, target_id, title_en, title_pt, price, play_product_id, price_label, starts_at, ends_at, created_by)
  values (p_target_kind, p_target_id, btrim(p_title_en), btrim(p_title_pt),
          case when p_target_kind = 'store_item' then p_price end, case when p_target_kind = 'product' then p_play_product_id end,
          nullif(btrim(coalesce(p_price_label, '')), ''), v_start, v_start + make_interval(days => p_days), v_uid)
  returning * into v_new;
  perform pb_private.audit(v_uid, 'promotion.created', p_target_kind, p_target_id, to_jsonb(v_new));
  return to_jsonb(v_new);
end $$;

create function public.admin_end_promotion(p_id bigint) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_perm('economy.manage'); v_new public.promotions;
begin
  update public.promotions set ended_at = now() where id = p_id and ended_at is null returning * into v_new;
  if v_new.id is null then raise exception 'pb:promotion_not_found'; end if;
  perform pb_private.audit(v_uid, 'promotion.ended', v_new.target_kind, v_new.target_id, jsonb_build_object('id', p_id));
  return to_jsonb(v_new);
end $$;

-- ajuste manual (suporte): sempre com motivo, sempre na auditoria
create function public.admin_grant_tokens(p_public_id bigint, p_amount int, p_note text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_perm('economy.manage'); v_target uuid := pb_private.profile_by_public_id(p_public_id);
begin
  if v_target is null then raise exception 'pb:user_not_found'; end if;
  if p_amount is null or p_amount = 0 or abs(p_amount) > 100000 then raise exception 'pb:bad_value'; end if;
  if char_length(btrim(coalesce(p_note, ''))) < 3 then raise exception 'pb:note_required'; end if;
  perform pb_private.add_tokens(v_target, p_amount, 'admin', 'admin:' || gen_random_uuid(), left(btrim(p_note), 200));
  perform pb_private.audit(v_uid, 'tokens.granted', 'user', v_target::text, jsonb_build_object('amount', p_amount, 'note', left(btrim(p_note), 200)));
  return jsonb_build_object('balance', pb_private.token_balance(v_target));
end $$;

create function public.admin_user_wallet(p_public_id bigint) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_perm('economy.manage'); v_target uuid := pb_private.profile_by_public_id(p_public_id);
begin
  if v_target is null then raise exception 'pb:user_not_found'; end if;
  return pb_private.wallet(v_target) - 'account_hash';
end $$;

create function public.admin_upsert_season(p_id text, p_name_en text, p_name_pt text, p_starts_at timestamptz, p_ends_at timestamptz, p_copy_from text default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := pb_private.require_perm('economy.manage'); v_new public.pass_seasons;
begin
  if p_ends_at <= p_starts_at or p_ends_at - p_starts_at > interval '120 days' then raise exception 'pb:bad_window'; end if;
  if exists (select 1 from public.pass_seasons s where s.id <> p_id and s.starts_at < p_ends_at and p_starts_at < s.ends_at) then raise exception 'pb:season_overlap'; end if;
  insert into public.pass_seasons (id, name_en, name_pt, starts_at, ends_at) values (p_id, btrim(p_name_en), btrim(p_name_pt), p_starts_at, p_ends_at)
  on conflict (id) do update set name_en = excluded.name_en, name_pt = excluded.name_pt, starts_at = excluded.starts_at, ends_at = excluded.ends_at
  returning * into v_new;
  if p_copy_from is not null and not exists (select 1 from public.pass_rewards where season_id = p_id) then
    insert into public.pass_rewards (season_id, level, track, tokens, item_id)
    select p_id, level, track, tokens, item_id from public.pass_rewards where season_id = p_copy_from;
  end if;
  perform pb_private.audit(v_uid, 'season.saved', 'season', p_id, to_jsonb(v_new) || jsonb_build_object('copy_from', p_copy_from));
  return to_jsonb(v_new);
end $$;

-- ------------------------------------------------------------------------------------------------------------
-- Execução: svc_* só service_role; leitura pública: store_catalog; demais: authenticated (cada uma confere por dentro)

do $$
declare f record;
begin
  for f in
    select p.oid::regprocedure as sig, p.proname, n.nspname
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where (n.nspname = 'public' and p.proname in ('store_catalog', 'my_wallet', 'buy_store_item', 'set_profile_style', 'my_pass', 'claim_mission',
             'claim_pass_reward', 'svc_product_for_play', 'svc_grant_purchase', 'svc_revoke_purchase', 'svc_expire_subscription', 'svc_purchase_by_token',
             'svc_user_by_account_hash', 'svc_has_perm', 'admin_economy',
             'admin_upsert_store_item', 'admin_upsert_product', 'admin_product_window', 'admin_create_promotion', 'admin_end_promotion',
             'admin_grant_tokens', 'admin_user_wallet', 'admin_upsert_season'))
       or (n.nspname = 'pb_private' and p.proname in ('add_tokens', 'token_balance', 'grant_level_tokens', 'owns_item', 'give_item', 'active_promo',
             'tier_rank', 'pass_tier', 'pass_expiry', 'current_season', 'add_pass_xp', 'tier_xp', 'completion_tier', 'on_completion_xp',
             'period_key', 'period_start', 'missions_of', 'mission_progress', 'wallet', 'public_style', 'product_by_play_id'))
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    execute format('grant execute on function %s to service_role', f.sig);
    if f.nspname = 'public' then
      if f.proname like 'svc\_%' then
        null;
      elsif f.proname = 'store_catalog' then
        execute format('grant execute on function %s to anon, authenticated', f.sig);
      else
        execute format('grant execute on function %s to authenticated', f.sig);
      end if;
    end if;
  end loop;
end $$;
revoke all on all tables in schema pb_private from public, anon, authenticated;

-- Tokens das conclusões que já contavam para o RATE antes desta migração (mesma regra)
select pb_private.grant_level_tokens(id) from public.profiles;
