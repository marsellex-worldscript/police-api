begin;

create function pd_admin_read_private.role_directory(p_token text,p_offset integer)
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
      r.role,r.department as role_department
    from public.ws_profiles p left join public.pd_ws_roles r on r.login=lower(p.login)
    where nullif(btrim(p.login),'') is not null
    order by lower(p.login),p.login limit 201 offset p_offset
  ) row;
  return jsonb_build_object('ok',true,'items',directory-200,'has_more',jsonb_array_length(directory)>200);
end;
$$;

create function public.pd_role_directory(p_token text,p_offset integer default 0)
returns jsonb language sql stable security invoker set search_path='' as $$
  select pd_admin_read_private.role_directory(p_token,p_offset)
$$;

create function pd_admin_read_private.delete_punishment(p_id uuid,p_actor text,p_version integer)
returns void language plpgsql security definer set search_path='' as $$
declare
  actor public.pd_ws_roles%rowtype;
  record public.pd_punishments%rowtype;
begin
  select * into actor from public.pd_ws_roles where login=p_actor for share;
  if not found or actor.role not in ('leader','minister','admin','developer') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  select * into record from public.pd_punishments where id=p_id for update;
  if not found then raise sqlstate 'PT404' using message='Запись не найдена'; end if;
  if actor.role='leader' and actor.department is distinct from record.department then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  if record.version is distinct from p_version then
    raise sqlstate 'PT409' using message='Запись изменилась';
  end if;
  delete from public.pd_punishments where id=p_id;
end;
$$;

create function public.pd_punishment_delete(p_id uuid,p_actor text,p_version integer)
returns void language sql security invoker set search_path='' as $$
  select pd_admin_read_private.delete_punishment(p_id,p_actor,p_version)
$$;

create function pd_admin_read_private.exam_results(p_token text,p_filters jsonb)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  viewer jsonb := pd_admin_read_private.read(p_token,'me',null)->'user';
  exam text := coalesce(p_filters->>'exam_slug','');
  exam_status text := coalesce(p_filters->>'status','');
  page_limit integer;
  page_offset integer;
  results jsonb;
begin
  if coalesce(viewer->>'role','') not in ('admin','developer','minister','leader','senior') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  if exam not in ('','private','captain') or exam_status not in ('','passed','failed','pending_review')
    or coalesce(p_filters->>'limit','20') !~ '^[0-9]{1,2}$'
    or coalesce(p_filters->>'offset','0') !~ '^[0-9]{1,6}$' then
    raise sqlstate 'PT400' using message='Некорректный фильтр';
  end if;
  page_limit := coalesce(p_filters->>'limit','20')::integer;
  page_offset := coalesce(p_filters->>'offset','0')::integer;
  if page_limit not between 1 and 50 or page_offset>100000 then
    raise sqlstate 'PT400' using message='Некорректная страница';
  end if;
  select coalesce(jsonb_agg(to_jsonb(a) order by a.submitted_at desc,a.id desc),'[]'::jsonb) into results from (
    select id,exam_slug,nickname,score,total,pass_percent,status,submitted_at
    from public.pd_exam_attempts
    where (exam='' or exam_slug=exam) and (exam_status='' or status=exam_status)
    order by submitted_at desc,id desc limit page_limit+1 offset page_offset
  ) a;
  return jsonb_build_object('ok',true,'items',results-page_limit,'has_more',jsonb_array_length(results)>page_limit,
    'next_offset',case when jsonb_array_length(results)>page_limit then page_offset+page_limit end);
end;
$$;

create or replace function public.pd_portal_read(p_session_token text,p_resource text,p_filters jsonb default '{}'::jsonb)
returns jsonb language sql stable security invoker set search_path='' as $$
  select case when p_resource='quest-history'
    then pd_admin_read_private.quest_history_visibility(p_session_token,
      pd_admin_read_private.portal_read(p_session_token,p_resource,p_filters))
    when p_resource='exam-attempts' then pd_admin_read_private.exam_results(p_session_token,p_filters)
    else pd_admin_read_private.portal_read(p_session_token,p_resource,p_filters) end
$$;

create function pd_admin_read_private.activity_avatars(p_names text[])
returns table(nickname text, avatar_url text)
language sql stable security definer set search_path='' as $$
  with wanted as (
    select distinct lower(regexp_replace(btrim(name),'[[:space:]_]+','_','g')) as key
    from unnest(p_names) with ordinality as n(name,position)
    where position<=200 and char_length(name) between 1 and 64
  ), matches as (
    select w.key, count(*) as candidates, max(case
      when btrim(p.avatar_path) ~ '^[a-zA-Z0-9_.-]+(/[a-zA-Z0-9_.-]+)*$' and strpos(p.avatar_path,'..')=0
        then 'https://pbwgvyhchpzmgqjyqxzv.supabase.co/storage/v1/object/public/ws-avatars/'||btrim(p.avatar_path)
      when starts_with(p.avatar_url,'https://pbwgvyhchpzmgqjyqxzv.supabase.co/storage/v1/object/public/ws-avatars/')
        and p.avatar_url !~ '[<>[:space:]]' then p.avatar_url
      end) as picture
    from wanted w join public.ws_profiles p
      on lower(regexp_replace(btrim(p.nickname),'[[:space:]_]+','_','g'))=w.key
    group by w.key
  )
  select key,picture from matches where candidates=1 and picture is not null
$$;

create function public.pd_activity_avatars(p_names text[])
returns table(nickname text, avatar_url text)
language sql stable security invoker set search_path='' as $$
  select * from pd_admin_read_private.activity_avatars(p_names)
$$;

revoke all on function pd_admin_read_private.role_directory(text,integer),public.pd_role_directory(text,integer),
  pd_admin_read_private.exam_results(text,jsonb),pd_admin_read_private.activity_avatars(text[]),public.pd_activity_avatars(text[]),
  pd_admin_read_private.delete_punishment(uuid,text,integer),public.pd_punishment_delete(uuid,text,integer)
  from public,anon,authenticated;
grant execute on function pd_admin_read_private.role_directory(text,integer),public.pd_role_directory(text,integer),
  pd_admin_read_private.exam_results(text,jsonb),pd_admin_read_private.activity_avatars(text[]),public.pd_activity_avatars(text[])
  to anon,authenticated,service_role;
grant execute on function pd_admin_read_private.delete_punishment(uuid,text,integer),public.pd_punishment_delete(uuid,text,integer)
  to service_role;

create or replace function pd_admin_read_private.portal_login(p_login text, p_password text)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare
  v_login text := lower(btrim(coalesce(p_login, '')));
  v_attempts integer;
  v_result jsonb;
begin
  if v_login !~ '^[a-z0-9_.-]{3,32}$' or coalesce(char_length(p_password),0) not between 1 and 128 then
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
  return jsonb_build_object('ok',true,'session_token',v_result->>'session_token','expires_at',now()+interval '24 hours');
end;
$$;

create or replace function pd_admin_read_private.news(p_session_token text, p_offset integer)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  if coalesce(pd_admin_read_private.read(p_session_token,'me',null) #>> '{user,role}','') not in ('admin','developer','minister') then
    raise sqlstate 'PT403' using message = 'Недостаточно прав';
  end if;
  return jsonb_build_object(
    'ok', true,
    'items', coalesce((
      select jsonb_agg(to_jsonb(post) order by post.created_at desc, post.id desc)
      from (
        select id, category, category_color, title, image_url, body, mirror_to_vk, version, created_at
        from public.pd_news_posts
        order by created_at desc, id desc
        offset greatest(coalesce(p_offset, 0), 0) limit 16
      ) post
    ), '[]'::jsonb),
    'images', coalesce((
      select jsonb_agg(value order by touched_at desc, asset_key)
      from (
        select value, touched_at, asset_key from public.pd_news_editor_assets
        where kind = 'image' order by touched_at desc, asset_key limit 10
      ) recent
    ), '[]'::jsonb),
    'categories', coalesce((
      select jsonb_agg(jsonb_build_object('name', value, 'color', color) order by touched_at desc, asset_key)
      from (
        select value, color, touched_at, asset_key from public.pd_news_editor_assets
        where kind = 'category' order by touched_at desc, asset_key limit 10
      ) recent
    ), '[]'::jsonb)
  );
end;
$$;

create or replace function public.pd_minister_locked_slots(p_nickname text default null)
returns jsonb language sql stable security invoker set search_path=''
as $$
  with protected_names as (
    select lower(regexp_replace(btrim(p.nickname),'[[:space:]_]+','_','g')) as name
    from public.ws_profiles p join public.pd_ws_roles r on lower(r.login)=lower(p.login)
    where r.role in ('admin','developer','minister') and nullif(btrim(p.nickname),'') is not null
  )
  select jsonb_build_object(
    'slots',coalesce((select jsonb_agg(l.slot) from public.pd_portal_leadership l
      where l.slot not in ('leader_lspd','leader_sfpd','leader_lvpd','swat_commander','swat_deputy','swat_deputy_2','swat_director','fbi_hrt_director') or lower(regexp_replace(btrim(l.nickname),'[[:space:]_]+','_','g')) in
      (select name from protected_names)), '[]'::jsonb),
    'protected_name', coalesce(lower(regexp_replace(btrim(p_nickname),'[[:space:]_]+','_','g')) in
      (select name from protected_names), false)
  )
$$;

notify pgrst,'reload schema';
commit;
