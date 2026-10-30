-- Pulsebreak — limpeza dos dados TEMPORÁRIOS do teste no servidor real (contas pbt_ana, pbt_bia, pbt_caio e tudo
-- que veio delas). Não toca na conta LZ (nem na senha), nos catálogos, no verificador nem no esquema.
-- Rode UMA vez no SQL Editor do painel. Tem travas: se algo não conferir, nada é apagado.

do $$
declare
  v_users jsonb := (select value from pb_private.system_state where key = 'pbt:users');
  v_ids uuid[];
  v_owner uuid := (select (value ->> 'user_id')::uuid from pb_private.system_state where key = 'owner');
  n int;
begin
  if v_users is null then raise exception 'nada a limpar: os dados de teste já foram removidos'; end if;
  v_ids := array[(v_users->'pbt_ana'->>'uid')::uuid, (v_users->'pbt_bia'->>'uid')::uuid, (v_users->'pbt_caio'->>'uid')::uuid];
  -- travas: exatamente as 3 contas de teste pbt_*, nenhuma delas é o dono
  if v_owner = any (v_ids) then raise exception 'trava: o dono está na lista'; end if;
  select count(*) into n from public.profiles where id = any (v_ids) and username_canon in ('pbt_ana', 'pbt_bia', 'pbt_caio');
  if n <> 3 then raise exception 'trava: contas de teste não conferem (%)', n; end if;

  -- auditoria gerada pelos testes (mantém owner.provisioned)
  delete from pb_private.audit_log
  where actor_id = any (v_ids) or target_id in (select unnest(v_ids)::text)
     or target_type in ('level', 'comment', 'report', 'suggestion');
  -- tentativas de login/recuperação e limites de taxa dos testes
  delete from pb_private.auth_attempts
  where key like 'u:pbt%' or key like 'r:pbt%' or key = 'u:lz' or key like 'ip:%' or key like 'rip:%';
  delete from pb_private.rate_events where user_id = any (v_ids);
  -- contas de teste (cascata: perfis, fase de teste e versões, conclusões, votos, comentários, seguidores,
  -- favoritos, denúncias, evento, projetos, estado salvo, sessões)
  delete from auth.users where id = any (v_ids) and email like '%@accounts.pulsebreak.invalid';
  -- dados temporários do teste
  delete from pb_private.system_state where key like 'pbt:%';
  -- o login de teste do dono não conta como acesso real
  update public.profiles set last_seen_at = null where id = v_owner;
  -- numeração pública volta a seguir do dono (10001) e das fases (100001)
  perform setval(pg_get_serial_sequence('public.profiles', 'public_id'), (select max(public_id) from public.profiles), true);
  if not exists (select 1 from public.levels) then
    perform setval(pg_get_serial_sequence('public.levels', 'id'), 100001, false);
  end if;
end $$;

-- conferência (deve mostrar só LZ, nenhuma fase/conclusão/comentário, auditoria só com owner.provisioned)
select jsonb_build_object(
  'profiles', (select jsonb_agg(jsonb_build_object('username', username, 'public_id', public_id)) from public.profiles),
  'auth_users', (select count(*) from auth.users),
  'owner_ok', (select pb_private.is_owner(id) from public.profiles where username_canon = 'lz'),
  'levels', (select count(*) from public.levels), 'completions', (select count(*) from public.completions),
  'comments', (select count(*) from public.level_comments), 'events', (select count(*) from public.featured_levels),
  'audit', (select jsonb_agg(action) from pb_private.audit_log), 'auth_attempts', (select count(*) from pb_private.auth_attempts),
  'state_keys', (select jsonb_agg(key order by key) from pb_private.system_state)
) as depois_da_limpeza;
