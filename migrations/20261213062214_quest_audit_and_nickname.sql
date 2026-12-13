begin;
CREATE OR REPLACE FUNCTION public.pd_quest_adjust_balance(p_department text, p_track text, p_nickname text, p_amount numeric, p_reviewer text, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
declare w public.pd_quest_members%rowtype;
begin
 if abs(p_amount)>100000 or p_amount=0 then raise exception 'Invalid amount'; end if;
 select * into w from public.pd_quest_members where department=p_department and track=p_track and lower(nickname)=lower(p_nickname) for update;
 if not found then raise exception 'Member not found'; end if;
 if w.balance+p_amount<0 then raise sqlstate 'PT422' using message='Недостаточно баллов'; end if;
 update public.pd_quest_members set balance=balance+p_amount,updated_at=now() where id=w.id;
 insert into public.pd_quest_ledger(department,track,nickname,amount,description,performed_by)
 values(w.department,w.track,w.nickname,p_amount,left(p_reason,500),p_reviewer);
 return jsonb_build_object('ok',true,'balance',w.balance+p_amount);
end $function$;
CREATE OR REPLACE FUNCTION public.pd_quest_review_request(p_id uuid, p_action text, p_reviewer text, p_note text DEFAULT ''::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
declare r public.pd_quest_requests%rowtype; w public.pd_quest_members%rowtype; delta numeric(12,2);
begin
 if p_action not in ('approved','rejected') then raise exception 'Invalid action'; end if;
 select * into r from public.pd_quest_requests where id=p_id for update;
 if not found or r.status<>'pending' then raise sqlstate 'PT409' using message='Заявка уже обработана или удалена'; end if;
 if p_action='approved' then
   select * into w from public.pd_quest_members where department=r.department and track=r.track and lower(nickname)=lower(r.nickname) for update;
   if not found then raise sqlstate 'PT422' using message='У сотрудника нет баланса в этом департаменте'; end if;
   delta:=case when r.kind='reward' then -abs(r.points) else abs(r.points) end;
   if w.balance+delta<0 then raise sqlstate 'PT422' using message='Недостаточно баллов'; end if;
   update public.pd_quest_members set balance=balance+delta,updated_at=now() where id=w.id;
   insert into public.pd_quest_ledger(request_id,department,track,nickname,amount,description,performed_by)
      values(r.id,r.department,r.track,r.nickname,delta,r.item_title || case when r.item_id in ('senior_14','leader_14') then ' · ' || (case when r.quantity=1 then 100000 else r.quantity end)::text || ' $' else '' end,p_reviewer);
 end if;
 update public.pd_quest_requests set status=p_action,reviewed_by=p_reviewer,review_note=left(coalesce(p_note,''),1000),reviewed_at=now() where id=p_id;
 return jsonb_build_object('ok',true,'status',p_action);
end $function$;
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
$function$
;
create or replace function pd_admin_read_private.portal_login(p_login text, p_password text)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare
  v_login text := lower(btrim(coalesce(p_login, '')));
  v_identifier text := v_login;
  v_attempts integer;
  v_result jsonb;
begin
  if char_length(v_identifier) between 3 and 80 and not exists (
    select 1 from public.ws_profiles where lower(login)=v_identifier
    union all select 1 from pd_admin_read_private.registration_requests where login=v_identifier and status='pending'
  ) then
    select case when count(*)=1 then min(login) end into v_login from (
      select lower(login) login from public.ws_profiles where lower(regexp_replace(btrim(nickname),'[[:space:]_]+','_','g'))=regexp_replace(v_identifier,'[[:space:]_]+','_','g')
      union all select login from pd_admin_read_private.registration_requests where status='pending' and lower(regexp_replace(btrim(nickname),'[[:space:]_]+','_','g'))=regexp_replace(v_identifier,'[[:space:]_]+','_','g')
    ) candidates;
  end if;
  if coalesce(v_login,'') !~ '^[a-z0-9_.-]{3,32}$' or coalesce(char_length(p_password),0) not between 1 and 128 then
    return jsonb_build_object('ok',false,'status',401,'error','Неверный логин или пароль');
  end if;
  if not exists (select 1 from public.ws_profiles where lower(login)=v_login)
    and not exists (select 1 from pd_admin_read_private.registration_requests where login=v_login and status='pending')
  then return jsonb_build_object('ok',false,'status',401,'error','Неверный логин или пароль'); end if;
  -- Returning the outcome commits the attempt counter even when credentials fail.
  insert into pd_admin_read_private.portal_signin_window as w values (
    encode(extensions.digest(v_login,'sha256'),'hex'), now(), 1
  )
  on conflict (login_hash) do update
    set attempts = case when w.window_started < now() - interval '5 minutes' then 1 else least(w.attempts+1,13) end,
        window_started = case when w.window_started < now() - interval '5 minutes' then now() else w.window_started end
  returning attempts into v_attempts;
  if v_attempts > 12 then
    return jsonb_build_object('ok',false,'status',429,'error','Слишком много попыток. Повторите через несколько минут.');
  end if;
  v_result := public.ws_profile_login(v_login,p_password);
  if coalesce(v_result->>'ok','0') <> '1' or coalesce(v_result->>'session_token','') !~ '^[a-f0-9]{64}$' then
    if exists (
      select 1 from pd_admin_read_private.registration_requests
      where login=v_login and status='pending'
        and extensions.crypt(p_password,password_hash)=password_hash
    ) then
      delete from pd_admin_read_private.portal_signin_window
      where login_hash=encode(extensions.digest(v_login,'sha256'),'hex');
      return jsonb_build_object('ok',false,'status',423,'error','Заявка подана, ожидайте рассмотрения руководством.');
    end if;
    return jsonb_build_object('ok',false,'status',401,'error','Неверный логин или пароль');
  end if;
  delete from pd_admin_read_private.portal_signin_window
  where login_hash = encode(extensions.digest(v_login,'sha256'),'hex');
  return jsonb_build_object('ok',true,'session_token',v_result->>'session_token','expires_at',now()+interval '24 hours');
end;
$$;
create or replace function pd_admin_read_private.read_registrations(p_token text,p_status text,p_offset integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  viewer jsonb := pd_admin_read_private.read(p_token,'me',null)->'user';
begin
  if coalesce(viewer->>'role','') not in ('admin','developer','minister') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  if coalesce(p_status,'') not in ('pending','approved','rejected') or p_offset is null or p_offset<0 then
    raise sqlstate 'PT400' using message='Проверьте параметры списка';
  end if;
  return jsonb_build_object('ok',true,'total',(
    select count(*) from pd_admin_read_private.registration_requests q where q.status=p_status
  ),'items',coalesce((
    select jsonb_agg(to_jsonb(r) order by r.created_at desc,r.id) from (
      select q.id,q.login,q.nickname,q.department,q.account_number,q.vk_url,q.status,q.created_at,q.reviewed_at,q.reviewed_by,
        (select p.nickname from public.ws_profiles p where lower(p.login)=lower(q.reviewed_by) limit 1) as reviewer_nickname
      from pd_admin_read_private.registration_requests q where q.status=p_status
      order by q.created_at desc,q.id limit 50 offset p_offset
    ) r
  ),'[]'::jsonb));
end;
$$;

alter table public.pd_quest_ledger add column balance_before numeric, add column balance_after numeric;
create function pd_admin_read_private.quest_ledger_snapshot() returns trigger
language plpgsql set search_path='' as $$
begin
  select m.balance into new.balance_after from public.pd_quest_members m
  where m.department=new.department and m.track=new.track and lower(m.nickname)=lower(new.nickname)
  order by m.id limit 1;
  new.balance_before:=new.balance_after-new.amount;
  return new;
end;
$$;
revoke all on function pd_admin_read_private.quest_ledger_snapshot() from public,anon,authenticated;
grant execute on function pd_admin_read_private.quest_ledger_snapshot() to service_role;
create trigger quest_ledger_snapshot before insert on public.pd_quest_ledger
for each row execute function pd_admin_read_private.quest_ledger_snapshot();
create function pd_admin_read_private.quest_balance_audit(p_token text,p_offset integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare viewer jsonb := pd_admin_read_private.read(p_token,'me',null)->'user';
begin
  if coalesce(viewer->>'role','') not in ('minister','admin','developer') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  return jsonb_build_object('items',coalesce((
    select jsonb_agg(to_jsonb(row) order by row.created_at desc,row.id desc) from (
      select l.*, coalesce(a.nickname,l.performed_by) as actor_nickname,
        coalesce(m.display_nickname,l.nickname) as member_nickname, r.review_note
      from public.pd_quest_ledger l
      left join lateral (select nickname from public.ws_profiles where lower(login)=lower(l.performed_by) limit 1) a on true
      left join lateral (select display_nickname from public.pd_quest_members where department=l.department and track=l.track and lower(nickname)=lower(l.nickname) limit 1) m on true
      left join public.pd_quest_requests r on r.id=l.request_id
      order by l.created_at desc,l.id desc limit 50 offset greatest(coalesce(p_offset,0),0)
    ) row
  ),'[]'::jsonb));
end;
$$;
create function public.pd_quest_balance_audit(p_token text,p_offset integer default 0)
returns jsonb language sql stable security invoker set search_path='' as $$
  select pd_admin_read_private.quest_balance_audit(p_token,p_offset)
$$;
revoke all on function pd_admin_read_private.quest_balance_audit(text,integer),public.pd_quest_balance_audit(text,integer) from public;
grant execute on function pd_admin_read_private.quest_balance_audit(text,integer),public.pd_quest_balance_audit(text,integer) to anon,authenticated,service_role;
create or replace function pd_admin_read_private.site_versions(p_session_token text,p_before bigint)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  result jsonb;
  completed bigint;
  waiting bigint;
begin
  if coalesce(pd_admin_read_private.read(p_session_token,'me',null)#>>'{user,role}','') not in ('admin','developer') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  select count(*) filter(where status='added'), count(*) filter(where status in ('pending','review'))
    into completed,waiting from public.pd_site_versions;
  select coalesce(jsonb_agg(to_jsonb(row_data) order by row_data.record_number desc),'[]'::jsonb) into result
  from (
    select t.id,t.record_number,t.body,t.status,t.created_by,t.version,p.avatar_url,p.avatar_path,p.nickname as author_nickname
    from (
      select id,record_number,body,status,created_by,version from public.pd_site_versions
      where p_before is null or record_number<p_before order by record_number desc limit 21
    ) t
    left join lateral (
      select avatar_url,avatar_path,nickname from public.ws_profiles where lower(login)=t.created_by
      order by login limit 1
    ) p on true
  ) row_data;
  return jsonb_build_object('items',result,'added',completed,'waiting',waiting);
end;
$$;

create function public.pd_registry_author_names(p_logins text[])
returns table(login text,nickname text) language sql stable security definer set search_path='' as $$
 select distinct lower(p.login),p.nickname
 from unnest(p_logins) with ordinality as n(login,position)
 join public.ws_profiles p on lower(p.login)=lower(n.login)
 where n.position<=200 and exists (
   select 1 from public.pd_punishments r where lower(r.issued_by)=lower(p.login)
 )
$$;
revoke all on function public.pd_registry_author_names(text[]) from public;
grant execute on function public.pd_registry_author_names(text[]) to anon,authenticated,service_role;

notify pgrst,'reload schema';

commit;

