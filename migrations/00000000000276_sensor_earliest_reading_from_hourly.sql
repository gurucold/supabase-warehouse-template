-- WH-54: include 24-month sensor_hourly alongside 90-day sensor_readings when computing
-- first_reading_at / earliest_reading_at on get_sensor_device(uuid) so long-range chips
-- (6 months, 1 year, 2 years) appear on sensors older than 90 days.
-- (get_sensor_polling_data is updated in migrations/definitions/get_sensor_polling_data.sql;
-- get_sensor_report_devices already reads both tables via LEAST.)
--
-- Patched by text with a marker count; no role, table, column, grant, owner, search_path or
-- volatility changes. The pg_temp helper is dropped at the end.

DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[]);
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

SELECT pg_temp.patch_function('public.get_sensor_device(uuid)'::regprocedure, ARRAY[
$m$  SELECT min(r.measured_at) INTO v_first FROM public.sensor_readings r WHERE r.device_id = p_device_id;$m$
], ARRAY[
$m$  -- WH-54: read both 24-month sensor_hourly and 90-day sensor_readings (LEAST ignores NULL when one table is empty).
  SELECT LEAST((SELECT min(h.hour) FROM public.sensor_hourly h WHERE h.device_id = p_device_id),
               (SELECT min(r.measured_at) FROM public.sensor_readings r WHERE r.device_id = p_device_id))
    INTO v_first;$m$
]);

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
