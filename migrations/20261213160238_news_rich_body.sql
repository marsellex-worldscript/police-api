begin;
alter table public.pd_news_posts add column body_html text;
grant select(body_html) on public.pd_news_posts to anon,authenticated;
create or replace function pd_admin_read_private.news(p_session_token text, p_offset integer)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  if coalesce(pd_admin_read_private.read(p_session_token,'me',null) #>> '{user,role}','') not in ('admin','developer','minister') then
    raise sqlstate 'PT403' using message = 'Недостаточно прав';
  end if;
  return jsonb_build_object(
    'ok', true,
    'items', coalesce((
      select jsonb_agg(to_jsonb(post) order by post.created_at desc, post.id desc)
      from (
        select id, category, category_color, title, image_url, body, body_html, mirror_to_vk, version, created_at
        from public.pd_news_posts
        order by created_at desc, id desc
        offset greatest(coalesce(p_offset, 0), 0) limit 16
      ) post
    ), '[]'::jsonb),
    'images', coalesce((
      select jsonb_agg(value order by touched_at desc, asset_key)
      from (
        select value, touched_at, asset_key from public.pd_news_editor_assets
        where kind = 'image' order by touched_at desc, asset_key limit 10
      ) recent
    ), '[]'::jsonb),
    'categories', coalesce((
      select jsonb_agg(jsonb_build_object('name', value, 'color', color) order by touched_at desc, asset_key)
      from (
        select value, color, touched_at, asset_key from public.pd_news_editor_assets
        where kind = 'category' order by touched_at desc, asset_key limit 10
      ) recent
    ), '[]'::jsonb)
  );
end;
$$;
notify pgrst,'reload schema';
commit;
