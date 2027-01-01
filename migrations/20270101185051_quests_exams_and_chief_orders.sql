update public.pd_exams set chapters='[{"count":6},{"count":10,"random":true},{"count":6,"random":true}]', question_limit=22
where slug='captain';

alter table pd_admin_read_private.minister_orders add column chief_nickname text
  check (char_length(chief_nickname) between 1 and 80);

CREATE OR REPLACE FUNCTION pd_admin_read_private.minister_orders_write(p_token text, p_action text, p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  result jsonb:=pd_admin_read_private.minister_orders_write_record(p_token,p_action,p_data-'attachments');
  v_order_id uuid:=(result->>'id')::uuid;
  chief_name text := nullif(btrim(p_data->>'chief_nickname'),'');
  previous_images jsonb;
  attachment jsonb;
  items jsonb:='[]'::jsonb;
  encoded text;
  label text;
  bytes bytea;
begin
  if p_action in ('create','edit') and p_data ? 'chief_nickname' then
    if (p_action='create' and chief_name is null) or char_length(chief_name)>80 then
      raise sqlstate 'PT400' using message='Укажите игровой ник шефа (до 80 символов)';
    end if;
    update pd_admin_read_private.minister_orders set chief_nickname=chief_name where id=v_order_id;
  elsif p_action='create' then
    raise sqlstate 'PT400' using message='Укажите игровой ник шефа';
  end if;
  if p_action in ('create','edit') and p_data ? 'attachments' then
    if jsonb_typeof(p_data->'attachments') is distinct from 'array' then
      raise sqlstate 'PT400' using message='Проверьте изображения поручения';
    end if;
    if jsonb_array_length(p_data->'attachments')>2 then
      select images into previous_images from pd_admin_read_private.minister_order_images where order_id=v_order_id;
      if p_action='create' or previous_images is null or
        jsonb_array_length(p_data->'attachments')>jsonb_array_length(previous_images) or exists (
          select 1 from jsonb_array_elements(p_data->'attachments') a(img)
          where not exists (select 1 from jsonb_array_elements(previous_images) p(img)
            where p.img->>'base64'=a.img->>'base64')
        ) then
        raise sqlstate 'PT400' using message='К поручению можно добавить до двух изображений';
      end if;
    end if;
    for attachment in select value from jsonb_array_elements(p_data->'attachments') loop
      encoded:=attachment->>'base64';
      label:=btrim(coalesce(attachment->>'comment',''));
      if encoded is null or char_length(encoded)>400000 or char_length(encoded)%4<>0
        or encoded !~ '^[A-Za-z0-9+/]+={0,2}$' or char_length(label)>400 then
        raise sqlstate 'PT400' using message='Изображение должно быть до 300 КБ, комментарий — до 400 символов';
      end if;
      bytes:=decode(encoded,'base64');
      if octet_length(bytes)<16 or octet_length(bytes)>300000
        or substring(bytes from 1 for 4)<>decode('52494646','hex')
        or substring(bytes from 9 for 4)<>decode('57454250','hex') then
        raise sqlstate 'PT400' using message='Проверьте формат изображения WebP и размер до 300 КБ';
      end if;
      items:=items || jsonb_build_array(jsonb_build_object('base64',encoded,'comment',label));
    end loop;
    if items='[]'::jsonb then
      delete from pd_admin_read_private.minister_order_images i where i.order_id=v_order_id;
    else
      insert into pd_admin_read_private.minister_order_images as i (order_id,images)
      values (v_order_id,items)
      on conflict on constraint minister_order_images_pkey do update set images=excluded.images;
    end if;
  end if;
  return result;
end;
$function$;

create table pd_admin_read_private.quest_weekly_focus (
  singleton boolean primary key default true check(singleton),
  title text not null check(char_length(title) between 1 and 160),
  description text not null check(char_length(description)<=4000),
  version integer not null default 1
);
alter table pd_admin_read_private.quest_weekly_focus enable row level security;
revoke all on pd_admin_read_private.quest_weekly_focus from public,anon,authenticated;
insert into pd_admin_read_private.quest_weekly_focus(title,description) values ('Фокус недели',
  'Министр может выбрать работу, за которую на этой неделе начисляется больше баллов. Например, массовый патруль может принести 10 баллов вместо 7. Фокус действует только в те недели, когда он объявлен.');

create function pd_admin_read_private.quest_focus(p_token text,p_title text,p_description text,p_version integer)
returns jsonb language plpgsql security definer set search_path=''
as $$
declare
  focus pd_admin_read_private.quest_weekly_focus%rowtype;
begin
  if p_version is not null then
    if coalesce(pd_admin_read_private.read(p_token,'me',null)#>>'{user,role}','') not in ('minister','admin','developer') then
      raise sqlstate 'PT403' using message='Недостаточно прав';
    end if;
    if coalesce(char_length(btrim(p_title)),0) not between 1 and 160 or p_description is null or char_length(btrim(p_description))>4000 then
      raise sqlstate 'PT400' using message='Проверьте заголовок и описание фокуса';
    end if;
    update pd_admin_read_private.quest_weekly_focus set title=btrim(p_title),description=btrim(p_description),version=version+1
      where singleton and version=p_version returning * into focus;
    if not found then raise sqlstate 'PT409' using message='Фокус уже изменился. Обновите страницу'; end if;
  else
    select * into focus from pd_admin_read_private.quest_weekly_focus where singleton;
  end if;
  return to_jsonb(focus)-'singleton';
end;
$$;
create function public.pd_quest_focus(p_token text default null,p_title text default null,p_description text default null,p_version integer default null)
returns jsonb language sql security invoker set search_path=''
as $$ select pd_admin_read_private.quest_focus(p_token,p_title,p_description,p_version) $$;
revoke all on function public.pd_quest_focus(text,text,text,integer),pd_admin_read_private.quest_focus(text,text,text,integer) from public;
grant execute on function public.pd_quest_focus(text,text,text,integer),pd_admin_read_private.quest_focus(text,text,text,integer) to anon,authenticated;

create function pd_admin_read_private.finish_exam_review(p_token text,p_id uuid,p_marks jsonb)
returns jsonb language plpgsql security definer set search_path=''
as $$
declare
  viewer jsonb := pd_admin_read_private.read(p_token,'me',null)->'user';
  attempt public.pd_exam_attempts%rowtype;
  revised jsonb;
  score_count integer;
  manual_count integer;
  outcome text;
begin
  if coalesce(viewer->>'role','') not in ('senior','leader','minister','admin','developer') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  if jsonb_typeof(p_marks) is distinct from 'object' then
    raise sqlstate 'PT400' using message='Отметьте каждый ответ как верный или неверный';
  end if;
  select * into attempt from public.pd_exam_attempts where id=p_id for update;
  if not found then raise sqlstate 'PT404' using message='Результат не найден'; end if;
  if attempt.status<>'pending_review' then raise sqlstate 'PT409' using message='Эта сдача уже проверена'; end if;
  select count(*) into manual_count from jsonb_array_elements(attempt.review) q
    where q->'manual'='true'::jsonb;
  if manual_count=0 or manual_count<>(select count(*) from jsonb_object_keys(p_marks)) or exists (
    select 1 from jsonb_array_elements(attempt.review) q where q->'manual'='true'::jsonb
      and jsonb_typeof(p_marks->(q->>'question_id')) is distinct from 'boolean'
  ) then raise sqlstate 'PT400' using message='Отметьте каждый ответ как верный или неверный'; end if;
  select jsonb_agg(case when q->'manual'='true'::jsonb then q||jsonb_build_object('is_correct',p_marks->(q->>'question_id'),
    'reviewed_by',viewer->>'login','reviewed_at',now()) else q end order by position)
    into revised from jsonb_array_elements(attempt.review) with ordinality as entry(q,position);
  select count(*) into score_count from jsonb_array_elements(revised) q where q->'is_correct'='true'::jsonb;
  outcome := case when score_count*100>=attempt.total*attempt.pass_percent then 'passed' else 'failed' end;
  update public.pd_exam_attempts set review=revised,score=score_count,status=outcome,
    reviewed_by=viewer->>'login',reviewed_at=now() where id=p_id;
  return jsonb_build_object('ok',true,'score',score_count,'total',attempt.total,'status',outcome);
end;
$$;
create function public.pd_finish_exam_review(p_token text,p_id uuid,p_marks jsonb)
returns jsonb language sql security invoker set search_path=''
as $$ select pd_admin_read_private.finish_exam_review(p_token,p_id,p_marks) $$;
revoke all on function public.pd_finish_exam_review(text,uuid,jsonb),pd_admin_read_private.finish_exam_review(text,uuid,jsonb) from public;
grant execute on function public.pd_finish_exam_review(text,uuid,jsonb),pd_admin_read_private.finish_exam_review(text,uuid,jsonb) to anon,authenticated;

CREATE OR REPLACE FUNCTION pd_admin_read_private.portal_read(p_session_token text, p_resource text, p_filters jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_user jsonb := (pd_admin_read_private.read(p_session_token,'me',null))->'user';
  v_role text := v_user->>'role';
  v_login text := v_user->>'login';
  v_nick text := v_user->>'nickname';
  v_dept text := nullif(v_user->>'department','');
  v_filter text := p_filters->>'department';
  v_track text := case when v_role='leader' then 'leader' else 'senior' end;
  v_admin boolean := coalesce(v_role in ('admin','developer'),false);
  v_manager boolean := coalesce(v_role in ('admin','developer','minister'),false);
  v_leader boolean := coalesce(v_role='leader' and v_dept in ('LSPD','SFPD','LVPD'),false);
  v_items jsonb;
  v_extra jsonb;
  v_exam text := coalesce(p_filters->>'exam_slug','');
  v_status text := coalesce(p_filters->>'status','');
  v_limit integer;
  v_offset integer;
  v_attempt jsonb;
  v_snapshot boolean;
begin
  if v_dept not in ('LSPD','SFPD','LVPD') then v_dept := null; end if;
  if v_filter is not null and v_filter not in ('LSPD','SFPD','LVPD') then v_filter := null; end if;
  case p_resource
  when 'quest-bootstrap' then
    select to_jsonb(m) into v_extra from (
      select id,department,nickname,account_number,track,balance,warnings,proof,note,updated_at
      from public.pd_quest_members
      where v_role in ('senior','leader') and department=v_dept and track=v_track and (site_login=v_login or (site_login is null and pd_admin_read_private.quest_name_key(nickname)=pd_admin_read_private.quest_name_key(v_nick)
        and 1=(select count(*) from public.ws_profiles p where pd_admin_read_private.quest_name_key(p.nickname)=pd_admin_read_private.quest_name_key(v_nick))))
      order by (site_login is not null) desc,id limit 1
    ) m;
    return jsonb_build_object(
      'ok',true,'me',jsonb_build_object('nickname',v_nick,'login',v_login,'role',v_role,'department',v_dept,
        'permissions',case when v_manager then 'all' when v_leader then 'leader' else 'self' end,'track',v_track),
      'member',v_extra,
      'jobs',coalesce((select jsonb_agg(to_jsonb(j) order by j.sort_order) from (
        select id,title,audience,points_min,points_max,calc_type,requirements,daily_limit,weekly_limit,active,sort_order
        from public.pd_quest_catalog where active
      ) j),'[]'::jsonb),
      'rewards',coalesce((select jsonb_agg(to_jsonb(r) order by r.sort_order) from (
        select id,title,audience,cost,conditions,requires_approval,active,sort_order
        from public.pd_quest_rewards where active
      ) r),'[]'::jsonb)
    );
  when 'quest-roster-public' then
    select jsonb_agg(to_jsonb(x) order by x.department,x.track,x.nickname) into v_items from (
      select m.department,m.nickname,m.track,m.balance,coalesce(p.avatar_url,'') as avatar_url
      from (select department,nickname,track,balance from public.pd_quest_members
        where track in ('senior','leader') order by department,track,nickname limit 300) m
      left join lateral (
        select avatar_url from public.ws_profiles p
        where p.nickname=m.nickname and p.avatar_url like 'https://%' limit 1
      ) p on true
    ) x;
  when 'quest-requests' then
    select jsonb_agg(to_jsonb(r) order by r.created_at desc) into v_items from (
      select id,kind,department,track,nickname,requested_by,item_id,item_title,quantity,points,evidence_url,note,status,reviewed_by,review_note,created_at,reviewed_at
      from public.pd_quest_requests
      where (v_manager and (v_filter is null or department=v_filter))
        or (v_leader and department=v_dept and (track='senior' or requested_by=v_login))
        or (not v_manager and not v_leader and requested_by=v_login)
      order by created_at desc limit 120
    ) r;
  when 'quest-history', 'quest-ledger' then
    if not (v_manager or v_leader) and v_dept is null then
      raise sqlstate 'PT403' using message = 'Нет департамента';
    end if;
    if p_resource = 'quest-history' then
      select jsonb_agg(to_jsonb(h) order by h.id desc) into v_items from (
        select id,source_sheet,source_row,track,department,nickname,event_type,before_points,amount,after_points,description,event_date,date_text,needs_review,source_data
        from public.pd_quest_legacy_history
        where (v_manager and (v_filter is null or department=v_filter))
          or (v_leader and department=v_dept and track='senior')
          or (not v_manager and not v_leader and department=v_dept and track=v_track and lower(nickname)=lower(v_nick))
        order by id desc limit 1000
      ) h;
    else
      select jsonb_agg(to_jsonb(l) order by l.created_at desc) into v_items from (
        select id,department,track,nickname,amount,description,performed_by,created_at
        from public.pd_quest_ledger
        where v_manager
          or (v_leader and department=v_dept and track='senior')
          or (not v_manager and not v_leader and department=v_dept and track=v_track and lower(nickname)=lower(v_nick))
        order by created_at desc limit 300
      ) l;
    end if;
  when 'quest-frozen' then
    if not (v_manager or v_leader) then
      raise sqlstate 'PT403' using message = 'Раздел доступен шефам и администрации';
    end if;
    select jsonb_agg(to_jsonb(f) order by f.created_at desc) into v_items from (
      select id,source_history_id,department,nickname,amount,status,created_at,imported_by,thawed_at,thawed_by,
        target_login,balance_before,balance_after
      from public.pd_quest_leader_frozen where v_manager or department=v_dept
      order by created_at desc limit 1000
    ) f;
    if v_admin then
      select jsonb_agg(to_jsonb(h) order by h.id desc) into v_extra from (
        select h.id,h.department,h.nickname,h.description,h.amount,h.before_points,h.after_points,h.event_date,h.date_text,h.needs_review
        from public.pd_quest_legacy_history h
        where h.track='leader' and h.department in ('LSPD','SFPD','LVPD')
          and h.description ilike '%замороз%' and h.description not ilike '%размороз%'
          and lower(coalesce(h.source_data #>> '{values,7}','')) not in ('true','да','1')
          and not exists (select 1 from public.pd_quest_leader_frozen f where f.source_history_id=h.id::text)
        order by h.id desc limit 1000
      ) h;
    end if;
    return jsonb_build_object('ok',true,'items',coalesce(v_items,'[]'::jsonb),'legacy',coalesce(v_extra,'[]'::jsonb),
      'can_manage',v_admin,'department',v_dept);
  when 'exam-editor', 'exam-attempts', 'exam-attempt' then
    if (p_resource='exam-editor' and not v_admin) or
      (p_resource<>'exam-editor' and coalesce(v_role,'') not in ('senior','leader','minister','admin','developer')) then
      raise sqlstate 'PT403' using message = 'Недостаточно прав';
    end if;
    if v_exam <> '' and v_exam not in ('private','captain','attestation') then
      raise sqlstate 'PT400' using message = 'Неизвестный экзамен';
    end if;
    if p_resource = 'exam-editor' then
      select to_jsonb(e) into v_extra from (
        select slug,title,description,pass_percent,active from public.pd_exams where slug=v_exam
      ) e;
      if v_extra is null then raise sqlstate 'PT404' using message = 'Экзамен не найден'; end if;
      select jsonb_agg(to_jsonb(q) order by q.question_order,q.created_at) into v_items from (
        select id,exam_slug,question_order,title,description,answer_mode,allow_custom,options,accepted_text,created_at,updated_at
        from public.pd_exam_questions where exam_slug=v_exam order by question_order,created_at limit 300
      ) q;
      return jsonb_build_object('ok',true,'exam',v_extra,'questions',coalesce(v_items,'[]'::jsonb));
    end if;
    if p_resource = 'exam-attempts' then
      if coalesce(p_filters->>'limit','20') !~ '^[0-9]{1,2}$'
        or coalesce(p_filters->>'offset','0') !~ '^[0-9]{1,6}$'
        or (v_status<>'' and v_status not in ('passed','failed','pending_review')) then
        raise sqlstate 'PT400' using message = 'Некорректный фильтр';
      end if;
      v_limit := coalesce(p_filters->>'limit','20')::integer;
      v_offset := coalesce(p_filters->>'offset','0')::integer;
      if v_limit not between 1 and 50 or v_offset > 100000 then
        raise sqlstate 'PT400' using message = 'Некорректная страница';
      end if;
      select coalesce(jsonb_agg(to_jsonb(a) order by a.submitted_at desc,a.id desc),'[]'::jsonb) into v_items from (
        select id,exam_slug,nickname,score,total,pass_percent,status,submitted_at from public.pd_exam_attempts
        where (v_exam='' or exam_slug=v_exam) and (v_status='' or status=v_status)
        order by submitted_at desc,id desc limit v_limit+1 offset v_offset
      ) a;
      return jsonb_build_object('ok',true,'items',v_items-v_limit,'has_more',jsonb_array_length(v_items)>v_limit,
        'next_offset',case when jsonb_array_length(v_items)>v_limit then v_offset+v_limit else null end);
    end if;
    if coalesce(p_filters->>'id','') !~* '^[a-f0-9]{8}-[a-f0-9]{4}-[1-8][a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$' then
      raise sqlstate 'PT400' using message = 'Неверный ID сдачи';
    end if;
    select to_jsonb(a) into v_attempt from (
      select id,exam_slug,nickname,answers,review,score,total,pass_percent,status,submitted_at,reviewed_by,reviewed_at
      from public.pd_exam_attempts where id=(p_filters->>'id')::uuid
    ) a;
    if v_attempt is null then raise sqlstate 'PT404' using message = 'Результат не найден'; end if;
    v_snapshot := coalesce(jsonb_typeof(v_attempt->'review')='array' and v_attempt->'review'<>'[]'::jsonb,false);
    if v_snapshot then
      v_items := v_attempt->'review';
    else
      select jsonb_agg(jsonb_build_object(
        'question_id',q.id,'title',q.title,'description',coalesce(q.description,''),'answer_mode',q.answer_mode,
        'options',q.options,'accepted_text',q.accepted_text,'selected_ids',a.selected,'free_text',a.free,
        'is_correct', case when a.free<>'' then exists(
          select 1 from jsonb_array_elements_text(coalesce(q.accepted_text,'[]'::jsonb)) t(value)
          where lower(regexp_replace(btrim(t.value),'\s+',' ','g'))=lower(regexp_replace(a.free,'\s+',' ','g'))
        ) when q.answer_mode='text' then false
        else jsonb_array_length(a.selected)=jsonb_array_length(r.correct) and r.correct @> a.selected end
      ) order by q.question_order,q.created_at) into v_items
      from public.pd_exam_questions q
      cross join lateral (select
        coalesce(v_attempt->'answers'->q.id::text->'choice_ids','[]'::jsonb) as selected,
        btrim(coalesce(v_attempt->'answers'->q.id::text->>'free_text','')) as free
      ) a
      cross join lateral (select coalesce(jsonb_agg(o->'id'),'[]'::jsonb) as correct
        from jsonb_array_elements(coalesce(q.options,'[]'::jsonb)) o where o->'correct'='true'::jsonb) r
      where q.exam_slug=v_attempt->>'exam_slug' and (v_attempt->'answers') ? q.id::text;
    end if;
    if v_role in ('senior','leader') then
      select jsonb_agg(q-ARRAY['options','selected_ids'] order by position) into v_items
      from jsonb_array_elements(coalesce(v_items,'[]'::jsonb)) with ordinality as items(q,position)
      where q->'manual'='true'::jsonb;
    end if;
    return jsonb_build_object('ok',true,'attempt',v_attempt-'answers'-'review','review',coalesce(v_items,'[]'::jsonb),'snapshot_available',v_snapshot);
  else
    raise sqlstate 'PT404' using message = 'Раздел не найден';
  end case;
  return jsonb_build_object('ok',true,'items',coalesce(v_items,'[]'::jsonb));
end;
$function$;
