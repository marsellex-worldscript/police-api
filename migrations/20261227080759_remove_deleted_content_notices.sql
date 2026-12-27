-- Keep only notifications whose linked news post or gathering still exists.
CREATE FUNCTION pd_admin_read_private.remove_deleted_content_notices()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF TG_TABLE_SCHEMA = 'public' AND TG_TABLE_NAME = 'pd_news_posts' THEN
    DELETE FROM pd_admin_read_private.site_notices
    WHERE link = 'news.html?post=' || OLD.id;
  ELSIF TG_TABLE_SCHEMA = 'pd_admin_read_private' AND TG_TABLE_NAME = 'gatherings' THEN
    DELETE FROM pd_admin_read_private.site_notices
    WHERE link IN (
      'gatherings.html?event=' || OLD.id,
      'gatherings.html?view=mine&event=' || OLD.id
    );
  END IF;
  RETURN OLD;
END;
$function$;

REVOKE ALL ON FUNCTION pd_admin_read_private.remove_deleted_content_notices()
FROM PUBLIC, anon, authenticated;

CREATE TRIGGER pd_news_cleanup_site_notices
AFTER DELETE ON public.pd_news_posts
FOR EACH ROW EXECUTE FUNCTION pd_admin_read_private.remove_deleted_content_notices();

CREATE TRIGGER pd_gathering_cleanup_site_notices
AFTER DELETE ON pd_admin_read_private.gatherings
FOR EACH ROW EXECUTE FUNCTION pd_admin_read_private.remove_deleted_content_notices();

DELETE FROM pd_admin_read_private.site_notices AS notice
WHERE (
  notice.link LIKE 'news.html?post=%'
  AND NOT EXISTS (
    SELECT 1 FROM public.pd_news_posts AS post
    WHERE 'news.html?post=' || post.id = notice.link
  )
) OR (
  (notice.link LIKE 'gatherings.html?event=%' OR notice.link LIKE 'gatherings.html?view=mine&event=%')
  AND NOT EXISTS (
    SELECT 1 FROM pd_admin_read_private.gatherings AS gathering
    WHERE notice.link IN (
      'gatherings.html?event=' || gathering.id,
      'gatherings.html?view=mine&event=' || gathering.id
    )
  )
);
