create table pd_admin_read_private.gatherings (
  id uuid primary key default gen_random_uuid(),
  author text not null,
  title text not null check(char_length(title) between 3 and 120),
  description text not null check(char_length(description) between 1 and 6000),
  starts_at timestamptz not null,
  ends_at timestamptz check(ends_at>starts_at),
  cover text,
  state text not null default 'pending' check(state in ('pending','approved','rejected')),
  reason text,
  created_at timestamptz not null default now(),
  reviewed_at timestamptz,
  reviewed_by text
);
create index gatherings_feed on pd_admin_read_private.gatherings(reviewed_at desc,id desc) where state='approved';
create index gatherings_author on pd_admin_read_private.gatherings(author,created_at desc,id desc);
create table pd_admin_read_private.gathering_members (
  gathering_id uuid references pd_admin_read_private.gatherings(id) on delete cascade,
  login text not null,
  joined_at timestamptz not null default now(),
  primary key(gathering_id,login)
);
create index gathering_members_order on pd_admin_read_private.gathering_members(gathering_id,joined_at,login);
alter table pd_admin_read_private.gatherings enable row level security;
alter table pd_admin_read_private.gathering_members enable row level security;
revoke all on pd_admin_read_private.gatherings,pd_admin_read_private.gathering_members from public,anon,authenticated;

create function pd_admin_read_private.gathering_manager(viewer jsonb)
returns boolean language sql immutable security invoker set search_path='' as $$
 select coalesce(viewer->>'role' in ('admin','developer'),false) or exists (
   select 1 from jsonb_array_elements(case when jsonb_typeof(viewer->'roles')='array' then viewer->'roles' else '[]'::jsonb end) r where r->>'role' in ('admin','developer')
 )
$$;
create function pd_admin_read_private.gathering_profile(p_login text)
returns jsonb language sql stable security invoker set search_path='' as $$
  select jsonb_build_object('nickname',coalesce(nullif(btrim(p.nickname),''),p_login),
    'avatar_url',case
      when btrim(p.avatar_path) ~ '^[a-zA-Z0-9_.-]+(/[a-zA-Z0-9_.-]+)*$' and strpos(p.avatar_path,'..')=0
        then 'https://pbwgvyhchpzmgqjyqxzv.supabase.co/storage/v1/object/public/ws-avatars/'||btrim(p.avatar_path)
      when starts_with(p.avatar_url,'https://pbwgvyhchpzmgqjyqxzv.supabase.co/storage/v1/object/public/ws-avatars/')
        and p.avatar_url !~ '[<>[:space:]]' then p.avatar_url end,
    'role',r.role,'role_department',r.department,'roles',r.roles)
  from (select p_login as login) l
  left join public.ws_profiles p on p.login=l.login
  left join public.pd_ws_roles r on r.login=l.login
$$;
revoke all on function pd_admin_read_private.gathering_manager(jsonb),
  pd_admin_read_private.gathering_profile(text) from public,anon,authenticated;

create function pd_admin_read_private.gatherings_read(p_view text,p_token text,p_id uuid,p_offset integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  viewer jsonb;
  viewer_login text;
  can_review boolean;
  is_approved boolean;
  result jsonb;
begin
  if p_token is not null then viewer:=pd_admin_read_private.read(p_token,'me',null)->'user'; end if;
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
      g.cover is not null as has_cover,
      case when p_view='feed' then g.reviewed_at else g.created_at end as sort_at
    from pd_admin_read_private.gatherings g
    where (p_view='feed' and g.state='approved') or (p_view='mine' and g.author=viewer_login)
      or (p_view='review' and g.state='pending') or (p_view='event' and g.id=p_id)
    order by sort_at desc,g.id desc limit 13 offset p_offset
  )
  select jsonb_build_object('can_review',can_review,'items',coalesce(jsonb_agg(
    (to_jsonb(g)-array['author','reason','sort_at'])||jsonb_build_object(
      'organizer',pd_admin_read_private.gathering_profile(g.author),
      'is_mine',coalesce(g.author=viewer_login,false),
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
$$;

create function pd_admin_read_private.gatherings_write(p_token text,p_action text,p_data jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  viewer jsonb:=pd_admin_read_private.read(p_token,'me',null)->'user';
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
  if viewer_login is null then raise sqlstate 'PT401' using message='Войдите в аккаунт'; end if;
  if jsonb_typeof(p_data) is distinct from 'object' then
    raise sqlstate 'PT400' using message='Проверьте заявку';
  end if;
  if p_action='submit' then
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
$$;

create function public.pd_gatherings_read(p_view text,p_token text default null,p_id uuid default null,p_offset integer default 0)
returns jsonb language sql stable security invoker set search_path='' as $$
 select pd_admin_read_private.gatherings_read(p_view,p_token,p_id,p_offset)
$$;
create function public.pd_gatherings_write(p_token text,p_action text,p_data jsonb)
returns jsonb language sql security invoker set search_path='' as $$
 select pd_admin_read_private.gatherings_write(p_token,p_action,p_data)
$$;
revoke all on function public.pd_gatherings_read(text,text,uuid,integer),public.pd_gatherings_write(text,text,jsonb),
  pd_admin_read_private.gatherings_read(text,text,uuid,integer),pd_admin_read_private.gatherings_write(text,text,jsonb) from public;
grant execute on function public.pd_gatherings_read(text,text,uuid,integer),public.pd_gatherings_write(text,text,jsonb),
  pd_admin_read_private.gatherings_read(text,text,uuid,integer),pd_admin_read_private.gatherings_write(text,text,jsonb) to anon,authenticated;

create or replace function pd_admin_read_private.site_notice_list(p_token text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  viewer text := pd_admin_read_private.read(p_token,'me',null)->'user'->>'login';
  avatar_root constant text := 'https://pbwgvyhchpzmgqjyqxzv.supabase.co/storage/v1/object/public/ws-avatars/';
begin
  return jsonb_build_object('ok',true,'items',coalesce((
    select jsonb_agg(jsonb_build_object('id',n.id,'nickname',coalesce(nullif(p.nickname,''),'Police Department'),
      'avatar_url',case when btrim(p.avatar_path) ~ '^[a-zA-Z0-9_.-]+(/[a-zA-Z0-9_.-]+)*$'
        and strpos(p.avatar_path,'..')=0 then avatar_root||btrim(p.avatar_path)
        when starts_with(p.avatar_url,avatar_root) then p.avatar_url end,
      'message',n.message,'link',n.link,'created_at',n.created_at) ||
      case when n.link like 'gatherings.html?%' then jsonb_build_object('role',r.role,'role_department',r.department,'roles',r.roles)
      else '{}'::jsonb end order by n.created_at desc,n.id desc)
    from (
      select * from (
        select 'site:'||s.id as id,s.actor,s.message,s.link,s.created_at
        from pd_admin_read_private.site_notices s
        where (s.recipient=viewer or s.recipient is null)
          and not exists(select 1 from pd_admin_read_private.site_notice_reads r where r.login=viewer and r.notice_id=s.id)
        union all
        select 'bonus:'||b.id,null,'По вашему призу №'||b.reward_id||' изменён статус. '||
          case b.status when 'issued' then 'Админ выдал вам приз!' when 'void' then 'Админ обнулил приз.'
            else 'Приз снова ожидает выдачи.' end,'profile.html#settings',b.created_at
        from public.pd_bonus_notices b where b.login=viewer and not b.seen
      ) unioned order by created_at desc,id desc limit 40
    ) n left join public.ws_profiles p on p.login=n.actor
    left join public.pd_ws_roles r on r.login=n.actor and n.link like 'gatherings.html?%'
  ),'[]'::jsonb));
end;
$$;
