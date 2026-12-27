CREATE TABLE pd_admin_read_private.site_prime_roles (
  token_hash text PRIMARY KEY REFERENCES public.ws_sessions(token_hash) ON DELETE CASCADE,
  role text NOT NULL CHECK (role IN ('user','officer','senior','leader','swat_commander','fbi_hrt_director','minister','admin')),
  department text NOT NULL,
  CHECK (CASE WHEN role IN ('leader','senior') THEN department IN ('LSPD','SFPD','LVPD') ELSE department='ALL' END)
);
ALTER TABLE pd_admin_read_private.site_prime_roles ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON pd_admin_read_private.site_prime_roles FROM PUBLIC,anon,authenticated;

CREATE FUNCTION pd_admin_read_private.site_effective_roles(p_hash text,p_login text)
RETURNS TABLE(role text,department text,roles jsonb,base_role text,prime_role text)
LANGUAGE sql STABLE SET search_path = ''
AS $$
  SELECT CASE WHEN prime.role IS NOT NULL THEN nullif(prime.role,'user') ELSE assigned.role END,
    CASE WHEN prime.role IS NOT NULL THEN prime.department ELSE assigned.department END,
    CASE WHEN prime.role IS NULL THEN pd_admin_read_private.role_list(assigned.roles,assigned.role,assigned.department)
      WHEN prime.role='user' THEN '[]'::jsonb
      ELSE jsonb_build_array(jsonb_build_object('role',prime.role,'department',prime.department)) END,
    assigned.role, prime.role
  FROM (VALUES (p_login)) AS viewer(login)
  LEFT JOIN public.pd_ws_roles assigned ON assigned.login=viewer.login
  LEFT JOIN pd_admin_read_private.site_prime_roles prime ON prime.token_hash=p_hash AND assigned.role='developer'
$$;

CREATE FUNCTION public.pd_set_prime(p_token text,p_role text,p_department text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  hash_key text;
  actor text;
  dept text := CASE WHEN p_role IN ('leader','senior') THEN p_department ELSE 'ALL' END;
BEGIN
  IF coalesce(p_token,'') !~* '^[a-f0-9]{64}$' THEN
    RAISE sqlstate 'PT401' USING message='Войдите в профиль';
  END IF;
  hash_key:=encode(extensions.digest(lower(p_token),'sha256'),'hex');
  PERFORM 1 FROM public.ws_sessions WHERE token_hash=hash_key FOR KEY SHARE;
  SELECT session.login INTO actor FROM pd_admin_read_private.site_session_info(hash_key) session;
  IF actor IS NULL THEN RAISE sqlstate 'PT401' USING message='Сессия истекла'; END IF;
  IF NOT EXISTS (SELECT FROM public.pd_ws_roles r WHERE r.login=actor AND r.role='developer') THEN
    RAISE sqlstate 'PT403' USING message='Режим PRIME доступен разработчику';
  END IF;
  IF p_role IS NULL THEN
    DELETE FROM pd_admin_read_private.site_prime_roles WHERE token_hash=hash_key;
  ELSE
    IF p_role NOT IN ('user','officer','senior','leader','swat_commander','fbi_hrt_director','minister','admin')
      OR dept IS NULL OR (p_role IN ('leader','senior') AND dept NOT IN ('LSPD','SFPD','LVPD')) THEN
      RAISE sqlstate 'PT400' USING message='Выберите роль и, если нужно, департамент';
    END IF;
    INSERT INTO pd_admin_read_private.site_prime_roles(token_hash,role,department) VALUES(hash_key,p_role,dept)
    ON CONFLICT(token_hash) DO UPDATE SET role=excluded.role,department=excluded.department;
  END IF;
  RETURN jsonb_build_object('ok',true,'prime_role',p_role);
END;
$$;
REVOKE ALL ON FUNCTION public.pd_set_prime(text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.pd_set_prime(text,text,text) TO anon,authenticated;

-- The older API cannot evaluate a temporary role. Reject such sessions there.
CREATE OR REPLACE FUNCTION public.pd_site_session_check(p_hash text)
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT to_jsonb(s)
  FROM pd_admin_read_private.site_session_info(p_hash) s
  CROSS JOIN LATERAL pd_admin_read_private.site_effective_roles(p_hash,s.login) identity
  WHERE identity.prime_role IS NULL
$$;

CREATE FUNCTION public.pd_site_api_context(p_hash text)
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT to_jsonb(s)||jsonb_build_object(
    'role',identity.role,'department',identity.department,'roles',identity.roles,
    'prime_role',identity.prime_role,'base_role',identity.base_role
  )
  FROM pd_admin_read_private.site_session_info(p_hash) s
  CROSS JOIN LATERAL pd_admin_read_private.site_effective_roles(p_hash,s.login) identity
$$;
REVOKE ALL ON FUNCTION public.pd_site_api_context(text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.pd_site_api_context(text) TO service_role;

CREATE OR REPLACE FUNCTION pd_admin_read_private.read(p_session_token text, p_resource text, p_search text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_login text;
  v_hash text;
  v_base_role text;
  v_prime_role text;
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

  v_hash:=encode(extensions.digest(lower(p_session_token),'sha256'),'hex');
  select i.login into v_login from pd_admin_read_private.site_session_info(v_hash) i;

  if coalesce(v_login, '') = '' then
    raise sqlstate 'PT401' using message = 'Сессия истекла';
  end if;

  select identity.role,identity.department,identity.roles,identity.base_role,identity.prime_role
    into v_role,v_department,v_roles,v_base_role,v_prime_role
    from pd_admin_read_private.site_effective_roles(v_hash,v_login) identity;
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
      'id',v_login,'login',v_login,'nickname',v_nick,'role',v_role,'base_role',v_base_role,'prime_role',v_prime_role,'role_department',v_department,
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
$function$;

CREATE OR REPLACE FUNCTION public.pd_site_change_role(p_token text, p_target text, p_role text, p_department text, p_revoke boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  viewer jsonb := pd_admin_read_private.read(p_token, 'me', NULL)->'user';
  actor text := viewer->>'login';
  effective text := viewer->>'role';
  target text := lower(btrim(p_target));
  dept text := CASE WHEN p_role IN ('leader','senior') THEN p_department ELSE 'ALL' END;
BEGIN
  IF nullif(actor, '') IS NULL THEN
    RAISE sqlstate 'PT401' USING message = 'Войдите в профиль';
  END IF;
  IF target IS NULL OR target !~ '^[a-z0-9_.-]{3,32}$' THEN
    RAISE sqlstate 'PT400' USING message = 'Выберите пользователя';
  END IF;
  IF p_role IS NULL OR p_role NOT IN ('developer','admin','minister','leader','senior','swat_commander','fbi_hrt_director','officer') THEN
    RAISE sqlstate 'PT400' USING message = 'Выберите роль';
  END IF;
  IF dept IS NULL OR dept NOT IN ('LSPD','SFPD','LVPD','ALL')
    OR (p_role IN ('leader','senior') AND dept='ALL') THEN
    RAISE sqlstate 'PT400' USING message = 'Выберите департамент';
  END IF;
  IF coalesce(effective NOT IN ('developer','admin','minister'),true) OR
    (effective='admin' AND NOT coalesce(p_revoke,false) AND p_role NOT IN ('leader','senior','officer','swat_commander','fbi_hrt_director')) OR
    (effective='minister' AND (p_role NOT IN ('leader','senior','officer') OR EXISTS(
      SELECT FROM public.pd_ws_roles r WHERE r.login=target AND r.role IN ('developer','admin','minister','swat_commander','fbi_hrt_director')
    ))) THEN
    RAISE sqlstate 'PT403' USING message='Недостаточно прав';
  END IF;
  RETURN public.pd_ws_change_role(actor, target, p_role, dept, coalesce(p_revoke,false));
END;
$function$;
