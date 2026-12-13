begin;

create or replace function public.pd_ws_change_role(p_actor text,p_target text,p_role text,p_dept text,p_revoke boolean)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  actor text := lower(btrim(p_actor));
  target text := lower(btrim(p_target));
  actor_role text;
  target_row public.pd_ws_roles%rowtype;
  assigned jsonb;
  existing jsonb;
  effective jsonb;
  assignment jsonb;
  requested_role text := p_role;
  requested_dept text := p_dept;
  priority constant text[] := array['developer','admin','minister','leader','senior','swat_commander','fbi_hrt_director'];
  audit_action text;
begin
  -- Serialize grants and revocations across accounts to protect the last developer.
  perform pg_catalog.pg_advisory_xact_lock(390018201);
  select role into actor_role from public.pd_ws_roles where login=actor for share;
  if actor=target or actor_role is null or actor_role not in ('developer','admin','minister') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  select * into target_row from public.pd_ws_roles where login=target for update;
  assigned := pd_admin_read_private.role_list(target_row.roles,target_row.role,target_row.department);
  if p_revoke and requested_role is null then
    if jsonb_array_length(assigned)=0 then return jsonb_build_object('changed',false); end if;
    if jsonb_array_length(assigned)>1 then raise sqlstate 'PT400' using message='Выберите роль для снятия'; end if;
    requested_role := assigned->0->>'role';
    requested_dept := assigned->0->>'department';
  end if;
  if not coalesce(requested_role=any(priority),false)
    or not coalesce(case when requested_role in ('leader','senior')
      then requested_dept in ('LSPD','SFPD','LVPD') else requested_dept='ALL' end,false) then
    raise sqlstate 'PT400' using message='Некорректная роль или департамент';
  end if;
  if p_revoke is not true and actor_role='admin' and requested_role not in (
    'leader','senior','swat_commander','fbi_hrt_director'
  ) then raise sqlstate 'PT403' using message='Недостаточно прав'; end if;
  if actor_role='minister' and (
    requested_role not in ('leader','senior')
    or target_row.role in ('developer','admin','minister','swat_commander','fbi_hrt_director')
  ) then raise sqlstate 'PT403' using message='Недостаточно прав'; end if;

  select entry into existing from jsonb_array_elements(assigned) as items(entry)
    where entry->>'role'=requested_role;
  assignment := jsonb_build_object('role',requested_role,'department',requested_dept);

  if p_revoke then
    if existing is distinct from assignment then
      raise sqlstate 'PT409' using message='Роль уже снята или изменилась';
    end if;
    if requested_role='developer' and not exists (
      select 1 from public.pd_ws_roles where role='developer' and login<>target
    ) then raise sqlstate 'PT409' using message='Нельзя снять роль последнего разработчика'; end if;
    select coalesce(jsonb_agg(entry order by position),'[]'::jsonb) into assigned
      from jsonb_array_elements(assigned) with ordinality as items(entry,position)
      where entry->>'role'<>requested_role;
    audit_action := 'revoke';
  else
    if not exists(select 1 from public.ws_profiles where lower(login)=target and password_hash is not null) then
      raise sqlstate 'PT404' using message='Пользователь не найден';
    end if;
    if existing=assignment then return jsonb_build_object('changed',false,'roles',assigned); end if;
    if existing is null then
      assigned := assigned || jsonb_build_array(assignment);
      audit_action := 'grant';
    else
      select jsonb_agg(case when entry->>'role'=requested_role then assignment else entry end order by position)
        into assigned from jsonb_array_elements(assigned) with ordinality as items(entry,position);
      audit_action := 'change';
    end if;
  end if;

  -- The scalar role remains the source for existing authorization rules.
  select entry into effective from jsonb_array_elements(assigned) as items(entry)
    order by array_position(priority,entry->>'role') limit 1;
  if effective is null then
    delete from public.pd_ws_roles where login=target;
  else
    insert into public.pd_ws_roles(login,role,department,roles,assigned_by)
    values(target,effective->>'role',effective->>'department',assigned,actor)
    on conflict(login) do update set role=excluded.role, department=excluded.department, roles=excluded.roles,
      assigned_by=excluded.assigned_by, assigned_at=now();
  end if;
  insert into public.pd_ws_role_events(actor_login,target_login,action,role,department)
    values(actor,target,audit_action,requested_role,requested_dept);
  return jsonb_build_object('changed',true,'roles',assigned);
end
$$;

commit;
