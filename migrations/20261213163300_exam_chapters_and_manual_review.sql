begin;
alter table public.pd_exams
  drop constraint pd_exams_slug_check,
  add constraint pd_exams_slug_check check (slug in ('private','captain','attestation')),
  add column chapters jsonb not null default '[]'::jsonb;

update public.pd_exams set chapters='[{"count":5,"random":true},{"count":5,"random":true},{"count":5,"random":true},{"count":4,"random":true},{"count":6,"random":true}]',question_limit=25 where slug='private';
update public.pd_exams set chapters='[{"count":8},{"count":18},{"count":6,"random":true}]',question_limit=32 where slug='captain';
insert into public.pd_exams(slug,title,description,pass_percent,active,question_limit,chapters)
values('attestation','Повышение квалификации (аттестация)','Аттестация с практическими RP-ситуациями.',80,true,16,
  '[{"count":3},{"count":3},{"count":2},{"count":6},{"count":2,"random":true,"rp":true}]');

alter table public.pd_exam_questions add column chapter integer not null default 1 check(chapter between 1 and 5),
  add column rp_steps jsonb not null default '[]'::jsonb check(jsonb_typeof(rp_steps)='array');
alter table public.pd_exam_attempts add column session_id uuid unique,
  add column reviewed_by text, add column reviewed_at timestamptz;
create table public.pd_exam_sessions(
  id uuid primary key default gen_random_uuid(),
  exam_slug text not null references public.pd_exams(slug) on delete cascade,
  nickname text not null,
  questions jsonb not null,
  pass_percent integer not null,
  progress jsonb not null default '{}'::jsonb,
  version int not null default 0,
  expires_at timestamptz not null default(now()+interval '3 hours')
);
alter table public.pd_exam_sessions enable row level security;
revoke all on public.pd_exam_sessions from public,anon,authenticated;
grant select,insert,update,delete on public.pd_exam_sessions to service_role;
create index pd_exam_sessions_expires on public.pd_exam_sessions(expires_at);

create or replace function pd_public_read_private.exams(p_slug text)
returns jsonb language sql stable security definer set search_path='' as $$
  with listed as (
    select e.slug,e.title,e.description,e.pass_percent,e.active,e.created_at,e.chapters,
      e.question_limit as question_count,
      not exists (
        select 1 from jsonb_array_elements(e.chapters) with ordinality as ch(rule,n)
        where (ch.rule->>'count')::int > (
          select count(*) from public.pd_exam_questions q where q.exam_slug=e.slug and q.chapter=ch.n
            and (jsonb_array_length(q.rp_steps)>0)=coalesce((ch.rule->>'rp')::boolean,false)
        )
      ) as ready
    from public.pd_exams e where e.active and (p_slug is null or e.slug=p_slug)
  )
  select case when p_slug is null then jsonb_build_object('ok',true,'exams',
    coalesce((select jsonb_agg(to_jsonb(e)-'created_at' order by e.created_at) from listed e),'[]'::jsonb))
  else (select jsonb_build_object('ok',true,'exam',to_jsonb(e)-'created_at') from listed e) end
$$;

create function pd_admin_read_private.exam_chapter_editor(p_token text,p_slug text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare exam jsonb;
begin
  if coalesce(pd_admin_read_private.read(p_token,'me',null)#>>'{user,role}','') not in ('admin','developer') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  select jsonb_build_object('slug',slug,'title',title,'description',description,'pass_percent',pass_percent,'active',active,'chapters',chapters)
    into exam from public.pd_exams where slug=p_slug;
  if exam is null then raise sqlstate 'PT404' using message='Экзамен не найден'; end if;
  return jsonb_build_object('ok',true,'exam',exam,'questions',coalesce((
    select jsonb_agg(to_jsonb(q) order by q.chapter,q.question_order,q.created_at,q.id) from (
      select id,exam_slug,chapter,question_order,title,description,answer_mode,allow_custom,options,accepted_text,rp_steps,created_at
      from public.pd_exam_questions where exam_slug=p_slug order by chapter,question_order,created_at,id limit 1000
    ) q
  ),'[]'::jsonb));
end;
$$;
revoke all on function pd_admin_read_private.exam_chapter_editor(text,text) from public;
grant execute on function pd_admin_read_private.exam_chapter_editor(text,text) to anon,authenticated,service_role;

create or replace function public.pd_portal_read(p_session_token text,p_resource text,p_filters jsonb default '{}'::jsonb)
returns jsonb language sql stable security invoker set search_path='' as $$
  select case when p_resource='quest-history'
    then pd_admin_read_private.quest_history_visibility(p_session_token,
      pd_admin_read_private.portal_read(p_session_token,p_resource,p_filters))
    when p_resource='exam-editor' then pd_admin_read_private.exam_chapter_editor(p_session_token,p_filters->>'exam_slug')
    when p_resource='exam-attempts' then pd_admin_read_private.exam_results(p_session_token,p_filters)
    else pd_admin_read_private.portal_read(p_session_token,p_resource,p_filters) end
$$;

create or replace function pd_admin_read_private.exam_results(p_token text,p_filters jsonb)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  viewer jsonb := pd_admin_read_private.read(p_token,'me',null)->'user';
  exam text := coalesce(p_filters->>'exam_slug','');
  exam_status text := coalesce(p_filters->>'status','');
  page_limit integer;
  page_offset integer;
  results jsonb;
begin
  if coalesce(viewer->>'role','') not in ('admin','developer','minister','leader','senior') then
    raise sqlstate 'PT403' using message='Недостаточно прав';
  end if;
  if exam not in ('','private','captain','attestation') or exam_status not in ('','passed','failed','pending_review')
    or coalesce(p_filters->>'limit','20') !~ '^[0-9]{1,2}$'
    or coalesce(p_filters->>'offset','0') !~ '^[0-9]{1,6}$' then
    raise sqlstate 'PT400' using message='Некорректный фильтр';
  end if;
  page_limit := coalesce(p_filters->>'limit','20')::integer;
  page_offset := coalesce(p_filters->>'offset','0')::integer;
  if page_limit not between 1 and 50 or page_offset>100000 then
    raise sqlstate 'PT400' using message='Некорректная страница';
  end if;
  select coalesce(jsonb_agg(to_jsonb(a) order by a.submitted_at desc,a.id desc),'[]'::jsonb) into results from (
    select id,exam_slug,nickname,score,total,pass_percent,status,submitted_at
    from public.pd_exam_attempts
    where (exam='' or exam_slug=exam) and (exam_status='' or status=exam_status)
    order by submitted_at desc,id desc limit page_limit+1 offset page_offset
  ) a;
  return jsonb_build_object('ok',true,'items',results-page_limit,'has_more',jsonb_array_length(results)>page_limit,
    'next_offset',case when jsonb_array_length(results)>page_limit then page_offset+page_limit end);
end;
$$;
notify pgrst,'reload schema';
commit;
