alter table pd_admin_read_private.quest_history_edits add column deleted_at timestamptz;

create function pd_admin_read_private.change_chief_work(p_token text,p_source text,p_id text,p_action text,p_data jsonb)
returns jsonb language plpgsql security definer set search_path=''
as $$
declare
  viewer jsonb := pd_admin_read_private.read(p_token,'me',null)->'user';
  actor text := viewer->>'login';
  base jsonb;
  prior pd_admin_read_private.quest_history_edits%rowtype;
  changes jsonb;
  work_start date;
  work_end date;
  start_text text := nullif(p_data->>'event_date','');
  end_text text := nullif(p_data->>'period_end','');
  points_text text := nullif(btrim(p_data->>'amount'),'');
  points numeric;
  nickname text := btrim(coalesce(p_data->>'nickname',''));
  reason text := btrim(coalesce(p_data->>'description',''));
begin
  if coalesce(actor,'')='' then raise sqlstate 'PT401' using message='Войдите в профиль'; end if;
  if coalesce(viewer->>'role','') not in ('minister','admin','developer') then
    raise sqlstate 'PT403' using message='Раздел доступен руководству';
  end if;
  if coalesce(p_action,'') not in ('edit','delete') or
    not coalesce((p_source='legacy' and p_id ~ '^[1-9][0-9]{0,17}$') or
                 (p_source='work' and p_id ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'),false) then
    raise sqlstate 'PT400' using message='Некорректная запись учёта работы';
  end if;

  perform pg_advisory_xact_lock(hashtext(p_source),hashtext(p_id));
  if p_source='legacy' then
    select jsonb_build_object('date_text',h.date_text,'amount',h.amount) into base
    from public.pd_quest_legacy_history h
    where h.id=p_id::bigint and h.source_sheet='УЧЁТ РАБОТЫ ШЕФОВ';
  else
    select jsonb_build_object('amount',w.amount) into base
    from public.pd_quest_chief_work w where w.id=p_id::uuid;
  end if;
  if base is null then raise sqlstate 'PT404' using message='Запись учёта работы не найдена'; end if;

  select * into prior from pd_admin_read_private.quest_history_edits where source=p_source and row_id=p_id;
  if prior.deleted_at is not null then
    if p_action='delete' then return jsonb_build_object('ok',true); end if;
    raise sqlstate 'PT404' using message='Запись учёта работы удалена';
  end if;

  if p_action='delete' then
    insert into pd_admin_read_private.quest_history_edits(source,row_id,data,updated_by,deleted_at)
    values(p_source,p_id,'{}'::jsonb,actor,now())
    on conflict(source,row_id) do update set deleted_at=excluded.deleted_at,updated_by=excluded.updated_by,updated_at=now();
    return jsonb_build_object('ok',true);
  end if;

  base := base || coalesce(prior.data,'{}'::jsonb);
  if char_length(nickname) not between 1 and 80 or char_length(reason) not between 1 and 500 then
    raise sqlstate 'PT400' using message='Проверьте ник и причину начисления';
  end if;
  if points_text is not null then
    if points_text !~ '^[+-]?([0-9]{1,7}(\.[0-9]{1,2})?|\.[0-9]{1,2})$' then
      raise sqlstate 'PT400' using message='Укажите число баллов с точностью до сотых';
    end if;
    points := points_text::numeric;
  end if;
  if abs(points)>1000000 or (points is null and (p_source='work' or base->>'amount' is not null)) then
    raise sqlstate 'PT400' using message='Проверьте число баллов';
  end if;
  if (start_text is not null and start_text !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$')
     or (end_text is not null and end_text !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$')
     or (start_text is null and (end_text is not null or p_source='work')) then
    raise sqlstate 'PT400' using message='Проверьте даты периода';
  end if;
  begin
    work_start := start_text::date;
    work_end := end_text::date;
  exception when invalid_datetime_format or datetime_field_overflow then
    raise sqlstate 'PT400' using message='Проверьте даты периода';
  end;
  if work_end<work_start then raise sqlstate 'PT400' using message='Проверьте даты периода'; end if;

  changes := jsonb_build_object('nickname',nickname,'description',reason,'amount',points,
    'event_date',work_start,'period_end',coalesce(work_end,work_start),
    'date_text',case when work_start is null then base->>'date_text' end);
  insert into pd_admin_read_private.quest_history_edits(source,row_id,data,updated_by)
  values(p_source,p_id,changes,actor)
  on conflict(source,row_id) do update set data=excluded.data,updated_by=excluded.updated_by,updated_at=now();
  return jsonb_build_object('ok',true);
end;
$$;

create function public.pd_change_chief_work(p_token text,p_source text,p_id text,p_action text,p_data jsonb)
returns jsonb language sql security invoker set search_path=''
as $$ select pd_admin_read_private.change_chief_work(p_token,p_source,p_id,p_action,p_data) $$;
revoke all on function public.pd_change_chief_work(text,text,text,text,jsonb),
  pd_admin_read_private.change_chief_work(text,text,text,text,jsonb) from public,anon,authenticated;
grant execute on function public.pd_change_chief_work(text,text,text,text,jsonb),
  pd_admin_read_private.change_chief_work(text,text,text,text,jsonb) to anon,authenticated;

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
  where e.deleted_at is null
    and not exists(select 1 from pd_admin_read_private.quest_exchange_removals d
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
  if exists(select 1 from pd_admin_read_private.quest_history_edits
      where source=p_source and row_id=p_id and deleted_at is not null) then
    raise sqlstate 'PT404' using message='Запись учёта работы удалена';
  end if;
  insert into pd_admin_read_private.quest_history_edits(source,row_id,data,updated_by)
    values(p_source,p_id,p_data,p_actor)
    on conflict(source,row_id) do update set data=excluded.data,updated_by=excluded.updated_by,updated_at=now();
end;
$function$;
