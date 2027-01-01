CREATE OR REPLACE FUNCTION public.pd_quest_mark_exchange_thawed(p_id bigint, p_actor text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare h public.pd_quest_legacy_history%rowtype;
        actor public.pd_ws_roles%rowtype;
begin
  select * into actor from public.pd_ws_roles where login=p_actor for share;
  if not found then raise sqlstate 'PT403' using message='Недостаточно прав'; end if;
  select * into h from public.pd_quest_legacy_history where id=p_id for update;
  if not found then raise sqlstate 'PT404' using message='Операция не найдена'; end if;
  if not coalesce((h.source_sheet='ИСТОРИЯ ОБМЕНА ШЕФОВ' and actor.role in ('minister','admin','developer')) or
       (h.source_sheet='ИСТОРИЯ ОБМЕНА СС' and (actor.role in ('minister','admin','developer') or
        (actor.role='leader' and actor.department=h.department))),false) then
    raise sqlstate 'PT403' using message='Нет доступа к этой записи';
  end if;
  if coalesce(h.description,'') !~* 'замороз' or h.description ~* 'размороз' then
    raise sqlstate 'PT400' using message='Запись не относится к заморозке';
  end if;
  if lower(coalesce(h.source_data->'values'->>7,'')) in ('true','да','1') then
    return jsonb_build_object('ok',true);
  end if;
  if exists(select 1 from public.pd_quest_leader_frozen where source_history_id=h.id::text) then
    raise sqlstate 'PT409' using message='Эта заморозка проводится через реестр замороженных баллов';
  end if;
  if jsonb_typeof(h.source_data->'values') is distinct from 'array' or jsonb_array_length(h.source_data->'values')<7 then
    raise sqlstate 'PT409' using message='Проверьте исходную запись';
  end if;
  update public.pd_quest_legacy_history
    set source_data=jsonb_set(h.source_data,'{values,7}','true'::jsonb,true)
        || jsonb_build_object('thaw_marked_by',p_actor,'thaw_marked_at',now())
  where id=h.id;
  return jsonb_build_object('ok',true);
end;
$function$;
revoke all on function public.pd_quest_mark_exchange_thawed(bigint,text) from public,anon,authenticated;
grant execute on function public.pd_quest_mark_exchange_thawed(bigint,text) to service_role;

CREATE OR REPLACE FUNCTION pd_admin_read_private.bonus(p_token text, p_view text, p_status text, p_before bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  account jsonb;
  owner_login text;
  config public.pd_case_settings%rowtype;
  today date := (now() at time zone 'Europe/Moscow')::date;
  rows jsonb;
begin
  if p_view in ('cases','config','scratch') then
    select * into config from public.pd_case_settings where id=1;
    if p_view in ('cases','scratch') then
      owner_login:=pd_admin_read_private.require_section(p_token,'bonuses')->>'login';
      if p_view='scratch' then
        return jsonb_build_object('ready',exists(select from public.pd_range_prizes where uses_scratch),
          'opened',exists(select from public.pd_scratch_openings where login=owner_login and opened_on=today));
      end if;
      return jsonb_build_object('ready',pd_admin_read_private.case_catalog_ready(config.cases),
        'opened',exists(select from public.pd_case_openings where login=owner_login and opened_on=today),
        'next_at',((today+1)::timestamp at time zone 'Europe/Moscow'));
    end if;
  end if;
  account := pd_admin_read_private.read(p_token,'me',null)->'user';
  owner_login := account->>'login';
  if (p_view='admin' and coalesce(account->>'role','') not in ('minister','admin','developer'))
    or (p_view in ('config','catalog') and coalesce(account->>'role','') not in ('admin','developer')) then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  if p_view='config' then
    return jsonb_build_object('version',config.version,'cases',(select jsonb_agg(c-'prizes' order by n)
      from jsonb_array_elements(config.cases) with ordinality t(c,n)));
  end if;
  if p_view='catalog' then
    select jsonb_agg(to_jsonb(p)-'updated_at'-'updated_by' order by p.sort_order,p.id) into rows
      from (select * from public.pd_range_prizes order by sort_order,id offset greatest(p_before,0) limit 31) p;
    return jsonb_build_object('items',coalesce(rows,'[]'::jsonb));
  end if;
  if p_view='notices' then
    select jsonb_agg(to_jsonb(n) order by n.id desc) into rows
      from (select id,reward_id,status,created_at from public.pd_bonus_notices where login=owner_login and not seen order by id desc limit 25) n;
    return jsonb_build_object('items',coalesce(rows,'[]'::jsonb));
  end if;
  if p_view not in ('admin','mine') or p_view is null then raise sqlstate 'PT400' using message='Неизвестный раздел'; end if;
  select jsonb_agg(to_jsonb(r) order by r.id desc) into rows from (
    select id,login,source,case_key,prize,status,version,created_at from public.pd_bonus_rewards
    where (p_view='admin' or login=owner_login) and (p_status is null or status=p_status)
      and (p_before is null or id<p_before) order by id desc limit 21
  ) r;
  return jsonb_build_object('items',coalesce(rows,'[]'::jsonb),
    'case_count',case when p_view='mine' then (select count(*) from public.pd_case_openings where login=owner_login) end);
end;
$function$;

create function pd_admin_read_private.set_bonus_queue_status(p_token text,p_id bigint,p_version integer,p_status text)
returns jsonb
language plpgsql security definer set search_path=''
as $$
declare
  account jsonb := pd_admin_read_private.read(p_token,'me',null)->'user';
begin
  if coalesce(account->>'role','') not in ('minister','admin','developer') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  if coalesce(p_id,0)<1 or coalesce(p_version,0)<1 or coalesce(p_status,'') not in ('pending','issued','void') then
    raise sqlstate 'PT400' using message='Некорректный статус приза';
  end if;
  return jsonb_build_object('ok',true,'result',public.pd_bonus_status(p_id,p_version,p_status,account->>'login'));
end;
$$;

create function public.pd_set_bonus_queue_status(p_token text,p_id bigint,p_version integer,p_status text)
returns jsonb language sql security invoker set search_path=''
as $$ select pd_admin_read_private.set_bonus_queue_status(p_token,p_id,p_version,p_status) $$;
revoke all on function public.pd_set_bonus_queue_status(text,bigint,integer,text),
  pd_admin_read_private.set_bonus_queue_status(text,bigint,integer,text) from public,anon,authenticated;
grant execute on function public.pd_set_bonus_queue_status(text,bigint,integer,text),
  pd_admin_read_private.set_bonus_queue_status(text,bigint,integer,text) to anon,authenticated;
