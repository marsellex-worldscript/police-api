begin;

create or replace function pd_admin_read_private.site_notice_event()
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
    insert into pd_admin_read_private.site_notices(recipient,message,link)
    values(new.login,'Получена награда боевого пропуска за уровень '||v_level,'battle-pass.html#inventory');
  end if;
  return new;
end;
$$;

create or replace function pd_admin_read_private.public_profile(p_login text,p_nick text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  player public.ws_profiles%rowtype;
  links public.pd_portal_user_links%rowtype;
  owner_login text;
  lookup_nick text := lower(regexp_replace(btrim(coalesce(p_nick,'')),'[[:space:]_]+',' ','g'));
  unique_nick boolean;
  avatar_root constant text := 'https://pbwgvyhchpzmgqjyqxzv.supabase.co/storage/v1/object/public/ws-avatars/';
  avatar text;
begin
  if p_login is not null and lower(p_login) ~ '^[a-z0-9_.-]{3,32}$' then
    select p.* into player from public.ws_profiles p where lower(p.login)=lower(p_login) limit 1;
  elsif char_length(lookup_nick) between 3 and 80 then
    select p.* into player from public.ws_profiles p
    where lower(regexp_replace(btrim(p.nickname),'[[:space:]_]+',' ','g'))=lookup_nick
      and 1=(select count(*) from public.ws_profiles w
        where lower(regexp_replace(btrim(w.nickname),'[[:space:]_]+',' ','g'))=lookup_nick);
  end if;
  owner_login:=lower(player.login);
  if nullif(owner_login,'') is null or exists (
    select 1 from pd_admin_read_private.profile_archive a where a.login=owner_login and a.archived
  ) then raise sqlstate 'PT404' using message='Профиль не найден'; end if;
  lookup_nick:=lower(regexp_replace(btrim(player.nickname),'[[:space:]_]+',' ','g'));
  select count(*)=1 into unique_nick from public.ws_profiles w
  where lower(regexp_replace(btrim(w.nickname),'[[:space:]_]+',' ','g'))=lookup_nick;
  select * into links from public.pd_portal_user_links where login=owner_login;
  avatar:=case
    when btrim(player.avatar_path) ~ '^[a-zA-Z0-9_.-]+(/[a-zA-Z0-9_.-]+)*$' and strpos(player.avatar_path,'..')=0
      then avatar_root||btrim(player.avatar_path)
    when starts_with(player.avatar_url,avatar_root) then player.avatar_url
  end;
  return jsonb_build_object('ok',true,'profile',jsonb_build_object(
    'nickname',player.nickname,'department',coalesce(nullif(links.profile_department,''),player.department),
    'created_at',player.created_at,'avatar_url',avatar,
    'vk_url',links.vk_url,'forum_url',links.forum_url,
    'bp_level',(select least(s.max_level,1+coalesce(p.xp,0)/nullif(s.xp_per_level,0))
      from public.pd_bp_seasons s left join public.pd_bp_progress p on p.season_id=s.id and p.login=owner_login
      where now()>=s.starts_at and now()<s.ends_at order by s.starts_at desc limit 1)
  ),'metrics',(
    select jsonb_build_object('jail',count(*) filter(where action_type='JAIL'),
      'thefts',count(*) filter(where action_type in ('UGON0','UGON1','UGON2')),
      'liquidations',count(*) filter(where action_type='LIQUIDATION'),'fines',count(*) filter(where action_type='FINE'))
    from public.ws_earnings where login=owner_login and cancelled_at is null
  ),'rewards',coalesce((
    select jsonb_agg(to_jsonb(r) order by r.created_at desc) from (
      select q.item_title as title,coalesce(q.reviewed_at,q.created_at) as created_at
      from public.pd_quest_requests q where q.requested_by=owner_login and q.kind='reward' and q.status='approved'
      union all
      select coalesce(r.title,'Награда боевого пропуска · уровень '||r.level),c.claimed_at from public.pd_bp_claims c
      join public.pd_bp_rewards r on r.id=c.reward_id where c.login=owner_login and r.coins>0
      union all
      select coalesce(b.prize->>'name','Награда'),b.created_at from public.pd_bonus_rewards b
      where b.login=owner_login and b.status='issued'
      order by created_at desc limit 30
    ) r
  ),'[]'::jsonb),'punishments',coalesce((
    select jsonb_agg(to_jsonb(r) order by r.issued_at desc) from (
      select p.department,p.punishment_type,p.article,p.issued_at
      from public.pd_punishments p where p.status='active' and unique_nick
        and lower(regexp_replace(btrim(p.nickname),'[[:space:]_]+',' ','g'))=lookup_nick
      order by p.issued_at desc limit 30
    ) r
  ),'[]'::jsonb));
end;
$$;

commit;
