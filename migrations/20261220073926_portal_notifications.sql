begin;

alter table public.pd_news_posts add column published_by text;
grant insert(published_by) on public.pd_news_posts to service_role;

create table pd_admin_read_private.site_notices(
  id bigint generated always as identity primary key,
  recipient text,
  actor text,
  message text not null,
  link text not null,
  created_at timestamptz not null default now()
);
create index site_notices_recipient_time on pd_admin_read_private.site_notices(recipient,created_at desc,id desc);
create table pd_admin_read_private.site_notice_reads(
  login text not null,
  notice_id bigint references pd_admin_read_private.site_notices(id) on delete cascade,
  primary key(login,notice_id)
);

create function pd_admin_read_private.site_notice_event()
returns trigger language plpgsql security definer set search_path='' as $$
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
      values(v_recipient,new.created_by,'На вас внесено наказание: '||new.punishment_type,'reestr.html');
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
    insert into pd_admin_read_private.site_notices(recipient,message,link)
    values(new.login,'Получена награда боевого пропуска за уровень '||v_level,'battle-pass.html#inventory');
  end if;
  return new;
end;
$$;
revoke all on function pd_admin_read_private.site_notice_event() from public,anon,authenticated;
create trigger site_notice_news after insert on public.pd_news_posts for each row execute function pd_admin_read_private.site_notice_event();
create trigger site_notice_punishment after insert on public.pd_punishments for each row execute function pd_admin_read_private.site_notice_event();
create trigger site_notice_exchange after insert on public.pd_quest_requests for each row execute function pd_admin_read_private.site_notice_event();
create trigger site_notice_bp_claim after insert on public.pd_bp_claims for each row execute function pd_admin_read_private.site_notice_event();

create function pd_admin_read_private.site_notice_list(p_token text)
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
      'message',n.message,'link',n.link,'created_at',n.created_at) order by n.created_at desc,n.id desc)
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
  ),'[]'::jsonb));
end;
$$;
create function pd_admin_read_private.site_notice_seen(p_token text,p_ids text[])
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  viewer text := pd_admin_read_private.read(p_token,'me',null)->'user'->>'login';
begin
  if coalesce(cardinality(p_ids),0) not between 1 and 40 then
    raise sqlstate 'PT400' using message='Выберите уведомления';
  end if;
  insert into pd_admin_read_private.site_notice_reads(login,notice_id)
  select viewer,s.id from pd_admin_read_private.site_notices s
  where s.id in (select substring(id from 6)::bigint from unnest(p_ids) id where id ~ '^site:[0-9]{1,18}$')
    and (s.recipient=viewer or s.recipient is null)
  on conflict do nothing;
  update public.pd_bonus_notices b set seen=true where b.login=viewer
    and b.id in (select substring(id from 7)::bigint from unnest(p_ids) id where id ~ '^bonus:[0-9]{1,18}$');
  return jsonb_build_object('ok',true);
end;
$$;

create function public.pd_site_notices(p_token text)
returns jsonb language sql stable security invoker set search_path='' as $$
  select pd_admin_read_private.site_notice_list(p_token)
$$;
create function public.pd_site_notice_seen(p_token text,p_ids text[])
returns jsonb language sql security invoker set search_path='' as $$
  select pd_admin_read_private.site_notice_seen(p_token,p_ids)
$$;
revoke all on function pd_admin_read_private.site_notice_list(text),pd_admin_read_private.site_notice_seen(text,text[]),
  public.pd_site_notices(text),public.pd_site_notice_seen(text,text[]) from public;
grant execute on function pd_admin_read_private.site_notice_list(text),pd_admin_read_private.site_notice_seen(text,text[]),
  public.pd_site_notices(text),public.pd_site_notice_seen(text,text[]) to anon,authenticated;

commit;
