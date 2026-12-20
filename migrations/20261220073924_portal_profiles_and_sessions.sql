begin;

create table pd_admin_read_private.profile_archive(
  login text primary key,
  archived boolean not null,
  archived_at timestamptz not null,
  changed_at timestamptz not null,
  changed_by text not null
);

create table pd_admin_read_private.site_session_activity(
  token_hash text primary key references public.ws_sessions(token_hash) on delete cascade,
  last_active_at timestamptz not null
);

create function pd_admin_read_private.site_session_info(p_hash text)
returns table(login text, expires_at timestamptz)
language sql stable security definer set search_path='' as $$
  select lower(btrim(s.login)), least(s.expires_at,coalesce(t.last_active_at,s.created_at) + interval '3 days')
  from public.ws_sessions s
  left join pd_admin_read_private.site_session_activity t using(token_hash)
  left join pd_admin_read_private.profile_archive a on a.login=lower(btrim(s.login))
  where s.token_hash=p_hash and s.expires_at>now() and s.created_at<=now()+interval '1 minute'
    and coalesce(t.last_active_at,s.created_at)>now()-interval '3 days'
    and (a.login is null or (not a.archived and s.created_at>a.archived_at))
$$;

revoke all on function pd_admin_read_private.site_session_info(text) from public,anon,authenticated;

create function public.pd_site_session_check(p_hash text)
returns jsonb language sql stable security definer set search_path='' as $$
  select to_jsonb(s) from pd_admin_read_private.site_session_info(p_hash) s
$$;
revoke all on function public.pd_site_session_check(text) from public,anon,authenticated;
grant execute on function public.pd_site_session_check(text) to service_role;

create function pd_admin_read_private.site_session_touch(p_token text)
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
  select i.expires_at into v_expiry from pd_admin_read_private.site_session_info(v_hash) i;
  if v_expiry is null then raise sqlstate 'PT401' using message='Сессия истекла'; end if;
  return jsonb_build_object('ok',true,'expires_at',v_expiry);
end;
$$;
create function public.pd_site_session_touch(p_token text)
returns jsonb language sql security invoker set search_path='' as $$
  select pd_admin_read_private.site_session_touch(p_token)
$$;
revoke all on function pd_admin_read_private.site_session_touch(text),public.pd_site_session_touch(text) from public;
grant execute on function pd_admin_read_private.site_session_touch(text),public.pd_site_session_touch(text) to anon,authenticated;

create function public.pd_manage_profile_archive(p_actor text,p_target text,p_archived boolean)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  v_actor text;
  v_target text;
begin
  select role into v_actor from public.pd_ws_roles where login=p_actor;
  select role into v_target from public.pd_ws_roles where login=p_target;
  if coalesce(v_actor,'') not in ('developer','admin') or p_actor=p_target or v_target='developer'
    or (v_actor='admin' and v_target='admin') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  perform 1 from public.ws_profiles where lower(login)=p_target for update;
  if not found then raise sqlstate 'PT404' using message='Профиль не найден'; end if;
  if p_archived then
    insert into pd_admin_read_private.profile_archive as a values(p_target,true,now(),now(),p_actor)
    on conflict(login) do update set archived=true,archived_at=now(),changed_at=now(),changed_by=p_actor where not a.archived;
  else
    update pd_admin_read_private.profile_archive set archived=false,changed_at=now(),changed_by=p_actor
    where login=p_target and archived;
  end if;
  return jsonb_build_object('ok',true,'archived',p_archived);
end;
$$;
revoke all on function public.pd_manage_profile_archive(text,text,boolean) from public,anon,authenticated;
grant execute on function public.pd_manage_profile_archive(text,text,boolean) to service_role;

create or replace function pd_admin_read_private.read(p_session_token text, p_resource text, p_search text)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_login text;
  v_nick text;
  v_role text;
  v_department text;
  v_roles jsonb;
  v_avatar text;
  v_root constant text := 'https://pbwgvyhchpzmgqjyqxzv.supabase.co/storage/v1/object/public/ws-avatars/';
  v_manager boolean;
  v_admin boolean;
  v_leader boolean;
  v_rows jsonb;
  v_search text;
begin
  -- Checking the World Script token here is read-only. The existing WS
  -- access-state function extends the session and is used by the write API.
  if coalesce(p_session_token, '') !~* '^[a-f0-9]{64}$' then
    raise sqlstate 'PT401' using message = 'Требуется авторизация';
  end if;

  select i.login into v_login from pd_admin_read_private.site_session_info(
    encode(extensions.digest(lower(p_session_token),'sha256'),'hex')
  ) i;

  if coalesce(v_login, '') = '' then
    raise sqlstate 'PT401' using message = 'Сессия истекла';
  end if;

  select role, department, pd_admin_read_private.role_list(roles,role,department)
    into v_role, v_department, v_roles from public.pd_ws_roles where login = v_login;
  select coalesce(nickname, v_login),
    case
      when btrim(avatar_path) ~ '^[a-zA-Z0-9_.-]+(/[a-zA-Z0-9_.-]+)*$'
        and strpos(avatar_path, '..') = 0 then v_root || btrim(avatar_path)
      when starts_with(avatar_url, v_root) and avatar_url !~ '[<> \\]' then avatar_url
      else null
    end
  into v_nick, v_avatar
  from public.ws_profiles where lower(login) = v_login limit 1;
  v_nick := coalesce(v_nick, v_login);

  v_admin := coalesce(v_role in ('developer','admin'), false);
  v_manager := v_admin or v_role is not distinct from 'minister';
  v_leader := coalesce(v_role = 'leader' and v_department in ('LSPD','SFPD','LVPD'), false);

  if p_resource = 'me' then
    return jsonb_build_object('ok',true,'user',jsonb_build_object(
      'id',v_login,'login',v_login,'nickname',v_nick,'role',v_role,'role_department',v_department,
      'department',coalesce(v_department,''),'roles',coalesce(v_roles,'[]'::jsonb),'avatar_url',v_avatar,'is_admin',v_admin,
      'editable_departments', case when v_manager then array['LSPD','SFPD','LVPD']
        when v_role in ('leader','senior') and v_department in ('LSPD','SFPD','LVPD') then array[v_department] else array[]::text[] end
    ));
  end if;

  if not (case
    when p_resource in ('users','range') then v_admin
    when p_resource in ('role-users','role-requests','quest-history') then v_manager
    when p_resource in ('quest-bootstrap','quest-roster','quest-requests') then v_manager or v_leader
    else false
  end) then
    raise sqlstate 'PT403' using message = 'Недостаточно прав';
  end if;

  if p_resource = 'users' then
    select jsonb_agg(to_jsonb(x) order by x.nickname) into v_rows from (
      select p.login,p.nickname,p.department,p.avatar_url,p.avatar_path,r.role,r.department as role_department,pd_admin_read_private.role_list(r.roles,r.role,r.department) as roles,coalesce(l.vk_url,'') as vk_url,coalesce(a.archived,false) as archived
      from public.ws_profiles p
      left join public.pd_ws_roles r on r.login = lower(p.login)
      left join public.pd_portal_user_links l on l.login = lower(p.login)
      left join pd_admin_read_private.profile_archive a on a.login=lower(p.login)
      where p.login <> ''
      order by p.nickname limit 500
    ) x;
  elsif p_resource = 'range' then
    return jsonb_build_object('ok',true,'prizes',coalesce((
      select jsonb_agg(to_jsonb(x) order by x.sort_order) from (
        select id,name,tier,hp,armor,image_url,icon,is_enabled,sort_order
        from public.pd_range_prizes order by sort_order limit 200
      ) x
    ),'[]'::jsonb),'settings',(
      select to_jsonb(x) from (
        select id,round_seconds,speed_multiplier,bonus_a,bonus_b,bonus_interval,max_extra_seconds
        from public.pd_range_settings where id=1
      ) x
    ));
  elsif p_resource = 'role-users' then
    v_search := lower(btrim(coalesce(p_search,'')));
    if v_search ~ '^[a-z0-9_.-]{2,32}$' then
      select jsonb_agg(to_jsonb(x) order by x.login) into v_rows from (
        select lower(p.login) as id,lower(p.login) as login,p.nickname,p.avatar_url,p.avatar_path,r.role,r.department as role_department,pd_admin_read_private.role_list(r.roles,r.role,r.department) as roles,r.department
        from public.ws_profiles p left join public.pd_ws_roles r on r.login = lower(p.login)
        where starts_with(lower(p.login),v_search) order by p.login limit 20
      ) x;
    end if;
  elsif p_resource = 'role-requests' then
    select jsonb_agg(to_jsonb(x) order by x.created_at desc) into v_rows from (
      select r.id,r.requested_by,r.target_login,r.target_login as target_id,r.department,r.status,r.created_at,
        coalesce(a.nickname,r.requested_by) as requested_by_user,coalesce(b.nickname,r.target_login) as target_user
      from public.pd_ws_role_requests r
      left join public.ws_profiles a on a.login=r.requested_by
      left join public.ws_profiles b on b.login=r.target_login
      where r.status='pending' order by r.created_at desc limit 100
    ) x;
  elsif p_resource = 'quest-bootstrap' then
    return jsonb_build_object('ok',true,'me',jsonb_build_object(
      'nickname',v_nick,'login',v_login,'role',v_role,
      'department',case when v_department in ('LSPD','SFPD','LVPD') then v_department else null end,
      'permissions',case when v_manager then 'all' else 'leader' end,
      'track',case when v_leader then 'leader' else 'senior' end
    ),'jobs',coalesce((
      select jsonb_agg(to_jsonb(x) order by x.sort_order) from (
        select id,title,audience,points_min,points_max,calc_type,requirements,daily_limit,weekly_limit,active,sort_order
        from public.pd_quest_catalog where active
      ) x
    ),'[]'::jsonb),'rewards',coalesce((
      select jsonb_agg(to_jsonb(x) order by x.sort_order) from (
        select id,title,audience,cost,conditions,requires_approval,active,sort_order from public.pd_quest_rewards where active
      ) x
    ),'[]'::jsonb));
  elsif p_resource = 'quest-roster' then
    select jsonb_agg(to_jsonb(x) order by x.department,x.track,x.nickname) into v_rows from (
      select id,department,nickname,account_number,track,balance,warnings,proof,note,updated_at
      from public.pd_quest_members
      where v_manager or (department=v_department and track='senior')
      order by department,track,nickname limit 300
    ) x;
  elsif p_resource = 'quest-requests' then
    select jsonb_agg(to_jsonb(x) order by x.created_at desc) into v_rows from (
      select id,kind,department,track,nickname,requested_by,item_id,item_title,quantity,points,evidence_url,note,status,reviewed_by,review_note,created_at,reviewed_at
      from public.pd_quest_requests
      where v_manager or (department=v_department and (track='senior' or requested_by=v_login))
      order by created_at desc limit 120
    ) x;
  elsif p_resource = 'quest-history' then
    select jsonb_agg(to_jsonb(x) order by x.id desc) into v_rows from (
      select id,source_sheet,source_row,track,department,nickname,event_type,before_points,amount,after_points,description,event_date,date_text,needs_review,source_data
      from public.pd_quest_legacy_history order by id desc limit 1000
    ) x;
  end if;
  return jsonb_build_object('ok',true,'items',coalesce(v_rows,'[]'::jsonb));
end;
$$;

create or replace function pd_admin_read_private.portal_login(p_login text, p_password text)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare
  v_login text := lower(btrim(coalesce(p_login, '')));
  v_identifier text := v_login;
  v_attempts integer;
  v_result jsonb;
begin
  if char_length(v_identifier) between 3 and 80 and not exists (
    select 1 from public.ws_profiles where lower(login)=v_identifier
    union all select 1 from pd_admin_read_private.registration_requests where login=v_identifier and status='pending'
  ) then
    select case when count(*)=1 then min(login) end into v_login from (
      select lower(login) login from public.ws_profiles where lower(regexp_replace(btrim(nickname),'[[:space:]_]+','_','g'))=regexp_replace(v_identifier,'[[:space:]_]+','_','g')
      union all select login from pd_admin_read_private.registration_requests where status='pending' and lower(regexp_replace(btrim(nickname),'[[:space:]_]+','_','g'))=regexp_replace(v_identifier,'[[:space:]_]+','_','g')
    ) candidates;
  end if;
  if coalesce(v_login,'') !~ '^[a-z0-9_.-]{3,32}$' or coalesce(char_length(p_password),0) not between 1 and 128 then
    return jsonb_build_object('ok',false,'status',401,'error','Неверный логин или пароль');
  end if;
  if not exists (select 1 from public.ws_profiles where lower(login)=v_login)
    and not exists (select 1 from pd_admin_read_private.registration_requests where login=v_login and status='pending')
  then return jsonb_build_object('ok',false,'status',401,'error','Неверный логин или пароль'); end if;
  -- Returning the outcome commits the attempt counter even when credentials fail.
  insert into pd_admin_read_private.portal_signin_window as w values (
    encode(extensions.digest(v_login,'sha256'),'hex'), now(), 1
  )
  on conflict (login_hash) do update
    set attempts = case when w.window_started < now() - interval '5 minutes' then 1 else least(w.attempts+1,13) end,
        window_started = case when w.window_started < now() - interval '5 minutes' then now() else w.window_started end
  returning attempts into v_attempts;
  if v_attempts > 12 then
    return jsonb_build_object('ok',false,'status',429,'error','Слишком много попыток. Повторите через несколько минут.');
  end if;
  v_result := public.ws_profile_login(v_login,p_password);
  if coalesce(v_result->>'ok','0') <> '1' or coalesce(v_result->>'session_token','') !~ '^[a-f0-9]{64}$' then
    if exists (
      select 1 from pd_admin_read_private.registration_requests
      where login=v_login and status='pending'
        and extensions.crypt(p_password,password_hash)=password_hash
    ) then
      delete from pd_admin_read_private.portal_signin_window
      where login_hash=encode(extensions.digest(v_login,'sha256'),'hex');
      return jsonb_build_object('ok',false,'status',423,'error','Заявка подана, ожидайте рассмотрения руководством.');
    end if;
    return jsonb_build_object('ok',false,'status',401,'error','Неверный логин или пароль');
  end if;
  delete from pd_admin_read_private.portal_signin_window
  where login_hash = encode(extensions.digest(v_login,'sha256'),'hex');
  if exists(select 1 from pd_admin_read_private.profile_archive where login=v_login and archived) then
    return jsonb_build_object('ok',false,'status',403,'error','Профиль сайта в архиве');
  end if;
  return jsonb_build_object('ok',true,'session_token',v_result->>'session_token','expires_at',now()+interval '3 days');
end;
$$;

create or replace function public.pd_self_reset_password(p_login text,p_session_hash text,p_current text,p_replacement text)
returns boolean language plpgsql security invoker set search_path=''
as $$
declare
  account public.ws_profiles%rowtype;
begin
  select * into account from public.ws_profiles where lower(login)=p_login for update;
  if not found or p_current is null or octet_length(p_current)>72 or p_replacement is null or char_length(p_replacement)<8 or octet_length(p_replacement)>72
    or account.password_hash is null or extensions.crypt(p_current,account.password_hash) is distinct from account.password_hash
  then return false; end if;
  if not exists (
    select 1 from public.pd_site_session_check(p_session_hash) as s(value) where s.value->>'login'=p_login
  ) then return false; end if;
  update public.ws_profiles set password_hash=extensions.crypt(p_replacement,extensions.gen_salt('bf',10)),updated_at=now()
    where login=account.login;
  delete from public.ws_sessions where lower(login)=p_login and token_hash<>p_session_hash;
  return true;
end;
$$;

commit;
