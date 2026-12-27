alter table public.pd_ws_roles
  drop constraint pd_ws_roles_role_check,
  drop constraint pd_ws_role_department_check,
  add constraint pd_ws_roles_role_check check (role in
    ('developer','admin','minister','leader','senior','swat_commander','fbi_hrt_director','officer')),
  add constraint pd_ws_role_department_check check (
    (role in ('developer','admin','minister','swat_commander','fbi_hrt_director','officer') and department='ALL')
    or (role in ('leader','senior') and department in ('LSPD','SFPD','LVPD'))
  );

alter table pd_admin_read_private.gatherings add column revision integer not null default 1;

create function pd_admin_read_private.has_portal_role(viewer jsonb, allowed text[])
returns boolean language sql immutable set search_path='' as $$
  select coalesce(viewer->>'role'=any(allowed),false)
    or exists (select from jsonb_array_elements(coalesce(viewer->'roles','[]'::jsonb)) r
      where r->>'role'=any(allowed))
$$;

create function pd_admin_read_private.require_section(p_token text,p_section text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  viewer jsonb := pd_admin_read_private.read(p_token,'me',null)->'user';
begin
  if p_section='bonuses' and not pd_admin_read_private.has_portal_role(
    viewer,array['senior','leader','minister','admin','developer']
  ) then raise sqlstate 'PT403' using message='У вас нет прав для перехода в раздел бонусов'; end if;
  if p_section='battle-pass' and not pd_admin_read_private.has_portal_role(
    viewer,array['officer','senior','leader','minister','admin','developer','swat_commander','fbi_hrt_director']
  ) then raise sqlstate 'PT403' using message='Боевой пропуск доступен сотрудникам полиции'; end if;
  return viewer;
end
$$;

create function pd_admin_read_private.can_create_gathering(viewer jsonb)
returns boolean language sql immutable set search_path='' as $$
  select pd_admin_read_private.has_portal_role(
    viewer,array['senior','leader','minister','admin','developer','swat_commander','fbi_hrt_director']
  )
$$;

revoke all on function pd_admin_read_private.has_portal_role(jsonb,text[]),
  pd_admin_read_private.require_section(text,text), pd_admin_read_private.can_create_gathering(jsonb)
  from public,anon,authenticated;

CREATE OR REPLACE FUNCTION public.pd_ws_change_role(p_actor text, p_target text, p_role text, p_dept text, p_revoke boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
  priority constant text[] := array['developer','admin','minister','leader','senior','swat_commander','fbi_hrt_director','officer'];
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
  if p_revoke is not true and actor_role='admin' and requested_role not in (
    'leader','senior','swat_commander','fbi_hrt_director','officer'
  ) then raise sqlstate 'PT403' using message='Недостаточно прав'; end if;
  if actor_role='minister' and (
    requested_role not in ('leader','senior','officer')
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
$function$;

create or replace function pd_admin_read_private.gathering_manager(viewer jsonb)
returns boolean language sql immutable set search_path='' as $$
  select pd_admin_read_private.has_portal_role(viewer,array['minister','admin','developer'])
$$;

CREATE OR REPLACE FUNCTION pd_admin_read_private.gatherings_read(p_view text, p_token text, p_id uuid, p_offset integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  viewer jsonb;
  viewer_login text;
  can_review boolean;
  is_approved boolean;
  result jsonb;
begin
  viewer:=pd_admin_read_private.require_section(p_token,'gatherings');
  viewer_login:=viewer->>'login';
  can_review:=pd_admin_read_private.gathering_manager(viewer);
  if p_view is null or p_view not in ('feed','mine','review','event','participants','cover') or p_offset is null or p_offset<0 then
    raise sqlstate 'PT400' using message='Неизвестный раздел сборов';
  end if;
  if (p_view='mine' and viewer_login is null) or (p_view='review' and not can_review) then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  if p_view in ('event','participants','cover') then
    select g.state='approved' into is_approved from pd_admin_read_private.gatherings g
    where g.id=p_id and (g.state='approved' or g.author=viewer_login or can_review);
    if not found or (p_view='participants' and not is_approved) then
      raise sqlstate 'PT404' using message='Сбор не найден';
    end if;
  end if;
  if p_view='cover' then
    select jsonb_build_object('cover',g.cover) into result from pd_admin_read_private.gatherings g where g.id=p_id;
    return result;
  end if;
  if p_view='participants' then
    return jsonb_build_object('items',coalesce((
      select jsonb_agg(pd_admin_read_private.gathering_profile(m.login) order by m.joined_at,m.login)
      from (select login,joined_at from pd_admin_read_private.gathering_members where gathering_id=p_id
        order by joined_at,login limit 101 offset p_offset) m),'[]'::jsonb));
  end if;
  with selected as (
    select g.id,g.author,g.title,g.description,g.starts_at,g.ends_at,g.state,g.reason,g.created_at,g.reviewed_at,
      g.cover is not null as has_cover,g.revision,
      case when p_view='feed' then g.reviewed_at else g.created_at end as sort_at
    from pd_admin_read_private.gatherings g
    where (p_view='feed' and g.state='approved') or (p_view='mine' and g.author=viewer_login)
      or (p_view='review' and g.state='pending') or (p_view='event' and g.id=p_id)
    order by sort_at desc,g.id desc limit 13 offset p_offset
  )
  select jsonb_build_object('can_review',can_review,'can_create',pd_admin_read_private.can_create_gathering(viewer),'items',coalesce(jsonb_agg(
    (to_jsonb(g)-array['author','reason','sort_at'])||jsonb_build_object(
      'organizer',pd_admin_read_private.gathering_profile(g.author),
      'is_mine',g.author=viewer_login,
      'can_edit',can_review or (g.author=viewer_login and pd_admin_read_private.can_create_gathering(viewer)),
      'can_delete',can_review,
      'reason',case when g.author=viewer_login or can_review then g.reason end,
      'participant_count',(select count(*) from pd_admin_read_private.gathering_members m where m.gathering_id=g.id),
      'joined',exists(select 1 from pd_admin_read_private.gathering_members m where m.gathering_id=g.id and m.login=viewer_login),
      'participants',coalesce((
        select jsonb_agg(pd_admin_read_private.gathering_profile(m.login) order by m.joined_at,m.login)
        from (select login,joined_at from pd_admin_read_private.gathering_members where gathering_id=g.id order by joined_at,login limit 5) m
      ),'[]'::jsonb))
    order by g.sort_at desc,g.id desc),'[]'::jsonb)) into result
  from selected g;
  return result;
end;
$function$;

CREATE OR REPLACE FUNCTION pd_admin_read_private.gatherings_write(p_token text, p_action text, p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
<<write_gathering>>
declare
  viewer jsonb:=pd_admin_read_private.require_section(p_token,'gatherings');
  viewer_login text:=viewer->>'login';
  event_id uuid;
  event_row pd_admin_read_private.gatherings%rowtype;
  title text;
  description text;
  v_reason text;
  cover text;
  bytes bytea;
  start_time timestamptz;
  end_time timestamptz;
begin
  if jsonb_typeof(p_data) is distinct from 'object' then
    raise sqlstate 'PT400' using message='Проверьте заявку';
  end if;
  if p_action in ('edit','delete') then
    if coalesce(p_data->>'id','') !~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}
    title:=btrim(coalesce(p_data->>'title',''));
    description:=btrim(coalesce(p_data->>'description',''));
    cover:=nullif(p_data->>'cover','');
    if char_length(title) not between 3 and 120 or char_length(description) not between 1 and 6000
      or coalesce(p_data->>'starts_at','') !~ '^20[0-9]{2}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}\+03:00$'
      or (p_data->>'ends_at' is not null and (p_data->>'ends_at') !~ '^20[0-9]{2}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}\+03:00$') then
      raise sqlstate 'PT400' using message='Проверьте название, описание и время сбора';
    end if;
    start_time:=(p_data->>'starts_at')::timestamptz;
    end_time:=(p_data->>'ends_at')::timestamptz;
    if end_time<=start_time then raise sqlstate 'PT400' using message='Окончание должно быть позже начала'; end if;
    if cover is not null then
      if char_length(cover)>400000 or char_length(cover)%4<>0 or cover !~ '^[A-Za-z0-9+/]+={0,2}$' then
        raise sqlstate 'PT400' using message='Проверьте изображение, допустимый размер — 300 КБ';
      end if;
      bytes:=decode(cover,'base64');
      if octet_length(bytes) not between 16 and 300000 or substring(bytes from 1 for 4)<>decode('52494646','hex')
        or substring(bytes from 9 for 4)<>decode('57454250','hex') then
        raise sqlstate 'PT400' using message='Изображение должно быть в формате WebP размером до 300 КБ';
      end if;
    end if;
    if p_action='submit' then
      insert into pd_admin_read_private.gatherings(author,title,description,starts_at,ends_at,cover)
      values(viewer_login,title,description,start_time,end_time,cover) returning id into event_id;
    else
      -- Author revisions return to moderation. Keep the gathering ID and participant list.
      update pd_admin_read_private.gatherings g
      set title=write_gathering.title, description=write_gathering.description,
        starts_at=start_time, ends_at=end_time,
        cover=case when p_data ? 'cover' then write_gathering.cover else g.cover end,
        revision=g.revision+1,
        state=case when pd_admin_read_private.gathering_manager(viewer) then g.state else 'pending' end,
        reason=case when pd_admin_read_private.gathering_manager(viewer) then g.reason end,
        reviewed_by=case when pd_admin_read_private.gathering_manager(viewer) then g.reviewed_by end,
        reviewed_at=case when pd_admin_read_private.gathering_manager(viewer) then g.reviewed_at end
      where g.id=event_id;
    end if;
  else
    if p_action is null or p_action not in ('join','leave','approve','reject')
      or coalesce(p_data->>'id','') !~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' then
      raise sqlstate 'PT400' using message='Откройте сбор заново';
    end if;
    event_id:=(p_data->>'id')::uuid;
    if p_action in ('approve','reject') then
      if not pd_admin_read_private.gathering_manager(viewer) then raise sqlstate 'PT403' using message='Недостаточно прав'; end if;
      v_reason:=btrim(coalesce(p_data->>'reason',''));
      if p_action='reject' and char_length(v_reason) not between 1 and 1000 then
        raise sqlstate 'PT400' using message='Укажите причину отказа (до 1000 символов)';
      end if;
      update pd_admin_read_private.gatherings g set state=case p_action when 'approve' then 'approved' else 'rejected' end,
        reason=case when p_action='reject' then v_reason end,reviewed_by=viewer_login,reviewed_at=now(),revision=g.revision+1
      where g.id=event_id and g.state='pending'
        and (not (p_data ? 'revision') or g.revision::text=p_data->>'revision') returning g.* into event_row;
      if not found then raise sqlstate 'PT409' using message='Заявка уже изменена или рассмотрена. Обновите список'; end if;
      if p_action='approve' then
        insert into pd_admin_read_private.site_notices(actor,message,link)
        values(event_row.author,'Организовал сбор: '||event_row.title,'gatherings.html?event='||event_id);
      else
        insert into pd_admin_read_private.site_notices(recipient,actor,message,link)
        values(event_row.author,viewer_login,'Заявка на сбор отклонена: '||event_row.title,'gatherings.html?view=mine&event='||event_id);
      end if;
    else
      perform 1 from pd_admin_read_private.gatherings where id=event_id and state='approved' for share;
      if not found then raise sqlstate 'PT404' using message='Сбор не найден'; end if;
      if p_action='join' then
        insert into pd_admin_read_private.gathering_members(gathering_id,login) values(event_id,viewer_login)
        on conflict do nothing;
      else
        delete from pd_admin_read_private.gathering_members where gathering_id=event_id and login=viewer_login;
      end if;
    end if;
  end if;
  return jsonb_build_object('ok',true,'id',event_id);
exception when invalid_datetime_format or datetime_field_overflow then
  raise sqlstate 'PT400' using message='Проверьте дату и время сбора';
end;
$function$;
      or coalesce(p_data->>'revision','') !~ '^[1-9][0-9]{0,9}
    title:=btrim(coalesce(p_data->>'title',''));
    description:=btrim(coalesce(p_data->>'description',''));
    cover:=nullif(p_data->>'cover','');
    if char_length(title) not between 3 and 120 or char_length(description) not between 1 and 6000
      or coalesce(p_data->>'starts_at','') !~ '^20[0-9]{2}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}\+03:00$'
      or (p_data->>'ends_at' is not null and (p_data->>'ends_at') !~ '^20[0-9]{2}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}\+03:00$') then
      raise sqlstate 'PT400' using message='Проверьте название, описание и время сбора';
    end if;
    start_time:=(p_data->>'starts_at')::timestamptz;
    end_time:=(p_data->>'ends_at')::timestamptz;
    if end_time<=start_time then raise sqlstate 'PT400' using message='Окончание должно быть позже начала'; end if;
    if cover is not null then
      if char_length(cover)>400000 or char_length(cover)%4<>0 or cover !~ '^[A-Za-z0-9+/]+={0,2}$' then
        raise sqlstate 'PT400' using message='Проверьте изображение, допустимый размер — 300 КБ';
      end if;
      bytes:=decode(cover,'base64');
      if octet_length(bytes) not between 16 and 300000 or substring(bytes from 1 for 4)<>decode('52494646','hex')
        or substring(bytes from 9 for 4)<>decode('57454250','hex') then
        raise sqlstate 'PT400' using message='Изображение должно быть в формате WebP размером до 300 КБ';
      end if;
    end if;
    insert into pd_admin_read_private.gatherings(author,title,description,starts_at,ends_at,cover)
    values(viewer_login,title,description,start_time,end_time,cover) returning id into event_id;
  else
    if p_action is null or p_action not in ('join','leave','approve','reject')
      or coalesce(p_data->>'id','') !~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' then
      raise sqlstate 'PT400' using message='Откройте сбор заново';
    end if;
    event_id:=(p_data->>'id')::uuid;
    if p_action in ('approve','reject') then
      if not pd_admin_read_private.gathering_manager(viewer) then raise sqlstate 'PT403' using message='Недостаточно прав'; end if;
      v_reason:=btrim(coalesce(p_data->>'reason',''));
      if p_action='reject' and char_length(v_reason) not between 1 and 1000 then
        raise sqlstate 'PT400' using message='Укажите причину отказа (до 1000 символов)';
      end if;
      update pd_admin_read_private.gatherings g set state=case p_action when 'approve' then 'approved' else 'rejected' end,
        reason=case when p_action='reject' then v_reason end,reviewed_by=viewer_login,reviewed_at=now()
      where g.id=event_id and g.state='pending' returning g.* into event_row;
      if not found then raise sqlstate 'PT409' using message='Заявка уже рассмотрена'; end if;
      if p_action='approve' then
        insert into pd_admin_read_private.site_notices(actor,message,link)
        values(event_row.author,'Организовал сбор: '||event_row.title,'gatherings.html?event='||event_id);
      else
        insert into pd_admin_read_private.site_notices(recipient,actor,message,link)
        values(event_row.author,viewer_login,'Заявка на сбор отклонена: '||event_row.title,'gatherings.html?view=mine&event='||event_id);
      end if;
    else
      perform 1 from pd_admin_read_private.gatherings where id=event_id and state='approved';
      if not found then raise sqlstate 'PT404' using message='Сбор не найден'; end if;
      if p_action='join' then
        insert into pd_admin_read_private.gathering_members(gathering_id,login) values(event_id,viewer_login)
        on conflict do nothing;
      else
        delete from pd_admin_read_private.gathering_members where gathering_id=event_id and login=viewer_login;
      end if;
    end if;
  end if;
  return jsonb_build_object('ok',true,'id',event_id);
exception when invalid_datetime_format or datetime_field_overflow then
  raise sqlstate 'PT400' using message='Проверьте дату и время сбора';
end;
$function$; then
      raise sqlstate 'PT400' using message='Откройте сбор заново';
    end if;
    event_id:=(p_data->>'id')::uuid;
    select * into event_row from pd_admin_read_private.gatherings where id=event_id for update;
    if not found then raise sqlstate 'PT404' using message='Сбор не найден'; end if;
    if not pd_admin_read_private.gathering_manager(viewer) and
      (p_action='delete' or event_row.author<>viewer_login or not pd_admin_read_private.can_create_gathering(viewer)) then
      raise sqlstate 'PT403' using message='Недостаточно прав';
    end if;
    if event_row.revision<>(p_data->>'revision')::bigint then
      raise sqlstate 'PT409' using message='Сбор уже изменился. Обновите страницу';
    end if;
    if p_action='delete' then
      delete from pd_admin_read_private.gatherings where id=event_id;
      return jsonb_build_object('ok',true,'id',event_id);
    end if;
  end if;
  if p_action in ('submit','edit') then
    if p_action='submit' and not pd_admin_read_private.can_create_gathering(viewer) then
      raise sqlstate 'PT403' using message='Создавать сборы может старший состав и выше';
    end if;
    title:=btrim(coalesce(p_data->>'title',''));
    description:=btrim(coalesce(p_data->>'description',''));
    cover:=nullif(p_data->>'cover','');
    if char_length(title) not between 3 and 120 or char_length(description) not between 1 and 6000
      or coalesce(p_data->>'starts_at','') !~ '^20[0-9]{2}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}\+03:00$'
      or (p_data->>'ends_at' is not null and (p_data->>'ends_at') !~ '^20[0-9]{2}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}\+03:00$') then
      raise sqlstate 'PT400' using message='Проверьте название, описание и время сбора';
    end if;
    start_time:=(p_data->>'starts_at')::timestamptz;
    end_time:=(p_data->>'ends_at')::timestamptz;
    if end_time<=start_time then raise sqlstate 'PT400' using message='Окончание должно быть позже начала'; end if;
    if cover is not null then
      if char_length(cover)>400000 or char_length(cover)%4<>0 or cover !~ '^[A-Za-z0-9+/]+={0,2}$' then
        raise sqlstate 'PT400' using message='Проверьте изображение, допустимый размер — 300 КБ';
      end if;
      bytes:=decode(cover,'base64');
      if octet_length(bytes) not between 16 and 300000 or substring(bytes from 1 for 4)<>decode('52494646','hex')
        or substring(bytes from 9 for 4)<>decode('57454250','hex') then
        raise sqlstate 'PT400' using message='Изображение должно быть в формате WebP размером до 300 КБ';
      end if;
    end if;
    insert into pd_admin_read_private.gatherings(author,title,description,starts_at,ends_at,cover)
    values(viewer_login,title,description,start_time,end_time,cover) returning id into event_id;
  else
    if p_action is null or p_action not in ('join','leave','approve','reject')
      or coalesce(p_data->>'id','') !~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' then
      raise sqlstate 'PT400' using message='Откройте сбор заново';
    end if;
    event_id:=(p_data->>'id')::uuid;
    if p_action in ('approve','reject') then
      if not pd_admin_read_private.gathering_manager(viewer) then raise sqlstate 'PT403' using message='Недостаточно прав'; end if;
      v_reason:=btrim(coalesce(p_data->>'reason',''));
      if p_action='reject' and char_length(v_reason) not between 1 and 1000 then
        raise sqlstate 'PT400' using message='Укажите причину отказа (до 1000 символов)';
      end if;
      update pd_admin_read_private.gatherings g set state=case p_action when 'approve' then 'approved' else 'rejected' end,
        reason=case when p_action='reject' then v_reason end,reviewed_by=viewer_login,reviewed_at=now()
      where g.id=event_id and g.state='pending' returning g.* into event_row;
      if not found then raise sqlstate 'PT409' using message='Заявка уже рассмотрена'; end if;
      if p_action='approve' then
        insert into pd_admin_read_private.site_notices(actor,message,link)
        values(event_row.author,'Организовал сбор: '||event_row.title,'gatherings.html?event='||event_id);
      else
        insert into pd_admin_read_private.site_notices(recipient,actor,message,link)
        values(event_row.author,viewer_login,'Заявка на сбор отклонена: '||event_row.title,'gatherings.html?view=mine&event='||event_id);
      end if;
    else
      perform 1 from pd_admin_read_private.gatherings where id=event_id and state='approved';
      if not found then raise sqlstate 'PT404' using message='Сбор не найден'; end if;
      if p_action='join' then
        insert into pd_admin_read_private.gathering_members(gathering_id,login) values(event_id,viewer_login)
        on conflict do nothing;
      else
        delete from pd_admin_read_private.gathering_members where gathering_id=event_id and login=viewer_login;
      end if;
    end if;
  end if;
  return jsonb_build_object('ok',true,'id',event_id);
exception when invalid_datetime_format or datetime_field_overflow then
  raise sqlstate 'PT400' using message='Проверьте дату и время сбора';
end;
$function$;

CREATE OR REPLACE FUNCTION pd_admin_read_private.battle_pass_read(p_token text, p_view text, p_season integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  viewer jsonb;
  player text;
  season public.pd_bp_seasons%rowtype;
  progress public.pd_bp_progress%rowtype;
  today date := pd_admin_read_private.bp_day();
begin
  viewer:=pd_admin_read_private.require_section(p_token,'battle-pass');
  player:=viewer->>'login';
  if p_view='review' then
    if coalesce(viewer->>'role','') not in ('admin','developer') then
      raise sqlstate 'PT403' using message='Недостаточно прав';
    end if;
    return jsonb_build_object('ok',true,'items',coalesce((
      select jsonb_agg(to_jsonb(r) order by r.created_at)
      from (
        select s.id,s.login,s.day,s.evidence,s.xp,s.created_at,t.title,p.nickname
        from public.pd_bp_submissions s join public.pd_bp_tasks t on t.id=s.task_id
        left join public.ws_profiles p on p.login=s.login
        where s.status='pending' order by s.created_at limit 200
      ) r),'[]'::jsonb));
  end if;
  if p_view not in ('dashboard','ranking') then raise sqlstate 'PT404' using message='Раздел не найден'; end if;

  select * into season from public.pd_bp_seasons s
    where (p_season is null and now()>=s.starts_at and now()<s.ends_at)
      or (p_view='ranking' and p_season=s.id and s.starts_at<=now())
    order by s.starts_at desc limit 1;

  if p_view='ranking' then
    return jsonb_build_object('ok',true,'season_id',season.id,'items',coalesce((
      select jsonb_agg(jsonb_build_object('place',r.place,'nickname',r.nickname,'xp',r.xp,'level',r.level,
        'completed',r.completed,'mine',r.login=player) order by r.place)
      from (
        select row_number() over(order by p.xp desc,p.completed desc,p.login) as place,
          coalesce(nullif(w.nickname,''),'Участник') as nickname,p.login,p.xp,
          least(season.max_level,1+p.xp/season.xp_per_level) as level,p.completed
        from public.pd_bp_progress p left join public.ws_profiles w on w.login=p.login
        where p.season_id=season.id and p.xp>0
        order by p.xp desc,p.completed desc,p.login limit 200
      ) r),'[]'::jsonb));
  end if;

  select * into progress from public.pd_bp_progress p where p.season_id=season.id and p.login=player;
  return jsonb_build_object(
    'ok',true,'season',case when season.id is null then null else to_jsonb(season) end,
    'seasons',coalesce((select jsonb_agg(jsonb_build_object('id',s.id,'title',s.title,'ends_at',s.ends_at) order by s.starts_at desc)
      from public.pd_bp_seasons s where s.starts_at<=now()),'[]'::jsonb),
    'profile',case when player is null then null else jsonb_build_object(
      'nickname',viewer->>'nickname','avatar_url',viewer->>'avatar_url','xp',coalesce(progress.xp,0),
      'level',least(season.max_level,1+coalesce(progress.xp,0)/nullif(season.xp_per_level,0)),
      'coins',coalesce(progress.coins,0),'completed',coalesce(progress.completed,0),
      'reroll_at',progress.rerolled_at+interval '3 hours') end,
    'level_cases',coalesce((select jsonb_agg(jsonb_build_object('level',l.level,'case_id',l.case_id,'used_at',l.used_at) order by l.level)
      from public.pd_bp_level_cases l where l.season_id=season.id and l.login=player),'[]'::jsonb),
    'day',today,'refresh_at',((today+1)+time '06:00') at time zone 'Europe/Moscow',
    'task_refresh_at',(
      select min(edge) from (
        select unnest(array[season.tasks_from,season.tasks_until]) as edge
        union all
        select unnest(array[t.active_from,t.active_until]) from public.pd_bp_tasks t
          where t.season_id=season.id and t.enabled and t.archived_on is null
      ) edges where edge>now()
    ),
    'tasks',coalesce((select jsonb_agg(to_jsonb(t)||jsonb_build_object('status',q.status,'note',q.note) order by t.slot)
      from pd_admin_read_private.bp_tasks(season.id,player,today) t
      left join public.pd_bp_submissions q on q.season_id=season.id and q.login=player and q.day=today and q.slot=t.slot
    ),'[]'::jsonb),
    'rewards',coalesce((select jsonb_agg(to_jsonb(r)||jsonb_build_object('claimed_at',c.claimed_at) order by r.level,r.track)
      from public.pd_bp_rewards r left join public.pd_bp_claims c
        on c.season_id=season.id and c.login=player and c.reward_id=r.id where r.season_id=season.id and r.track='base' and (r.enabled or c.claimed_at is not null)),'[]'::jsonb),
    'cases',coalesce((select jsonb_agg(to_jsonb(c) order by c.id) from public.pd_bp_cases c where c.season_id=season.id and c.enabled),'[]'::jsonb),
    'openings',coalesce((select jsonb_agg(to_jsonb(o) order by o.opened_at desc)
      from (select o.id,o.case_id,o.coins,o.xp,o.choice,o.opened_at,o.claimed_at,o.prize
        from public.pd_bp_openings o where o.season_id=season.id and o.login=player order by o.opened_at desc limit 100) o
    ),'[]'::jsonb)
  );
end;
$function$;

CREATE OR REPLACE FUNCTION pd_admin_read_private.bp_online(p_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  viewer text := pd_admin_read_private.require_section(p_token,'battle-pass')->>'login';
  avatar_root constant text := 'https://pbwgvyhchpzmgqjyqxzv.supabase.co/storage/v1/object/public/ws-avatars/';
  payload jsonb;
begin
  if coalesce(viewer,'')='' then raise sqlstate 'PT401' using message='Требуется авторизация'; end if;
  select jsonb_build_object('ok',true,'count',coalesce(max(r.total),0),
    'items',coalesce(jsonb_agg(jsonb_build_object('nickname',r.nickname,'avatar_url',r.avatar_url,'mine',r.mine)
      order by r.seen_at desc,r.nickname),'[]'::jsonb))
  into payload from (
    select b.seen_at,nullif(btrim(w.nickname),'') as nickname,b.login=viewer as mine,
      case
        when btrim(w.avatar_path) ~ '^[a-zA-Z0-9_.-]+(/[a-zA-Z0-9_.-]+)*$' and strpos(w.avatar_path,'..')=0
          then avatar_root||btrim(w.avatar_path)
        when starts_with(w.avatar_url,avatar_root) and w.avatar_url !~ '[<>[:space:]]'
          then w.avatar_url
      end as avatar_url,
      count(*) over() as total
    from pd_admin_read_private.bp_presence b
    join public.ws_profiles w on w.login=b.login
    where b.seen_at>=now()-interval '90 seconds' and nullif(btrim(w.nickname),'') is not null
    order by b.seen_at desc,w.nickname,b.login
    limit 80
  ) r;
  return payload;
end;
$function$;

CREATE OR REPLACE FUNCTION pd_admin_read_private.bonus(p_token text, p_view text, p_status text, p_before bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  account jsonb;
  owner_login text;
  config public.pd_case_settings%rowtype;
  today date := (now() at time zone 'Europe/Moscow')::date;
  rows jsonb;
begin
  if p_view in ('cases','config','scratch') then
    select * into config from public.pd_case_settings where id=1;
    if p_view in ('cases','scratch') then
      owner_login:=pd_admin_read_private.require_section(p_token,'bonuses')->>'login';
      if p_view='scratch' then
        return jsonb_build_object('ready',exists(select from public.pd_range_prizes where uses_scratch),
          'opened',exists(select from public.pd_scratch_openings where login=owner_login and opened_on=today));
      end if;
      return jsonb_build_object('ready',pd_admin_read_private.case_catalog_ready(config.cases),
        'opened',exists(select from public.pd_case_openings where login=owner_login and opened_on=today),
        'next_at',((today+1)::timestamp at time zone 'Europe/Moscow'));
    end if;
  end if;
  account := pd_admin_read_private.read(p_token,'me',null)->'user';
  owner_login := account->>'login';
  if p_view in ('config','admin','catalog') and coalesce(account->>'role','') not in ('admin','developer') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  if p_view='config' then
    return jsonb_build_object('version',config.version,'cases',(select jsonb_agg(c-'prizes' order by n)
      from jsonb_array_elements(config.cases) with ordinality t(c,n)));
  end if;
  if p_view='catalog' then
    select jsonb_agg(to_jsonb(p)-'updated_at'-'updated_by' order by p.sort_order,p.id) into rows
      from (select * from public.pd_range_prizes order by sort_order,id offset greatest(p_before,0) limit 31) p;
    return jsonb_build_object('items',coalesce(rows,'[]'::jsonb));
  end if;
  if p_view='notices' then
    select jsonb_agg(to_jsonb(n) order by n.id desc) into rows
      from (select id,reward_id,status,created_at from public.pd_bonus_notices where login=owner_login and not seen order by id desc limit 25) n;
    return jsonb_build_object('items',coalesce(rows,'[]'::jsonb));
  end if;
  if p_view not in ('admin','mine') or p_view is null then raise sqlstate 'PT400' using message='Неизвестный раздел'; end if;
  select jsonb_agg(to_jsonb(r) order by r.id desc) into rows from (
    select id,login,source,case_key,prize,status,version,created_at from public.pd_bonus_rewards
    where (p_view='admin' or login=owner_login) and (p_status is null or status=p_status)
      and (p_before is null or id<p_before) order by id desc limit 21
  ) r;
  return jsonb_build_object('items',coalesce(rows,'[]'::jsonb),
    'case_count',case when p_view='mine' then (select count(*) from public.pd_case_openings where login=owner_login) end);
end;
$function$;

create function pd_admin_read_private.read_portal_section(p_token text,p_section text,p_slug text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform pd_admin_read_private.require_section(p_token,p_section);
  case p_section
    when 'chiefs' then return pd_public_read_private.chiefs();
    when 'chief-terms' then return (select jsonb_build_object('entries',entries,'updated_at',updated_at)
      from public.pd_chief_term_snapshot where id=1);
    when 'exams' then return pd_public_read_private.exams(p_slug);
    when 'bonuses' then return jsonb_build_object('ok',true,
      'prizes',coalesce((select jsonb_agg(to_jsonb(r) order by r.sort_order,r.id) from (
        select id,name,tier,hp,armor,image_url,icon,is_enabled,sort_order
        from public.pd_range_prizes where is_enabled order by sort_order,id limit 100
      ) r),'[]'::jsonb),
      'settings',(select to_jsonb(s) from (
        select id,round_seconds,speed_multiplier,bonus_a,bonus_b,bonus_interval,max_extra_seconds
        from public.pd_range_settings where id=1
      ) s));
    else raise sqlstate 'PT404' using message='Раздел не найден';
  end case;
end
$$;

create function public.pd_portal_section(p_token text,p_section text,p_slug text default null)
returns jsonb language sql stable set search_path='' as $$
  select pd_admin_read_private.read_portal_section(p_token,p_section,p_slug)
$$;
revoke all on function public.pd_portal_section(text,text,text),
  pd_admin_read_private.read_portal_section(text,text,text) from public,anon,authenticated;
grant execute on function public.pd_portal_section(text,text,text),
  pd_admin_read_private.read_portal_section(text,text,text) to anon,authenticated;
revoke execute on function public.pd_public_chiefs(),public.pd_public_exams(text),
  pd_public_read_private.chiefs(),pd_public_read_private.exams(text) from public,anon,authenticated;
revoke select on public.pd_chief_term_snapshot from anon,authenticated;

create function pd_admin_read_private.read_signed_in_quests(p_resource text,p_token text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform pd_admin_read_private.require_section(p_token,'quests');
  return case p_resource
    when 'rewards' then pd_admin_read_private.quest_exchange_catalog()
    when 'jobs' then pd_admin_read_private.quest_public_jobs()
    else pd_admin_read_private.quest_workspace(p_token,p_resource) end;
end
$$;
revoke all on function pd_admin_read_private.read_signed_in_quests(text,text) from public,anon,authenticated;
grant execute on function pd_admin_read_private.read_signed_in_quests(text,text) to anon,authenticated,service_role;
create or replace function public.pd_quest_workspace(p_resource text,p_session_token text default null)
returns jsonb language sql stable set search_path='' as $$
  select pd_admin_read_private.read_signed_in_quests(p_resource,p_session_token)
$$;

create function pd_admin_read_private.rename_profile(p_token text,p_nickname text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  viewer jsonb := pd_admin_read_private.read(p_token,'me',null)->'user';
  owner_login text := viewer->>'login';
  old_nickname text;
  old_key text;
  new_key text := lower(p_nickname);
begin
  if p_nickname is null or char_length(p_nickname)>24 or p_nickname !~ '^[A-Za-z]+_[A-Za-z]+$' then
    raise sqlstate 'PT400' using message='Введите игровой ник в формате Имя_Фамилия латинскими буквами';
  end if;
  select p.nickname into old_nickname from public.ws_profiles p where lower(p.login)=owner_login for update;
  if not found then raise sqlstate 'PT404' using message='Профиль не найден'; end if;
  if p_nickname=old_nickname then return jsonb_build_object('ok',true,'nickname',p_nickname); end if;
  old_key:=lower(regexp_replace(btrim(old_nickname),'[[:space:]_]+','_','g'));
  if exists (select 1 from public.ws_profiles p where lower(p.login) is distinct from owner_login
    and (lower(regexp_replace(btrim(p.nickname),'[[:space:]_]+','_','g'))=new_key
     or lower(p.login)=new_key)) then
    raise sqlstate 'PT409' using message='Этот ник уже используется';
  end if;
  -- Quest permissions historically look up the member by nickname. A rename
  -- must never attach the session to somebody else's existing quest record.
  if old_key<>new_key and exists (
    select from public.pd_quest_members m
    where lower(regexp_replace(btrim(m.nickname),'[[:space:]_]+','_','g'))=new_key
  ) then raise sqlstate 'PT409' using message='Этот ник уже есть в составе квестов. Обратитесь к администратору'; end if;

  if viewer->>'role' in ('senior','leader') then
    update public.pd_quest_members m set nickname=p_nickname
    where m.id=(
      select case when count(*)=1 then (array_agg(q.id))[1] end
      from public.pd_quest_members q
      where q.track=viewer->>'role' and q.department=viewer->>'role_department'
        and lower(regexp_replace(btrim(q.nickname),'[[:space:]_]+','_','g'))=old_key
    );
  end if;
  update public.ws_profiles p set nickname=p_nickname where lower(p.login)=owner_login;
  return jsonb_build_object('ok',true,'nickname',p_nickname);
exception when unique_violation then
  raise sqlstate 'PT409' using message='Этот ник уже используется';
end
$$;

create function public.pd_self_rename(p_token text,p_nickname text)
returns jsonb language sql set search_path='' as $$
  select pd_admin_read_private.rename_profile(p_token,p_nickname)
$$;
revoke all on function public.pd_self_rename(text,text),
  pd_admin_read_private.rename_profile(text,text) from public,anon,authenticated;
grant execute on function public.pd_self_rename(text,text),
  pd_admin_read_private.rename_profile(text,text) to anon,authenticated;
