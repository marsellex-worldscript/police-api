begin;

alter table public.pd_exam_questions
  add column image_url text;

create or replace function pd_admin_read_private.exam_chapter_editor(p_token text,p_slug text)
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
      select id,exam_slug,chapter,question_order,title,description,answer_mode,allow_custom,options,accepted_text,rp_steps,image_url,created_at
      from public.pd_exam_questions where exam_slug=p_slug order by chapter,question_order,created_at,id limit 1000
    ) q
  ),'[]'::jsonb));
end;
$$;

commit;
