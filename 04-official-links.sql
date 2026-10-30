-- Pulsebreak (LZ APPs) — links oficiais (Discord, YouTube, Instagram, TikTok), editáveis pelo painel sem
-- atualizar o app. Leitura pública (o app mostra só os preenchidos); escrita só pela RPC, com a permissão
-- links.manage (Owner, Dev Owner e ADM), validação por serviço no servidor e registro na auditoria.
-- Aditiva: não muda tabelas existentes. Nenhum link é inventado: só o Discord oficial que o app já usava vem
-- preenchido; os outros ficam vazios até o dono informar.
--
-- Reverter (se precisar):
--   drop function if exists public.admin_set_official_link(text, text);
--   drop table if exists public.official_links;
--   drop function if exists pb_private.valid_official_link(text, text);
--   update public.roles set permissions = array_remove(permissions, 'links.manage');
--   delete from pb_private.permissions where id = 'links.manage';

insert into pb_private.permissions (id, description)
values ('links.manage', 'Editar os links oficiais (Discord, YouTube, Instagram, TikTok)')
on conflict (id) do nothing;

update public.roles set permissions = array_append(permissions, 'links.manage')
where id in ('owner', 'dev_owner', 'adm') and not ('links.manage' = any (permissions));

-- formato aceito por serviço (sempre https, só o endereço do perfil/convite, sem parâmetros)
create or replace function pb_private.valid_official_link(p_service text, p_url text) returns boolean
language sql immutable set search_path = '' as $$
  select p_url is not null and char_length(p_url) <= 200 and case p_service
    when 'discord'   then p_url ~ '^https://(discord\.gg/[A-Za-z0-9-]{2,64}|(www\.)?discord(app)?\.com/invite/[A-Za-z0-9-]{2,64})/?$'
    when 'youtube'   then p_url ~ '^https://(www\.|m\.)?youtube\.com/(@[A-Za-z0-9._-]{3,30}|channel/UC[A-Za-z0-9_-]{22}|c/[A-Za-z0-9._-]{1,100}|user/[A-Za-z0-9._-]{1,100})/?$'
    when 'instagram' then p_url ~ '^https://(www\.)?instagram\.com/[A-Za-z0-9._]{1,30}/?$'
    when 'tiktok'    then p_url ~ '^https://(www\.)?tiktok\.com/@[A-Za-z0-9._]{2,24}/?$'
    else false
  end;
$$;

create table if not exists public.official_links (
  service    text primary key check (service in ('discord', 'youtube', 'instagram', 'tiktok')),
  url        text not null default '' check (url = '' or pb_private.valid_official_link(service, url)),
  sort       int not null default 0,
  updated_at timestamptz not null default now()
);
alter table public.official_links enable row level security;
revoke all on public.official_links from public, anon, authenticated;
grant select on public.official_links to anon, authenticated;
drop policy if exists official_links_public_read on public.official_links;
create policy official_links_public_read on public.official_links for select to anon, authenticated using (true);

insert into public.official_links (service, url, sort) values
  ('discord', 'https://discord.gg/eFDFQgt7h5', 1),
  ('youtube', '', 2),
  ('instagram', '', 3),
  ('tiktok', '', 4)
on conflict (service) do nothing;

-- grava um link (vazio = esconder). Devolve todos os links.
create or replace function public.admin_set_official_link(p_service text, p_url text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := pb_private.require_perm('links.manage');
  v_url text := btrim(coalesce(p_url, ''));
  v_old text;
begin
  perform pb_private.rate_limit(v_uid, 'links.set', 30, interval '10 minutes');
  select l.url into v_old from public.official_links l where l.service = p_service for update;
  if not found then raise exception 'pb:unknown_link'; end if;
  if v_url <> '' and not pb_private.valid_official_link(p_service, v_url) then
    raise exception 'pb:invalid_link';
  end if;
  if v_url <> v_old then
    update public.official_links set url = v_url, updated_at = now() where service = p_service;
    perform pb_private.audit(v_uid, 'link.updated', 'link', p_service, jsonb_build_object('old', v_old, 'new', v_url));
  end if;
  return (select jsonb_object_agg(l.service, l.url) from public.official_links l);
end $$;

revoke all on function public.admin_set_official_link(text, text) from public, anon, authenticated;
grant execute on function public.admin_set_official_link(text, text) to authenticated;
revoke all on function pb_private.valid_official_link(text, text) from public, anon, authenticated;
