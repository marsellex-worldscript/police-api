create table pd_admin_read_private.punishment_audit_log (
  id bigint generated always as identity primary key,
  punishment_id uuid not null,
  action text not null check (action in ('created','updated','paid','cancelled','restored','deleted')),
  actor_login text,
  actor_nickname text,
  nickname text not null,
  department text not null,
  changes jsonb not null,
  created_at timestamptz not null default statement_timestamp()
);
alter table pd_admin_read_private.punishment_audit_log enable row level security;
revoke all on table pd_admin_read_private.punishment_audit_log from public, anon, authenticated;

create function pd_admin_read_private.log_punishment_change()
returns trigger
language plpgsql security definer set search_path=''
as $$
declare
  old_fields jsonb;
  new_fields jsonb;
  fields jsonb;
  operation text;
  account text;
  display_name text;
  context jsonb := coalesce(nullif(current_setting('pd.punishment_audit_context',true),''),'{}')::jsonb;
begin
  if tg_op <> 'INSERT' then old_fields := to_jsonb(old); end if;
  if tg_op <> 'DELETE' then new_fields := to_jsonb(new); end if;

  select jsonb_object_agg(field,jsonb_build_object('before',old_fields->field,'after',new_fields->field))
    into fields
    from unnest(array[
      'department','nickname','account_number','punishment_type','article','reason','evidence_url',
      'issued_by','status','issued_at','paid_at','paid_by','redemption_type',
      'redemption_proof_url','redemption_proof_label','report_url'
    ]) as columns(field)
    where nullif(old_fields->field,'null'::jsonb) is distinct from nullif(new_fields->field,'null'::jsonb);
  if fields is null then return null; end if;

  operation := case
    when tg_op='INSERT' then 'created'
    when tg_op='DELETE' then 'deleted'
    when old.status is distinct from new.status and new.status='paid' then 'paid'
    when old.status is distinct from new.status and new.status='cancelled' then 'cancelled'
    when old.status is distinct from new.status and new.status='active' then 'restored'
    else 'updated'
  end;
  if tg_op='INSERT' then
    account := new.created_by;
  elsif context->>'id'=coalesce(new.id,old.id)::text and context->>'operation'=tg_op then
    account := context->>'actor';
  end if;
  if account is not null then
    select nullif(btrim(p.nickname),'') into display_name
      from public.ws_profiles p where lower(p.login)=lower(account)
      order by (p.login=account) desc, p.login limit 1;
  end if;

  insert into pd_admin_read_private.punishment_audit_log
    (punishment_id,action,actor_login,actor_nickname,nickname,department,changes)
  values (coalesce(new.id,old.id),operation,account,display_name,
    coalesce(new.nickname,old.nickname),coalesce(new.department,old.department),fields);
  return null;
end;
$$;
revoke all on function pd_admin_read_private.log_punishment_change() from public, anon, authenticated;

create trigger pd_punishment_change_history
after insert or update or delete on public.pd_punishments
for each row execute function pd_admin_read_private.log_punishment_change();

CREATE OR REPLACE FUNCTION pd_admin_read_private.update_punishment(p_id uuid, p_actor text, p_version integer, p_patch jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  previous_audit_context text := current_setting('pd.punishment_audit_context',true);
  current_record public.pd_punishments%rowtype;
  replacement public.pd_punishments%rowtype;
  actor public.pd_ws_roles%rowtype;
  author public.pd_ws_roles%rowtype;
  result jsonb;
begin
  select * into actor from public.pd_ws_roles where login=p_actor for share;
  if not found then raise sqlstate 'PT403' using message='Недостаточно прав'; end if;
  select * into current_record from public.pd_punishments where id=p_id for update;
  if not found then raise sqlstate 'PT404' using message='Запись не найдена'; end if;
  if current_record.status<>'active' or current_record.version is distinct from p_version then
    raise sqlstate 'PT409' using message='Закрытая или устаревшая запись';
  end if;
  if current_record.created_role is null then
    select * into author from public.pd_ws_roles where login=lower(btrim(current_record.created_by));
  end if;
  if not pd_admin_read_private.can_manage_punishment(
    current_record,actor.login,actor.role,actor.department,author.role,author.department
  ) then raise sqlstate 'PT403' using message='Недостаточно прав'; end if;

  replacement := jsonb_populate_record(current_record,p_patch);
  perform set_config('pd.punishment_audit_context',
    jsonb_build_object('id',p_id,'actor',actor.login,'operation','UPDATE')::text,true);
  update public.pd_punishments p set
    nickname=replacement.nickname, account_number=replacement.account_number,
    punishment_type=replacement.punishment_type, article=replacement.article, reason=replacement.reason,
    evidence_url=replacement.evidence_url, report_url=replacement.report_url, redemption_type=replacement.redemption_type,
    redemption_proof_url=replacement.redemption_proof_url, redemption_proof_label=replacement.redemption_proof_label,
    status=replacement.status, paid_at=replacement.paid_at, paid_by=replacement.paid_by, updated_by=actor.login
  where id=p_id
  returning to_jsonb(p)-array['created_by','created_role','updated_by'] into result;
  perform set_config('pd.punishment_audit_context',coalesce(previous_audit_context,''),true);
  return result;
end;
$function$;

CREATE OR REPLACE FUNCTION pd_admin_read_private.delete_punishment(p_id uuid, p_actor text, p_version integer)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  previous_audit_context text := current_setting('pd.punishment_audit_context',true);
  actor public.pd_ws_roles%rowtype;
  record public.pd_punishments%rowtype;
begin
  select * into actor from public.pd_ws_roles where login=p_actor for share;
  if not found or actor.role not in ('leader','minister','admin','developer') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  select * into record from public.pd_punishments where id=p_id for update;
  if not found then raise sqlstate 'PT404' using message='Запись не найдена'; end if;
  if actor.role='leader' and actor.department is distinct from record.department then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  if record.version is distinct from p_version then
    raise sqlstate 'PT409' using message='Запись изменилась';
  end if;
  perform set_config('pd.punishment_audit_context',
    jsonb_build_object('id',p_id,'actor',actor.login,'operation','DELETE')::text,true);
  delete from public.pd_punishments where id=p_id;
  perform set_config('pd.punishment_audit_context',coalesce(previous_audit_context,''),true);
end;
$function$;

create function pd_admin_read_private.punishment_audit(p_token text, p_before bigint)
returns jsonb
language plpgsql stable security definer set search_path=''
as $$
declare
  viewer jsonb := pd_admin_read_private.read(p_token,'me',null)->'user';
begin
  if coalesce(viewer->>'login','')='' then
    raise sqlstate 'PT401' using message='Требуется авторизация';
  end if;
  if coalesce(viewer->>'role','') not in ('admin','developer') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;

  return (
    with page as (
      select a.* from pd_admin_read_private.punishment_audit_log a
      where a.id < coalesce(p_before,9223372036854775807)
      order by a.id desc limit 31
    ), visible as (
      select * from page order by id desc limit 30
    )
    select jsonb_build_object(
      'items',coalesce(jsonb_agg(to_jsonb(visible) || jsonb_build_object('id',id::text) order by id desc),'[]'::jsonb),
      'next_before',case when (select count(*) from page)>30 then min(id)::text end
    ) from visible
  );
end;
$$;

create function public.pd_punishment_audit(p_token text, p_before bigint default null)
returns jsonb
language sql stable security invoker set search_path=''
as $$
  select pd_admin_read_private.punishment_audit(p_token,p_before);
$$;

revoke all on function pd_admin_read_private.punishment_audit(text,bigint),
  public.pd_punishment_audit(text,bigint) from public;
grant execute on function pd_admin_read_private.punishment_audit(text,bigint),
  public.pd_punishment_audit(text,bigint) to anon, authenticated;
