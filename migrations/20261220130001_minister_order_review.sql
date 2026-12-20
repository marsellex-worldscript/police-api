begin;

alter table pd_admin_read_private.minister_orders
  add column deleted_at timestamptz, add column deleted_by text;

create or replace function pd_admin_read_private.minister_orders_list(p_token text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare viewer jsonb:=pd_admin_read_private.minister_orders_access(p_token);
begin
  return jsonb_build_object('ok',true,'manage',viewer->>'role' in ('minister','admin','developer'),
    'developer',viewer->>'role'='developer','department',viewer->>'department','now',now(),
    'items',coalesce((select jsonb_agg(
      (to_jsonb(o)-array['created_by','report_by','decision_by','deleted_at','deleted_by']) ||
      jsonb_build_object(
        'author',coalesce(author.nickname,o.created_by),
        'reporter',coalesce(reporter.nickname,o.report_by),
        'reviewer',coalesce(reviewer.nickname,o.decision_by))
      order by o.ends_on desc,o.created_at desc)
      from pd_admin_read_private.minister_orders o
      left join public.ws_profiles author on author.login=o.created_by
      left join public.ws_profiles reporter on reporter.login=o.report_by
      left join public.ws_profiles reviewer on reviewer.login=o.decision_by
      where o.deleted_at is null),'[]'::jsonb));
end;
$$;

create or replace function pd_admin_read_private.minister_orders_write(p_token text,p_action text,p_data jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  viewer jsonb:=pd_admin_read_private.minister_orders_access(p_token);
  actor text:=viewer->>'login';
  developer boolean:=viewer->>'role'='developer';
  manage boolean:=viewer->>'role' in ('minister','admin','developer');
  moscow_day date:=(now() at time zone 'Europe/Moscow')::date;
  entry pd_admin_read_private.minister_orders%rowtype;
  v_id uuid;
  v_title text:=btrim(coalesce(p_data->>'title',''));
  v_description text:=btrim(coalesce(p_data->>'description',''));
  v_department text:=coalesce(p_data->>'department','');
  v_start date;
  v_end date;
  v_state text:=coalesce(p_data->>'state','');
  v_note text:=btrim(coalesce(p_data->>'note',''));
  v_proofs text[];
begin
  if coalesce(p_action,'') not in ('create','edit','report','decide','delete')
    or p_data is null or jsonb_typeof(p_data)<>'object' then
    raise sqlstate 'PT400' using message='Неверные данные поручения';
  end if;
  if p_action='delete' and not developer then
    raise sqlstate 'PT403' using message='Удалять поручения может только разработчик';
  end if;
  if p_action<>'report' and not manage then
    raise sqlstate 'PT403' using message='Менять поручения может только руководство';
  end if;
  if p_action<>'create' then
    if coalesce(p_data->>'id','') !~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' then
      raise sqlstate 'PT400' using message='Откройте поручение заново';
    end if;
    v_id:=(p_data->>'id')::uuid;
    select * into entry from pd_admin_read_private.minister_orders where id=v_id and deleted_at is null for update;
    if not found then raise sqlstate 'PT404' using message='Поручение не найдено'; end if;
    if p_data->>'version' is distinct from entry.version::text then
      raise sqlstate 'PT409' using message='Поручение уже изменилось. Обновите список';
    end if;
  end if;

  if p_action='delete' then
    update pd_admin_read_private.minister_orders
      set deleted_at=now(),deleted_by=actor,version=version+1 where id=v_id;
  elsif p_action in ('create','edit') then
    if char_length(v_title) not between 1 and 160 or char_length(v_description) not between 1 and 7000
      or v_department not in ('LSPD','SFPD','LVPD')
      or coalesce(p_data->>'starts_on','') !~ '^20[0-9]{2}-[0-9]{2}-[0-9]{2}$'
      or coalesce(p_data->>'ends_on','') !~ '^20[0-9]{2}-[0-9]{2}-[0-9]{2}$' then
      raise sqlstate 'PT400' using message='Проверьте название, описание, департамент и сроки';
    end if;
    v_start:=(p_data->>'starts_on')::date;
    v_end:=(p_data->>'ends_on')::date;
    if v_end<v_start then raise sqlstate 'PT400' using message='Окончание должно быть не раньше начала'; end if;
    if p_action='create' then
      insert into pd_admin_read_private.minister_orders(department,title,description,starts_on,ends_on,created_by)
      values(v_department,v_title,v_description,v_start,v_end,actor) returning id into v_id;
    else
      if entry.department<>v_department and (entry.report_at is not null or entry.decision_at is not null) then
        raise sqlstate 'PT409' using message='У поручения уже есть отчёт или решение. Департамент менять нельзя';
      end if;
      update pd_admin_read_private.minister_orders
      set department=v_department,title=v_title,description=v_description,starts_on=v_start,ends_on=v_end,version=version+1
      where id=v_id;
    end if;
  elsif p_action='report' then
    if not developer and (viewer->>'role' is distinct from 'leader' or viewer->>'department' is distinct from entry.department) then
      raise sqlstate 'PT403' using message='Сдать отчёт может лидер этого департамента';
    end if;
    if not developer and (moscow_day not between entry.starts_on and entry.ends_on or entry.state not in ('assigned','failed')) then
      raise sqlstate 'PT409' using message='Сейчас нельзя сдать отчёт по этому поручению';
    end if;
    if jsonb_typeof(p_data->'proofs') is distinct from 'array' or char_length(v_note)>1000 then
      raise sqlstate 'PT400' using message='Проверьте ссылки и комментарий';
    end if;
    select array_agg(btrim(proof)) into v_proofs from jsonb_array_elements_text(p_data->'proofs') proof;
    if coalesce(cardinality(v_proofs),0) not between 1 and 10 or exists (
      select 1 from unnest(v_proofs) proof where proof is null or char_length(proof)>850
        or proof !~ '^https://[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?([/?#][^[:space:]<>"]*)?$'
    ) then raise sqlstate 'PT400' using message='Добавьте от одной до десяти HTTPS-ссылок'; end if;
    update pd_admin_read_private.minister_orders
    set state='review',report_by=actor,report_at=now(),proofs=v_proofs,report_note=v_note,
      decision_by=null,decision_at=null,decision_note='',version=version+1 where id=v_id;
  else
    if v_state not in ('completed','failed','exempt') or char_length(v_note)>1000 then
      raise sqlstate 'PT400' using message='Выберите решение и проверьте комментарий';
    end if;
    update pd_admin_read_private.minister_orders
    set state=v_state,decision_by=actor,decision_at=now(),decision_note=v_note,version=version+1 where id=v_id;
  end if;
  return jsonb_build_object('ok',true,'id',v_id);
exception when invalid_datetime_format or datetime_field_overflow then
  raise sqlstate 'PT400' using message='Проверьте даты поручения';
end;
$$;

commit;
