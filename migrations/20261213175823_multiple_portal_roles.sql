begin;

alter table public.pd_ws_roles
  add column roles jsonb,
  drop constraint pd_ws_roles_role_check,
  drop constraint pd_ws_role_department_check,
  add constraint pd_ws_roles_role_check check (role in
    ('developer','admin','minister','leader','senior','swat_commander','fbi_hrt_director')),
  add constraint pd_ws_role_department_check check (
    (role in ('developer','admin','minister','swat_commander','fbi_hrt_director') and department='ALL')
    or (role in ('leader','senior') and department in ('LSPD','SFPD','LVPD'))
  ),
  add constraint pd_ws_roles_list_check check (roles is null or jsonb_typeof(roles)='array');

-- Preserve the current assignment for accounts created before the ordered list.
create function pd_admin_read_private.role_list(p_roles jsonb,p_role text,p_department text)
returns jsonb language sql immutable set search_path='' as $$
  select case
    when p_role is null then '[]'::jsonb
    when p_roles @> jsonb_build_array(jsonb_build_object('role',p_role,'department',p_department)) then p_roles
    else jsonb_build_array(jsonb_build_object('role',p_role,'department',p_department)) || coalesce((
      select jsonb_agg(entry order by position)
      from jsonb_array_elements(p_roles) with ordinality as entries(entry,position)
      where entry->>'role' <> p_role
    ),'[]'::jsonb)
  end
$$;
revoke all on function pd_admin_read_private.role_list(jsonb,text,text) from public;

create function public.pd_ws_change_role(p_actor text,p_target text,p_role text,p_dept text,p_revoke boolean)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  actor text := lower(btrim(p_actor));
  target text := lower(btrim(p_target));
  actor_role text;
  target_row public.pd_ws_roles%rowtype;
  assigned jsonb;
  existing jsonb;
  effective jsonb;
  assignment jsonb;
  requested_role text := p_role;
  requested_dept text := p_dept;
  priority constant text[] := array['developer','admin','minister','leader','senior','swat_commander','fbi_hrt_director'];
  audit_action text;
begin
  -- Serialize grants and revocations across accounts to protect the last developer.
  perform pg_catalog.pg_advisory_xact_lock(390018201);
  select role into actor_role from public.pd_ws_roles where login=actor for share;
  if actor=target or actor_role is null or actor_role not in ('developer','admin','minister') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  select * into target_row from public.pd_ws_roles where login=target for update;
  assigned := pd_admin_read_private.role_list(target_row.roles,target_row.role,target_row.department);
  if p_revoke and requested_role is null then
    if jsonb_array_length(assigned)=0 then return jsonb_build_object('changed',false); end if;
    if jsonb_array_length(assigned)>1 then raise sqlstate 'PT400' using message='Выберите роль для снятия'; end if;
    requested_role := assigned->0->>'role';
    requested_dept := assigned->0->>'department';
  end if;
  if not coalesce(requested_role=any(priority),false)
    or not coalesce(case when requested_role in ('leader','senior')
      then requested_dept in ('LSPD','SFPD','LVPD') else requested_dept='ALL' end,false) then
    raise sqlstate 'PT400' using message='Некорректная роль или департамент';
  end if;
  if actor_role='minister' and (
    requested_role not in ('leader','senior')
    or target_row.role in ('developer','admin','minister','swat_commander','fbi_hrt_director')
  ) then raise sqlstate 'PT403' using message='Недостаточно прав'; end if;

  select entry into existing from jsonb_array_elements(assigned) as items(entry)
    where entry->>'role'=requested_role;
  assignment := jsonb_build_object('role',requested_role,'department',requested_dept);

  if p_revoke then
    if existing is distinct from assignment then
      raise sqlstate 'PT409' using message='Роль уже снята или изменилась';
    end if;
    if requested_role='developer' and not exists (
      select 1 from public.pd_ws_roles where role='developer' and login<>target
    ) then raise sqlstate 'PT409' using message='Нельзя снять роль последнего разработчика'; end if;
    select coalesce(jsonb_agg(entry order by position),'[]'::jsonb) into assigned
      from jsonb_array_elements(assigned) with ordinality as items(entry,position)
      where entry->>'role'<>requested_role;
    audit_action := 'revoke';
  else
    if not exists(select 1 from public.ws_profiles where lower(login)=target and password_hash is not null) then
      raise sqlstate 'PT404' using message='Пользователь не найден';
    end if;
    if existing=assignment then return jsonb_build_object('changed',false,'roles',assigned); end if;
    if existing is null then
      assigned := assigned || jsonb_build_array(assignment);
      audit_action := 'grant';
    else
      select jsonb_agg(case when entry->>'role'=requested_role then assignment else entry end order by position)
        into assigned from jsonb_array_elements(assigned) with ordinality as items(entry,position);
      audit_action := 'change';
    end if;
  end if;

  -- The scalar role remains the source for existing authorization rules.
  select entry into effective from jsonb_array_elements(assigned) as items(entry)
    order by array_position(priority,entry->>'role') limit 1;
  if effective is null then
    delete from public.pd_ws_roles where login=target;
  else
    insert into public.pd_ws_roles(login,role,department,roles,assigned_by)
    values(target,effective->>'role',effective->>'department',assigned,actor)
    on conflict(login) do update set role=excluded.role, department=excluded.department, roles=excluded.roles,
      assigned_by=excluded.assigned_by, assigned_at=now();
  end if;
  insert into public.pd_ws_role_events(actor_login,target_login,action,role,department)
    values(actor,target,audit_action,requested_role,requested_dept);
  return jsonb_build_object('changed',true,'roles',assigned);
end
$$;
revoke all on function public.pd_ws_change_role(text,text,text,text,boolean) from public,anon,authenticated;
grant execute on function public.pd_ws_change_role(text,text,text,text,boolean) to service_role;

create or replace function public.pd_ws_role_assign(p_actor text,p_target text,p_role text,p_dept text)
returns jsonb language sql set search_path='' as $$
  select public.pd_ws_change_role(p_actor,p_target,p_role,p_dept,false) || '{"status":"approved"}'::jsonb
$$;

create or replace function public.pd_ws_role_revoke(p_actor text,p_target text)
returns boolean language sql set search_path='' as $$
  select (public.pd_ws_change_role(p_actor,p_target,null,null,true)->>'changed')::boolean
$$;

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

  select lower(btrim(s.login)) into v_login
  from public.ws_sessions s
  where s.token_hash = encode(extensions.digest(lower(p_session_token), 'sha256'), 'hex')
    and s.expires_at > now()
    and s.created_at > now() - interval '24 hours'
    and s.created_at <= now() + interval '1 minute'
  limit 1;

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
      select p.login,p.nickname,p.department,p.avatar_url,p.avatar_path,r.role,r.department as role_department,pd_admin_read_private.role_list(r.roles,r.role,r.department) as roles,coalesce(l.vk_url,'') as vk_url
      from public.ws_profiles p
      left join public.pd_ws_roles r on r.login = lower(p.login)
      left join public.pd_portal_user_links l on l.login = lower(p.login)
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

create or replace function pd_admin_read_private.role_directory(p_token text,p_offset integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  viewer jsonb := pd_admin_read_private.read(p_token,'me',null)->'user';
  directory jsonb;
begin
  if coalesce(viewer->>'role','') not in ('admin','developer','minister') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  if p_offset is null or p_offset<0 then raise sqlstate 'PT400' using message='Некорректная страница'; end if;
  select coalesce(jsonb_agg(to_jsonb(row) order by row.login),'[]'::jsonb) into directory
  from (
    select lower(p.login) as id,lower(p.login) as login,p.nickname,p.avatar_path,p.avatar_url,
      r.role,r.department as role_department,pd_admin_read_private.role_list(r.roles,r.role,r.department) as roles
    from public.ws_profiles p left join public.pd_ws_roles r on r.login=lower(p.login)
    where nullif(btrim(p.login),'') is not null
    order by lower(p.login),p.login limit 201 offset p_offset
  ) row;
  return jsonb_build_object('ok',true,'items',directory-200,'has_more',jsonb_array_length(directory)>200);
end;
$$;

commit;
