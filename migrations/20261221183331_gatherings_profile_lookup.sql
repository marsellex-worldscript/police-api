create or replace function pd_admin_read_private.gathering_profile(p_login text)
returns jsonb language sql stable security invoker set search_path='' as $$
  select jsonb_build_object('nickname',coalesce(nullif(btrim(p.nickname),''),p_login),
    'avatar_url',case
      when btrim(p.avatar_path) ~ '^[a-zA-Z0-9_.-]+(/[a-zA-Z0-9_.-]+)*$' and strpos(p.avatar_path,'..')=0
        then 'https://pbwgvyhchpzmgqjyqxzv.supabase.co/storage/v1/object/public/ws-avatars/'||btrim(p.avatar_path)
      when starts_with(p.avatar_url,'https://pbwgvyhchpzmgqjyqxzv.supabase.co/storage/v1/object/public/ws-avatars/')
        and p.avatar_url !~ '[<>[:space:]]' then p.avatar_url end,
    'role',r.role,'role_department',r.department,'roles',r.roles)
  from (select p_login as login) l
  left join lateral (
    select nickname,avatar_path,avatar_url from public.ws_profiles
    where lower(login)=lower(l.login) order by (login=l.login) desc,login limit 1
  ) p on true
  left join public.pd_ws_roles r on r.login=l.login
$$;
create or replace function pd_admin_read_private.site_notice_list(p_token text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  viewer text := pd_admin_read_private.read(p_token,'me',null)->'user'->>'login';
  avatar_root constant text := 'https://pbwgvyhchpzmgqjyqxzv.supabase.co/storage/v1/object/public/ws-avatars/';
begin
  return jsonb_build_object('ok',true,'items',coalesce((
    select jsonb_agg(jsonb_build_object('id',n.id,'nickname',coalesce(g.profile->>'nickname',nullif(p.nickname,''),'Police Department'),
      'avatar_url',case when g.profile is not null then g.profile->>'avatar_url'
        when btrim(p.avatar_path) ~ '^[a-zA-Z0-9_.-]+(/[a-zA-Z0-9_.-]+)*$'
        and strpos(p.avatar_path,'..')=0 then avatar_root||btrim(p.avatar_path)
        when starts_with(p.avatar_url,avatar_root) then p.avatar_url end,
      'message',n.message,'link',n.link,'created_at',n.created_at) ||
      case when n.link like 'gatherings.html?%' then jsonb_build_object('role',g.profile->'role','role_department',g.profile->'role_department','roles',g.profile->'roles')
      else '{}'::jsonb end order by n.created_at desc,n.id desc)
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
    ) n left join public.ws_profiles p on p.login=n.actor and n.link not like 'gatherings.html?%'
    left join lateral (select pd_admin_read_private.gathering_profile(n.actor) as profile
      where n.link like 'gatherings.html?%' and n.actor is not null) g on true
  ),'[]'::jsonb));
end;
$$;
