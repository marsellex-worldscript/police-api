create table pd_admin_read_private.minister_order_images (
  order_id uuid primary key references pd_admin_read_private.minister_orders(id) on delete cascade,
  images jsonb not null check (jsonb_typeof(images)='array'),
  image_count integer generated always as (jsonb_array_length(images)) stored check (image_count between 1 and 6)
);
alter table pd_admin_read_private.minister_order_images enable row level security;
revoke all on pd_admin_read_private.minister_order_images from public,anon,authenticated;

create or replace function pd_admin_read_private.minister_orders_list(p_token text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare viewer jsonb:=pd_admin_read_private.minister_orders_access(p_token);
begin
  return jsonb_build_object('ok',true,'manage',viewer->>'role' in ('minister','admin','developer'),
    'developer',viewer->>'role'='developer','department',viewer->>'department','now',now(),
    'items',coalesce((select jsonb_agg(
      (to_jsonb(o)-array['created_by','report_by','decision_by','deleted_at','deleted_by']) ||
      jsonb_build_object(
        'author',coalesce(nullif(btrim(author.nickname),''),o.created_by),
        'author_identity',jsonb_build_object(
          'role',roles.role,'department',roles.department,'roles',roles.roles,
          'avatar_url',case
            when btrim(author.avatar_path) ~ '^[a-zA-Z0-9_.-]+(/[a-zA-Z0-9_.-]+)*$' and strpos(author.avatar_path,'..')=0
              then 'https://pbwgvyhchpzmgqjyqxzv.supabase.co/storage/v1/object/public/ws-avatars/'||btrim(author.avatar_path)
            when starts_with(author.avatar_url,'https://pbwgvyhchpzmgqjyqxzv.supabase.co/storage/v1/object/public/ws-avatars/')
              and author.avatar_url !~ '[<>[:space:]]' then author.avatar_url
          end),
        'attachment_count',coalesce(images.image_count,0),
        'reporter',coalesce(reporter.nickname,o.report_by),
        'reviewer',coalesce(reviewer.nickname,o.decision_by))
      order by o.ends_on desc,o.created_at desc)
      from pd_admin_read_private.minister_orders o
      left join public.ws_profiles author on author.login=o.created_by
      left join public.pd_ws_roles roles on roles.login=o.created_by
      left join public.ws_profiles reporter on reporter.login=o.report_by
      left join public.ws_profiles reviewer on reviewer.login=o.decision_by
      left join pd_admin_read_private.minister_order_images images on images.order_id=o.id
      where o.deleted_at is null),'[]'::jsonb));
end;
$$;

alter function pd_admin_read_private.minister_orders_write(text,text,jsonb) rename to minister_orders_write_record;
revoke all on function pd_admin_read_private.minister_orders_write_record(text,text,jsonb) from public,anon,authenticated;

create function pd_admin_read_private.minister_orders_write(p_token text,p_action text,p_data jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  result jsonb:=pd_admin_read_private.minister_orders_write_record(p_token,p_action,p_data-'attachments');
  v_order_id uuid:=(result->>'id')::uuid;
  attachment jsonb;
  items jsonb:='[]'::jsonb;
  encoded text;
  label text;
  bytes bytea;
begin
  if p_action in ('create','edit') and p_data ? 'attachments' then
    if jsonb_typeof(p_data->'attachments') is distinct from 'array' then
      raise sqlstate 'PT400' using message='Проверьте изображения поручения';
    end if;
    if jsonb_array_length(p_data->'attachments')>6 then
      raise sqlstate 'PT400' using message='К поручению можно добавить до шести изображений';
    end if;
    for attachment in select value from jsonb_array_elements(p_data->'attachments') loop
      encoded:=attachment->>'base64';
      label:=btrim(coalesce(attachment->>'comment',''));
      if encoded is null or char_length(encoded)>400000 or char_length(encoded)%4<>0
        or encoded !~ '^[A-Za-z0-9+/]+={0,2}$' or char_length(label)>400 then
        raise sqlstate 'PT400' using message='Изображение должно быть до 300 КБ, комментарий — до 400 символов';
      end if;
      bytes:=decode(encoded,'base64');
      if octet_length(bytes)<16 or octet_length(bytes)>300000
        or substring(bytes from 1 for 4)<>decode('52494646','hex')
        or substring(bytes from 9 for 4)<>decode('57454250','hex') then
        raise sqlstate 'PT400' using message='Проверьте формат изображения WebP и размер до 300 КБ';
      end if;
      items:=items || jsonb_build_array(jsonb_build_object('base64',encoded,'comment',label));
    end loop;
    if items='[]'::jsonb then
      delete from pd_admin_read_private.minister_order_images i where i.order_id=v_order_id;
    else
      insert into pd_admin_read_private.minister_order_images as i (order_id,images)
      values (v_order_id,items)
      on conflict on constraint minister_order_images_pkey do update set images=excluded.images;
    end if;
  end if;
  return result;
end;
$$;

create function pd_admin_read_private.minister_order_images(p_token text,p_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
  perform pd_admin_read_private.minister_orders_access(p_token);
  select jsonb_build_object('version',o.version,'items',coalesce(i.images,'[]'::jsonb)) into result
  from pd_admin_read_private.minister_orders o
  left join pd_admin_read_private.minister_order_images i on i.order_id=o.id
  where o.id=p_id and o.deleted_at is null;
  if not found then raise sqlstate 'PT404' using message='Поручение не найдено'; end if;
  return result;
end;
$$;

create or replace function public.pd_minister_order_write(p_token text,p_action text,p_data jsonb)
returns jsonb language sql security invoker set search_path='' as $$
  select pd_admin_read_private.minister_orders_write(p_token,p_action,p_data);
$$;
create function public.pd_minister_order_images(p_token text,p_id uuid)
returns jsonb language sql stable security invoker set search_path='' as $$
  select pd_admin_read_private.minister_order_images(p_token,p_id);
$$;

revoke all on function pd_admin_read_private.minister_orders_write(text,text,jsonb),
  pd_admin_read_private.minister_order_images(text,uuid),public.pd_minister_order_images(text,uuid) from public;
grant execute on function pd_admin_read_private.minister_orders_write(text,text,jsonb),
  pd_admin_read_private.minister_order_images(text,uuid),public.pd_minister_order_images(text,uuid) to anon,authenticated;
