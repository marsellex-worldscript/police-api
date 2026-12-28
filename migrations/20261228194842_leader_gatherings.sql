create function pd_admin_read_private.gathering_leader_departments(p_viewer jsonb)
returns text[] language sql immutable set search_path='' as $$
  select coalesce(array_agg(distinct assignment->>'department'),'{}'::text[])
  from jsonb_array_elements(pd_admin_read_private.role_list(
    p_viewer->'roles',p_viewer->>'role',coalesce(p_viewer->>'role_department',p_viewer->>'department')
  )) assignment
  where assignment->>'role'='leader' and assignment->>'department' in ('LSPD','SFPD','LVPD')
$$;

create function pd_admin_read_private.gathering_leader_can_review(p_departments text[],p_login text,p_author text)
returns boolean language sql stable set search_path='' as $$
  select cardinality(p_departments)>0 and p_author<>p_login and exists (
    select 1
    from public.pd_ws_roles r
    cross join lateral jsonb_array_elements(pd_admin_read_private.role_list(r.roles,r.role,r.department)) assignment
    where r.login=p_author and assignment->>'role'='senior'
      and assignment->>'department'=any(p_departments)
  )
$$;

create function pd_admin_read_private.notify_gathering_published(p_author text,p_title text,p_id uuid)
returns void language sql set search_path='' as $$
  insert into pd_admin_read_private.site_notices(actor,message,link)
  select p_author,'Организовал сбор: '||p_title,'gatherings.html?event='||p_id
  where not exists (
    select 1 from pd_admin_read_private.site_notices
    where recipient is null and link='gatherings.html?event='||p_id
  )
$$;

revoke execute on function pd_admin_read_private.gathering_leader_departments(jsonb),
  pd_admin_read_private.gathering_leader_can_review(text[],text,text),
  pd_admin_read_private.notify_gathering_published(text,text,uuid) from public,anon,authenticated;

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
  manager boolean;
  leader_departments text[];
  can_publish boolean;
  is_approved boolean;
  result jsonb;
begin
  viewer:=pd_admin_read_private.require_section(p_token,'gatherings');
  viewer_login:=viewer->>'login';
  manager:=pd_admin_read_private.gathering_manager(viewer);
  leader_departments:=pd_admin_read_private.gathering_leader_departments(viewer);
  can_publish:=cardinality(leader_departments)>0;
  can_review:=manager or can_publish;
  if p_view is null or p_view not in ('feed','mine','review','event','participants','cover') or p_offset is null or p_offset<0 then
    raise sqlstate 'PT400' using message='Неизвестный раздел сборов';
  end if;
  if (p_view='mine' and viewer_login is null) or (p_view='review' and not can_review) then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  if p_view in ('event','participants','cover') then
    select g.state='approved' into is_approved from pd_admin_read_private.gatherings g
    where g.id=p_id and (g.state='approved' or g.author=viewer_login or manager
      or (g.state='pending' and pd_admin_read_private.gathering_leader_can_review(leader_departments,viewer_login,g.author)));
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
      or (p_view='review' and g.state='pending'
        and (manager or pd_admin_read_private.gathering_leader_can_review(leader_departments,viewer_login,g.author))) or (p_view='event' and g.id=p_id)
    order by sort_at desc,g.id desc limit 13 offset p_offset
  )
  select jsonb_build_object('can_review',can_review,'can_publish',can_publish,'can_create',pd_admin_read_private.can_create_gathering(viewer),'items',coalesce(jsonb_agg(
    (to_jsonb(g)-array['author','reason','sort_at'])||jsonb_build_object(
      'organizer',pd_admin_read_private.gathering_profile(g.author),
      'is_mine',g.author=viewer_login,
      'can_edit',manager or (g.author=viewer_login and pd_admin_read_private.can_create_gathering(viewer)),
      'can_delete',manager or (can_publish and g.author=viewer_login),
      'can_reject',manager,
      'reason',case when g.author=viewer_login or manager then g.reason end,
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
  manager boolean:=pd_admin_read_private.gathering_manager(viewer);
  leader_departments text[]:=pd_admin_read_private.gathering_leader_departments(viewer);
  can_publish boolean:=cardinality(leader_departments)>0;
  published_state text;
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
    if coalesce(p_data->>'id','') !~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
      or coalesce(p_data->>'revision','') !~ '^[1-9][0-9]{0,9}$' then
      raise sqlstate 'PT400' using message='Откройте сбор заново';
    end if;
    event_id:=(p_data->>'id')::uuid;
    select * into event_row from pd_admin_read_private.gatherings where id=event_id for update;
    if not found then raise sqlstate 'PT404' using message='Сбор не найден'; end if;
    if not manager and (event_row.author<>viewer_login or
      (p_action='delete' and not can_publish) or
      (p_action='edit' and not pd_admin_read_private.can_create_gathering(viewer))) then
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
    if p_action='submit' then
      insert into pd_admin_read_private.gatherings(author,title,description,starts_at,ends_at,cover,state,reviewed_by,reviewed_at)
      values(viewer_login,title,description,start_time,end_time,cover,
        case when can_publish then 'approved' else 'pending' end,
        case when can_publish then viewer_login end,case when can_publish then now() end)
      returning id,state into event_id,published_state;
      if can_publish then
        perform pd_admin_read_private.notify_gathering_published(viewer_login,title,event_id);
      end if;
    else
      update pd_admin_read_private.gatherings g
      set title=write_gathering.title, description=write_gathering.description,
        starts_at=start_time, ends_at=end_time,
        cover=case when p_data ? 'cover' then write_gathering.cover else g.cover end,
        revision=g.revision+1,
        state=case when can_publish and g.author=viewer_login then 'approved'
          when manager then g.state else 'pending' end,
        reason=case when manager and not (can_publish and g.author=viewer_login) then g.reason end,
        reviewed_by=case when can_publish and g.author=viewer_login then
          case when g.state='approved' then g.reviewed_by else viewer_login end
          when manager then g.reviewed_by end,
        reviewed_at=case when can_publish and g.author=viewer_login then
          case when g.state='approved' then g.reviewed_at else now() end
          when manager then g.reviewed_at end
      where g.id=event_id returning g.state into published_state;
      if published_state='approved' and event_row.state<>'approved' then
        perform pd_admin_read_private.notify_gathering_published(event_row.author,title,event_id);
      end if;
    end if;
  else
    if p_action is null or p_action not in ('join','leave','approve','reject')
      or coalesce(p_data->>'id','') !~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' then
      raise sqlstate 'PT400' using message='Откройте сбор заново';
    end if;
    event_id:=(p_data->>'id')::uuid;
    if p_action in ('approve','reject') then
      if not manager and (p_action<>'approve' or not exists (
        select 1 from pd_admin_read_private.gatherings g where g.id=event_id
          and pd_admin_read_private.gathering_leader_can_review(leader_departments,viewer_login,g.author)
      )) then raise sqlstate 'PT403' using message='Недостаточно прав'; end if;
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
        perform pd_admin_read_private.notify_gathering_published(event_row.author,event_row.title,event_id);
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
  return jsonb_build_object('ok',true,'id',event_id,'state',coalesce(published_state,event_row.state));
exception when invalid_datetime_format or datetime_field_overflow then
  raise sqlstate 'PT400' using message='Проверьте дату и время сбора';
end;
$function$;
