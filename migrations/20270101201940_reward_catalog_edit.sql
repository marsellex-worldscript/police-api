create function pd_admin_read_private.save_quest_reward(
  p_token text,p_id text,p_title text,p_cost numeric,p_conditions text
)
returns jsonb language plpgsql security definer set search_path=''
as $$
declare
  viewer jsonb := pd_admin_read_private.read(p_token,'me',null)->'user';
  saved_id text;
begin
  if coalesce(viewer->>'role','') not in ('minister','admin','developer') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  if coalesce(p_id,'') !~ '^[a-z0-9_-]{2,80}$'
     or coalesce(char_length(btrim(p_title)),0) not between 1 and 160
     or char_length(btrim(coalesce(p_conditions,'')))>1400
     or (p_cost is not null and (p_cost not between 0 and 1000000 or p_cost<>round(p_cost,2))) then
    raise sqlstate 'PT400' using message='Проверьте название, стоимость и условия обмена';
  end if;
  update public.pd_quest_rewards r
  set title=btrim(p_title),cost=p_cost,conditions=btrim(coalesce(p_conditions,'')),
      cost_label=case when r.cost is distinct from p_cost then null else r.cost_label end
  where r.id=p_id and r.active
  returning r.id into saved_id;
  if saved_id is null then raise sqlstate 'PT404' using message='Пункт обмена не найден'; end if;
  return jsonb_build_object('ok',true);
end;
$$;

create function public.pd_save_quest_reward(
  p_token text,p_id text,p_title text,p_cost numeric,p_conditions text
)
returns jsonb language sql security invoker set search_path=''
as $$
  select pd_admin_read_private.save_quest_reward(p_token,p_id,p_title,p_cost,p_conditions)
$$;
revoke all on function public.pd_save_quest_reward(text,text,text,numeric,text),
  pd_admin_read_private.save_quest_reward(text,text,text,numeric,text) from public,anon,authenticated;
grant execute on function public.pd_save_quest_reward(text,text,text,numeric,text),
  pd_admin_read_private.save_quest_reward(text,text,text,numeric,text) to anon,authenticated;
