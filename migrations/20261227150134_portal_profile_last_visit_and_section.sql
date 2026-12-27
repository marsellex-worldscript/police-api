ALTER TABLE pd_admin_read_private.portal_presence ADD COLUMN section text;
CREATE TABLE pd_admin_read_private.portal_last_visit (
  login text PRIMARY KEY CHECK (login ~ '^[a-z0-9_.-]{3,32}$'),
  seen_at timestamptz NOT NULL
);
ALTER TABLE pd_admin_read_private.portal_last_visit ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON pd_admin_read_private.portal_last_visit FROM PUBLIC,anon,authenticated;

-- Preserve the most recent site heartbeat already recorded for each account.
INSERT INTO pd_admin_read_private.portal_last_visit(login,seen_at)
SELECT lower(btrim(s.login)),max(p.seen_at)
FROM pd_admin_read_private.portal_presence p
JOIN public.ws_sessions s USING (token_hash)
WHERE lower(btrim(s.login)) ~ '^[a-z0-9_.-]{3,32}$'
GROUP BY lower(btrim(s.login));

CREATE FUNCTION public.pd_portal_activity(p_token text,p_section text,p_target text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  checked_at timestamptz := statement_timestamp();
  token_key text;
  viewer_login text;
  section_key text := CASE WHEN p_section IN ('index','chiefs','orders','leadership','profile','player','news','handbook','employees','quests','battle-pass','bonuses','gatherings','thefts','reestr','exams','binder-guide','frozen-points','suggestions') THEN p_section END;
  target_login text := lower(btrim(p_target));
  roster jsonb;
  recent timestamptz;
  active_section text;
  is_online boolean := false;
BEGIN
  IF p_token ~* '^[a-f0-9]{64}$' THEN
    token_key:=encode(extensions.digest(lower(p_token),'sha256'),'hex');
    SELECT lower(btrim(s.login)) INTO viewer_login FROM public.ws_sessions s
    WHERE s.token_hash=token_key AND EXISTS (SELECT FROM pd_admin_read_private.site_session_info(token_key))
    FOR KEY SHARE;
    IF viewer_login ~ '^[a-z0-9_.-]{3,32}$' THEN
      INSERT INTO pd_admin_read_private.portal_presence AS p(token_hash,seen_at,section)
      VALUES(token_key,checked_at,section_key)
      ON CONFLICT(token_hash) DO UPDATE SET seen_at=excluded.seen_at,section=excluded.section
      WHERE p.seen_at<excluded.seen_at AND
        (p.seen_at<excluded.seen_at-interval '20 seconds' OR p.section IS DISTINCT FROM excluded.section);
      IF FOUND THEN
        INSERT INTO pd_admin_read_private.portal_last_visit AS p(login,seen_at)
        VALUES(viewer_login,checked_at)
        ON CONFLICT(login) DO UPDATE SET seen_at=excluded.seen_at WHERE p.seen_at<excluded.seen_at;
      END IF;
    END IF;
  END IF;
  roster:=public.pd_portal_online(NULL);
  IF target_login ~ '^[a-z0-9_.-]{3,32}$'
    AND EXISTS(SELECT FROM public.ws_profiles w WHERE lower(w.login)=target_login)
    AND NOT EXISTS(SELECT FROM pd_admin_read_private.profile_archive a WHERE a.login=target_login AND a.archived) THEN
    SELECT v.seen_at INTO recent FROM pd_admin_read_private.portal_last_visit v WHERE v.login=target_login;
    SELECT p.section INTO active_section
    FROM pd_admin_read_private.portal_presence p
    JOIN public.ws_sessions s USING (token_hash)
    WHERE lower(btrim(s.login))=target_login
      AND p.seen_at>=checked_at-interval '90 seconds'
      AND EXISTS(SELECT FROM pd_admin_read_private.site_session_info(p.token_hash))
    ORDER BY p.seen_at DESC,p.token_hash LIMIT 1;
    is_online:=FOUND;
  END IF;
  RETURN roster||jsonb_build_object('profile',jsonb_build_object(
    'online',is_online,'section',active_section,
    'seconds_ago',CASE WHEN recent IS NOT NULL THEN greatest(0,floor(extract(epoch FROM checked_at-recent))) END
  ));
END;
$function$;
REVOKE ALL ON FUNCTION public.pd_portal_activity(text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.pd_portal_activity(text,text,text) TO anon,authenticated;
