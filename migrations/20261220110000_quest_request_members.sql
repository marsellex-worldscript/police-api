begin;
alter table public.pd_quest_requests add column member_id uuid;
-- Keep the original ID even if a roster entry is deleted, so an old exchange
-- cannot be applied to a replacement employee with the same nickname.
grant select(member_id),insert(member_id) on public.pd_quest_requests to service_role;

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
       and lower(regexp_replace(btrim(m.nickname),'[[:space:]_]+',' ','g'))=
           lower(regexp_replace(btrim(r.nickname),'[[:space:]_]+',' ','g'));
     if cardinality(member_ids)>1 then
       raise sqlstate 'PT424' using message='Найдено несколько записей сотрудника в составе';
     end if;
   end if;
   select * into w from public.pd_quest_members
   where department=r.department and track=r.track and id=coalesce(r.member_id,member_ids[1]) for update;
   if not found then raise sqlstate 'PT404' using message='Запись сотрудника в составе не найдена'; end if;
   delta:=case when r.kind='reward' then -abs(r.points) else abs(r.points) end;
   if w.balance+delta<0 then raise sqlstate 'PT422' using message='Недостаточно баллов'; end if;
   update public.pd_quest_members set balance=balance+delta,updated_at=now() where id=w.id;
   insert into public.pd_quest_ledger(request_id,department,track,nickname,amount,description,performed_by)
      values(r.id,r.department,r.track,r.nickname,delta,r.item_title || case when r.item_id in ('senior_14','leader_14') then ' · ' || (case when r.quantity=1 then 100000 else r.quantity end)::text || ' $' else '' end,p_reviewer);
 end if;
 update public.pd_quest_requests set status=p_action,reviewed_by=p_reviewer,review_note=left(coalesce(p_note,''),1000),reviewed_at=now() where id=p_id;
 return jsonb_build_object('ok',true,'status',p_action);
end $function$;

commit;
