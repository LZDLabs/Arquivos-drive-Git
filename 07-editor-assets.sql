-- Pulsebreak (LZ APPs) — imagens das fases (objeto Imagem e fundo próprio). level_assets passa a devolver também
-- o caminho de cada imagem na pasta do criador (bucket level-images, já existente: 1 MB, PNG/JPEG/WebP). O app
-- confere o SHA-256 de cada arquivo baixado. Redefine level_assets (mesmo retorno de antes + "images").

create or replace function public.level_assets(p_level bigint, p_version int default null) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_l public.levels; v_viewer uuid := auth.uid(); v_data jsonb; v_sha text; v_images jsonb;
begin
  select * into v_l from public.levels where id = p_level;
  if not found or (v_l.status <> 'public' and v_l.creator_id is distinct from v_viewer and not pb_private.has_perm(v_viewer, 'levels.moderate')) then
    raise exception 'pb:level_not_found';
  end if;
  select data into v_data from public.level_versions where level_id = p_level and version = coalesce(p_version, v_l.current_version);
  if not found then raise exception 'pb:version_not_found'; end if;
  v_sha := v_data -> 'audio' ->> 'sha256';
  select coalesce(jsonb_object_agg(h.sha, (
           select o.name from storage.objects o
           where o.bucket_id = 'level-images' and o.name like v_l.creator_id::text || '/' || h.sha || '.%'
           order by o.created_at limit 1)), '{}'::jsonb)
  into v_images
  from (select distinct x as sha from (
          select jsonb_array_elements(coalesce(v_data -> 'objects', '[]'::jsonb)) -> 'props' -> 'image' ->> 'sha256' as x
          union all select v_data -> 'settings' -> 'background' -> 'image' ->> 'sha256') s
        where x ~ '^[0-9a-f]{64}$') h;
  return jsonb_build_object('audio',
    case when v_data -> 'audio' ->> 'kind' = 'custom' and v_sha ~ '^[0-9a-f]{64}$' then
      (select o.name from storage.objects o
       where o.bucket_id = 'level-audio' and o.name like v_l.creator_id::text || '/' || v_sha || '.%'
       order by o.created_at limit 1)
    end,
    'images', v_images);
end $$;

revoke all on function public.level_assets(bigint, int) from public, anon, authenticated;
grant execute on function public.level_assets(bigint, int) to anon, authenticated, service_role;
