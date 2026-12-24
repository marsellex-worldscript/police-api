create function pd_admin_read_private.site_version_feed(
  p_session_token text,p_filter text,p_before_at timestamptz,p_before bigint
)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  result jsonb;
  completed bigint;
  waiting bigint;
begin
  if coalesce(pd_admin_read_private.read(p_session_token,'me',null)#>>'{user,role}','') not in ('admin','developer') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  if p_filter is null or p_filter not in ('waiting','added') or ((p_before is null)<>(p_before_at is null)) then
    raise sqlstate 'PT400' using message='Некорректный раздел или дата';
  end if;
  select count(*) filter(where status='added'),count(*) filter(where status in ('pending','review'))
    into completed,waiting from public.pd_site_versions;
  select coalesce(jsonb_agg(to_jsonb(row_data) order by row_data.created_at desc,row_data.record_number desc),'[]'::jsonb)
    into result
  from (
    select t.id,t.record_number,t.body,t.status,t.created_by,t.version,t.created_at,
      p.avatar_url,p.avatar_path,p.nickname as author_nickname,
      r.role,r.department as role_department,pd_admin_read_private.role_list(r.roles,r.role,r.department) as roles
    from (
      select id,record_number,body,status,created_by,version,created_at
      from public.pd_site_versions
      where (status='added')=(p_filter='added')
        and (p_before is null or (created_at,record_number)<(p_before_at,p_before))
      order by created_at desc,record_number desc limit 21
    ) t
    left join lateral (
      select avatar_url,avatar_path,nickname from public.ws_profiles
      where lower(login)=lower(t.created_by)
      order by (login=t.created_by) desc,login limit 1
    ) p on true
    left join public.pd_ws_roles r on r.login=lower(t.created_by)
  ) row_data;
  return jsonb_build_object('items',result,'added',completed,'waiting',waiting);
end;
$$;

create function public.pd_site_version_feed(
  p_session_token text,p_filter text,p_before_at timestamptz default null,p_before bigint default null
)
returns jsonb language sql stable security invoker set search_path='' as $$
  select pd_admin_read_private.site_version_feed(p_session_token,p_filter,p_before_at,p_before)
$$;
revoke execute on function public.pd_site_version_feed(text,text,timestamptz,bigint),
  pd_admin_read_private.site_version_feed(text,text,timestamptz,bigint) from public;
grant execute on function public.pd_site_version_feed(text,text,timestamptz,bigint),
  pd_admin_read_private.site_version_feed(text,text,timestamptz,bigint) to anon,authenticated;
