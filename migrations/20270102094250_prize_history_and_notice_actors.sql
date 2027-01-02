alter table public.pd_bonus_notices add column actor text;

-- A matching update timestamp identifies the actor of the latest historical status change.
update public.pd_bonus_notices n
set actor=r.updated_by
from public.pd_bonus_rewards r
where r.id=n.reward_id and r.login=n.login and r.status=n.status and r.updated_at=n.created_at
  and nullif(btrim(r.updated_by),'') is not null;

create function pd_admin_read_private.bonus_prize_label(prize jsonb)
returns text language sql immutable set search_path=''
as $$
  with fields as (
    select coalesce(nullif(btrim(prize->>'title'),''),nullif(btrim(prize->>'name'),'')) title,
      case when prize->>'amount' ~ '^[0-9]{1,14}(\.[0-9]+)?$' then (prize->>'amount')::numeric end amount
  )
  select case
    when amount is null or amount<=0 then title
    when title is null then replace(to_char(amount,'FM999,999,999,999,990'),',',' ')||' $'
    when regexp_replace(title,'[^0-9]','','g')=trunc(amount)::text then title
    else title||' · '||replace(to_char(amount,'FM999,999,999,999,990'),',',' ')||' $'
  end from fields
$$;
revoke all on function pd_admin_read_private.bonus_prize_label(jsonb) from public,anon,authenticated;

CREATE OR REPLACE FUNCTION public.pd_bonus_status(p_id bigint, p_version integer, p_status text, p_admin text)
 RETURNS integer
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  reward public.pd_bonus_rewards%rowtype;
begin
  select * into reward from public.pd_bonus_rewards where id=p_id for update;
  if not found then raise sqlstate 'PT404' using message='Приз не найден'; end if;
  if reward.version<>p_version then raise sqlstate 'PT409' using message='Статус уже изменился. Обновите список'; end if;
  if reward.status=p_status then return reward.version; end if;
  update public.pd_bonus_rewards set status=p_status,version=version+1,updated_by=p_admin,updated_at=now() where id=p_id;
  insert into public.pd_bonus_notices(login,reward_id,status,actor) values(reward.login,reward.id,p_status,p_admin);
  return reward.version+1;
end;
$function$;

CREATE OR REPLACE FUNCTION pd_admin_read_private.site_notice_history(p_token text, p_before timestamp with time zone, p_before_id text, p_mark boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  viewer text:=pd_admin_read_private.read(p_token,'me',null)#>>'{user,login}';
  items jsonb;
  unread boolean;
  max_site bigint;
  max_bonus bigint;
begin
  select max(id) into max_site from pd_admin_read_private.site_notices where recipient=viewer or recipient is null;
  select max(id) into max_bonus from public.pd_bonus_notices where login=viewer;
  unread:=exists(select 1 from pd_admin_read_private.site_notices s where s.id<=max_site and (s.recipient=viewer or s.recipient is null)
    and not exists(select 1 from pd_admin_read_private.site_notice_reads r where r.login=viewer and r.notice_id=s.id))
    or exists(select 1 from public.pd_bonus_notices where login=viewer and not seen and id<=max_bonus);
  with history as (
    select 'site:'||s.id as id,s.actor,s.message,s.link,s.created_at,s.complaints,
      exists(select 1 from pd_admin_read_private.site_notice_reads r where r.login=viewer and r.notice_id=s.id) as seen
    from pd_admin_read_private.site_notices s where s.id<=max_site and (s.recipient=viewer or s.recipient is null)
    union all
    select 'bonus:'||b.id,b.actor,
      (case b.status when 'issued' then 'Выдан приз №' when 'void' then 'Обнулён приз №'
        else 'Ожидает выдачи приз №' end)||b.reward_id||
      coalesce(' — '||pd_admin_read_private.bonus_prize_label(prize.prize),''),
      'profile.html#rewards',b.created_at,null,b.seen
    from public.pd_bonus_notices b
    left join public.pd_bonus_rewards prize on prize.id=b.reward_id and prize.login=b.login
    where b.login=viewer and b.id<=max_bonus
  ), page as (
    select * from history where p_before is null or (created_at,id)<(p_before,p_before_id)
    order by created_at desc,id desc limit 31
  )
  select coalesce(jsonb_agg(to_jsonb(n)-'actor'||jsonb_build_object(
    'nickname',coalesce(g.profile->>'nickname','Police Department'),'avatar_url',g.profile->'avatar_url',
    'has_actor',n.actor is not null,
    'role',g.profile->'role','role_department',g.profile->'role_department','roles',g.profile->'roles')
    order by n.created_at desc,n.id desc),'[]'::jsonb) into items
  from page n left join lateral (select pd_admin_read_private.gathering_profile(n.actor) as profile
    where n.actor is not null) g on true;

  if p_mark and unread then
    insert into pd_admin_read_private.site_notice_reads(login,notice_id)
    select viewer,s.id from pd_admin_read_private.site_notices s where s.id<=max_site
      and (s.recipient=viewer or s.recipient is null)
      and not exists(select 1 from pd_admin_read_private.site_notice_reads r where r.login=viewer and r.notice_id=s.id)
    on conflict do nothing;
    update public.pd_bonus_notices set seen=true where login=viewer and id<=max_bonus and not seen;
  end if;
  return jsonb_build_object('items',items,'unread',unread and not coalesce(p_mark,false));
end;
$function$;

CREATE OR REPLACE FUNCTION pd_admin_read_private.site_notice_event()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_recipient text;
  v_level integer;
begin
  if tg_table_name='pd_news_posts' then
    insert into pd_admin_read_private.site_notices(actor,message,link)
    values(new.published_by,'Новая публикация: '||new.title,'news.html?post='||new.id);
  elsif tg_table_name='pd_punishments' then
    if new.status<>'active' then return new; end if;
    select case when count(*)=1 then min(m.login) end into v_recipient from (
      select l.login from public.pd_portal_user_links l where l.account_number=new.account_number::text
      union
      select r.login from pd_admin_read_private.registration_requests r
      where r.status='approved' and r.account_number=new.account_number::text
    ) m where exists(select 1 from public.ws_profiles p where lower(p.login)=m.login
      and lower(regexp_replace(btrim(p.nickname),'[[:space:]_]+',' ','g'))=
        lower(regexp_replace(btrim(new.nickname),'[[:space:]_]+',' ','g')));
    if v_recipient is not null then
      insert into pd_admin_read_private.site_notices(recipient,actor,message,link)
      values(v_recipient,new.created_by,'На вас внесено наказание: '||new.punishment_type,'reestr.html?entry='||new.id);
    end if;
  elsif tg_table_name='pd_quest_requests' then
    if new.kind<>'reward' or new.status<>'pending' then return new; end if;
    insert into pd_admin_read_private.site_notices(recipient,actor,message,link)
    select r.login,new.requested_by,'Заявка на обмен баллов: '||new.item_title,'admin.html?quest-requests=1#quests'
    from public.pd_ws_roles r where r.login<>new.requested_by
      and (r.role in ('admin','developer','minister') or (
        new.track='senior' and r.role='leader' and r.department=new.department
      ));
  elsif tg_table_name='pd_bp_claims' then
    select level into v_level from public.pd_bp_rewards where id=new.reward_id;
    insert into pd_admin_read_private.site_notices(recipient,actor,message,link)
    values(new.login,new.login,'Получена награда боевого пропуска за уровень '||v_level,'battle-pass.html#inventory');
  end if;
  return new;
end;
$function$;

create function pd_admin_read_private.player_bonus_history(p_token text,p_login text,p_status text,p_before bigint)
returns jsonb language plpgsql stable security definer set search_path=''
as $$
declare
  viewer jsonb := pd_admin_read_private.read(p_token,'me',null)->'user';
  target text := lower(btrim(p_login));
begin
  if coalesce(viewer->>'role','') not in ('minister','admin','developer') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  if coalesce(target,'') !~ '^[a-z0-9_.-]{3,32}$' or
    (p_status is not null and p_status not in ('pending','issued','void')) then
    raise sqlstate 'PT400' using message='Проверьте параметры истории призов';
  end if;
  return jsonb_build_object('items',coalesce((
    select jsonb_agg(to_jsonb(r) order by r.id desc) from (
      select id,source,case_key,prize,status,created_at from public.pd_bonus_rewards
      where login=target and (p_status is null or status=p_status)
        and (p_before is null or id<p_before) order by id desc limit 21
    ) r
  ),'[]'::jsonb),'case_count',(select count(*) from public.pd_case_openings where login=target));
end;
$$;
create function public.pd_player_bonus_history(p_token text,p_login text,p_status text default null,p_before bigint default null)
returns jsonb language sql stable security invoker set search_path=''
as $$ select pd_admin_read_private.player_bonus_history(p_token,p_login,p_status,p_before) $$;
revoke all on function public.pd_player_bonus_history(text,text,text,bigint),
  pd_admin_read_private.player_bonus_history(text,text,text,bigint) from public,anon,authenticated;
grant execute on function public.pd_player_bonus_history(text,text,text,bigint),
  pd_admin_read_private.player_bonus_history(text,text,text,bigint) to anon,authenticated;

create or replace function pd_admin_read_private.bp_notice_case_prize()
returns trigger language plpgsql security definer set search_path=''
as $$
begin
  if new.prize is not null then
    insert into pd_admin_read_private.site_notices(recipient,actor,message,link)
    values(new.login,new.login,'Приз из кейса: '||(new.prize->>'title'),'battle-pass.html#cases');
  end if;
  return new;
end;
$$;
