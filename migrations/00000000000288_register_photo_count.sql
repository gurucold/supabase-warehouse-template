-- Migration 288: the day's count of register pages read from a photo (WH-706, topic "register_photo_count").
--
-- The edge function read-grn-page sends one photographed page of the paper GRN register to the Claude API and answers what is written on
-- it. Each reading costs the facility money, so a person has a number of readings a day, counted here before the photo is sent.
--
--  1. warehouse_security.register_photo_reads: one row per person and day of the facility (India), with the readings taken. A count
--     only: nothing of a photo or of what was read. No grant to any app role and no policy.
--  2. warehouse_security.register_photo_limit(): the limit. auth_config key register_photo_daily_limit, a whole number up to 99999
--     (0: nobody may read a page), set by the operator as the SMS ceilings are; 60 when it is absent or is not such a number.
--  3. public.register_photo_check(p_gr_no): may the caller read a page, and has the caller reached the limit (writes nothing). With a
--     GRN number it also answers whether a GRN has it, a deleted one included: the rule save_grn refuses by. (check_grn_exists leaves
--     deleted GRNs out and stays as it is for its other callers.)
--     {success:true, data:{limit, used, reached, number_used}}; number_used is null without a number.
--  4. public.register_photo_take(): takes one of today's readings, or refuses when none is left. One statement on one row, so two
--     requests at the same moment cannot pass the limit. {success:true, data:{taken, limit, used}}.
--     Both are for those who may create a GRN (definitions/00_authorize_rpc.sql, beside save_grn): never a customer account.
--  5. run_database_retention removes the counts with the other rate-limit records (retention key ephemeral_auth, 7 days).
--
-- No role is created, altered or dropped.

-- ===== 1. the table =====
CREATE TABLE warehouse_security.register_photo_reads (
  user_id uuid NOT NULL,
  day     date NOT NULL,
  reads   integer NOT NULL CHECK (reads > 0),
  PRIMARY KEY (user_id, day)
);
ALTER TABLE warehouse_security.register_photo_reads OWNER TO supabase_admin;
ALTER TABLE warehouse_security.register_photo_reads ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE warehouse_security.register_photo_reads FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON TABLE warehouse_security.register_photo_reads IS
  'Register pages read from a photo, per person and day (WH-706, migration 288). A count only, nothing of the photo or the reading. Removed after the ephemeral_auth retention days.';

-- ===== 2. the limit =====
CREATE FUNCTION warehouse_security.register_photo_limit() RETURNS integer
 LANGUAGE sql STABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
  SELECT COALESCE((SELECT c.value::integer FROM warehouse_security.auth_config c
                    WHERE c.key = 'register_photo_daily_limit' AND c.value ~ '^[0-9]{1,5}$'), 60)
$$;
ALTER FUNCTION warehouse_security.register_photo_limit() OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_security.register_photo_limit() FROM PUBLIC, anon, authenticated, service_role;

-- ===== 3. the check =====
CREATE FUNCTION public.register_photo_check(p_gr_no text DEFAULT NULL) RETURNS jsonb
 LANGUAGE plpgsql STABLE
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE
  v_limit integer;
  v_used integer;
BEGIN
  PERFORM warehouse_security.authorize_rpc('register_photo_check', jsonb_build_object());
  v_limit := warehouse_security.register_photo_limit();
  v_used := COALESCE((SELECT r.reads FROM warehouse_security.register_photo_reads r
                       WHERE r.user_id = auth.uid() AND r.day = warehouse_security.business_date(now())), 0);
  RETURN jsonb_build_object('success', true, 'data', jsonb_build_object(
    'limit', v_limit, 'used', v_used, 'reached', v_used >= v_limit,
    'number_used', CASE WHEN p_gr_no IS NOT NULL THEN EXISTS (SELECT 1 FROM public.goodsreceived g WHERE g.gr_no = p_gr_no) END));
END $function$;
ALTER FUNCTION public.register_photo_check(text) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION public.register_photo_check(text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.register_photo_check(text) TO authenticated;
COMMENT ON FUNCTION public.register_photo_check(text) IS
  'WH-706 (migration 288): whether the caller may read a register page and has reached the day''s limit; with a number, whether a GRN has it, deleted ones included (the rule of save_grn). Writes nothing.';

-- ===== 4. taking a reading =====
CREATE FUNCTION public.register_photo_take() RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE
  v_user uuid := auth.uid();
  v_limit integer;
  v_used integer;
BEGIN
  PERFORM warehouse_security.authorize_rpc('register_photo_take', jsonb_build_object());
  v_limit := warehouse_security.register_photo_limit();
  -- The second request on the same row waits for the first and then sees its count, so the limit holds for simultaneous requests too.
  IF v_limit > 0 THEN
    INSERT INTO warehouse_security.register_photo_reads AS r (user_id, day, reads)
    VALUES (v_user, warehouse_security.business_date(now()), 1)
    ON CONFLICT (user_id, day) DO UPDATE SET reads = r.reads + 1 WHERE r.reads < v_limit
    RETURNING r.reads INTO v_used;
  END IF;
  RETURN jsonb_build_object('success', true, 'data', jsonb_build_object(
    'taken', v_used IS NOT NULL, 'limit', v_limit, 'used', COALESCE(v_used, v_limit)));
END $function$;
ALTER FUNCTION public.register_photo_take() OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION public.register_photo_take() FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.register_photo_take() TO authenticated;
COMMENT ON FUNCTION public.register_photo_take() IS
  'WH-706 (migration 288): counts one reading of a register page for the caller today, or answers taken false when the day''s limit is reached. Called before the photo is sent to the Claude API.';

-- ===== 5. retention =====
-- Written against run_database_retention as migration 209 left it. Migration 191's helper: every marker must match once, and no
-- replacement may contain its own marker.
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF array_length(p_old, 1) IS DISTINCT FROM array_length(p_new, 1) THEN
    RAISE EXCEPTION '%: the marker list and the replacement list differ in length', p_function;
  END IF;
  FOR i IN 1 .. array_length(p_old, 1) LOOP
    IF position(p_old[i] IN p_new[i]) > 0 THEN
      RAISE EXCEPTION '%: the replacement of marker % contains the marker', p_function, i;
    END IF;
    v_count := (length(v_def) - length(replace(v_def, p_old[i], ''))) / length(p_old[i]);
    IF v_count <> 1 THEN
      RAISE EXCEPTION '%: expected marker % once, found % times', p_function, i, v_count;
    END IF;
    v_def := replace(v_def, p_old[i], p_new[i]);
  END LOOP;
  EXECUTE v_def;
END $$;

SELECT pg_temp.patch_function('warehouse_maintenance.run_database_retention(timestamptz, boolean)'::regprocedure, ARRAY[
$m$ result := result || jsonb_build_object('ip_rate_limits', affected);
    DELETE FROM public.idempotency_keys$m$,
$m$      'ip_rate_limits', (SELECT count(*) FROM public.ip_rate_limits WHERE updated_at < auth_cutoff),
      'idempotency_keys'$m$
], ARRAY[
$m$ result := result || jsonb_build_object('ip_rate_limits', affected);
    -- Migration 288 (WH-706): the per-day counts of register pages read from a photo.
    DELETE FROM warehouse_security.register_photo_reads WHERE day < warehouse_security.business_date(auth_cutoff);
    GET DIAGNOSTICS affected = ROW_COUNT; result := result || jsonb_build_object('register_photo_reads', affected);
    DELETE FROM public.idempotency_keys$m$,
$m$      'ip_rate_limits', (SELECT count(*) FROM public.ip_rate_limits WHERE updated_at < auth_cutoff),
      'register_photo_reads', (SELECT count(*) FROM warehouse_security.register_photo_reads WHERE day < warehouse_security.business_date(auth_cutoff)),
      'idempotency_keys'$m$
]);

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);
