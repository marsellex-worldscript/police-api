create or replace function public.pd_complaint_poll_finish(p_from timestamptz,p_until timestamptz,p_topics jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  checkpoint timestamptz;
  notices integer;
begin
  select checked_through into checkpoint from pd_admin_read_private.complaint_checkpoint where singleton for update;
  if checkpoint<>p_from or p_until<=checkpoint or p_until>now() then
    return jsonb_build_object('advanced',false);
  end if;
  if jsonb_typeof(p_topics) is distinct from 'array' or jsonb_array_length(p_topics)>200 then
    raise sqlstate 'PT400' using message='Некорректный список тем';
  end if;
  with topics as (
    select distinct on (t.id) t.* from jsonb_to_recordset(p_topics) as t
      (id bigint,nickname text,author text,title text,url text,created_at timestamptz)
    where t.id>0 and t.url ~ ('^https://forum[.]gta-samp[.]ru/index[.]php[?]/topic/'||t.id||'(-[^/?#]+)?/$')
      and t.created_at>checkpoint and t.created_at<=p_until and length(t.nickname) between 2 and 80
    order by t.id,t.created_at
  ), targets as (
    select t.*,m.login from topics t cross join lateral (
      select min(lower(w.login)) as login from public.ws_profiles w
      where lower(regexp_replace(btrim(w.nickname),'[[:space:]_]+',' ','g'))=
        lower(regexp_replace(btrim(t.nickname),'[[:space:]_]+',' ','g'))
      having count(distinct lower(w.login))=1
    ) m
  ), new_ids as (
    insert into pd_admin_read_private.complaint_deliveries(login,topic_id)
    select login,id from targets on conflict do nothing returning login,topic_id
  ), grouped as (
    select t.login,jsonb_agg(jsonb_build_object('title',left(t.title,250),'author',coalesce(nullif(left(t.author,100),''),'Не указан'),
      'url',t.url) order by t.created_at desc,t.id desc) as entries
    from targets t join new_ids n on n.login=t.login and n.topic_id=t.id group by t.login
  ), written as (
    insert into pd_admin_read_private.site_notices(recipient,message,link,complaints)
    select login,case when jsonb_array_length(entries)>1 then 'На тебя написали несколько жалоб в гос. фракциях!'
      else 'На тебя написали жалобу в гос. фракциях!' end,entries->0->>'url',entries from grouped
    returning recipient,message,complaints
  ), queued as (
    insert into pd_admin_read_private.complaint_vk_outbox(login,vk_id,kind,message,expires_at)
    select n.recipient,v.vk_id,'notice',left(n.message||E'\n\n'||(
      select string_agg('Жалоба от '||(c->>'author')||'. '||(c->>'title')||E'\n'||(c->>'url'),E'\n\n')
      from jsonb_array_elements(n.complaints) c),3500),now()+interval '2 days'
    from written n join pd_admin_read_private.complaint_vk_settings v on v.login=n.recipient and v.confirmed
  )
  select count(*) into notices from written;
  update pd_admin_read_private.complaint_checkpoint set checked_through=p_until where singleton;
  return jsonb_build_object('advanced',true,'notices',notices);
end;
$$;
