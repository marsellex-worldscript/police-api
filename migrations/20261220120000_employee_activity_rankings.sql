begin;

create table pd_admin_read_private.binder_presence_intervals (
  login text not null,
  presence_key text not null,
  session_started_at timestamptz not null,
  started_at timestamptz not null,
  seen_at timestamptz not null check (seen_at > started_at),
  primary key(login,presence_key,session_started_at)
);
create index binder_presence_recent on pd_admin_read_private.binder_presence_intervals(seen_at);

create function pd_admin_read_private.record_binder_interval()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if new.login is null or btrim(new.login)='' or old.login is distinct from new.login
    or old.session_id is distinct from new.session_id
    or old.started_at is distinct from new.started_at
    or new.last_seen<=old.last_seen
    or new.last_seen-old.last_seen>interval '8 minutes' then
    return new;
  end if;
  insert into pd_admin_read_private.binder_presence_intervals as i
    (login,presence_key,session_started_at,started_at,seen_at)
  values(lower(btrim(new.login)),new.presence_key,new.started_at,old.last_seen,new.last_seen)
  on conflict(login,presence_key,session_started_at) do update set seen_at=greatest(i.seen_at,excluded.seen_at);
  return new;
end;
$$;
revoke all on function pd_admin_read_private.record_binder_interval() from public,anon,authenticated;
create trigger record_binder_interval after update on public.ws_online_presence
for each row execute function pd_admin_read_private.record_binder_interval();

select cron.schedule('pd-trim-binder-presence','31 3 * * *',
  'delete from pd_admin_read_private.binder_presence_intervals where seen_at < now() - interval ''30 days''');

create function pd_admin_read_private.employee_activity(p_metric text,p_period text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  as_of timestamptz := now();
  cutoff timestamptz;
  action_code text;
  rows jsonb;
begin
  cutoff:=case p_period when 'day' then as_of-interval '24 hours'
    when 'week' then as_of-interval '168 hours' when 'month' then as_of-interval '720 hours' end;
  action_code:=case p_metric when 'kills' then 'LIQUIDATION' when 'jail' then 'JAIL' when 'fines' then 'FINE' end;
  if cutoff is null or (action_code is null and p_metric is distinct from 'binder') then
    raise sqlstate 'PT400' using message='Неизвестный показатель или период';
  end if;
  with totals as (
    select i.login,null::text as nickname,
      sum(extract(epoch from upper(r.part)-lower(r.part)))::bigint as amount
    from (
      select login,range_agg(tstzrange(greatest(started_at,cutoff),least(seen_at,as_of),'[)')) as intervals
      from pd_admin_read_private.binder_presence_intervals
      where p_metric='binder' and seen_at>cutoff and started_at<as_of
      group by login
    ) i cross join lateral unnest(i.intervals) r(part) group by i.login
    union all
    select nullif(lower(btrim(e.login)),''),
      (array_agg(nullif(btrim(e.nickname),'') order by e.created_at desc,e.id desc)
        filter(where nullif(btrim(e.nickname),'') is not null))[1], count(*)
    from public.ws_earnings e
    where e.action_type=action_code and e.cancelled_at is null
      and e.created_at>=cutoff and e.created_at<as_of
    group by nullif(lower(btrim(e.login)),''),case when nullif(btrim(e.login),'') is null then lower(btrim(e.nickname)) end
  ), ranked as (
    select coalesce(nullif(btrim(profile.nickname),''),t.nickname) nickname,
      coalesce(nullif(links.profile_department,''),nullif(roles.department,''),profile.department,'') department,
      t.amount as count
    from totals t left join lateral (
      select p.nickname,p.department from public.ws_profiles p where lower(p.login)=t.login order by p.updated_at desc limit 1
    ) profile on true
    left join public.pd_ws_roles roles on roles.login=t.login
    left join public.pd_portal_user_links links on links.login=t.login
    where t.amount>0 and not exists(select 1 from pd_admin_read_private.profile_archive a where a.login=t.login and a.archived)
  )
  select coalesce(jsonb_agg(to_jsonb(r) order by r.count desc,r.nickname),'[]'::jsonb)
    into rows from ranked r where r.nickname is not null;
  return jsonb_build_object('ok',true,'items',rows);
end;
$$;
create function public.pd_employee_activity(p_metric text,p_period text)
returns jsonb language sql stable security invoker set search_path='' as $$
  select pd_admin_read_private.employee_activity(p_metric,p_period)
$$;
revoke all on function public.pd_employee_activity(text,text),pd_admin_read_private.employee_activity(text,text) from public;
grant execute on function public.pd_employee_activity(text,text),pd_admin_read_private.employee_activity(text,text) to anon,authenticated;
commit;
