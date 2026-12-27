-- Resolve the actor from the site session and keep permission checks in the role service.
CREATE FUNCTION public.pd_site_change_role(
  p_token text, p_target text, p_role text, p_department text, p_revoke boolean
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  actor text := pd_admin_read_private.read(p_token, 'me', NULL)#>>'{user,login}';
  target text := lower(btrim(p_target));
  dept text := CASE WHEN p_role IN ('leader','senior') THEN p_department ELSE 'ALL' END;
BEGIN
  IF nullif(actor, '') IS NULL THEN
    RAISE sqlstate 'PT401' USING message = 'Войдите в профиль';
  END IF;
  IF target IS NULL OR target !~ '^[a-z0-9_.-]{3,32}$' THEN
    RAISE sqlstate 'PT400' USING message = 'Выберите пользователя';
  END IF;
  IF p_role IS NULL OR p_role NOT IN ('developer','admin','minister','leader','senior','swat_commander','fbi_hrt_director','officer') THEN
    RAISE sqlstate 'PT400' USING message = 'Выберите роль';
  END IF;
  IF dept IS NULL OR dept NOT IN ('LSPD','SFPD','LVPD','ALL')
    OR (p_role IN ('leader','senior') AND dept='ALL') THEN
    RAISE sqlstate 'PT400' USING message = 'Выберите департамент';
  END IF;
  RETURN public.pd_ws_change_role(actor, target, p_role, dept, coalesce(p_revoke,false));
END;
$function$;
REVOKE ALL ON FUNCTION public.pd_site_change_role(text,text,text,text,boolean) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.pd_site_change_role(text,text,text,text,boolean) TO anon,authenticated;
