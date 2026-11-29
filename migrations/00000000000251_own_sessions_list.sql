-- WH-432, topic "own_sessions_list". Named by topic; its number is taken when the work is assembled for main. It needs migrations 140
-- (session devices) and 248 (session device name) in the numbered chain before it.
--  1. public.list_own_sessions() returns up to 10 newest unexpired sessions of the caller (auth.uid()), with no user ID parameter.
--     Each row matches list_user_sessions (id, user_agent, device_name, created_ip masked /24 or /48, created_at, last_refreshed_at,
--     expires_at, is_current).
--  2. service_role without a sub claim (auth.uid() IS NULL) returns {success: true, data: {sessions: []}} without leaking any other
--     user's sessions.
--  3. migrations/definitions/00_authorize_rpc.sql admits list_own_sessions for every active role (admin, supervisor, staff, customer);
--     inactive, soft-deleted, and unauthenticated callers are refused with 42501.
--  4. Existing list_user_sessions(p_user_id uuid) and revoke_session(p_session_id uuid) are untouched.

CREATE FUNCTION public.list_own_sessions() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions'
    AS $$
DECLARE
  v_caller uuid := auth.uid();
  v_current text := auth.jwt()->>'session_id';
  v_sessions jsonb;
BEGIN
  PERFORM warehouse_security.authorize_rpc('list_own_sessions', jsonb_build_object());
  IF v_caller IS NULL THEN
    RETURN jsonb_build_object('success', true, 'data', jsonb_build_object('sessions', '[]'::jsonb));
  END IF;
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'id', s.id,
      'user_agent', s.user_agent,
      'device_name', s.device_name,
      -- Masked: IPv4 to its /24, IPv6 to its /48.
      'created_ip', CASE WHEN s.created_ip IS NULL THEN NULL
                         ELSE text(network(set_masklen(s.created_ip, CASE family(s.created_ip) WHEN 4 THEN 24 ELSE 48 END))) END,
      'created_at', s.created_at,
      'last_refreshed_at', COALESCE(s.last_refreshed_at, s.created_at),
      'expires_at', s.expires_at,
      'is_current', COALESCE(s.id::text = v_current, false)
    ) ORDER BY s.created_at DESC, s.id), '[]'::jsonb)
    INTO v_sessions
    FROM (
      SELECT id, user_agent, device_name, created_ip, created_at, last_refreshed_at, expires_at
        FROM warehouse_security.refresh_sessions
       WHERE user_id = v_caller
         AND expires_at > now()
       ORDER BY created_at DESC, id
       LIMIT 10
    ) s;
  RETURN jsonb_build_object('success', true, 'data', jsonb_build_object('sessions', v_sessions));
END $$;
ALTER FUNCTION public.list_own_sessions() OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION public.list_own_sessions() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.list_own_sessions() TO authenticated, service_role;
COMMENT ON FUNCTION public.list_own_sessions() IS 'WH-432: the caller''s own unexpired sessions (up to 10 newest, newest first, with source address masked to /24 or /48 and device_name). Any signed-in active role; service_role without sub returns an empty list.';

NOTIFY pgrst, 'reload schema';
