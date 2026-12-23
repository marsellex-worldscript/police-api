create table pd_admin_read_private.complaint_vk_community (
  singleton boolean primary key default true check(singleton),
  group_id bigint not null check(group_id>0),
  secret text not null,
  confirmation text not null,
  key_id uuid not null,
  verified_at timestamptz
);
create table pd_admin_read_private.complaint_vk_codes (
  login text primary key,
  code_hash bytea not null unique,
  group_id bigint not null,
  expires_at timestamptz not null
);
create table pd_admin_read_private.complaint_vk_events (
  group_id bigint not null,
  event_key text not null,
  recipient bigint not null,
  random_id integer generated always as identity (start with 1300000000),
  reply jsonb,
  received_at timestamptz not null default now(),
  primary key(group_id,event_key)
);
alter table pd_admin_read_private.complaint_vk_community enable row level security;
alter table pd_admin_read_private.complaint_vk_codes enable row level security;
alter table pd_admin_read_private.complaint_vk_events enable row level security;
revoke all on pd_admin_read_private.complaint_vk_community,pd_admin_read_private.complaint_vk_codes,
  pd_admin_read_private.complaint_vk_events from public,anon,authenticated;
alter table pd_admin_read_private.complaint_vk_settings add column callback_group_id bigint;
alter table pd_admin_read_private.complaint_vk_outbox add column callback_group_id bigint;

create function pd_admin_read_private.complaint_vk_config(p_token text,p_group bigint,p_confirmation text,p_key text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  viewer jsonb:=pd_admin_read_private.read(p_token,'me',null)->'user';
  saved pd_admin_read_private.complaint_vk_community%rowtype;
  new_key_id uuid;
begin
  if not pd_admin_read_private.gathering_manager(viewer) then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  if p_group is not null then
    perform pg_advisory_xact_lock(hashtext('complaint-vk-community'));
    select * into saved from pd_admin_read_private.complaint_vk_community where singleton for update;
    if p_group not between 1 and 999999999999999
      or coalesce(p_confirmation,'') !~ '^[A-Za-z0-9_-]{4,128}$'
      or (p_key is not null and (length(p_key) not between 16 and 512 or p_key !~ '^[A-Za-z0-9_.-]+$'))
      or ((saved.key_id is null or saved.group_id<>p_group) and p_key is null) then
      raise sqlstate 'PT400' using message='Проверьте ID группы, строку подтверждения и ключ сообщества';
    end if;
    new_key_id:=saved.key_id;
    if p_key is not null then
      if new_key_id is null then
        new_key_id:=vault.create_secret(p_key,'pd-complaint-callback-vk-community');
      else
        perform vault.update_secret(new_key_id,p_key);
      end if;
    end if;
    insert into pd_admin_read_private.complaint_vk_community(group_id,secret,confirmation,key_id)
    values(p_group,encode(extensions.gen_random_bytes(24),'hex'),p_confirmation,new_key_id)
    on conflict(singleton) do update set group_id=excluded.group_id,
      secret=case when complaint_vk_community.group_id=excluded.group_id then complaint_vk_community.secret else excluded.secret end,
      confirmation=excluded.confirmation,key_id=excluded.key_id,
      verified_at=case when complaint_vk_community.group_id=excluded.group_id
        and complaint_vk_community.confirmation=excluded.confirmation then complaint_vk_community.verified_at end;
  end if;
  select * into saved from pd_admin_read_private.complaint_vk_community where singleton;
  return jsonb_build_object('group_id',saved.group_id,'confirmation',saved.confirmation,
    'secret',saved.secret,'has_key',saved.key_id is not null,'verified_at',saved.verified_at);
end;
$$;

create function public.pd_complaint_vk_config(p_token text,p_group bigint default null,p_confirmation text default null,p_key text default null)
returns jsonb language sql security invoker set search_path='' as $$
 select pd_admin_read_private.complaint_vk_config(p_token,p_group,p_confirmation,p_key)
$$;
revoke execute on function public.pd_complaint_vk_config(text,bigint,text,text),
 pd_admin_read_private.complaint_vk_config(text,bigint,text,text) from public;
grant execute on function public.pd_complaint_vk_config(text,bigint,text,text),
 pd_admin_read_private.complaint_vk_config(text,bigint,text,text) to anon,authenticated;

create or replace function pd_admin_read_private.complaint_vk(p_token text,p_action text,p_code text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  profile jsonb:=pd_admin_read_private.read(p_token,'me',null)->'user';
  viewer text:=profile->>'login';
  nickname text;
  community pd_admin_read_private.complaint_vk_community%rowtype;
  saved pd_admin_read_private.complaint_vk_settings%rowtype;
  deadline timestamptz;
  code text;
begin
  select * into community from pd_admin_read_private.complaint_vk_community where singleton;
  select nullif(btrim(w.nickname),'') into nickname from public.ws_profiles w
    where lower(w.login)=viewer order by (w.login=viewer) desc,w.login limit 1;
  if p_action='disconnect' then
    perform pg_advisory_xact_lock(hashtext('complaint-vk-link'),hashtext(viewer));
    delete from pd_admin_read_private.complaint_vk_codes where login=viewer;
    update pd_admin_read_private.complaint_vk_settings set confirmed=false where login=viewer;
    delete from pd_admin_read_private.complaint_vk_outbox where login=viewer;
  elsif p_action='request' then
    if community.verified_at is null then raise sqlstate 'PT409' using message='Группа VK ещё не подключена'; end if;
    if nickname is null then
      raise sqlstate 'PT400' using message='Для подключения нужен игровой ник';
    end if;
    perform pg_advisory_xact_lock(hashtext('complaint-vk-link'),hashtext(viewer));
    if exists(select 1 from pd_admin_read_private.complaint_vk_settings where login=viewer and confirmed
      and callback_group_id=community.group_id) then raise sqlstate 'PT409' using message='Уведомления уже подключены'; end if;
    if exists(select 1 from pd_admin_read_private.complaint_vk_codes where login=viewer and group_id=community.group_id
      and expires_at>clock_timestamp()+interval '57 seconds') then
      raise sqlstate 'PT429' using message='Новый код можно сгенерировать через несколько секунд';
    end if;
    code:='PD-'||upper(encode(extensions.gen_random_bytes(6),'hex'));
    deadline:=clock_timestamp()+interval '60 seconds';
    insert into pd_admin_read_private.complaint_vk_codes(login,code_hash,group_id,expires_at)
    values(viewer,extensions.digest(code,'sha256'),community.group_id,deadline)
    on conflict(login) do update set code_hash=excluded.code_hash,group_id=excluded.group_id,expires_at=excluded.expires_at;
  elsif p_action is distinct from 'status' then
    raise sqlstate 'PT400' using message='Неизвестное действие';
  end if;
  select * into saved from pd_admin_read_private.complaint_vk_settings where login=viewer;
  select expires_at into deadline from pd_admin_read_private.complaint_vk_codes where login=viewer
    and group_id=community.group_id and expires_at>clock_timestamp();
  return jsonb_build_object('configured',community.verified_at is not null,
    'enabled',coalesce(saved.confirmed and saved.callback_group_id=community.group_id,false),
    'nickname',nickname,'expires_at',deadline,'server_time',clock_timestamp(),'code',code);
end;
$$;

create function public.pd_complaint_vk_event(p_group bigint,p_secret text,p_type text,p_event_key text,p_recipient bigint,p_text text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  community pd_admin_read_private.complaint_vk_community%rowtype;
  prior pd_admin_read_private.complaint_vk_events%rowtype;
  viewer text;
  nickname text;
  code_digest bytea;
  v_reply jsonb;
begin
  select * into community from pd_admin_read_private.complaint_vk_community
  where singleton and group_id=p_group and secret=p_secret;
  if not found then return null; end if;
  if p_type='confirmation' then
    if community.verified_at is null then
      update pd_admin_read_private.complaint_vk_community set verified_at=clock_timestamp()
      where singleton and group_id=p_group and secret=p_secret and verified_at is null;
    end if;
    return jsonb_build_object('confirmation',community.confirmation);
  end if;
  if p_type<>'message_new' or community.verified_at is null or p_recipient is null then return '{}'::jsonb; end if;
  if p_recipient not between 1 and 1999999999 or coalesce(p_event_key,'') !~ '^[A-Za-z0-9:_-]{1,120}$'
    or not (lower(p_text)='+увед' or upper(p_text) ~ '^PD-[A-F0-9]{12}$') then return '{}'::jsonb; end if;
  insert into pd_admin_read_private.complaint_vk_events(group_id,event_key,recipient)
  values(p_group,p_event_key,p_recipient) on conflict do nothing;
  select * into prior from pd_admin_read_private.complaint_vk_events
    where group_id=p_group and event_key=p_event_key for update;
  if prior.recipient<>p_recipient then return '{}'::jsonb; end if;
  if prior.reply is null then
    if lower(p_text)='+увед' then
      v_reply:=jsonb_build_object('kind','instructions');
    else
      code_digest:=extensions.digest(upper(p_text),'sha256');
      select login into viewer from pd_admin_read_private.complaint_vk_codes
        where group_id=p_group and code_hash=code_digest and expires_at>clock_timestamp();
      v_reply:=jsonb_build_object('kind','expired');
      if viewer is not null then
        perform pg_advisory_xact_lock(hashtext('complaint-vk-link'),hashtext(viewer));
        if exists(select 1 from pd_admin_read_private.complaint_vk_codes where login=viewer and group_id=p_group
          and code_hash=code_digest and expires_at>clock_timestamp()) then
          select nullif(btrim(p.nickname),'') into nickname from public.ws_profiles p
            where lower(p.login)=viewer order by (p.login=viewer) desc,p.login limit 1;
          if nickname is not null then
            begin
              insert into pd_admin_read_private.complaint_vk_settings(login,vk_id,confirmed,callback_group_id)
              values(viewer,p_recipient,true,p_group)
              on conflict(login) do update set vk_id=excluded.vk_id,confirmed=true,callback_group_id=p_group;
              delete from pd_admin_read_private.complaint_vk_codes where login=viewer and code_hash=code_digest;
              v_reply:=jsonb_build_object('kind','linked','login',viewer,'nickname',nickname);
            exception when unique_violation then
              v_reply:=jsonb_build_object('kind','already_linked');
            end;
          end if;
        end if;
      end if;
    end if;
    update pd_admin_read_private.complaint_vk_events e set reply=v_reply
      where e.group_id=p_group and e.event_key=p_event_key;
  else
    v_reply:=prior.reply;
  end if;
  return jsonb_build_object('reply',v_reply,'random_id',prior.random_id,
    'token',(select decrypted_secret from vault.decrypted_secrets where id=community.key_id));
end;
$$;

revoke execute on function public.pd_complaint_vk_event(bigint,text,text,text,bigint,text) from public,anon,authenticated;
grant execute on function public.pd_complaint_vk_event(bigint,text,text,text,bigint,text) to service_role;

create or replace function public.pd_complaint_vk_claim()
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  vk_token text;
  jobs jsonb;
begin
  select v.decrypted_secret into vk_token from pd_admin_read_private.complaint_vk_community c
  join vault.decrypted_secrets v on v.id=c.key_id where c.singleton and c.verified_at is not null;
  if vk_token is null then return jsonb_build_object('jobs','[]'::jsonb); end if;
  delete from pd_admin_read_private.complaint_vk_outbox where expires_at<=now() or attempts>=8;
  with due as (
    select o.id from pd_admin_read_private.complaint_vk_outbox o
    join pd_admin_read_private.complaint_vk_settings s on s.login=o.login and s.vk_id=o.vk_id
    join pd_admin_read_private.complaint_vk_community c on c.singleton and c.verified_at is not null
      and s.callback_group_id=c.group_id and o.callback_group_id=c.group_id
    where o.next_try<=now() and s.confirmed and o.kind='notice'
    order by o.next_try,o.id limit 20 for update of o skip locked
  ), claimed as (
    update pd_admin_read_private.complaint_vk_outbox o set attempts=o.attempts+1,next_try=now()+interval '15 minutes'
    from due where o.id=due.id returning o.id,o.vk_id,o.message,o.attempts
  )
  select jsonb_agg(to_jsonb(claimed)) into jobs from claimed;
  return jsonb_build_object('token',case when jobs is not null then vk_token end,'jobs',coalesce(jobs,'[]'::jsonb));
end;
$$;

create or replace function public.pd_complaint_poll_finish(p_from timestamptz,p_until timestamptz,p_topics jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  checkpoint timestamptz;
  notices integer;
begin
  select checked_through into checkpoint from pd_admin_read_private.complaint_checkpoint where singleton for update;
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
    insert into pd_admin_read_private.complaint_vk_outbox(login,vk_id,kind,message,expires_at,callback_group_id)
    select n.recipient,v.vk_id,'notice',left(n.message||E'\n\n'||(
      select string_agg('Жалоба от '||(c->>'author')||'. '||(c->>'title')||E'\n'||(c->>'url'),E'\n\n')
      from jsonb_array_elements(n.complaints) c),3500),now()+interval '2 days',c.group_id
    from written n join pd_admin_read_private.complaint_vk_settings v on v.login=n.recipient and v.confirmed
    join pd_admin_read_private.complaint_vk_community c on c.singleton and c.verified_at is not null and v.callback_group_id=c.group_id
  )
  select count(*) into notices from written;
  update pd_admin_read_private.complaint_checkpoint set checked_through=p_until where singleton;
  return jsonb_build_object('advanced',true,'notices',notices);
end;
$$;
