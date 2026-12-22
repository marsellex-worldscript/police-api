alter table pd_admin_read_private.site_notices add column complaints jsonb;
create table pd_admin_read_private.complaint_checkpoint (
  singleton boolean primary key default true check(singleton),
  checked_through timestamptz not null
);
insert into pd_admin_read_private.complaint_checkpoint(checked_through) values(now());
create table pd_admin_read_private.complaint_deliveries (
  login text not null, topic_id bigint not null,
  primary key(login,topic_id)
);
create table pd_admin_read_private.complaint_vk_settings (
  login text primary key, vk_id bigint not null, confirmed boolean not null default false,
  code_hash bytea, expires_at timestamptz, requested_at timestamptz not null default now(),
  guesses integer not null default 0
);
create unique index complaint_vk_verified_id on pd_admin_read_private.complaint_vk_settings(vk_id) where confirmed;
create table pd_admin_read_private.complaint_vk_outbox (
  id integer generated always as identity (start with 1200000000) primary key,
  login text not null, vk_id bigint not null, kind text not null check(kind in ('code','notice')),
  message text not null, attempts integer not null default 0, next_try timestamptz not null default now(),
  expires_at timestamptz not null
);
create index complaint_vk_pending on pd_admin_read_private.complaint_vk_outbox(next_try,id);
alter table pd_admin_read_private.complaint_checkpoint enable row level security;
alter table pd_admin_read_private.complaint_deliveries enable row level security;
alter table pd_admin_read_private.complaint_vk_settings enable row level security;
alter table pd_admin_read_private.complaint_vk_outbox enable row level security;
revoke all on pd_admin_read_private.complaint_checkpoint,pd_admin_read_private.complaint_deliveries,
 pd_admin_read_private.complaint_vk_settings,pd_admin_read_private.complaint_vk_outbox from public,anon,authenticated;

create function public.pd_complaint_poll_begin(p_key text)
returns jsonb language sql stable security definer set search_path='' as $$
 select jsonb_build_object('from',c.checked_through,'until',date_trunc('second',statement_timestamp()))
 from pd_admin_read_private.complaint_checkpoint c
 where exists(select 1 from vault.decrypted_secrets where name='pd-complaint-poll' and decrypted_secret=p_key)
$$;

create function public.pd_complaint_poll_finish(p_from timestamptz,p_until timestamptz,p_topics jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  checkpoint timestamptz;
  notices integer;
begin
  select checked_through into checkpoint from pd_admin_read_private.complaint_checkpoint for update;
  if checkpoint<>p_from or p_until<=checkpoint or p_until>now() then
    return jsonb_build_object('advanced',false);
  end if;
  if jsonb_typeof(p_topics) is distinct from 'array' or jsonb_array_length(p_topics)>200 then
    raise sqlstate 'PT400' using message='Некорректный список тем';
  end if;
  with topics as (
    select distinct on (t.id) t.* from jsonb_to_recordset(p_topics) as t
      (id bigint,nickname text,author text,title text,url text,created_at timestamptz)
    where t.id>0 and t.url ~ ('^https://forum[.]gta-samp[.]ru/index[.]php[?]/topic/'||t.id||'(-[^/?#]+)?/$')
      and t.created_at>checkpoint and t.created_at<=p_until and length(t.nickname) between 2 and 80
    order by t.id,t.created_at
  ), targets as (
    select t.*,m.login from topics t cross join lateral (
      select min(lower(w.login)) as login from public.ws_profiles w
      where lower(regexp_replace(btrim(w.nickname),'[[:space:]_]+',' ','g'))=
        lower(regexp_replace(btrim(t.nickname),'[[:space:]_]+',' ','g'))
      having count(distinct lower(w.login))=1
    ) m
  ), new_ids as (
    insert into pd_admin_read_private.complaint_deliveries(login,topic_id)
    select login,id from targets on conflict do nothing returning login,topic_id
  ), grouped as (
    select t.login,jsonb_agg(jsonb_build_object('title',left(t.title,250),'author',coalesce(nullif(left(t.author,100),''),'Не указан'),
      'url',t.url) order by t.created_at desc,t.id desc) as entries
    from targets t join new_ids n on n.login=t.login and n.topic_id=t.id group by t.login
  ), written as (
    insert into pd_admin_read_private.site_notices(recipient,message,link,complaints)
    select login,case when jsonb_array_length(entries)>1 then 'На тебя написали несколько жалоб в гос. фракциях!'
      else 'На тебя написали жалобу в гос. фракциях!' end,entries->0->>'url',entries from grouped
    returning recipient,message,complaints
  ), queued as (
    insert into pd_admin_read_private.complaint_vk_outbox(login,vk_id,kind,message,expires_at)
    select n.recipient,v.vk_id,'notice',left(n.message||E'\n\n'||(
      select string_agg('Жалоба от '||(c->>'author')||'. '||(c->>'title')||E'\n'||(c->>'url'),E'\n\n')
      from jsonb_array_elements(n.complaints) c),3500),now()+interval '2 days'
    from written n join pd_admin_read_private.complaint_vk_settings v on v.login=n.recipient and v.confirmed
  )
  select count(*) into notices from written;
  update pd_admin_read_private.complaint_checkpoint set checked_through=p_until;
  return jsonb_build_object('advanced',true,'notices',notices);
end;
$$;

create function pd_admin_read_private.complaint_vk(p_token text,p_action text,p_code text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  viewer text:=pd_admin_read_private.read(p_token,'me',null)#>>'{user,login}';
  vk bigint;
  saved pd_admin_read_private.complaint_vk_settings%rowtype;
  entropy bytea;
  code text;
  configured boolean;
  problem text;
begin
  perform pg_advisory_xact_lock(hashtext('complaint-vk'),hashtext(viewer));
  select substring(vk_url from '/id([1-9][0-9]{0,14})$')::bigint into vk
    from public.pd_portal_user_links where login=viewer;
  select * into saved from pd_admin_read_private.complaint_vk_settings where login=viewer;
  select exists(select 1 from public.pd_chief_vk_config_state where vk_secret_id is not null) into configured;

  if p_action='disconnect' then
    update pd_admin_read_private.complaint_vk_settings set confirmed=false,code_hash=null,expires_at=null where login=viewer;
    delete from pd_admin_read_private.complaint_vk_outbox where login=viewer;
  elsif p_action='request' then
    if not configured then raise sqlstate 'PT409' using message='Сообщество VK пока недоступно'; end if;
    if vk is null then raise sqlstate 'PT400' using message='Сохраните ссылку на профиль VK в личных данных'; end if;
    if saved.confirmed and saved.vk_id=vk then raise sqlstate 'PT409' using message='VK уже подключён'; end if;
    if saved.requested_at>now()-interval '15 minutes' then raise sqlstate 'PT429' using message='Повторить запрос можно через 15 минут'; end if;
    perform pg_advisory_xact_lock(hashtext('complaint-vk-id'),hashtext(vk::text));
    if exists(select 1 from pd_admin_read_private.complaint_vk_settings where vk_id=vk and
      login<>viewer and (confirmed or requested_at>now()-interval '15 minutes')) then
      raise sqlstate 'PT409' using message='Этот VK уже используется или для него недавно запрашивали код';
    end if;
    entropy:=extensions.gen_random_bytes(3);
    code:=lpad(((get_byte(entropy,0)*65536+get_byte(entropy,1)*256+get_byte(entropy,2))%1000000)::text,6,'0');
    insert into pd_admin_read_private.complaint_vk_settings(login,vk_id,code_hash,expires_at)
    values(viewer,vk,extensions.digest(viewer||':'||code,'sha256'),now()+interval '35 minutes')
    on conflict(login) do update set vk_id=excluded.vk_id,confirmed=false,code_hash=excluded.code_hash,
      expires_at=excluded.expires_at,requested_at=excluded.requested_at,guesses=0;
    delete from pd_admin_read_private.complaint_vk_outbox where login=viewer;
    insert into pd_admin_read_private.complaint_vk_outbox(login,vk_id,kind,message,expires_at)
    values(viewer,vk,'code','Код подключения уведомлений Police Department: '||code,now()+interval '35 minutes');
  elsif p_action='confirm' then
    if saved.expires_at is null or saved.expires_at<=now() or saved.vk_id is distinct from vk or saved.guesses>=5 then
      problem:='Код больше не действует. Запросите новый.';
    elsif saved.code_hash is distinct from extensions.digest(viewer||':'||coalesce(p_code,''),'sha256') then
      update pd_admin_read_private.complaint_vk_settings set guesses=guesses+1 where login=viewer;
      problem:='Код не совпал.';
    else
      perform pg_advisory_xact_lock(hashtext('complaint-vk-id'),hashtext(vk::text));
      if exists(select 1 from pd_admin_read_private.complaint_vk_settings where vk_id=vk and login<>viewer and confirmed) then
        problem:='Этот VK уже подключён к другому аккаунту.';
      else
        update pd_admin_read_private.complaint_vk_settings set confirmed=true,code_hash=null,expires_at=null where login=viewer;
        delete from pd_admin_read_private.complaint_vk_outbox where login=viewer and kind='code';
      end if;
    end if;
  elsif p_action is distinct from 'status' then
    raise sqlstate 'PT400' using message='Неизвестное действие';
  end if;
  select * into saved from pd_admin_read_private.complaint_vk_settings where login=viewer;
  return jsonb_build_object('configured',configured,'has_vk',vk is not null,
    'enabled',coalesce(saved.confirmed and saved.vk_id=vk,false),
    'pending',coalesce(saved.vk_id=vk and saved.expires_at>now() and saved.guesses<5,false),
    'requested_at',saved.requested_at,'error',problem);
end;
$$;

create function public.pd_complaint_vk(p_token text,p_action text,p_code text default null)
returns jsonb language sql security invoker set search_path='' as $$
 select pd_admin_read_private.complaint_vk(p_token,p_action,p_code)
$$;

create function public.pd_complaint_vk_claim()
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  vk_token text;
  jobs jsonb;
begin
  select v.decrypted_secret into vk_token from public.pd_chief_vk_config_state c
  join vault.decrypted_secrets v on v.id=c.vk_secret_id where c.id=1;
  if vk_token is null then return jsonb_build_object('jobs','[]'::jsonb); end if;
  delete from pd_admin_read_private.complaint_vk_outbox where expires_at<=now() or attempts>=8;
  with due as (
    select o.id from pd_admin_read_private.complaint_vk_outbox o
    join pd_admin_read_private.complaint_vk_settings s on s.login=o.login and s.vk_id=o.vk_id
    join public.pd_portal_user_links p on p.login=o.login and
      substring(p.vk_url from '/id([1-9][0-9]{0,14})$')=o.vk_id::text
    where o.next_try<=now() and ((s.confirmed and o.kind='notice') or (not s.confirmed and o.kind='code'))
    order by o.next_try,o.id limit 20 for update of o skip locked
  ), claimed as (
    update pd_admin_read_private.complaint_vk_outbox o set attempts=o.attempts+1,next_try=now()+interval '15 minutes'
    from due where o.id=due.id returning o.id,o.vk_id,o.message,o.attempts
  )
  select jsonb_agg(to_jsonb(claimed)) into jobs from claimed;
  return jsonb_build_object('token',case when jobs is not null then vk_token end,'jobs',coalesce(jobs,'[]'::jsonb));
end;
$$;

create function public.pd_complaint_vk_done(p_id integer,p_attempt integer)
returns void language sql security definer set search_path='' as $$
 delete from pd_admin_read_private.complaint_vk_outbox where id=p_id and attempts=p_attempt
$$;

revoke execute on function public.pd_complaint_poll_begin(text),public.pd_complaint_poll_finish(timestamptz,timestamptz,jsonb),
 public.pd_complaint_vk_claim(),public.pd_complaint_vk_done(integer,integer) from public,anon,authenticated;
grant execute on function public.pd_complaint_poll_begin(text),public.pd_complaint_poll_finish(timestamptz,timestamptz,jsonb),
 public.pd_complaint_vk_claim(),public.pd_complaint_vk_done(integer,integer) to service_role;
revoke execute on function pd_admin_read_private.complaint_vk(text,text,text),public.pd_complaint_vk(text,text,text) from public;
grant execute on function pd_admin_read_private.complaint_vk(text,text,text),public.pd_complaint_vk(text,text,text) to anon,authenticated;

create function pd_admin_read_private.site_notice_history(p_token text,p_before timestamptz,p_before_id text,p_mark boolean)
returns jsonb language plpgsql security definer set search_path='' as $$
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
    select 'bonus:'||b.id,null,'По вашему призу №'||b.reward_id||' изменён статус. '||
      case b.status when 'issued' then 'Админ выдал вам приз!' when 'void' then 'Админ обнулил приз.'
        else 'Приз снова ожидает выдачи.' end,'profile.html#settings',b.created_at,null,b.seen
    from public.pd_bonus_notices b where b.login=viewer and b.id<=max_bonus
  ), page as (
    select * from history where p_before is null or (created_at,id)<(p_before,p_before_id)
    order by created_at desc,id desc limit 31
  )
  select coalesce(jsonb_agg(to_jsonb(n)-'actor'||jsonb_build_object(
    'nickname',coalesce(g.profile->>'nickname','Police Department'),'avatar_url',g.profile->'avatar_url',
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
$$;
create function public.pd_site_notice_history(p_token text,p_before timestamptz default null,p_before_id text default null,p_mark boolean default false)
returns jsonb language sql security invoker set search_path='' as $$
  select pd_admin_read_private.site_notice_history(p_token,p_before,p_before_id,p_mark)
$$;
revoke execute on function pd_admin_read_private.site_notice_history(text,timestamptz,text,boolean),
 public.pd_site_notice_history(text,timestamptz,text,boolean) from public;
grant execute on function pd_admin_read_private.site_notice_history(text,timestamptz,text,boolean),
 public.pd_site_notice_history(text,timestamptz,text,boolean) to anon,authenticated;
