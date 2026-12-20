begin;

create or replace function pd_admin_read_private.site_session_touch(p_token text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  v_hash text;
  v_login text;
  v_expiry timestamptz;
begin
  if coalesce(p_token,'') !~* '^[a-f0-9]{64}$' then
    raise sqlstate 'PT401' using message='Сессия истекла';
  end if;
  v_hash:=encode(extensions.digest(lower(p_token),'sha256'),'hex');
  perform 1 from public.ws_sessions where token_hash=v_hash for update;
  select i.login into v_login from pd_admin_read_private.site_session_info(v_hash) i;
  if v_login is null then raise sqlstate 'PT401' using message='Сессия истекла'; end if;
  insert into pd_admin_read_private.site_session_activity as a values(v_hash,now())
  on conflict(token_hash) do update set last_active_at=excluded.last_active_at
  where a.last_active_at<excluded.last_active_at-interval '1 minute';
  update public.ws_sessions set expires_at=now()+interval '3 days'
  where token_hash=v_hash and expires_at<now()+interval '3 days';
  select i.expires_at into v_expiry from pd_admin_read_private.site_session_info(v_hash) i;
  if v_expiry is null then raise sqlstate 'PT401' using message='Сессия истекла'; end if;
  return jsonb_build_object('ok',true,'expires_at',v_expiry);
end;
$$;

create or replace function public.pd_bp_edit_prizes(p_actor text,p_action text,p_data jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  season public.pd_bp_seasons%rowtype;
  v_id integer := (p_data->>'id')::integer;
  v_enabled boolean := coalesce((p_data->>'enabled')::boolean,true);
  v_title text := nullif(p_data->>'title','');
  v_art text := nullif(p_data->>'image_url','');
  v_color text := coalesce(p_data->>'text_color','#a8ddff');
  v_cost integer := (p_data->>'cost')::integer;
  v_coins integer := (p_data->>'coins')::integer;
  v_level integer := (p_data->>'level')::integer;
  v_drops jsonb := coalesce(p_data->'drops','[]'::jsonb);
begin
  if not pd_admin_read_private.bp_lock_reviewer(p_actor) then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  select * into season from public.pd_bp_seasons where starts_at<=now() and ends_at>now()
  order by starts_at desc limit 1 for update;
  if not found then raise sqlstate 'PT409' using message='Нет активного сезона'; end if;
  if p_action='read' then
    return jsonb_build_object('ok',true,'milestone_case_id',season.milestone_case_id,'max_level',season.max_level,
      'rewards',coalesce((select jsonb_agg(to_jsonb(r) order by r.level) from public.pd_bp_rewards r where r.season_id=season.id and r.track='base'),'[]'::jsonb),
      'cases',coalesce((select jsonb_agg(to_jsonb(c) order by c.id) from public.pd_bp_cases c where c.season_id=season.id),'[]'::jsonb));
  elsif p_action='save-reward' then
    if v_level not between 1 and season.max_level then raise sqlstate 'PT400' using message='Уровень вне сезона'; end if;
    insert into public.pd_bp_rewards(season_id,level,track,coins,title,text_color,image_url,enabled)
    values(season.id,v_level,'base',v_coins,v_title,v_color,v_art,v_enabled)
    on conflict(season_id,level,track) do update set coins=excluded.coins,title=excluded.title,
      text_color=excluded.text_color,image_url=excluded.image_url,enabled=excluded.enabled;
  elsif p_action='save-case' then
    if v_id is null then
      insert into public.pd_bp_cases(season_id,title,art,cost,min_coins,max_coins,min_xp,max_xp,
        text_color,image_url,enabled,drops)
      values(season.id,v_title,'base-case',v_cost,1,1,1,1,v_color,v_art,v_enabled,v_drops)
      returning id into v_id;
    else
      if not v_enabled and (v_id=season.milestone_case_id or exists(
        select 1 from public.pd_bp_level_cases where season_id=season.id and case_id=v_id and used_at is null
      )) then raise sqlstate 'PT409' using message='Кейс назначен за уровни или уже есть у игроков'; end if;
      update public.pd_bp_cases set title=v_title,text_color=v_color,image_url=v_art,enabled=v_enabled,drops=v_drops,
        max_coins=least(max_coins,v_cost),min_coins=least(min_coins,v_cost),cost=v_cost
      where id=v_id and season_id=season.id;
      if not found then raise sqlstate 'PT404' using message='Кейс не найден'; end if;
    end if;
    if (p_data->>'milestone')::boolean and v_enabled then
      update public.pd_bp_seasons set milestone_case_id=v_id where id=season.id;
    end if;
  else
    raise sqlstate 'PT404' using message='Действие не найдено';
  end if;
  return jsonb_build_object('ok',true,'id',v_id);
end;
$$;

commit;
