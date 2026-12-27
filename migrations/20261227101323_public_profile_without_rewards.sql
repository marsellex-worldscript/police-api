CREATE OR REPLACE FUNCTION pd_admin_read_private.public_profile(p_login text, p_nick text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  player public.ws_profiles%rowtype;
  links public.pd_portal_user_links%rowtype;
  owner_login text;
  assignment public.pd_ws_roles%rowtype;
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
  select * into assignment from public.pd_ws_roles where login=owner_login;
  avatar:=case
    when btrim(player.avatar_path) ~ '^[a-zA-Z0-9_.-]+(/[a-zA-Z0-9_.-]+)*$' and strpos(player.avatar_path,'..')=0
      then avatar_root||btrim(player.avatar_path)
    when starts_with(player.avatar_url,avatar_root) then player.avatar_url
  end;
  return jsonb_build_object('ok',true,'profile',jsonb_build_object(
    'login',owner_login,'role',coalesce(assignment.role,'user'),
    'role_department',assignment.department,
    'roles',pd_admin_read_private.role_list(assignment.roles,assignment.role,assignment.department),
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
  ),'rewards','[]'::jsonb,'punishments',coalesce((
    select jsonb_agg(to_jsonb(r) order by r.issued_at desc) from (
      select p.department,p.punishment_type,p.article,p.issued_at
      from public.pd_punishments p where p.status='active' and unique_nick
        and lower(regexp_replace(btrim(p.nickname),'[[:space:]_]+',' ','g'))=lookup_nick
      order by p.issued_at desc limit 30
    ) r
  ),'[]'::jsonb));
end;
$function$
;
