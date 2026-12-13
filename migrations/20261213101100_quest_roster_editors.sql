begin;
alter table public.pd_quest_chief_work
  add column period_end date,
  alter column member_id drop not null;
alter table pd_admin_read_private.quest_manual_exchange
  alter column member_id drop not null;

create function pd_admin_read_private.quest_remove_member(p_id uuid,p_actor text)
returns void language plpgsql security definer set search_path='' as $$
declare
  member public.pd_quest_members%rowtype;
  actor public.pd_ws_roles%rowtype;
begin
  select * into actor from public.pd_ws_roles where login=p_actor for share;
  if not found then raise sqlstate 'PT403'; end if;
  select * into member from public.pd_quest_members where id=p_id for update;
  if not found then raise sqlstate 'PT404'; end if;
  if actor.role not in ('admin','developer','minister') and not (
    actor.role='leader' and actor.department is not distinct from member.department and member.track in ('senior','blacklist')
  ) then raise sqlstate 'PT403'; end if;
  if exists (select 1 from public.pd_quest_requests where status='pending' and department=member.department
    and track=member.track and lower(nickname)=lower(member.nickname)) then raise sqlstate 'PT409'; end if;
  update public.pd_quest_chief_work set member_id=null where member_id=p_id;
  update pd_admin_read_private.quest_manual_exchange set member_id=null where member_id=p_id;
  delete from public.pd_quest_members where id=p_id;
end;
$$;
create function public.pd_quest_remove_member(p_id uuid,p_actor text)
returns void language sql security invoker set search_path='' as $$
  select pd_admin_read_private.quest_remove_member(p_id,p_actor)
$$;

create function public.pd_quest_record_work_period(p_id uuid,p_member uuid,p_start date,p_end date,p_amount numeric,p_reason text,p_actor text)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare result jsonb;
begin
  if p_end is null or p_end<p_start or p_end>(now() at time zone 'Europe/Moscow')::date then
    raise sqlstate 'PT400';
  end if;
  result:=public.pd_quest_record_chief_work(p_id,p_member,p_start,p_amount,p_reason,p_actor);
  update public.pd_quest_chief_work set period_end=p_end where id=p_id and (period_end is null or period_end=p_end);
  if not found then raise sqlstate 'PT409'; end if;
  return result;
end;
$$;
grant update(period_end) on public.pd_quest_chief_work to service_role;

create table pd_admin_read_private.quest_history_edits (
  source text not null check(source in ('legacy','manual','ledger','work')),
  row_id text not null,
  data jsonb not null,
  updated_by text not null,
  updated_at timestamptz not null default now(),
  primary key (source,row_id)
);
alter table pd_admin_read_private.quest_history_edits enable row level security;
revoke all on pd_admin_read_private.quest_history_edits from public,anon,authenticated,service_role;

create function pd_admin_read_private.quest_edit_history(p_source text,p_id text,p_actor text,p_data jsonb)
returns void language plpgsql security definer set search_path='' as $$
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
  insert into pd_admin_read_private.quest_history_edits(source,row_id,data,updated_by)
    values(p_source,p_id,p_data,p_actor)
    on conflict(source,row_id) do update set data=excluded.data,updated_by=excluded.updated_by,updated_at=now();
end;
$$;
create function public.pd_quest_edit_history(p_source text,p_id text,p_actor text,p_data jsonb)
returns void language sql security invoker set search_path='' as $$
  select pd_admin_read_private.quest_edit_history(p_source,p_id,p_actor,p_data)
$$;

revoke all on function pd_admin_read_private.quest_remove_member(uuid,text),public.pd_quest_remove_member(uuid,text),
 public.pd_quest_record_work_period(uuid,uuid,date,date,numeric,text,text),
 pd_admin_read_private.quest_edit_history(text,text,text,jsonb),public.pd_quest_edit_history(text,text,text,jsonb)
 from public,anon,authenticated;
grant execute on function pd_admin_read_private.quest_remove_member(uuid,text),public.pd_quest_remove_member(uuid,text),
 public.pd_quest_record_work_period(uuid,uuid,date,date,numeric,text,text),
 pd_admin_read_private.quest_edit_history(text,text,text,jsonb),public.pd_quest_edit_history(text,text,text,jsonb)
 to service_role;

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

  if p_resource in ('leader-exchange','chief-work') and not manager then
    raise sqlstate 'PT403' using message='Раздел доступен руководству';
  end if;

  if p_resource='rankings' then
    select jsonb_agg(to_jsonb(r) order by r.department,r.balance desc,r.nickname) into items
    from (
      select case when viewer is not null then m.id end as id,m.department,coalesce(m.display_nickname,m.nickname) as nickname,m.track,m.balance,m.warnings,m.reprimands,
        case when manager or m.department=viewer_dept then m.proof end as proof,
        case when manager or (viewer_role='leader' and m.department=viewer_dept)
          then m.account_number end as account_number,
        case when manager or (viewer_role='leader' and m.department=viewer_dept) then m.note end as note,
        coalesce(manager or (viewer_role='leader' and m.department=viewer_dept and m.track in ('senior','blacklist')),false) as editable
      from public.pd_quest_members m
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
      coalesce(manager or (viewer_role='leader' and h.department=viewer_dept),false) as editable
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
  left join pd_admin_read_private.quest_history_edits e on e.source=r.value->>'source' and e.row_id=r.value->>'id';
  return jsonb_build_object('ok',true,'items',coalesce(items,'[]'::jsonb));
end;
$function$;


notify pgrst,'reload schema';
commit;
