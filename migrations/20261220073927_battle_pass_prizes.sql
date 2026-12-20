begin;
alter table public.pd_bp_rewards
  add column title text,
  add column text_color text not null default '#a8ddff',
  add column image_url text,
  add column enabled boolean not null default true,
  drop constraint pd_bp_rewards_coins_check,
  add check(coins>=0);
alter table public.pd_bp_cases
  add column image_url text,
  add column text_color text not null default '#a8ddff',
  add column enabled boolean not null default true,
  add column drops jsonb not null default '[]'::jsonb;
alter table public.pd_bp_openings
  add column prize jsonb,
  drop constraint pd_bp_openings_choice_check,
  add check(choice in ('coins','xp','prize'));
alter table public.pd_bp_seasons add column milestone_case_id integer references public.pd_bp_cases;
alter table public.pd_bonus_rewards drop constraint pd_bonus_rewards_source_check,
  add constraint pd_bonus_rewards_source_check check(source in ('case','range','scratch','battle_pass'));

update public.pd_bp_seasons s set milestone_case_id=(select min(c.id) from public.pd_bp_cases c where c.season_id=s.id);

create table public.pd_bp_level_cases(
  season_id integer not null references public.pd_bp_seasons,
  login text not null,
  level integer not null check(level between 10 and 100 and level%10=0),
  case_id integer not null references public.pd_bp_cases,
  used_at timestamptz,
  primary key(season_id,login,level)
);
alter table public.pd_bp_level_cases enable row level security;
revoke all on public.pd_bp_level_cases from public,anon,authenticated;
grant select,insert,update on public.pd_bp_level_cases to service_role;

create function pd_admin_read_private.bp_grant_level_cases()
returns trigger language plpgsql security definer set search_path='' as $$
declare
  v_season public.pd_bp_seasons%rowtype;
begin
  select * into v_season from public.pd_bp_seasons where id=new.season_id;
  if v_season.milestone_case_id is null or now()>=v_season.ends_at then return new; end if;
  with milestones as (
    insert into public.pd_bp_level_cases(season_id,login,level,case_id)
    select new.season_id,new.login,levels.level,v_season.milestone_case_id
    from generate_series(10,least(v_season.max_level,1+new.xp/v_season.xp_per_level),10) levels(level)
    on conflict do nothing returning level
  )
  insert into pd_admin_read_private.site_notices(recipient,message,link)
  select new.login,'Начислен кейс боевого пропуска за уровень '||level,'battle-pass.html#cases'
  from milestones;
  return new;
end;
$$;
revoke all on function pd_admin_read_private.bp_grant_level_cases() from public,anon,authenticated;
create trigger bp_grant_level_cases after insert or update of xp on public.pd_bp_progress
  for each row execute function pd_admin_read_private.bp_grant_level_cases();

update public.pd_bp_progress p set xp=p.xp where exists(
  select 1 from public.pd_bp_seasons s where p.season_id=s.id and p.xp>=s.xp_per_level*9
    and s.starts_at<=now() and s.ends_at>now()
);

create function public.pd_bp_edit_prizes(p_actor text,p_action text,p_data jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  season public.pd_bp_seasons%rowtype;
  v_id integer := (p_data->>'id')::integer;
  v_enabled boolean := coalesce((p_data->>'enabled')::boolean,true);
  v_title text := nullif(p_data->>'title','');
  v_art text := nullif(p_data->>'image_url','');
  v_color text := coalesce(p_data->>'text_color','#a8ddff');
  v_cost integer := (p_data->>'cost')::integer;
  v_coins integer := (p_data->>'coins')::integer;
  v_level integer := (p_data->>'level')::integer;
  v_drops jsonb := coalesce(p_data->'drops','[]'::jsonb);
begin
  if not pd_admin_read_private.bp_lock_reviewer(p_actor) then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  select * into season from public.pd_bp_seasons where starts_at<=now() and ends_at>now()
  order by starts_at desc limit 1 for update;
  if not found then raise sqlstate 'PT409' using message='Нет активного сезона'; end if;
  if p_action='read' then
    return jsonb_build_object('ok',true,'milestone_case_id',season.milestone_case_id,'max_level',season.max_level,
      'rewards',coalesce((select jsonb_agg(to_jsonb(r) order by r.level) from public.pd_bp_rewards r where r.season_id=season.id and r.track='base'),'[]'::jsonb),
      'cases',coalesce((select jsonb_agg(to_jsonb(c) order by c.id) from public.pd_bp_cases c where c.season_id=season.id),'[]'::jsonb));
  elsif p_action='save-reward' then
    if v_level not between 1 and season.max_level then raise sqlstate 'PT400' using message='Уровень вне сезона'; end if;
    insert into public.pd_bp_rewards(season_id,level,track,coins,title,text_color,image_url,enabled)
    values(season.id,v_level,'base',v_coins,v_title,v_color,v_art,v_enabled)
    on conflict(season_id,level,track) do update set coins=excluded.coins,title=excluded.title,
      text_color=excluded.text_color,image_url=excluded.image_url,enabled=excluded.enabled;
  elsif p_action='save-case' then
    if v_id is null then
      insert into public.pd_bp_cases(season_id,title,art,cost,min_coins,max_coins,min_xp,max_xp,
        text_color,image_url,enabled,drops)
      values(season.id,v_title,'base-case',v_cost,1,1,1,1,v_color,v_art,v_enabled,v_drops)
      returning id into v_id;
    else
      if not v_enabled and (v_id=season.milestone_case_id or exists(
        select 1 from public.pd_bp_level_cases where season_id=season.id and case_id=v_id and used_at is null
      )) then raise sqlstate 'PT409' using message='Кейс назначен за уровни или уже есть у игроков'; end if;
      update public.pd_bp_cases set title=v_title,text_color=v_color,image_url=v_art,enabled=v_enabled,drops=v_drops,
        max_coins=least(max_coins,v_cost),min_coins=least(min_coins,v_cost),cost=v_cost
      where id=v_id and season_id=season.id;
      if not found then raise sqlstate 'PT404' using message='Кейс не найден'; end if;
    end if;
    if (p_data->>'milestone')::boolean and v_enabled then
      update public.pd_bp_seasons set milestone_case_id=v_id where id=season.id;
    end if;
  else
    raise sqlstate 'PT404' using message='Действие не найдено';
  end if;
  return jsonb_build_object('ok',true);
end;
$$;
revoke all on function public.pd_bp_edit_prizes(text,text,jsonb) from public,anon,authenticated;
grant execute on function public.pd_bp_edit_prizes(text,text,jsonb) to service_role;

create or replace function pd_admin_read_private.battle_pass_read(p_token text,p_view text,p_season integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  viewer jsonb;
  player text;
  season public.pd_bp_seasons%rowtype;
  progress public.pd_bp_progress%rowtype;
  today date := pd_admin_read_private.bp_day();
begin
  if p_token is not null then
    viewer:=pd_admin_read_private.read(p_token,'me',null)->'user';
    player:=viewer->>'login';
  end if;
  if p_view='review' then
    if coalesce(viewer->>'role','') not in ('admin','developer') then
      raise sqlstate 'PT403' using message='Недостаточно прав';
    end if;
    return jsonb_build_object('ok',true,'items',coalesce((
      select jsonb_agg(to_jsonb(r) order by r.created_at)
      from (
        select s.id,s.login,s.day,s.evidence,s.xp,s.created_at,t.title,p.nickname
        from public.pd_bp_submissions s join public.pd_bp_tasks t on t.id=s.task_id
        left join public.ws_profiles p on p.login=s.login
        where s.status='pending' order by s.created_at limit 200
      ) r),'[]'::jsonb));
  end if;
  if p_view not in ('dashboard','ranking') then raise sqlstate 'PT404' using message='Раздел не найден'; end if;

  select * into season from public.pd_bp_seasons s
    where (p_season is null and now()>=s.starts_at and now()<s.ends_at)
      or (p_view='ranking' and p_season=s.id and s.starts_at<=now())
    order by s.starts_at desc limit 1;

  if p_view='ranking' then
    return jsonb_build_object('ok',true,'season_id',season.id,'items',coalesce((
      select jsonb_agg(jsonb_build_object('place',r.place,'nickname',r.nickname,'xp',r.xp,'level',r.level,
        'completed',r.completed,'mine',r.login=player) order by r.place)
      from (
        select row_number() over(order by p.xp desc,p.completed desc,p.login) as place,
          coalesce(nullif(w.nickname,''),'Участник') as nickname,p.login,p.xp,
          least(season.max_level,1+p.xp/season.xp_per_level) as level,p.completed
        from public.pd_bp_progress p left join public.ws_profiles w on w.login=p.login
        where p.season_id=season.id and p.xp>0
        order by p.xp desc,p.completed desc,p.login limit 200
      ) r),'[]'::jsonb));
  end if;

  select * into progress from public.pd_bp_progress p where p.season_id=season.id and p.login=player;
  return jsonb_build_object(
    'ok',true,'season',case when season.id is null then null else to_jsonb(season) end,
    'seasons',coalesce((select jsonb_agg(jsonb_build_object('id',s.id,'title',s.title,'ends_at',s.ends_at) order by s.starts_at desc)
      from public.pd_bp_seasons s where s.starts_at<=now()),'[]'::jsonb),
    'profile',case when player is null then null else jsonb_build_object(
      'nickname',viewer->>'nickname','avatar_url',viewer->>'avatar_url','xp',coalesce(progress.xp,0),
      'level',least(season.max_level,1+coalesce(progress.xp,0)/nullif(season.xp_per_level,0)),
      'coins',coalesce(progress.coins,0),'completed',coalesce(progress.completed,0),
      'reroll_at',progress.rerolled_at+interval '3 hours') end,
    'level_cases',coalesce((select jsonb_agg(jsonb_build_object('level',l.level,'case_id',l.case_id,'used_at',l.used_at) order by l.level)
      from public.pd_bp_level_cases l where l.season_id=season.id and l.login=player),'[]'::jsonb),
    'day',today,'refresh_at',((today+1)+time '06:00') at time zone 'Europe/Moscow',
    'task_refresh_at',(
      select min(edge) from (
        select unnest(array[season.tasks_from,season.tasks_until]) as edge
        union all
        select unnest(array[t.active_from,t.active_until]) from public.pd_bp_tasks t
          where t.season_id=season.id and t.enabled and t.archived_on is null
      ) edges where edge>now()
    ),
    'tasks',coalesce((select jsonb_agg(to_jsonb(t)||jsonb_build_object('status',q.status,'note',q.note) order by t.slot)
      from pd_admin_read_private.bp_tasks(season.id,player,today) t
      left join public.pd_bp_submissions q on q.season_id=season.id and q.login=player and q.day=today and q.slot=t.slot
    ),'[]'::jsonb),
    'rewards',coalesce((select jsonb_agg(to_jsonb(r)||jsonb_build_object('claimed_at',c.claimed_at) order by r.level,r.track)
      from public.pd_bp_rewards r left join public.pd_bp_claims c
        on c.season_id=season.id and c.login=player and c.reward_id=r.id where r.season_id=season.id and r.track='base' and (r.enabled or c.claimed_at is not null)),'[]'::jsonb),
    'cases',coalesce((select jsonb_agg(to_jsonb(c) order by c.id) from public.pd_bp_cases c where c.season_id=season.id and c.enabled),'[]'::jsonb),
    'openings',coalesce((select jsonb_agg(to_jsonb(o) order by o.opened_at desc)
      from (select o.id,o.case_id,o.coins,o.xp,o.choice,o.opened_at,o.claimed_at,o.prize
        from public.pd_bp_openings o where o.season_id=season.id and o.login=player order by o.opened_at desc limit 100) o
    ),'[]'::jsonb)
  );
end;
$$;

create or replace function public.pd_battle_pass_write(p_login text,p_action text,p_data jsonb)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare
  season public.pd_bp_seasons%rowtype;
  progress public.pd_bp_progress%rowtype;
  submission public.pd_bp_submissions%rowtype;
  reward public.pd_bp_rewards%rowtype;
  "case" public.pd_bp_cases%rowtype;
  opening public.pd_bp_openings%rowtype;
  today date := pd_admin_read_private.bp_day();
  assigned record;
  new_task integer;
  answer text := p_data->>'choice';
  function_slot integer;
  request_id uuid;
  v_prize jsonb;
  v_pass_level integer;
begin
  if p_action='review' then
    if not pd_admin_read_private.bp_lock_reviewer(p_login) then
      raise sqlstate 'PT403' using message='Недостаточно прав';
    end if;
    if answer is null or answer not in ('approved','rejected','withdrawn') then raise sqlstate 'PT400' using message='Выберите статус'; end if;
    select * into submission from public.pd_bp_submissions where id=(p_data->>'id')::uuid for update;
    if not found then raise sqlstate 'PT404' using message='Задание не найдено'; end if;
    if submission.created_at is distinct from (p_data->>'revision')::timestamptz then
      raise sqlstate 'PT409' using message='Заявка была изменена';
    end if;
    if submission.status<>'pending' then
      if submission.status=answer then return jsonb_build_object('ok',true); end if;
      raise sqlstate 'PT409' using message='Задание уже проверено';
    end if;
    if submission.login=p_login and answer<>'withdrawn' then raise sqlstate 'PT422' using message='Своё задание проверяет другой администратор'; end if;
    if answer='approved' then
      update public.pd_bp_progress set xp=xp+submission.xp,completed=completed+1
        where season_id=submission.season_id and login=submission.login;
    end if;
    update public.pd_bp_submissions set status=answer,reviewed_by=p_login,reviewed_at=now(),
      note=case when answer='withdrawn' then '' else left(coalesce(p_data->>'note',''),500) end where id=submission.id;
    return jsonb_build_object('ok',true);
  end if;

  select * into season from public.pd_bp_seasons where id=(p_data->>'season')::integer and now()>=starts_at and now()<ends_at for share;
  if not found then raise sqlstate 'PT409' using message='Сезон завершён или не начался'; end if;
  insert into public.pd_bp_progress(season_id,login) values(season.id,p_login) on conflict do nothing;
  select * into progress from public.pd_bp_progress where season_id=season.id and login=p_login for update;

  if p_action in ('submit','reroll') then
    if now()<season.tasks_from or now()>=season.tasks_until then
      raise sqlstate 'PT423' using message='Приём заданий закрыт';
    end if;
    if (p_data->>'day')::date is distinct from today then raise sqlstate 'PT409' using message='Список заданий обновился'; end if;
    function_slot:=(p_data->>'slot')::integer;
    select * into assigned from pd_admin_read_private.bp_tasks(season.id,p_login,today) t where t.slot=function_slot;
    if not found or assigned.task_id is distinct from (p_data->>'task')::integer then
      raise sqlstate 'PT409' using message='Задание уже изменилось';
    end if;
    select * into submission from public.pd_bp_submissions
      where season_id=season.id and login=p_login and day=today and slot=function_slot;
    if p_action='submit' then
      if coalesce(length(p_data->>'evidence'),0) not between 9 and 1500 or p_data->>'evidence' !~ '^https://' then
        raise sqlstate 'PT400' using message='Нужна HTTPS-ссылка на доказательства';
      end if;
      if submission.id is not null and submission.status<>'rejected' then
        if submission.evidence=p_data->>'evidence' then return jsonb_build_object('ok',true); end if;
        raise sqlstate 'PT409' using message='Задание уже отправлено';
      end if;
      if submission.id is null then
        insert into public.pd_bp_submissions(season_id,login,day,slot,task_id,evidence,xp)
          values(season.id,p_login,today,function_slot,assigned.task_id,p_data->>'evidence',assigned.xp);
      else
        update public.pd_bp_submissions set evidence=p_data->>'evidence',status='pending',created_at=now(),
          reviewed_by=null,reviewed_at=null,note='' where id=submission.id;
      end if;
    else
      if submission.id is not null or progress.rerolled_at>now()-interval '3 hours' then
        raise sqlstate 'PT409' using message='Перевыбор пока недоступен';
      end if;
      select t.id into new_task from public.pd_bp_tasks t
        where t.season_id=season.id and t.slot is null and pd_admin_read_private.bp_task_available(t) and not exists(
          select 1 from pd_admin_read_private.bp_tasks(season.id,p_login,today) a where a.task_id=t.id)
        order by random() limit 1 for share;
      if not found then raise sqlstate 'PT409' using message='Свободных заданий нет'; end if;
      insert into public.pd_bp_rerolls values(season.id,p_login,today,function_slot,new_task)
        on conflict(season_id,login,day,slot) do update set task_id=excluded.task_id;
      update public.pd_bp_progress set rerolled_at=now() where season_id=season.id and login=p_login;
    end if;
  elsif p_action='claim' then
    select * into reward from public.pd_bp_rewards where id=(p_data->>'id')::integer and season_id=season.id;
    if not found or reward.level>least(season.max_level,1+progress.xp/season.xp_per_level)
      or reward.track<>'base' or not reward.enabled then
      raise sqlstate 'PT409' using message='Награда пока закрыта';
    end if;
    insert into public.pd_bp_claims values(season.id,p_login,reward.id,now()) on conflict do nothing;
    if found then
      update public.pd_bp_progress set coins=coins+reward.coins where season_id=season.id and login=p_login;
      if reward.coins=0 then
        insert into public.pd_bonus_rewards(login,source,prize) values(p_login,'battle_pass',jsonb_build_object(
          'name',reward.title,'image_url',reward.image_url,'kind','item','icon','🎁'));
      end if;
    end if;
  elsif p_action='open' then
    request_id:=(p_data->>'request')::uuid;
    select * into opening from public.pd_bp_openings where id=request_id;
    if found then
      if opening.login=p_login and opening.season_id=season.id and opening.case_id=(p_data->>'id')::integer then
        return jsonb_build_object('ok',true);
      end if;
      raise sqlstate 'PT409' using message='Запрос уже обработан';
    end if;
    select * into "case" from public.pd_bp_cases where id=(p_data->>'id')::integer and season_id=season.id and enabled;
    if not found then raise sqlstate 'PT409' using message='Кейс недоступен'; end if;
    select level into v_pass_level from public.pd_bp_level_cases
    where case_id="case".id and season_id=season.id and login=p_login and used_at is null order by level limit 1 for update;
    if v_pass_level is null and progress.coins<"case".cost then
      raise sqlstate 'PT409' using message='Не хватает монет';
    end if;
    if jsonb_array_length("case".drops)>0 then
      with pool as (
        select d.value prize,d.position,
          sum((d.value->>'weight')::integer) over(order by d.position) upto
        from jsonb_array_elements("case".drops) with ordinality d(value,position)
      ), draw as (select random()*max(upto) value from pool)
      select pool.prize into strict v_prize from pool,draw where pool.upto>draw.value order by pool.position limit 1;
      v_prize:=v_prize||jsonb_build_object('case_title',"case".title);
      insert into public.pd_bp_openings(id,season_id,login,case_id,coins,xp,choice,claimed_at,prize)
      values(request_id,season.id,p_login,"case".id,0,0,'prize',now(),v_prize);
      if v_prize->>'kind'='item' then
        insert into public.pd_bonus_rewards(login,source,prize) values(p_login,'battle_pass',v_prize||jsonb_build_object('name',v_prize->>'title','icon','🎁'));
      end if;
    else
      insert into public.pd_bp_openings(id,season_id,login,case_id,coins,xp)
        values(request_id,season.id,p_login,"case".id,
          "case".min_coins+floor(random()*("case".max_coins-"case".min_coins+1))::integer,
          "case".min_xp+floor(random()*("case".max_xp-"case".min_xp+1))::integer);
    end if;
    if v_pass_level is not null then
      update public.pd_bp_level_cases set used_at=now() where season_id=season.id and login=p_login and level=v_pass_level;
    end if;
    update public.pd_bp_progress set
      coins=coins-case when v_pass_level is null then "case".cost else 0 end
        +case when v_prize->>'kind'='coins' then (v_prize->>'amount')::integer else 0 end,
      xp=xp+case when v_prize->>'kind'='xp' then (v_prize->>'amount')::integer else 0 end
    where season_id=season.id and login=p_login;
  elsif p_action='choose' then
    if answer is null or answer not in ('coins','xp') then raise sqlstate 'PT400' using message='Выберите награду'; end if;
    select * into opening from public.pd_bp_openings where id=(p_data->>'id')::uuid and season_id=season.id and login=p_login for update;
    if not found then raise sqlstate 'PT404' using message='Открытие не найдено'; end if;
    if opening.choice=answer then return jsonb_build_object('ok',true); end if;
    if opening.choice is not null then raise sqlstate 'PT409' using message='Награда уже выбрана'; end if;
    update public.pd_bp_openings set choice=answer,claimed_at=now() where id=opening.id;
    update public.pd_bp_progress set coins=coins+case when answer='coins' then opening.coins else 0 end,
      xp=xp+case when answer='xp' then opening.xp else 0 end where season_id=season.id and login=p_login;
  else
    raise sqlstate 'PT404' using message='Действие не найдено';
  end if;
  return jsonb_build_object('ok',true);
end;
$$;

create function pd_admin_read_private.bp_notice_case_prize()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if new.prize is not null then
    insert into pd_admin_read_private.site_notices(recipient,message,link)
    values(new.login,'Приз из кейса: '||(new.prize->>'title'),'battle-pass.html#cases');
  end if;
  return new;
end;
$$;
revoke all on function pd_admin_read_private.bp_notice_case_prize() from public,anon,authenticated;
create trigger bp_notice_case_prize after insert on public.pd_bp_openings
  for each row execute function pd_admin_read_private.bp_notice_case_prize();

commit;
