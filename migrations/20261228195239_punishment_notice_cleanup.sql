CREATE OR REPLACE FUNCTION pd_admin_read_private.remove_deleted_content_notices()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF TG_TABLE_SCHEMA = 'public' AND TG_TABLE_NAME = 'pd_news_posts' THEN
    DELETE FROM pd_admin_read_private.site_notices
    WHERE link = 'news.html?post=' || OLD.id;
  ELSIF TG_TABLE_SCHEMA = 'public' AND TG_TABLE_NAME = 'pd_punishments' THEN
    DELETE FROM pd_admin_read_private.site_notices
    WHERE link = 'reestr.html?entry=' || OLD.id;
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

CREATE TRIGGER pd_punishment_cleanup_site_notices
AFTER DELETE ON public.pd_punishments
FOR EACH ROW EXECUTE FUNCTION pd_admin_read_private.remove_deleted_content_notices();

DELETE FROM pd_admin_read_private.site_notices AS notice
WHERE notice.link ~ '^reestr[.]html[?]entry=[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
  AND NOT EXISTS (
    SELECT 1 FROM public.pd_punishments AS punishment
    WHERE notice.link = 'reestr.html?entry=' || punishment.id
  );
