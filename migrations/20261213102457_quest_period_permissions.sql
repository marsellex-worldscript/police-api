begin;
create function pd_admin_read_private.quest_record_work_period(p_id uuid,p_member uuid,p_start date,p_end date,p_amount numeric,p_reason text,p_actor text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare result jsonb;
begin
  if p_end is null or p_end<p_start or p_end>(now() at time zone 'Europe/Moscow')::date then
    raise sqlstate 'PT400';
  end if;
  result:=public.pd_quest_record_chief_work(p_id,p_member,p_start,p_amount,p_reason,p_actor);
  update public.pd_quest_chief_work set period_end=p_end where id=p_id and (period_end is null or period_end=p_end);
  if not found then raise sqlstate 'PT409'; end if;
  return result;
end;
$$;
revoke all on function pd_admin_read_private.quest_record_work_period(uuid,uuid,date,date,numeric,text,text) from public,anon,authenticated;
grant execute on function pd_admin_read_private.quest_record_work_period(uuid,uuid,date,date,numeric,text,text) to service_role;
create or replace function public.pd_quest_record_work_period(p_id uuid,p_member uuid,p_start date,p_end date,p_amount numeric,p_reason text,p_actor text)
returns jsonb language sql security invoker set search_path='' as $$
  select pd_admin_read_private.quest_record_work_period(p_id,p_member,p_start,p_end,p_amount,p_reason,p_actor)
$$;
revoke update(period_end) on public.pd_quest_chief_work from service_role;
notify pgrst,'reload schema';
commit;
