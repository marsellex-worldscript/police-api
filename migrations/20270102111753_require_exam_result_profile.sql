create function pd_admin_read_private.require_exam_profile()
returns trigger language plpgsql set search_path = '' as $$
begin
  if nullif(btrim(new.profile_login),'') is null then
    raise sqlstate 'PT409' using message='Обновите страницу и начните экзамен заново, чтобы привязать его к профилю';
  end if;
  return new;
end;
$$;
revoke all on function pd_admin_read_private.require_exam_profile() from public,anon,authenticated;

create trigger pd_exam_session_requires_profile
before insert on public.pd_exam_sessions
for each row execute function pd_admin_read_private.require_exam_profile();

create trigger pd_exam_result_requires_profile
before insert on public.pd_exam_attempts
for each row execute function pd_admin_read_private.require_exam_profile();
