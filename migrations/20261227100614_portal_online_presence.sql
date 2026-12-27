CREATE TABLE pd_admin_read_private.portal_presence (
  token_hash text PRIMARY KEY REFERENCES public.ws_sessions(token_hash) ON DELETE CASCADE,
  seen_at timestamptz NOT NULL
);
ALTER TABLE pd_admin_read_private.portal_presence ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON pd_admin_read_private.portal_presence FROM PUBLIC, anon, authenticated;
CREATE INDEX portal_presence_seen_at_idx ON pd_admin_read_private.portal_presence(seen_at);

CREATE FUNCTION public.pd_portal_online(p_token text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_now timestamptz := statement_timestamp();
  v_hash text;
  v_login text;
BEGIN
  IF p_token ~* '^[a-f0-9]{64}$' THEN
    v_hash := encode(extensions.digest(lower(p_token), 'sha256'), 'hex');
    SELECT s.login INTO v_login
    FROM public.ws_sessions s
    WHERE s.token_hash = v_hash
      AND EXISTS (SELECT FROM pd_admin_read_private.site_session_info(v_hash))
    FOR KEY SHARE;
    IF v_login IS NOT NULL THEN
      INSERT INTO pd_admin_read_private.portal_presence AS p(token_hash, seen_at)
      VALUES (v_hash, v_now)
      ON CONFLICT (token_hash) DO UPDATE SET seen_at = excluded.seen_at
      WHERE p.seen_at < excluded.seen_at - interval '20 seconds';
    END IF;
  END IF;

  RETURN jsonb_build_object('items', coalesce((
    SELECT jsonb_agg(jsonb_build_object(
      'login', active.login, 'role', coalesce(r.role, 'user'), 'role_department', r.department
    ) ORDER BY active.login)
    FROM (
      SELECT DISTINCT session.login
      FROM pd_admin_read_private.portal_presence p
      CROSS JOIN LATERAL pd_admin_read_private.site_session_info(p.token_hash) session
      WHERE p.seen_at >= v_now - interval '90 seconds'
        AND session.login ~ '^[a-z0-9_.-]{3,32}$'
        AND EXISTS (SELECT FROM public.ws_profiles w WHERE lower(w.login) = session.login)
    ) AS active
    LEFT JOIN public.pd_ws_roles r ON r.login = active.login
  ), '[]'::jsonb));
END;
$function$;

REVOKE ALL ON FUNCTION public.pd_portal_online(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pd_portal_online(text) TO anon, authenticated;
