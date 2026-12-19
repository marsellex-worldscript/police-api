begin;

alter table public.pd_quest_members add column sanctions smallint not null default 0
  check (sanctions between 0 and 3 and (track='leader' or sanctions=0));
alter table public.pd_punishments add column report_url text;


alter table public.pd_portal_user_links
  add column account_number text,
  add column profile_department text,
  add column profile_bank_account text,
  add column discord text,
  add column forum_url text;

create table public.pd_portal_suggestions (
  id uuid primary key default gen_random_uuid(),
  author text not null,
  title text not null check (char_length(title) between 3 and 150),
  body_html text not null check (octet_length(body_html) between 1 and 60000),
  created_at timestamptz not null default now()
);
alter table public.pd_portal_suggestions enable row level security;
revoke all on public.pd_portal_suggestions from public,anon,authenticated;
grant insert,select on public.pd_portal_suggestions to service_role;

create function pd_admin_read_private.portal_suggestions(p_token text,p_before timestamptz default null)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  viewer jsonb := pd_admin_read_private.read(p_token,'me',null)->'user';
begin
  if viewer->>'role' is distinct from 'developer' then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  return jsonb_build_object('ok',true,'items',coalesce((
    select jsonb_agg(to_jsonb(item) order by item.created_at desc) from (
      select s.id,s.author,s.title,s.body_html,s.created_at,coalesce(p.nickname,s.author) as nickname
      from public.pd_portal_suggestions s
      left join public.ws_profiles p on lower(p.login)=s.author
      where p_before is null or s.created_at<p_before
      order by s.created_at desc,id desc limit 21
    ) item
  ),'[]'::jsonb));
end
$$;

create function public.pd_portal_suggestions_read(p_token text,p_before timestamptz default null)
returns jsonb language sql stable security invoker set search_path='' as $$
  select pd_admin_read_private.portal_suggestions(p_token,p_before)
$$;
revoke all on function public.pd_portal_suggestions_read(text,timestamptz),
  pd_admin_read_private.portal_suggestions(text,timestamptz) from public;
grant execute on function public.pd_portal_suggestions_read(text,timestamptz),
  pd_admin_read_private.portal_suggestions(text,timestamptz) to anon,authenticated,service_role;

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
      select case when viewer is not null then m.id end as id,m.department,coalesce(m.display_nickname,m.nickname) as nickname,m.track,m.balance,m.warnings,m.reprimands,m.sanctions,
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

create or replace function pd_admin_read_private.profile(p_session_token text, p_offset integer)
returns jsonb language plpgsql stable security definer set search_path=''
as $$
declare
  account jsonb := pd_admin_read_private.read(p_session_token,'me',null)->'user';
  owner_login text := account->>'login';
  result jsonb;
  profile_record jsonb;
  metrics jsonb;
  total numeric;
begin
  if p_offset is null or p_offset < 0 then raise sqlstate 'PT400' using message='Неверная страница'; end if;
  select jsonb_build_object('created_at',p.created_at,'balance',p.balance,
    'department',coalesce(nullif(v.profile_department,''),p.department),
    'account_number',coalesce(v.account_number,(select r.account_number from pd_admin_read_private.registration_requests r
      where r.login=owner_login and r.status='approved' order by r.created_at desc limit 1),''),
    'bank_account',coalesce(v.profile_bank_account,p.bank_account::text,''),
    'discord',coalesce(v.discord,''),'forum_url',coalesce(v.forum_url,''),
    'vk_url',coalesce(v.vk_url,''),'cover_url',coalesce(v.cover_url,'')) into profile_record
  from public.ws_profiles p left join public.pd_portal_user_links v on v.login=owner_login
  where lower(p.login)=owner_login limit 1;

  select jsonb_build_object(
    'jail',count(*) filter (where action_type='JAIL'),
    'thefts',count(*) filter (where action_type in ('UGON0','UGON1','UGON2')),
    'liquidations',count(*) filter (where action_type='LIQUIDATION'),
    'fines',count(*) filter (where action_type='FINE')),
    coalesce(sum(amount) filter (where amount>0 and entry_kind like '%reward%' and entry_kind<>'goal_reward'),0)
  into metrics,total
  from public.ws_earnings where login=owner_login and cancelled_at is null;
  total := total + coalesce((select sum(reward_amount) from public.ws_goal_completions where login=owner_login),0);

  select coalesce(jsonb_agg(to_jsonb(r) order by r.created_at desc,r.source,r.entry_key), '[]'::jsonb) into result
  from (
    select * from (
      select e.created_at, 'ws' as source, coalesce(nullif(e.description,''),'Награда World Script') as title,
        e.amount, e.id::text as entry_key
      from public.ws_earnings e
      where e.login=owner_login and e.cancelled_at is null and e.amount>0 and e.entry_kind like '%reward%' and entry_kind<>'goal_reward'
      union all
      select g.completed_at, 'ws', 'Награда за цель World Script',g.reward_amount,g.id::text
      from public.ws_goal_completions g where g.login=owner_login and g.reward_amount>0
      union all
      select coalesce(q.reviewed_at,q.created_at), 'quest', q.item_title, null::numeric, q.id::text
      from public.pd_quest_requests q
      where q.requested_by=owner_login and q.kind='reward' and q.status='approved'
      union all
      select t.created_at, 'range', prize.name, null::numeric, t.id::text||':'||prize.position
      from public.pd_profile_range_rounds t
      cross join lateral jsonb_array_elements_text(t.prizes) with ordinality as prize(name,position)
      where t.login=owner_login
    ) combined
    order by created_at desc,source,entry_key offset p_offset limit 21
  ) r;

  return jsonb_build_object('ok',true,'profile',account||coalesce(profile_record,'{}'::jsonb),'reward_total',total,
    'rewards',result,'metrics',metrics||jsonb_build_object(
      'site',(select count(*) from public.pd_profile_visits where login=owner_login and kind='site'),
      'binder',(select count(*) from public.pd_profile_visits where login=owner_login and kind='binder'),
      'ws_sessions',(select count(distinct session_id) from public.ws_online_presence where login=owner_login)
    ));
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
    select 1 from public.ws_sessions where token_hash=p_session_hash and lower(login)=p_login
      and expires_at>now() and created_at>now()-interval '24 hours'
  ) then return false; end if;
  update public.ws_profiles set password_hash=extensions.crypt(p_replacement,extensions.gen_salt('bf',10)),updated_at=now()
    where login=account.login;
  delete from public.ws_sessions where lower(login)=p_login and token_hash<>p_session_hash;
  return true;
end;
$$;

create or replace function pd_admin_read_private.update_punishment(p_id uuid,p_actor text,p_version integer,p_patch jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  current_record public.pd_punishments%rowtype;
  replacement public.pd_punishments%rowtype;
  actor public.pd_ws_roles%rowtype;
  author public.pd_ws_roles%rowtype;
  result jsonb;
begin
  select * into actor from public.pd_ws_roles where login=p_actor for share;
  if not found then raise sqlstate 'PT403' using message='Недостаточно прав'; end if;
  select * into current_record from public.pd_punishments where id=p_id for update;
  if not found then raise sqlstate 'PT404' using message='Запись не найдена'; end if;
  if current_record.status<>'active' or current_record.version is distinct from p_version then
    raise sqlstate 'PT409' using message='Закрытая или устаревшая запись';
  end if;
  if current_record.created_role is null then
    select * into author from public.pd_ws_roles where login=lower(btrim(current_record.created_by));
  end if;
  if not pd_admin_read_private.can_manage_punishment(
    current_record,actor.login,actor.role,actor.department,author.role,author.department
  ) then raise sqlstate 'PT403' using message='Недостаточно прав'; end if;

  replacement := jsonb_populate_record(current_record,p_patch);
  update public.pd_punishments p set
    nickname=replacement.nickname, account_number=replacement.account_number,
    punishment_type=replacement.punishment_type, article=replacement.article, reason=replacement.reason,
    evidence_url=replacement.evidence_url, report_url=replacement.report_url, redemption_type=replacement.redemption_type,
    redemption_proof_url=replacement.redemption_proof_url, redemption_proof_label=replacement.redemption_proof_label,
    status=replacement.status, paid_at=replacement.paid_at, paid_by=replacement.paid_by, updated_by=actor.login
  where id=p_id
  returning to_jsonb(p)-array['created_by','created_role','updated_by'] into result;
  return result;
end;
$$;

create or replace function pd_admin_read_private.punishment_permissions(p_token text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  viewer jsonb := pd_admin_read_private.read(p_token,'me',null)->'user';
begin
  if coalesce(viewer->>'login','')='' then raise sqlstate 'PT401' using message='Требуется авторизация'; end if;
  return jsonb_build_object('ok',true,'items',coalesce((
    select jsonb_agg(p.id)
    from public.pd_punishments p
    left join public.pd_ws_roles author on author.login=lower(btrim(p.created_by))
    where p.status='active' and pd_admin_read_private.can_manage_punishment(
      p,viewer->>'login',viewer->>'role',viewer->>'role_department',author.role,author.department)
  ),'[]'::jsonb),'reports',coalesce((
    select jsonb_object_agg(p.id,p.report_url)
    from public.pd_punishments p
    left join public.pd_ws_roles author on author.login=lower(btrim(p.created_by))
    where p.status='active' and p.report_url is not null and pd_admin_read_private.can_manage_punishment(
      p,viewer->>'login',viewer->>'role',viewer->>'role_department',author.role,author.department)
  ),'{}'::jsonb));
end;
$$;

commit;
