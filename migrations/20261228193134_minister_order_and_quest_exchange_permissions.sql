create table pd_admin_read_private.quest_exchange_removals (
  source text not null check(source in ('legacy','manual','ledger')),
  row_id text not null,
  track text not null check(track in ('senior','leader')),
  snapshot jsonb not null,
  removed_by text not null,
  removed_at timestamptz not null default now(),
  primary key(source,row_id)
);
alter table pd_admin_read_private.quest_exchange_removals enable row level security;
revoke all on pd_admin_read_private.quest_exchange_removals from public,anon,authenticated;

create function pd_admin_read_private.remove_quest_exchange(p_token text,p_track text,p_source text,p_id text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  viewer jsonb:=pd_admin_read_private.read(p_token,'me',null)->'user';
  v_snapshot jsonb;
begin
  if coalesce(viewer->>'role','') not in ('minister','admin','developer') then
    raise sqlstate 'PT403' using message='Удалять обмены может только руководство';
  end if;
  if coalesce(p_track,'') not in ('leader','senior') or coalesce(p_source,'') not in ('legacy','manual','ledger')
    or coalesce(p_id,'') !~ (case p_source when 'legacy' then '^[1-9][0-9]{0,17}$'
       else '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' end) then
    raise sqlstate 'PT400' using message='Некорректная запись обмена';
  end if;

  perform pg_advisory_xact_lock(hashtext(p_source),hashtext(p_id));
  if exists(select 1 from pd_admin_read_private.quest_exchange_removals
    where source=p_source and row_id=p_id and track=p_track) then
    return jsonb_build_object('ok',true);
  end if;
  select item into v_snapshot
  from jsonb_array_elements(pd_admin_read_private.quest_workspace(p_token,p_track||'-exchange')->'items') item
  where item->>'source'=p_source and item->>'id'=p_id;
  if not found then raise sqlstate 'PT404' using message='Запись обмена не найдена'; end if;
  insert into pd_admin_read_private.quest_exchange_removals(source,row_id,track,snapshot,removed_by)
  values(p_source,p_id,p_track,v_snapshot,viewer->>'login');
  return jsonb_build_object('ok',true);
end;
$$;

create function public.pd_remove_quest_exchange(p_token text,p_track text,p_source text,p_id text)
returns jsonb language sql security invoker set search_path='' as $$
  select pd_admin_read_private.remove_quest_exchange(p_token,p_track,p_source,p_id)
$$;
revoke execute on function public.pd_remove_quest_exchange(text,text,text,text),
  pd_admin_read_private.remove_quest_exchange(text,text,text,text) from public;
grant execute on function public.pd_remove_quest_exchange(text,text,text,text),
  pd_admin_read_private.remove_quest_exchange(text,text,text,text) to anon,authenticated;

CREATE OR REPLACE FUNCTION pd_admin_read_private.minister_orders_access(p_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  viewer jsonb:=pd_admin_read_private.read(p_token,'me',null)->'user';
  v_role text:=coalesce(viewer->>'role','');
begin
  if v_role not in ('senior','leader','minister','admin','developer') then
    raise sqlstate 'PT403' using message='Поручения доступны лидерам и руководству';
  end if;
  return viewer;
end;
$function$;

CREATE OR REPLACE FUNCTION pd_admin_read_private.minister_orders_list(p_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare viewer jsonb:=pd_admin_read_private.minister_orders_access(p_token);
begin
  return jsonb_build_object('ok',true,'manage',viewer->>'role' in ('minister','admin','developer'),
    'developer',viewer->>'role'='developer','leader',viewer->>'role'='leader','department',viewer->>'department','now',now(),
    'items',coalesce((select jsonb_agg(
      (to_jsonb(o)-array['created_by','report_by','decision_by','deleted_at','deleted_by']) ||
      jsonb_build_object(
        'author',coalesce(nullif(btrim(author.nickname),''),o.created_by),
        'author_identity',jsonb_build_object(
          'role',roles.role,'department',roles.department,'roles',roles.roles,
          'avatar_url',case
            when btrim(author.avatar_path) ~ '^[a-zA-Z0-9_.-]+(/[a-zA-Z0-9_.-]+)*$' and strpos(author.avatar_path,'..')=0
              then 'https://pbwgvyhchpzmgqjyqxzv.supabase.co/storage/v1/object/public/ws-avatars/'||btrim(author.avatar_path)
            when starts_with(author.avatar_url,'https://pbwgvyhchpzmgqjyqxzv.supabase.co/storage/v1/object/public/ws-avatars/')
              and author.avatar_url !~ '[<>[:space:]]' then author.avatar_url
          end),
        'attachment_count',coalesce(images.image_count,0),
        'reporter',coalesce(reporter.nickname,o.report_by),
        'reviewer',coalesce(reviewer.nickname,o.decision_by))
      order by o.ends_on desc,o.created_at desc)
      from pd_admin_read_private.minister_orders o
      left join public.ws_profiles author on author.login=o.created_by
      left join public.pd_ws_roles roles on roles.login=o.created_by
      left join public.ws_profiles reporter on reporter.login=o.report_by
      left join public.ws_profiles reviewer on reviewer.login=o.decision_by
      left join pd_admin_read_private.minister_order_images images on images.order_id=o.id
      where o.deleted_at is null),'[]'::jsonb));
end;
$function$;

CREATE OR REPLACE FUNCTION pd_admin_read_private.quest_workspace(p_session_token text, p_resource text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  viewer jsonb;
  viewer_role text;
  viewer_dept text;
  manager boolean;
  wanted_sheet text;
  items jsonb;
begin
  if p_resource='rewards' then
    select jsonb_agg(to_jsonb(r) order by r.sort_order,r.id) into items from (
      select id,title,audience,cost,cost_label,conditions,sort_order
      from public.pd_quest_rewards where active
    ) r;
    return jsonb_build_object('ok',true,'items',coalesce(items,'[]'::jsonb));
  end if;
  if p_session_token is not null then
    viewer := pd_admin_read_private.read(p_session_token,'me',null)->'user';
    if coalesce(viewer->>'login','')='' then
      raise sqlstate 'PT401' using message='Войдите в профиль';
    end if;
  elsif p_resource is distinct from 'rankings' and p_resource is distinct from 'senior-exchange' then
    raise sqlstate 'PT401' using message='Войдите в профиль';
  end if;
  viewer_role := viewer->>'role';
  viewer_dept := viewer->>'department';
  manager := coalesce(viewer_role in ('minister','admin','developer'),false);

  if p_resource='chief-work' and not manager then
    raise sqlstate 'PT403' using message='Раздел доступен руководству';
  elsif p_resource='leader-exchange' and not (manager or coalesce(viewer_role in ('leader','senior'),false)) then
    raise sqlstate 'PT403' using message='Раздел доступен руководству и старшему составу';
  end if;

  if p_resource='rankings' then
    select jsonb_agg(to_jsonb(r) order by r.department,r.balance desc,r.nickname) into items
    from (
      select case when viewer is not null then m.id end as id,m.department,coalesce(identity.user_data->>'nickname',m.display_nickname,m.nickname) as nickname,m.track,m.balance,m.warnings,m.reprimands,m.sanctions,
        case when manager or m.department=viewer_dept then m.proof end as proof,
        case when manager or (viewer_role='leader' and m.department=viewer_dept)
          then m.account_number end as account_number,
        case when manager or (viewer_role='leader' and m.department=viewer_dept) then m.note end as note,
        coalesce(manager or (viewer_role='leader' and m.department=viewer_dept and m.track in ('senior','blacklist')),false) as editable,
        m.site_login,(identity.user_data || jsonb_build_object('login',m.site_login)) AS site_user
      from public.pd_quest_members m
      left join lateral (select pd_admin_read_private.gathering_profile(m.site_login) AS user_data where m.site_login is not null) identity on true
      where (m.track in ('leader','senior') or (m.track='blacklist' and m.blacklist_removed_at is null
          and (manager or m.department=viewer_dept)))
        and m.department in ('LSPD','SFPD','LVPD')
    ) r;
    return jsonb_build_object('ok',true,'items',coalesce(items,'[]'::jsonb));
  end if;

  wanted_sheet := case p_resource when 'senior-exchange' then 'ИСТОРИЯ ОБМЕНА СС'
    when 'leader-exchange' then 'ИСТОРИЯ ОБМЕНА ШЕФОВ' when 'chief-work' then 'УЧЁТ РАБОТЫ ШЕФОВ' end;
  if wanted_sheet is null then raise sqlstate 'PT404' using message='Раздел не найден'; end if;

  select jsonb_agg(to_jsonb(r)) into items from (
    select 'legacy' as source,h.id::text as id,h.department,h.nickname,h.before_points,h.amount,h.after_points,h.description,h.event_date,h.date_text,
      (h.description ~* 'замороз' and h.description !~* 'размороз') as freeze,
      (lower(coalesce(h.source_data->'values'->>7,'')) in ('true','да','1') or coalesce(f.status='thawed',false)) as thawed,
      (f.id is not null) as registered,
      coalesce(manager or (p_resource='senior-exchange' and viewer_role='leader' and h.department=viewer_dept),false) as editable
    from public.pd_quest_legacy_history h
    left join public.pd_quest_leader_frozen f on f.source_history_id=h.id::text
    where h.source_sheet=wanted_sheet
    order by h.event_date desc nulls last,h.id desc
  ) r;
  if p_resource='chief-work' then
    items := coalesce(items,'[]'::jsonb) || coalesce((
      select jsonb_agg(to_jsonb(w) order by w.event_date desc,w.created_at desc) from (
        select 'work' as source,id,department,nickname,event_date,period_end,amount,description,created_at,true as editable from public.pd_quest_chief_work
      ) w
    ),'[]'::jsonb);
  elsif p_resource in ('senior-exchange','leader-exchange') then
    items := coalesce(items,'[]'::jsonb) || coalesce((
      select jsonb_agg(to_jsonb(l) order by l.event_date desc,l.created_at desc) from (
        select 'ledger' as source,l.id,l.department,l.nickname,l.amount,l.description,l.created_at,l.balance_before as before_points,l.balance_after as after_points,
          (manager or (viewer_role='leader' and l.track='senior' and l.department=viewer_dept)) as editable,
          (l.created_at at time zone 'Europe/Moscow')::date as event_date
        from public.pd_quest_ledger l
        join public.pd_quest_requests q on q.id=l.request_id and q.kind='reward' and q.status='approved'
        where l.track=case p_resource when 'senior-exchange' then 'senior' else 'leader' end
      ) l
    ),'[]'::jsonb);
  end if;
  if p_resource in ('senior-exchange','leader-exchange') then
    items := coalesce((
      select jsonb_agg(jsonb_build_object(
        'source','manual','id',x.id,'editable',manager or (viewer_role='leader' and x.track='senior' and x.department=viewer_dept),
        'department',x.department,'nickname',x.nickname,'event_date',x.event_date,
        'before_points',x.before_points,'amount',x.amount,'after_points',x.before_points+x.amount,
        'description',x.description,'created_at',x.created_at,'manual',true
      ) order by x.created_at desc,x.id)
      from pd_admin_read_private.quest_manual_exchange x
      where x.track=case p_resource when 'senior-exchange' then 'senior' else 'leader' end
    ),'[]'::jsonb) || coalesce(items,'[]'::jsonb);
  end if;
  select coalesce(jsonb_agg(case when viewer is null then (r.value || coalesce(e.data,'{}'::jsonb))-array['id','source','editable']
    else r.value || coalesce(e.data,'{}'::jsonb) end order by r.ordinality),'[]'::jsonb) into items
  from jsonb_array_elements(coalesce(items,'[]'::jsonb)) with ordinality r(value,ordinality)
  left join pd_admin_read_private.quest_history_edits e on e.source=r.value->>'source' and e.row_id=r.value->>'id'
  where not exists(select 1 from pd_admin_read_private.quest_exchange_removals d
    where d.source=r.value->>'source' and d.row_id=r.value->>'id');
  return jsonb_build_object('ok',true,'items',coalesce(items,'[]'::jsonb));
end;
$function$;

CREATE OR REPLACE FUNCTION pd_admin_read_private.quest_edit_history(p_source text, p_id text, p_actor text, p_data jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare a public.pd_ws_roles%rowtype; d text; t text;
begin
  select * into a from public.pd_ws_roles where login=p_actor for share;
  if not found then raise sqlstate 'PT403'; end if;
  if p_source='legacy' then
    select department,case source_sheet when 'ИСТОРИЯ ОБМЕНА СС' then 'senior'
      when 'ИСТОРИЯ ОБМЕНА ШЕФОВ' then 'leader' when 'УЧЁТ РАБОТЫ ШЕФОВ' then 'work' end
      into d,t from public.pd_quest_legacy_history where id=p_id::bigint;
  elsif p_source='manual' then
    select department,track into d,t from pd_admin_read_private.quest_manual_exchange where id=p_id::uuid;
  elsif p_source='ledger' then
    select l.department,l.track into d,t from public.pd_quest_ledger l join public.pd_quest_requests q on q.id=l.request_id
      where l.id=p_id::uuid and q.kind='reward' and q.status='approved';
  elsif p_source='work' then
    select department,'work' into d,t from public.pd_quest_chief_work where id=p_id::uuid;
  end if;
  if t is null then raise sqlstate 'PT404'; end if;
  if a.role not in ('admin','developer','minister') and not
    (a.role='leader' and t='senior' and a.department is not distinct from d) then raise sqlstate 'PT403'; end if;
  perform pg_advisory_xact_lock(hashtext(p_source),hashtext(p_id));
  if exists(select 1 from pd_admin_read_private.quest_exchange_removals where source=p_source and row_id=p_id) then
    raise sqlstate 'PT404' using message='Запись обмена удалена';
  end if;
  insert into pd_admin_read_private.quest_history_edits(source,row_id,data,updated_by)
    values(p_source,p_id,p_data,p_actor)
    on conflict(source,row_id) do update set data=excluded.data,updated_by=excluded.updated_by,updated_at=now();
end;
$function$;

CREATE OR REPLACE FUNCTION pd_admin_read_private.quest_balance_audit(p_token text, p_offset integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare viewer jsonb := pd_admin_read_private.read(p_token,'me',null)->'user';
begin
  if coalesce(viewer->>'role','') not in ('minister','admin','developer') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  return jsonb_build_object('items',coalesce((
    with entries as (
      select l.created_at,l.id::text as key,to_jsonb(l)||jsonb_build_object(
        'actor_nickname',coalesce(a.nickname,l.performed_by),
        'member_nickname',coalesce(m.display_nickname,l.nickname),'review_note',r.review_note) as data
      from public.pd_quest_ledger l
      left join lateral (select nickname from public.ws_profiles where lower(login)=lower(l.performed_by) limit 1) a on true
      left join lateral (select display_nickname from public.pd_quest_members where department=l.department and track=l.track and lower(nickname)=lower(l.nickname) limit 1) m on true
      left join public.pd_quest_requests r on r.id=l.request_id
      union all
      select d.removed_at,'removed:'||d.source||':'||d.row_id,jsonb_build_object(
        'created_at',d.removed_at,'performed_by',d.removed_by,'actor_nickname',coalesce(a.nickname,d.removed_by),
        'member_nickname',d.snapshot->>'nickname','department',d.snapshot->>'department','track',d.track,
        'action','removed_exchange','description',d.snapshot->>'description','removed_amount',d.snapshot->'amount')
      from pd_admin_read_private.quest_exchange_removals d
      left join lateral (select nickname from public.ws_profiles where lower(login)=lower(d.removed_by) limit 1) a on true
    )
    select jsonb_agg(page.data order by page.created_at desc,page.key desc)
    from (select * from entries order by created_at desc,key desc limit 50 offset greatest(coalesce(p_offset,0),0)) page
  ),'[]'::jsonb));
end;
$function$;
