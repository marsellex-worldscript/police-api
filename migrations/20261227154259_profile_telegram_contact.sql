ALTER TABLE public.pd_portal_user_links ADD COLUMN telegram_username text;

CREATE OR REPLACE FUNCTION public.pd_save_profile_details(p_token text, p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  actor text := pd_admin_read_private.read(p_token,'me',NULL)#>>'{user,login}';
  account text := btrim(p_data->>'account_number');
  dept text := p_data->>'department';
  bank text := btrim(p_data->>'bank_account');
  discord_name text := btrim(p_data->>'discord');
  forum text := btrim(coalesce(p_data->>'forum_url',''));
  telegram text := btrim(p_data->>'telegram');
  vk text := btrim(coalesce(p_data->>'vk_url',''));
BEGIN
  IF nullif(actor,'') IS NULL THEN RAISE sqlstate 'PT401' USING message='Войдите в профиль'; END IF;
  IF account IS NULL OR account !~ '^[1-9][0-9]{0,15}$'
    OR dept IS NULL OR dept NOT IN ('LSPD','SFPD','LVPD')
    OR bank IS NULL OR bank !~ '^[0-9]{0,20}$'
    OR discord_name IS NULL OR length(discord_name)>100 THEN
    RAISE sqlstate 'PT400' USING message='Проверьте номер аккаунта, департамент и реквизиты';
  END IF;
  IF vk<>'' AND vk !~* '^https://vk[.]ru/[a-z0-9_][a-z0-9_.]{0,63}/?$' THEN
    RAISE sqlstate 'PT400' USING message='Укажите ссылку VK, например https://vk.ru/marsellex';
  END IF;
  IF forum<>'' AND (length(forum)>1500 OR forum !~* '^https://[^/@?#[:space:]]+([/?#][^[:space:]]*)?$') THEN
    RAISE sqlstate 'PT400' USING message='Укажите HTTPS-ссылку на форум';
  END IF;
  IF telegram IS NOT NULL AND telegram<>'' THEN
    telegram:=regexp_replace(telegram,'^(https://(t[.]me|telegram[.]me)/|@)','','i');
    telegram:=rtrim(telegram,'/');
    IF telegram !~* '^[a-z][a-z0-9_]{2,31}$' THEN
      RAISE sqlstate 'PT400' USING message='Укажите имя пользователя Telegram или ссылку t.me';
    END IF;
  END IF;
  INSERT INTO public.pd_portal_user_links(login,account_number,profile_department,profile_bank_account,discord,forum_url,vk_url,telegram_username,updated_by,updated_at)
    VALUES(actor,account,dept,bank,discord_name,forum,rtrim(vk,'/'),telegram,actor,now())
  ON CONFLICT(login) DO UPDATE SET account_number=excluded.account_number,profile_department=excluded.profile_department,
    profile_bank_account=excluded.profile_bank_account,discord=excluded.discord,forum_url=excluded.forum_url,
    telegram_username=CASE WHEN p_data ? 'telegram' THEN excluded.telegram_username ELSE pd_portal_user_links.telegram_username END,
    vk_url=excluded.vk_url,updated_by=excluded.updated_by,updated_at=excluded.updated_at;
  RETURN jsonb_build_object('ok',true);
END;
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
