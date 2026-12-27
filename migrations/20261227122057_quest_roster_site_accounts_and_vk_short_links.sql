ALTER TABLE public.pd_quest_members ADD COLUMN site_login text;
ALTER TABLE public.pd_quest_members ADD CONSTRAINT pd_quest_member_site_login_format
  CHECK (site_login IS NULL OR site_login ~ '^[a-z0-9_.-]{3,32}$');
CREATE UNIQUE INDEX pd_quest_member_site_login_key
  ON public.pd_quest_members (department,track,site_login)
  WHERE site_login IS NOT NULL;

CREATE FUNCTION pd_admin_read_private.quest_name_key(p_name text)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = ''
AS $$ SELECT lower(regexp_replace(btrim(p_name), '[[:space:]_]+', ' ', 'g')) $$;

WITH matched AS (
  SELECT m.id,m.department,m.track,min(lower(p.login)) AS login
  FROM public.pd_quest_members m
  JOIN public.ws_profiles p ON pd_admin_read_private.quest_name_key(m.nickname)=pd_admin_read_private.quest_name_key(p.nickname)
  WHERE lower(p.login) ~ '^[a-z0-9_.-]{3,32}$'
    AND NOT EXISTS (SELECT FROM pd_admin_read_private.profile_archive a WHERE a.login=lower(p.login) AND a.archived)
  GROUP BY m.id,m.department,m.track
  HAVING count(*)=1
), unique_members AS (
  SELECT id,login,count(*) OVER (PARTITION BY department,track,login) AS matches FROM matched
)
UPDATE public.pd_quest_members m SET site_login=u.login
FROM unique_members u WHERE u.id=m.id AND u.matches=1;

CREATE FUNCTION public.pd_quest_roster_account(p_token text,p_action text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  viewer jsonb := pd_admin_read_private.read(p_token,'me',NULL)->'user';
  actor text := viewer->>'role';
  dept text := p_data->>'department';
  track_name text := p_data->>'track';
  target_login text := lower(btrim(p_data->>'site_login'));
  term text := pd_admin_read_private.quest_name_key(left(p_data->>'query',64));
  profile public.ws_profiles%rowtype;
  member public.pd_quest_members%rowtype;
  candidates uuid[];
  target_id uuid;
  account text;
  reason text := left(btrim(coalesce(p_data->>'warnings','')),180);
  notes text := left(btrim(coalesce(p_data->>'note','')),500);
  links jsonb := coalesce(p_data->'proof_entries','[]'::jsonb);
  result jsonb;
BEGIN
  IF coalesce(actor NOT IN ('admin','developer','minister','leader'),true) THEN
    RAISE sqlstate 'PT403' USING message='Недостаточно прав для управления составом';
  END IF;
  IF p_action='search' THEN
    IF coalesce(length(term),0)<2 THEN RETURN jsonb_build_object('items','[]'::jsonb); END IF;
    SELECT coalesce(jsonb_agg(pd_admin_read_private.gathering_profile(s.login) ||
      jsonb_build_object('login',s.login) ORDER BY s.priority,s.login),'[]'::jsonb) INTO result
    FROM (
      SELECT DISTINCT lower(p.login) login,
        CASE WHEN lower(p.login)=term OR pd_admin_read_private.quest_name_key(p.nickname)=term THEN 0 ELSE 1 END AS priority
      FROM public.ws_profiles p
      WHERE lower(p.login) ~ '^[a-z0-9_.-]{3,32}$'
        AND (strpos(lower(p.login),lower(btrim(p_data->>'query')))>0 OR strpos(pd_admin_read_private.quest_name_key(p.nickname),term)>0)
        AND NOT EXISTS (SELECT FROM pd_admin_read_private.profile_archive a WHERE a.login=lower(p.login) AND a.archived)
      ORDER BY priority,login LIMIT 12
    ) s;
    RETURN jsonb_build_object('items',result);
  END IF;

  IF p_action IS DISTINCT FROM 'save' OR target_login IS NULL OR target_login !~ '^[a-z0-9_.-]{3,32}$' THEN
    RAISE sqlstate 'PT400' USING message='Выберите зарегистрированного пользователя из поиска';
  END IF;
  SELECT * INTO profile FROM public.ws_profiles w
  WHERE lower(w.login)=target_login
    AND NOT EXISTS (SELECT FROM pd_admin_read_private.profile_archive a WHERE a.login=target_login AND a.archived)
  ORDER BY (w.login=target_login) DESC LIMIT 1 FOR SHARE;
  IF NOT FOUND THEN RAISE sqlstate 'PT404' USING message='Пользователь не найден'; END IF;

  IF p_data ? 'member_id' THEN
    IF coalesce(p_data->>'member_id','') !~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' THEN
      RAISE sqlstate 'PT400' USING message='Укажите запись состава';
    END IF;
    target_id:=(p_data->>'member_id')::uuid;
    SELECT * INTO member FROM public.pd_quest_members WHERE id=target_id FOR UPDATE;
    IF NOT FOUND THEN RAISE sqlstate 'PT404' USING message='Запись состава не найдена'; END IF;
    dept:=member.department;
    track_name:=member.track;
  END IF;
  IF dept IS NULL OR dept NOT IN ('LSPD','SFPD','LVPD') OR track_name IS NULL OR track_name NOT IN ('senior','leader','blacklist')
    OR (actor='leader' AND (dept IS DISTINCT FROM viewer->>'department' OR track_name='leader')) THEN
    RAISE sqlstate 'PT403' USING message='Недоступно для этого департамента';
  END IF;

  IF target_id IS NOT NULL THEN
    IF member.site_login IS NOT NULL AND member.site_login<>target_login THEN
      RAISE sqlstate 'PT409' USING message='Запись уже привязана к другому аккаунту';
    END IF;
    UPDATE public.pd_quest_members SET site_login=target_login,updated_at=now() WHERE id=target_id;
    RETURN jsonb_build_object('ok',true,'id',target_id);
  END IF;
  IF track_name='blacklist' THEN
    IF reason='' THEN RAISE sqlstate 'PT400' USING message='Укажите причину добавления в чёрный список'; END IF;
    IF jsonb_typeof(links)<>'array' OR jsonb_array_length(links)>10 THEN
      RAISE sqlstate 'PT400' USING message='Добавьте до 10 ссылок';
    END IF;
    IF EXISTS (SELECT FROM jsonb_array_elements(links) item
      WHERE nullif(btrim(item->>'label'),'') IS NULL OR length(item->>'label')>80
        OR length(coalesce(item->>'url',''))>850
        OR coalesce(item->>'url','') !~ '^$|^https://[^/@?#[:space:]]+([/?#][^[:space:]]*)?$') THEN
      RAISE sqlstate 'PT400' USING message='Проверьте текст и HTTPS-ссылки';
    END IF;
  END IF;
  SELECT * INTO member FROM public.pd_quest_members
    WHERE department=dept AND track=track_name AND site_login=target_login FOR UPDATE;
  IF FOUND THEN
    IF track_name='blacklist' AND member.blacklist_removed_at IS NOT NULL THEN
      UPDATE public.pd_quest_members SET warnings=reason,proof=links::text,note=notes,blacklist_removed_at=NULL,updated_at=now() WHERE id=member.id;
      RETURN jsonb_build_object('ok',true,'id',member.id);
    END IF;
    RAISE sqlstate 'PT409' USING message='Этот аккаунт уже есть в выбранном списке';
  END IF;
  SELECT array_agg(m.id) INTO candidates FROM public.pd_quest_members m
    WHERE m.department=dept AND m.track=track_name
      AND pd_admin_read_private.quest_name_key(m.nickname)=pd_admin_read_private.quest_name_key(profile.nickname);
  IF cardinality(candidates)>0 THEN
    RAISE sqlstate 'PT409' USING message='Запись с таким ником уже есть. Откройте её и привяжите аккаунт вручную';
  END IF;
  SELECT coalesce(l.account_number,'') INTO account FROM public.pd_portal_user_links l WHERE l.login=target_login;
  INSERT INTO public.pd_quest_members(department,track,nickname,site_login,account_number,warnings,proof,note)
    VALUES(dept,track_name,coalesce(nullif(btrim(profile.nickname),''),target_login),target_login,coalesce(account,''),reason,
           CASE WHEN track_name='blacklist' THEN links::text ELSE '' END,notes) RETURNING id INTO target_id;
  RETURN jsonb_build_object('ok',true,'id',target_id);
EXCEPTION WHEN unique_violation THEN
  RAISE sqlstate 'PT409' USING message='Аккаунт или ник уже есть в этом списке';
END;
$$;
REVOKE ALL ON FUNCTION public.pd_quest_roster_account(text,text,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.pd_quest_roster_account(text,text,jsonb) TO anon,authenticated;

CREATE FUNCTION public.pd_save_profile_details(p_token text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  actor text := pd_admin_read_private.read(p_token,'me',NULL)#>>'{user,login}';
  account text := btrim(p_data->>'account_number');
  dept text := p_data->>'department';
  bank text := btrim(p_data->>'bank_account');
  discord_name text := btrim(p_data->>'discord');
  forum text := btrim(coalesce(p_data->>'forum_url',''));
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
  INSERT INTO public.pd_portal_user_links(login,account_number,profile_department,profile_bank_account,discord,forum_url,vk_url,updated_by,updated_at)
    VALUES(actor,account,dept,bank,discord_name,forum,rtrim(vk,'/'),actor,now())
  ON CONFLICT(login) DO UPDATE SET account_number=excluded.account_number,profile_department=excluded.profile_department,
    profile_bank_account=excluded.profile_bank_account,discord=excluded.discord,forum_url=excluded.forum_url,
    vk_url=excluded.vk_url,updated_by=excluded.updated_by,updated_at=excluded.updated_at;
  RETURN jsonb_build_object('ok',true);
END;
$$;
REVOKE ALL ON FUNCTION public.pd_save_profile_details(text,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.pd_save_profile_details(text,jsonb) TO anon,authenticated;

CREATE OR REPLACE FUNCTION pd_admin_read_private.quest_workspace(p_session_token text, p_resource text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  viewer jsonb;
  viewer_role text;
  viewer_dept text;
  manager boolean;
  wanted_sheet text;
  items jsonb;
begin
  if p_resource='rewards' then
    select jsonb_agg(to_jsonb(r) order by r.sort_order,r.id) into items from (
      select id,title,audience,cost,cost_label,conditions,sort_order
      from public.pd_quest_rewards where active
    ) r;
    return jsonb_build_object('ok',true,'items',coalesce(items,'[]'::jsonb));
  end if;
  if p_session_token is not null then
    viewer := pd_admin_read_private.read(p_session_token,'me',null)->'user';
    if coalesce(viewer->>'login','')='' then
      raise sqlstate 'PT401' using message='Войдите в профиль';
    end if;
  elsif p_resource is distinct from 'rankings' and p_resource is distinct from 'senior-exchange' then
    raise sqlstate 'PT401' using message='Войдите в профиль';
  end if;
  viewer_role := viewer->>'role';
  viewer_dept := viewer->>'department';
  manager := coalesce(viewer_role in ('minister','admin','developer'),false);

  if p_resource in ('leader-exchange','chief-work') and not manager then
    raise sqlstate 'PT403' using message='Раздел доступен руководству';
  end if;

  if p_resource='rankings' then
    select jsonb_agg(to_jsonb(r) order by r.department,r.balance desc,r.nickname) into items
    from (
      select case when viewer is not null then m.id end as id,m.department,coalesce(identity.user_data->>'nickname',m.display_nickname,m.nickname) as nickname,m.track,m.balance,m.warnings,m.reprimands,m.sanctions,
        case when manager or m.department=viewer_dept then m.proof end as proof,
        case when manager or (viewer_role='leader' and m.department=viewer_dept)
          then m.account_number end as account_number,
        case when manager or (viewer_role='leader' and m.department=viewer_dept) then m.note end as note,
        coalesce(manager or (viewer_role='leader' and m.department=viewer_dept and m.track in ('senior','blacklist')),false) as editable,
        m.site_login,(identity.user_data || jsonb_build_object('login',m.site_login)) AS site_user
      from public.pd_quest_members m
      left join lateral (select pd_admin_read_private.gathering_profile(m.site_login) AS user_data where m.site_login is not null) identity on true
      where (m.track in ('leader','senior') or (m.track='blacklist' and m.blacklist_removed_at is null
          and (manager or m.department=viewer_dept)))
        and m.department in ('LSPD','SFPD','LVPD')
    ) r;
    return jsonb_build_object('ok',true,'items',coalesce(items,'[]'::jsonb));
  end if;

  wanted_sheet := case p_resource when 'senior-exchange' then 'ИСТОРИЯ ОБМЕНА СС'
    when 'leader-exchange' then 'ИСТОРИЯ ОБМЕНА ШЕФОВ' when 'chief-work' then 'УЧЁТ РАБОТЫ ШЕФОВ' end;
  if wanted_sheet is null then raise sqlstate 'PT404' using message='Раздел не найден'; end if;

  select jsonb_agg(to_jsonb(r)) into items from (
    select 'legacy' as source,h.id::text as id,h.department,h.nickname,h.before_points,h.amount,h.after_points,h.description,h.event_date,h.date_text,
      (h.description ~* 'замороз' and h.description !~* 'размороз') as freeze,
      (lower(coalesce(h.source_data->'values'->>7,'')) in ('true','да','1') or coalesce(f.status='thawed',false)) as thawed,
      (f.id is not null) as registered,
      coalesce(manager or (viewer_role='leader' and h.department=viewer_dept),false) as editable
    from public.pd_quest_legacy_history h
    left join public.pd_quest_leader_frozen f on f.source_history_id=h.id::text
    where h.source_sheet=wanted_sheet
    order by h.event_date desc nulls last,h.id desc
  ) r;
  if p_resource='chief-work' then
    items := coalesce(items,'[]'::jsonb) || coalesce((
      select jsonb_agg(to_jsonb(w) order by w.event_date desc,w.created_at desc) from (
        select 'work' as source,id,department,nickname,event_date,period_end,amount,description,created_at,true as editable from public.pd_quest_chief_work
      ) w
    ),'[]'::jsonb);
  elsif p_resource in ('senior-exchange','leader-exchange') then
    items := coalesce(items,'[]'::jsonb) || coalesce((
      select jsonb_agg(to_jsonb(l) order by l.event_date desc,l.created_at desc) from (
        select 'ledger' as source,l.id,l.department,l.nickname,l.amount,l.description,l.created_at,l.balance_before as before_points,l.balance_after as after_points,
          (manager or (viewer_role='leader' and l.track='senior' and l.department=viewer_dept)) as editable,
          (l.created_at at time zone 'Europe/Moscow')::date as event_date
        from public.pd_quest_ledger l
        join public.pd_quest_requests q on q.id=l.request_id and q.kind='reward' and q.status='approved'
        where l.track=case p_resource when 'senior-exchange' then 'senior' else 'leader' end
      ) l
    ),'[]'::jsonb);
  end if;
  if p_resource in ('senior-exchange','leader-exchange') then
    items := coalesce((
      select jsonb_agg(jsonb_build_object(
        'source','manual','id',x.id,'editable',manager or (viewer_role='leader' and x.track='senior' and x.department=viewer_dept),
        'department',x.department,'nickname',x.nickname,'event_date',x.event_date,
        'before_points',x.before_points,'amount',x.amount,'after_points',x.before_points+x.amount,
        'description',x.description,'created_at',x.created_at,'manual',true
      ) order by x.created_at desc,x.id)
      from pd_admin_read_private.quest_manual_exchange x
      where x.track=case p_resource when 'senior-exchange' then 'senior' else 'leader' end
    ),'[]'::jsonb) || coalesce(items,'[]'::jsonb);
  end if;
  select coalesce(jsonb_agg(case when viewer is null then (r.value || coalesce(e.data,'{}'::jsonb))-array['id','source','editable']
    else r.value || coalesce(e.data,'{}'::jsonb) end order by r.ordinality),'[]'::jsonb) into items
  from jsonb_array_elements(coalesce(items,'[]'::jsonb)) with ordinality r(value,ordinality)
  left join pd_admin_read_private.quest_history_edits e on e.source=r.value->>'source' and e.row_id=r.value->>'id';
  return jsonb_build_object('ok',true,'items',coalesce(items,'[]'::jsonb));
end;
$function$;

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
    if not v_admin then raise sqlstate 'PT403' using message = 'Недостаточно прав'; end if;
    if v_exam <> '' and v_exam not in ('private','captain') then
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
      select id,exam_slug,nickname,answers,review,score,total,pass_percent,status,submitted_at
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
    return jsonb_build_object('ok',true,'attempt',v_attempt-'answers'-'review','review',coalesce(v_items,'[]'::jsonb),'snapshot_available',v_snapshot);
  else
    raise sqlstate 'PT404' using message = 'Раздел не найден';
  end case;
  return jsonb_build_object('ok',true,'items',coalesce(v_items,'[]'::jsonb));
end;
$function$;

CREATE OR REPLACE FUNCTION public.pd_quest_review_request(p_id uuid, p_action text, p_reviewer text, p_note text DEFAULT ''::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
declare r public.pd_quest_requests%rowtype; w public.pd_quest_members%rowtype; delta numeric(12,2); member_ids uuid[];
begin
 if coalesce(p_action,'') not in ('approved','rejected') then raise exception 'Invalid action'; end if;
 select * into r from public.pd_quest_requests where id=p_id for update;
 if not found or r.status<>'pending' then raise sqlstate 'PT409' using message='Заявка уже обработана или удалена'; end if;
 if p_action='approved' then
   if r.member_id is null then
     select array_agg(m.id) into member_ids from public.pd_quest_members m
     where m.department=r.department and m.track=r.track
       and (m.site_login=lower(r.requested_by) or (
         m.site_login is null
         and pd_admin_read_private.quest_name_key(m.nickname)=pd_admin_read_private.quest_name_key(r.nickname)
         and not exists(select 1 from public.pd_quest_members linked where linked.department=r.department and linked.track=r.track and linked.site_login=lower(r.requested_by))
       ));
     if cardinality(member_ids)>1 then
       raise sqlstate 'PT424' using message='Найдено несколько записей сотрудника в составе';
     end if;
   end if;
   select * into w from public.pd_quest_members
   where department=r.department and track=r.track and id=coalesce(r.member_id,member_ids[1])
     and (site_login is null or site_login=lower(r.requested_by)) for update;
   if not found then raise sqlstate 'PT404' using message='Запись сотрудника в составе не найдена'; end if;
   delta:=case when r.kind='reward' then -abs(r.points) else abs(r.points) end;
   if w.balance+delta<0 then raise sqlstate 'PT422' using message='Недостаточно баллов'; end if;
   update public.pd_quest_members set balance=balance+delta,updated_at=now() where id=w.id;
   insert into public.pd_quest_ledger(request_id,department,track,nickname,amount,description,performed_by)
      values(r.id,r.department,r.track,w.nickname,delta,r.item_title || case when r.item_id in ('senior_14','leader_14') then ' · ' || (case when r.quantity=1 then 100000 else r.quantity end)::text || ' $' else '' end,p_reviewer);
 end if;
 update public.pd_quest_requests set status=p_action,reviewed_by=p_reviewer,review_note=left(coalesce(p_note,''),1000),reviewed_at=now() where id=p_id;
 return jsonb_build_object('ok',true,'status',p_action);
end $function$;

CREATE OR REPLACE FUNCTION public.pd_quest_adjust_balance(p_department text, p_track text, p_nickname text, p_amount numeric, p_reviewer text, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
declare w public.pd_quest_members%rowtype;
begin
 if abs(p_amount)>100000 or p_amount=0 then raise exception 'Invalid amount'; end if;
 select * into w from public.pd_quest_members where department=p_department and track=p_track and nickname=p_nickname for update;
 if not found then
   select * into w from public.pd_quest_members m
   where m.department=p_department and m.track=p_track and lower(m.nickname)=lower(p_nickname)
     and 1=(select count(*) from public.pd_quest_members match where match.department=p_department and match.track=p_track and lower(match.nickname)=lower(p_nickname))
   for update;
 end if;
 if not found then raise exception 'Member not found'; end if;
 if w.balance+p_amount<0 then raise sqlstate 'PT422' using message='Недостаточно баллов'; end if;
 update public.pd_quest_members set balance=balance+p_amount,updated_at=now() where id=w.id;
 insert into public.pd_quest_ledger(department,track,nickname,amount,description,performed_by)
 values(w.department,w.track,w.nickname,p_amount,left(p_reason,500),p_reviewer);
 return jsonb_build_object('ok',true,'balance',w.balance+p_amount);
end $function$;

CREATE OR REPLACE FUNCTION public.pd_quest_thaw_leader_points(p_id uuid, p_target_login text, p_actor text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare v_item public.pd_quest_leader_frozen%rowtype; v_role public.pd_ws_roles%rowtype;
 v_nickname text; v_member_id uuid; v_before numeric; v_after numeric; v_result jsonb; v_count integer;
begin
 perform 1 from public.pd_ws_roles where login=p_actor and role in ('admin','developer') for share;
 if not found then return jsonb_build_object('ok',false,'status',403,'error','Разрешено только администратору или разработчику'); end if;
 select * into v_item from public.pd_quest_leader_frozen where id=p_id;
 if not found then return jsonb_build_object('ok',false,'status',404,'error','Заморозка не найдена'); end if;
 perform 1 from public.pd_quest_legacy_history where id::text=v_item.source_history_id and lower(coalesce(source_data->'values'->>7,'')) not in ('true','да','1') for update;
 if not found then return jsonb_build_object('ok',false,'status',409,'error','Архивная заморозка отсутствует или уже использована'); end if;
 select * into v_item from public.pd_quest_leader_frozen where id=p_id for update;
 if v_item.status<>'frozen' then return jsonb_build_object('ok',false,'status',409,'error','Баллы уже разморожены'); end if;
 select * into v_role from public.pd_ws_roles where login=lower(btrim(p_target_login)) for share;
 if not found or v_role.role is distinct from 'leader' or v_role.department is distinct from v_item.department then
  return jsonb_build_object('ok',false,'status',409,'error','Получатель должен быть действующим шефом того же департамента');
 end if;
 select nickname into v_nickname from public.ws_profiles where login=v_role.login for share;
 if not found or lower(btrim(v_nickname)) is distinct from lower(btrim(v_item.nickname)) then
  return jsonb_build_object('ok',false,'status',409,'error','Ник получателя не совпадает с владельцем заморозки');
 end if;
 -- Use the same member identity and transactional balance/ledger function as existing approvals.
 select count(*) into v_count from public.pd_quest_members where department=v_item.department and track='leader' and (site_login=v_role.login OR (site_login IS NULL AND lower(btrim(nickname))=lower(btrim(v_nickname))
    AND NOT EXISTS (SELECT 1 FROM public.pd_quest_members linked
      WHERE linked.department=v_item.department AND linked.track='leader' AND linked.site_login=v_role.login)));
 if v_count>1 then return jsonb_build_object('ok',false,'status',409,'error','Найдены дубли баланса: требуется сверка'); end if;
 if v_count=0 then
  insert into public.pd_quest_members(department,track,nickname,balance,site_login) values(v_item.department,'leader',v_nickname,0,v_role.login) on conflict(department,nickname,track) do nothing;
 end if;
 select id,balance into v_member_id,v_before from public.pd_quest_members where department=v_item.department and track='leader' and (site_login=v_role.login OR (site_login IS NULL AND lower(btrim(nickname))=lower(btrim(v_nickname))
    AND NOT EXISTS (SELECT 1 FROM public.pd_quest_members linked
      WHERE linked.department=v_item.department AND linked.track='leader' AND linked.site_login=v_role.login))) for update;
 select public.pd_quest_adjust_balance(p_department=>v_item.department,p_track=>'leader',p_nickname=>(select nickname from public.pd_quest_members where id=v_member_id),p_amount=>v_item.amount,p_reviewer=>p_actor,p_reason=>'Разморозка баллов шефа · '||v_item.id::text) into v_result;
 if v_result->>'ok' in ('false','0') then raise exception 'Balance operation rejected'; end if;
 select balance into v_after from public.pd_quest_members where id=v_member_id;
 if v_before is null or v_after is distinct from v_before+v_item.amount then raise exception 'Balance verification failed'; end if;
 update public.pd_quest_leader_frozen set status='thawed',thawed_by=p_actor,thawed_at=now(),target_login=v_role.login,balance_before=v_before,balance_after=v_after where id=p_id returning * into v_item;
 -- Keep the archive's existing "Разморозил" flag in sync where that column exists.
 update public.pd_quest_legacy_history set source_data=case when jsonb_typeof(source_data->'values')='array' and jsonb_array_length(source_data->'values')>7 then jsonb_set(source_data,'{values,7}','true'::jsonb) else source_data end where id::text=v_item.source_history_id;
 return jsonb_build_object('ok',true,'item',to_jsonb(v_item),'balance',v_after);
end $function$;
