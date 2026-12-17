-- WH-595 (rework 1): read-only facility admin contact from public.user_profiles.
-- Selects the oldest active, approved, non-deleted, non-service admin (falling back to
-- supervisor), exposed only to authenticated get-config (via service_role RPC) and
-- OTP-verified pending/rejected/disabled operator_enrollment_status callers.

CREATE FUNCTION warehouse_security.facility_admin_contact() RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
  SELECT COALESCE(
    (SELECT jsonb_build_object(
       'name', COALESCE(NULLIF(btrim(name), ''), NULLIF(btrim(display_name), ''), ''),
       'phone', '+' || mobile)
     FROM public.user_profiles
     WHERE role IN ('admin', 'supervisor')
       AND COALESCE(active, false) = true
       AND enrollment_status = 'approved'
       AND deleted_at IS NULL
       AND COALESCE(is_service_account, false) = false
       AND mobile ~ '^91[0-9]{10}$'
     ORDER BY (role = 'admin') DESC, created_at ASC, id ASC
     LIMIT 1),
    jsonb_build_object('name', '', 'phone', '')
  );
$$;

ALTER FUNCTION warehouse_security.facility_admin_contact() OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_security.facility_admin_contact() FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.get_facility_admin_contact() RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
  SELECT warehouse_security.facility_admin_contact();
$$;

ALTER FUNCTION public.get_facility_admin_contact() OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION public.get_facility_admin_contact() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_facility_admin_contact() TO service_role;

CREATE OR REPLACE FUNCTION public.operator_enrollment_status(p_token text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions'
    AS $_$
DECLARE state text;
BEGIN
  -- WH-114 (migration 154): enrolment tokens belong to the operator mode.
  IF COALESCE((SELECT value FROM warehouse_security.auth_config WHERE key='auth_mode'),'') <> 'operator' THEN
    RETURN jsonb_build_object('success',false,'code','unavailable');
  END IF;
  IF p_token IS NULL OR p_token !~ '^[0-9a-f]{64}$' THEN RETURN jsonb_build_object('success',false,'code','invalid_token'); END IF;
  SELECT p.enrollment_status INTO state FROM warehouse_security.enrollment_tokens t
    JOIN public.user_profiles p ON p.auth_user_id=t.user_id
    WHERE t.token_hash=encode(extensions.digest(p_token,'sha256'),'hex') AND t.expires_at>now();
  IF state IS NULL THEN RETURN jsonb_build_object('success',false,'code','invalid_token'); END IF;
  IF state IN ('pending', 'rejected', 'disabled') THEN
    RETURN jsonb_build_object('success', true, 'data', jsonb_build_object('status', state, 'contact', warehouse_security.facility_admin_contact()));
  END IF;
  RETURN jsonb_build_object('success', true, 'data', jsonb_build_object('status', state));
END $_$;

NOTIFY pgrst, 'reload schema';
