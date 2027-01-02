alter table public.pd_portal_chiefs add column second_appointed_on date;
alter table public.pd_portal_chiefs add constraint pd_portal_chiefs_second_term_order
  check (second_appointed_on is null or (appointed_on is not null and second_appointed_on>appointed_on));

create function pd_public_read_private.clear_stale_chief_second_term()
returns trigger language plpgsql set search_path='' as $$
begin
  if new.second_appointed_on is not distinct from old.second_appointed_on and
    (new.appointed_on is distinct from old.appointed_on or
      new.account_number is distinct from old.account_number or
      lower(regexp_replace(btrim(new.nickname),'[[:space:]_]+',' ','g')) is distinct from
      lower(regexp_replace(btrim(old.nickname),'[[:space:]_]+',' ','g'))) then
    new.second_appointed_on := null;
  end if;
  return new;
end;
$$;
revoke all on function pd_public_read_private.clear_stale_chief_second_term() from public,anon,authenticated;
create trigger pd_chief_clear_stale_second_term before update on public.pd_portal_chiefs
for each row execute function pd_public_read_private.clear_stale_chief_second_term();

create function public.pd_save_leadership_chief_term(
  p_slot text,p_nickname text,p_avatar_url text,p_vk_url text,p_forum_url text,p_gender text,
  p_account_number text,p_appointed_on date,p_actor text,p_second_appointed_on date
)
returns jsonb language plpgsql set search_path=''
as $$
declare
  result jsonb;
begin
  if p_second_appointed_on is not null and
    (p_appointed_on is null or p_second_appointed_on<=p_appointed_on or
      p_second_appointed_on>(now() at time zone 'Europe/Moscow')::date) then
    raise sqlstate 'PT400' using message='Второй срок должен начаться после первого и не позже сегодняшнего дня';
  end if;
  result:=public.pd_save_leadership_chief(p_slot,p_nickname,p_avatar_url,p_vk_url,p_forum_url,p_gender,
    p_account_number,p_appointed_on,p_actor);
  update public.pd_portal_chiefs set second_appointed_on=p_second_appointed_on
    where department=result#>>'{chief,department}';
  return jsonb_set(result,'{chief,second_appointed_on}',coalesce(to_jsonb(p_second_appointed_on),'null'::jsonb));
end;
$$;
revoke all on function public.pd_save_leadership_chief_term(text,text,text,text,text,text,text,date,text,date) from public,anon,authenticated;
grant execute on function public.pd_save_leadership_chief_term(text,text,text,text,text,text,text,date,text,date) to service_role;
grant update(second_appointed_on) on public.pd_portal_chiefs to service_role;

CREATE OR REPLACE FUNCTION pd_admin_read_private.review_registration(p_actor text, p_id uuid, p_decision text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  application pd_admin_read_private.registration_requests%rowtype;
begin
  perform 1 from public.pd_ws_roles where login=p_actor and role in ('admin','developer','minister') for share;
  if not found then raise sqlstate 'PT403' using message='Недостаточно прав'; end if;
  if coalesce(p_decision,'') not in ('approved','rejected') then
    raise sqlstate 'PT400' using message='Выберите решение';
  end if;
  select * into application from pd_admin_read_private.registration_requests where id=p_id for update;
  if not found then raise sqlstate 'PT404' using message='Заявка не найдена'; end if;
  if application.status=p_decision then return jsonb_build_object('ok',true,'status',p_decision); end if;
  if application.status<>'pending' then
    raise sqlstate 'PT409' using message='По заявке уже принято решение';
  end if;
  if p_decision='approved' then
    insert into public.ws_profiles(nickname,display_name,login,password_hash,department,bank_account)
    values(application.nickname,application.nickname,application.login,application.password_hash,
      application.department,application.bank_account);
    insert into public.pd_ws_roles(login,role,department,roles,assigned_by)
    values(application.login,'officer','ALL',jsonb_build_array(jsonb_build_object('role','officer','department','ALL')),p_actor)
    on conflict(login) do nothing;
    if application.vk_url<>'' then
      insert into public.pd_portal_user_links(login,vk_url,updated_by)
      values(application.login,application.vk_url,p_actor)
      on conflict (login) do update set vk_url=excluded.vk_url,updated_by=excluded.updated_by,updated_at=now();
    end if;
  end if;
  update pd_admin_read_private.registration_requests
  set status=p_decision,password_hash=null,reviewed_at=now(),reviewed_by=p_actor where id=p_id;
  return jsonb_build_object('ok',true,'status',p_decision);
exception when unique_violation then
  raise sqlstate 'PT422' using message='Логин или игровой ник уже занят';
end;
$function$;

CREATE OR REPLACE FUNCTION pd_admin_read_private.profile(p_session_token text, p_offset integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
    'telegram',coalesce(v.telegram_username,''),'discord',coalesce(v.discord,''),'forum_url',coalesce(v.forum_url,''),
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
        and not exists (
          select 1 from public.pd_quest_ledger l
          join pd_admin_read_private.quest_exchange_removals r
            on r.source='ledger' and r.row_id=l.id::text
          where l.request_id=q.id
        )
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
$function$;

CREATE OR REPLACE FUNCTION pd_admin_read_private.exam_chapter_editor(p_token text, p_slug text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare exam jsonb;
begin
  if coalesce(pd_admin_read_private.read(p_token,'me',null)#>>'{user,role}','') <>'developer' then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  select jsonb_build_object('slug',slug,'title',title,'description',description,'pass_percent',pass_percent,'active',active,'chapters',chapters)
    into exam from public.pd_exams where slug=p_slug;
  if exam is null then raise sqlstate 'PT404' using message='Экзамен не найден'; end if;
  return jsonb_build_object('ok',true,'exam',exam,'questions',coalesce((
    select jsonb_agg(to_jsonb(q) order by q.chapter,q.question_order,q.created_at,q.id) from (
      select id,exam_slug,chapter,question_order,title,description,answer_mode,allow_custom,options,accepted_text,rp_steps,image_url,created_at
      from public.pd_exam_questions where exam_slug=p_slug order by chapter,question_order,created_at,id limit 1000
    ) q
  ),'[]'::jsonb));
end;
$function$;

CREATE OR REPLACE FUNCTION pd_public_read_private.chiefs()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  with calendar as (
    select (pg_catalog.now() at time zone 'Europe/Moscow')::date as today,
           pg_catalog.date_trunc('week', pg_catalog.now() at time zone 'Europe/Moscow')::date as monday
  ), chiefs as (
    select department, nickname, account_number, avatar_url, appointed_on, second_appointed_on from public.pd_portal_chiefs
  ), activity as (
    select a.department, a.activity_date, a.ao
    from public.pd_chief_ao_daily a
    join chiefs c on c.department = a.department and a.chief_account = coalesce(c.account_number, '')
    cross join calendar
    where a.activity_date between monday - 49 and today
  ), automatic as (
    select p.department,(p.happened_at at time zone 'Europe/Moscow')::date as activity_date,p.points
    from public.pd_chief_points p
    join chiefs c on c.department=p.department and c.account_number=p.chief_account and c.appointed_on=p.appointed_on
    cross join calendar
    where p.happened_at >= ((monday-49)::timestamp at time zone 'Europe/Moscow')
      and p.happened_at < ((today+1)::timestamp at time zone 'Europe/Moscow')
  ), cards as (
    select c.*,
      (select sum(a.ao) from activity a where a.department = c.department and a.activity_date = today) as ao_day,
      (select sum(a.ao) from activity a where a.department = c.department and a.activity_date >= monday) as ao_week,
      (select sum(p.points) from automatic p where p.department=c.department and p.activity_date=today) as points_day,
      (select sum(p.points) from automatic p where p.department=c.department and p.activity_date>=monday) as points_week
    from chiefs c cross join calendar
  ), weeks as (
    select monday - 49 + 7 * n as starts, monday - 43 + 7 * n as ends
    from calendar cross join pg_catalog.generate_series(0, 7) as series(n)
  ), history as (
    select starts, ends, (
      select jsonb_object_agg(d.department, (
        select sum(a.ao) from activity a
        where a.department = d.department and a.activity_date between starts and ends
      ))
      from (values ('LSPD'), ('SFPD'), ('LVPD')) as d(department)
    ) as totals, (
      select jsonb_object_agg(d.department, (
        select sum(p.points) from automatic p where p.department=d.department and p.activity_date between starts and ends
      ))
      from (values ('LSPD'), ('SFPD'), ('LVPD')) as d(department)
    ) as points
    from weeks
  )
  select jsonb_build_object(
    'ok', true,
    'items', coalesce((select jsonb_agg(to_jsonb(c) order by c.department) from cards c), '[]'::jsonb),
    'activity', jsonb_build_object('today', today, 'week_start', monday, 'weeks', (
      select jsonb_agg(jsonb_build_object('start', starts, 'end', ends, 'totals', totals, 'points', points) order by starts)
      from history
    ))
  )
  from calendar;
$function$;
