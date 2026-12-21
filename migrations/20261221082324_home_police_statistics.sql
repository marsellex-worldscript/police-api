create function pd_admin_read_private.home_police_statistics(p_period text)
returns jsonb language sql stable security definer set search_path='' as $$
  with clock as (
    select now() as as_of, date_trunc('day', now(), 'Europe/Moscow') as today,
      case p_period when 'day' then 1 when 'week' then 7 when 'month' then 30 end as days
  ), bounds as (
    select *, today - (days - 1) * interval '24 hours' as starts_at,
      case when days = 1 then interval '1 hour' else interval '24 hours' end as step
    from clock where days is not null
  ), theft_snapshot as (
    select payload->'periods'->'month'->'items' as items, updated_at
    from public.pd_theft_snapshot
    where id=1 and jsonb_typeof(payload->'periods'->'month'->'items')='array'
  ), events as (
    select e.created_at as happened_at, case e.action_type when 'FINE' then 'fines' else 'arrests' end as metric,
      coalesce(nullif(btrim(p.nickname),''),nullif(btrim(e.nickname),'')) as nickname
    from bounds b join public.ws_earnings e on e.created_at >= b.starts_at and e.created_at <= b.as_of
    left join lateral (
      select nickname from public.ws_profiles where login=lower(btrim(e.login)) order by updated_at desc limit 1
    ) p on true
    where e.action_type in ('FINE','JAIL') and e.cancelled_at is null
    union all
    select t.happened_at, 'thefts', nullif(btrim(officer->>'nickname'),'')
    from bounds b cross join theft_snapshot s
    cross join lateral jsonb_array_elements(s.items) officers(officer)
    cross join lateral jsonb_array_elements(officer->'events') responses(response)
    cross join lateral (select to_timestamp((response->>'timestamp')::double precision) as happened_at) t
    where t.happened_at >= b.starts_at and t.happened_at <= b.as_of
  ), bucket_totals as (
    select date_bin(b.step,e.happened_at,b.starts_at) as at,
      count(*) filter(where metric='fines') as fines,
      count(*) filter(where metric='arrests') as arrests,
      count(*) filter(where metric='thefts') as thefts
    from bounds b cross join events e group by 1
  ), buckets as (
    select jsonb_agg(jsonb_build_object(
      'at', g.at,
      'fines', case when g.at <= b.as_of then coalesce(t.fines,0) end,
      'arrests', case when g.at <= b.as_of then coalesce(t.arrests,0) end,
      'thefts', case when g.at <= s.updated_at and g.at <= b.as_of then coalesce(t.thefts,0) end
    ) order by g.at) as items
    from bounds b cross join lateral generate_series(b.starts_at,b.today+interval '24 hours'-b.step,b.step) g(at)
    left join bucket_totals t on t.at=g.at
    left join theft_snapshot s on true
  ), score as (
    select lower(regexp_replace(nickname,'[[:space:]_]+','_','g')) as nick_key,
      min(nickname) as nickname,
      count(*) filter(where metric='thefts') as thefts,
      count(*) filter(where metric='fines') as fines,
      count(*) filter(where metric='arrests') as arrests,
      count(*) as points
    from events where nickname is not null group by 1
  ), winner as (
    select coalesce(nullif(btrim(p.nickname),''),s.nickname) as nickname,
      coalesce(nullif(l.profile_department,''),nullif(r.department,''),nullif(p.department,'')) as department,
      s.thefts,s.fines,s.arrests,s.points
    from score s
    left join lateral (
      select p.login,p.nickname,p.department
      from public.ws_profiles p
      where lower(regexp_replace(btrim(p.nickname),'[[:space:]_]+','_','g'))=s.nick_key
      order by p.updated_at desc limit 1
    ) p on true
    left join public.pd_ws_roles r on r.login=p.login
    left join public.pd_portal_user_links l on l.login=p.login
    where exists(select 1 from theft_snapshot t, bounds b where t.updated_at >= b.starts_at)
      and not exists(select 1 from pd_admin_read_private.profile_archive a where a.login=p.login and a.archived)
    order by s.points desc, s.arrests desc, s.thefts desc, s.nick_key
    limit 1
  )
  select jsonb_build_object(
    'buckets', (select items from buckets),
    'thefts_updated_at', (select updated_at from theft_snapshot),
    'leader', (select to_jsonb(w)||jsonb_build_object('avatar_url',a.avatar_url)
      from winner w left join lateral pd_admin_read_private.activity_avatars(array[w.nickname]) a on true)
  )
  from bounds
$$;

create function public.pd_home_police_statistics(p_period text)
returns jsonb language sql stable security invoker set search_path='' as $$
  select pd_admin_read_private.home_police_statistics(p_period)
$$;

revoke all on function public.pd_home_police_statistics(text),
  pd_admin_read_private.home_police_statistics(text) from public;
grant execute on function public.pd_home_police_statistics(text),
  pd_admin_read_private.home_police_statistics(text) to anon,authenticated;
