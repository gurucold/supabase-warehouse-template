-- WH-444, topic "dispatch recent vehicles": public.get_recent_vehicles(p_customer_id), a customer's last five DIFFERENT vehicle registrations
-- from their own live dispatches, most recent first, for the Create dispatch form's strip of vehicles. get_vehicle_suggestions (baseline)
-- is not used for it: it ranks by use count over GRNs and dispatches of the last 120 days, falls back to other customers' vehicles, and
-- is asked for one.
--  * Own dispatches only (customer_id = p_customer_id, deleted_at IS NULL, a registration that is not blank); never another customer's.
--  * Different = the same after the app's own comparison: white space collapsed to one space, trimmed, upper case (the app saves
--    normalizeVehicle(x).toUpperCase()). The answer is that form. Most recent = the latest disp_date (created_at when it has none).
--  * Answer { success: true, data: [text, ...] }, at most five, [] when the customer has none. A NULL customer id is refused.
--  * Roles: as the other dispatch reads (administrators, supervisors, staff; a customer account is refused by the final ELSE); the name is
--    in migrations/definitions/00_authorize_rpc.sql.
--  * A partial index serves the read (one customer's dispatches by date). No pg_temp helper is left behind; no role is created, altered
--    or dropped.

CREATE INDEX IF NOT EXISTS idx_dispatch_customer_recent_vehicle
  ON public.dispatch (customer_id, (COALESCE(disp_date, created_at)) DESC)
  WHERE deleted_at IS NULL AND registration IS NOT NULL;

CREATE FUNCTION public.get_recent_vehicles(p_customer_id uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_data jsonb;
BEGIN
  PERFORM warehouse_security.authorize_rpc('get_recent_vehicles', jsonb_build_object('p_customer_id', p_customer_id));
  IF p_customer_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'message', 'Customer is required');
  END IF;
  SELECT COALESCE(jsonb_agg(r.reg ORDER BY r.last_at DESC, r.reg), '[]'::jsonb)
    INTO v_data
    FROM (
      SELECT x.reg, max(x.at) AS last_at
        FROM (
          SELECT upper(btrim(regexp_replace(d.registration, '\s+', ' ', 'g'))) AS reg,
                 COALESCE(d.disp_date, d.created_at) AS at
            FROM public.dispatch d
           WHERE d.customer_id = p_customer_id
             AND d.deleted_at IS NULL
             AND d.registration IS NOT NULL
        ) x
       WHERE x.reg <> ''
       GROUP BY x.reg
       ORDER BY max(x.at) DESC, x.reg
       LIMIT 5
    ) r;
  RETURN jsonb_build_object('success', true, 'data', v_data);
END;
$$;

ALTER FUNCTION public.get_recent_vehicles(uuid) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION public.get_recent_vehicles(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_recent_vehicles(uuid) TO authenticated, service_role;
COMMENT ON FUNCTION public.get_recent_vehicles(uuid) IS
  'WH-444: a customer''s last five different vehicle registrations from their own live dispatches, most recent first.';

NOTIFY pgrst, 'reload schema';
