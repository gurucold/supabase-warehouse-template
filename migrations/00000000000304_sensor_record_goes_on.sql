-- Migration 304 (topic "sensor_record_goes_on", WH-747): a period of the temperature record goes on from what is stored when its readings are
-- deleted, a check reads only the last hour again, the report compares no period with every other, and the sensor charts can ask for one value
-- a day or a week. Faults W1, L8, L24 and L44 of the backend review.
--
--  1. W1: a sensor that was silent, or outside its limits, for more than the 90 days raw readings are kept lost that period: it was worked out
--     again from readings that no longer existed, so the gap was deleted and a too-warm time began later each day. The new table
--     warehouse_security.sensor_stretch_marks keeps, per sensor, the state of that work at a time ("through"): the last reading before it and
--     the out-of-range run open then (start, readings, worst reading, its limit). Mark 'base': where retention deleted up to, written in
--     run_database_retention before it deletes. Mark 'near': about an hour before the last check.
--  2. L8: derive_sensor_stretches starts at the 'near' mark, so a check reads about an hour and what is new, however long a period is open. A
--     reading that arrives late, from before that mark, makes the mark wrong: the work then starts, as before, at the oldest stretch the
--     reading can touch, or at the 'base' mark when that stretch began among deleted readings. Late readings correct a period as before.
--  3. The marks of the sensors a facility has now are made here from the stored stretches, the hourly rows and the readings still kept.
--     Gaps that were lost already are put back: where the hourly rows (kept 24 months) of a sensor have a hole of 89 days or more and no
--     "no readings" stretch says so, one is written with source 'hourly' and whole hours, by the rule of migration 186 for hourly rows. A
--     too-warm or too-cold time that was shortened already is not put back: the hourly rows show it only to the hour, and nothing is invented.
--  4. L24: get_temperature_report looked for the alert that covered a stretch among all stretches, for each. It now joins only those with an
--     alert of the same episode. The answer is the same.
--  5. L44: get_sensor_hourly takes a last parameter p_bucket: 'hour' (the default: the answer is as before), 'day' or 'week' (UTC, counted
--     from 1 January 1970, as the app does): one row per bucket with the lowest, highest and weighted average, and the number of readings
--     behind each average (temperature_count, humidity_count).
-- No API role can read or write the new table or call the maintenance functions.

-- ===== 1. The marks =====
CREATE TABLE warehouse_security.sensor_stretch_marks (
  device_id   uuid NOT NULL REFERENCES public.sensor_devices(id) ON DELETE CASCADE,
  mark        text NOT NULL CHECK (mark IN ('base', 'near')),
  through     timestamptz NOT NULL,
  last_at     timestamptz,
  last_hourly boolean NOT NULL DEFAULT false,
  kind        text CHECK (kind IN ('too_warm', 'too_cold')),
  started_at  timestamptz,
  readings    integer,
  worst       numeric,
  limit_value numeric,
  beyond      numeric,
  updated_at  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (device_id, mark),
  CHECK ((kind IS NULL) = (started_at IS NULL) AND (kind IS NULL) = (readings IS NULL))
);
ALTER TABLE warehouse_security.sensor_stretch_marks OWNER TO supabase_admin;
ALTER TABLE warehouse_security.sensor_stretch_marks ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE warehouse_security.sensor_stretch_marks FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON TABLE warehouse_security.sensor_stretch_marks IS
  'WH-747: per sensor, what its readings measured before "through" leave open: last_at (the last of them; last_hourly: the end of its hourly row) and the out-of-range run (kind, started_at, readings, worst, limit_value, beyond). base = up to where retention deleted readings, near = about an hour before the last check. Written and read by warehouse_maintenance.derive_sensor_stretches.';

CREATE FUNCTION warehouse_maintenance.keep_sensor_mark(p_device_id uuid, p_mark text, p_through timestamptz, p_last_at timestamptz,
  p_last_hourly boolean, p_kind text, p_started_at timestamptz, p_readings integer, p_worst numeric, p_limit numeric, p_beyond numeric)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'warehouse_security'
AS $function$
  INSERT INTO warehouse_security.sensor_stretch_marks AS k (device_id, mark, through, last_at, last_hourly, kind, started_at, readings, worst, limit_value, beyond)
  SELECT p_device_id, p_mark, p_through, p_last_at, COALESCE(p_last_hourly, false), p_kind,
         CASE WHEN p_kind IS NOT NULL THEN p_started_at END, CASE WHEN p_kind IS NOT NULL THEN p_readings END,
         CASE WHEN p_kind IS NOT NULL THEN p_worst END, CASE WHEN p_kind IS NOT NULL THEN p_limit END, CASE WHEN p_kind IS NOT NULL THEN p_beyond END
  ON CONFLICT (device_id, mark) DO UPDATE
    SET through = EXCLUDED.through, last_at = EXCLUDED.last_at, last_hourly = EXCLUDED.last_hourly, kind = EXCLUDED.kind,
        started_at = EXCLUDED.started_at, readings = EXCLUDED.readings, worst = EXCLUDED.worst, limit_value = EXCLUDED.limit_value,
        beyond = EXCLUDED.beyond, updated_at = now();
$function$;
ALTER FUNCTION warehouse_maintenance.keep_sensor_mark(uuid, text, timestamptz, timestamptz, boolean, text, timestamptz, integer, numeric, numeric, numeric) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_maintenance.keep_sensor_mark(uuid, text, timestamptz, timestamptz, boolean, text, timestamptz, integer, numeric, numeric, numeric)
  FROM PUBLIC, anon, authenticated, service_role;

-- ===== 2. The stretches of one sensor =====
-- p_keep_to (run_database_retention): only work out the state at that time and keep it as the 'base' mark; no stretch is written.
DROP FUNCTION warehouse_maintenance.derive_sensor_stretches(uuid, timestamptz, boolean, timestamptz, integer, integer);
CREATE FUNCTION warehouse_maintenance.derive_sensor_stretches(p_device_id uuid, p_from timestamp with time zone, p_full boolean, p_now timestamp with time zone, p_silent_minutes integer, p_out_minutes integer, p_keep_to timestamp with time zone DEFAULT NULL)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'warehouse_security', 'warehouse_maintenance'
AS $function$
DECLARE
  v_gap interval := make_interval(mins => p_silent_minutes);
  v_active boolean;
  v_w timestamptz;
  v_prev timestamptz;           -- the previous reading's time, or the end of the previous hourly row
  v_prev_hourly boolean := false;
  v_first_raw timestamptz;
  lim_at timestamptz[];
  lim_min numeric[];
  lim_max numeric[];
  lim_n integer;
  lim_i integer := 0;
  v_lo numeric;
  v_hi numeric;
  r record;
  v_k text;
  v_ex numeric;
  -- the raw run
  c_kind text; c_start timestamptz; c_n integer; c_best numeric; c_worst numeric; c_limit numeric;
  -- the hourly runs, warm and cold apart (one hour can be both)
  w_start timestamptz; w_end timestamptz; w_n integer; w_best numeric; w_worst numeric; w_limit numeric;
  k_start timestamptz; k_end timestamptz; k_n integer; k_best numeric; k_worst numeric; k_limit numeric;
  v_written bigint;
  -- WH-747: where the work begins and what is kept of it.
  v_base warehouse_security.sensor_stretch_marks;   -- the state at the oldest reading that retention left; none: nothing was deleted
  m warehouse_security.sensor_stretch_marks;        -- the state this run goes on from; device_id NULL: it starts with nothing open
  v_near_to timestamptz := p_now - interval '1 hour';
BEGIN
  SELECT d.active INTO v_active FROM public.sensor_devices d WHERE d.id = p_device_id;
  IF NOT FOUND THEN RETURN 0; END IF;
  SELECT array_agg(c.changed_at ORDER BY c.changed_at, c.id), array_agg(c.temperature_min ORDER BY c.changed_at, c.id),
         array_agg(c.temperature_max ORDER BY c.changed_at, c.id)
    INTO lim_at, lim_min, lim_max
    FROM warehouse_security.sensor_limit_changes c WHERE c.device_id = p_device_id;
  lim_n := COALESCE(cardinality(lim_at), 0);

  -- Work tables for this transaction (made once, without the notice IF NOT EXISTS would print for every sensor).
  IF to_regclass('pg_temp.sensor_stretch_new') IS NULL THEN
    CREATE TEMP TABLE sensor_stretch_new (
      kind text, started_at timestamptz, ended_at timestamptz, worst numeric, limit_value numeric, beyond numeric,
      readings integer, threshold_minutes integer, source text) ON COMMIT DROP;
    CREATE TEMP TABLE sensor_stretch_old (
      kind text, started_at timestamptz, ended_at timestamptz, alert_posted_at timestamptz, alert_state text, alert_via text) ON COMMIT DROP;
  END IF;
  TRUNCATE pg_temp.sensor_stretch_new;

  IF p_full THEN
    v_w := '-infinity';
    DELETE FROM warehouse_security.sensor_stretch_marks k WHERE k.device_id = p_device_id;
  ELSE
    SELECT * INTO v_base FROM warehouse_security.sensor_stretch_marks k WHERE k.device_id = p_device_id AND k.mark = 'base';
    IF p_keep_to IS NOT NULL THEN
      IF v_base.through >= p_keep_to THEN RETURN 0; END IF;
      m := v_base;
      v_w := COALESCE(v_base.through, '-infinity');
    ELSE
      -- The usual run: from the state about an hour back. A reading measured before it (a late delivery) makes that state wrong.
      DELETE FROM warehouse_security.sensor_stretch_marks k WHERE k.device_id = p_device_id AND k.mark = 'near' AND k.through > p_from;
      SELECT * INTO m FROM warehouse_security.sensor_stretch_marks k WHERE k.device_id = p_device_id AND k.mark = 'near';
      IF m.device_id IS NOT NULL THEN
        v_w := m.through;
      ELSE
        -- Otherwise from the start of the oldest stretch the new readings can touch, while its readings are still there; if some of them
        -- are deleted, from the state that was kept when they went.
        v_w := LEAST(p_from, (SELECT min(s.started_at) FROM warehouse_security.sensor_stretches s
                               WHERE s.device_id = p_device_id AND s.source = 'raw' AND (s.ended_at IS NULL OR s.ended_at >= p_from)));
        IF v_base.device_id IS NOT NULL AND v_w <= v_base.through THEN
          m := v_base;
          v_w := v_base.through;
        ELSE
          SELECT max(x.measured_at) INTO v_prev FROM public.sensor_readings x WHERE x.device_id = p_device_id AND x.measured_at < v_w;
          IF v_prev IS NULL AND v_base.last_at IS NOT NULL THEN
            -- Only deleted readings before it: the gap goes on from the last of them.
            m := v_base;
            v_w := v_base.through;
          END IF;
        END IF;
      END IF;
    END IF;
    IF m.device_id IS NOT NULL THEN
      v_prev := m.last_at; v_prev_hourly := m.last_hourly;
      c_kind := m.kind; c_start := m.started_at; c_n := m.readings; c_best := m.beyond; c_worst := m.worst; c_limit := m.limit_value;
    END IF;
  END IF;

  -- The hourly rows older than the oldest raw reading (first refresh only).
  IF p_full THEN
    SELECT min(x.measured_at) INTO v_first_raw FROM public.sensor_readings x WHERE x.device_id = p_device_id;
    FOR r IN SELECT h.hour, h.n, h.t_min, h.t_max FROM public.sensor_hourly h
              WHERE h.device_id = p_device_id AND (v_first_raw IS NULL OR h.hour < date_trunc('hour', v_first_raw, 'UTC'))
              ORDER BY h.hour LOOP
      IF v_prev IS NOT NULL AND r.hour - v_prev > v_gap THEN
        INSERT INTO pg_temp.sensor_stretch_new VALUES ('no_readings', v_prev, r.hour, NULL, NULL, NULL, 0, p_silent_minutes, 'hourly');
      END IF;
      WHILE lim_i < lim_n AND lim_at[lim_i + 1] <= r.hour LOOP lim_i := lim_i + 1; END LOOP;
      IF lim_n > 0 THEN v_lo := lim_min[GREATEST(lim_i, 1)]; v_hi := lim_max[GREATEST(lim_i, 1)]; END IF;
      -- too warm: a run goes on only through the next whole hour
      IF w_start IS NOT NULL AND (w_end <> r.hour OR NOT COALESCE(r.t_max > v_hi, false)) THEN
        INSERT INTO pg_temp.sensor_stretch_new VALUES ('too_warm', w_start, w_end, w_worst, w_limit, w_best, w_n, p_out_minutes, 'hourly');
        w_start := NULL;
      END IF;
      IF COALESCE(r.t_max > v_hi, false) THEN
        IF w_start IS NULL THEN w_start := r.hour; w_n := 0; w_best := NULL; END IF;
        w_n := w_n + r.n;
        v_ex := r.t_max - v_hi;
        IF w_best IS NULL OR v_ex > w_best THEN w_best := v_ex; w_worst := r.t_max; w_limit := v_hi; END IF;
        w_end := r.hour + interval '1 hour';
      END IF;
      -- too cold
      IF k_start IS NOT NULL AND (k_end <> r.hour OR NOT COALESCE(r.t_min < v_lo, false)) THEN
        INSERT INTO pg_temp.sensor_stretch_new VALUES ('too_cold', k_start, k_end, k_worst, k_limit, k_best, k_n, p_out_minutes, 'hourly');
        k_start := NULL;
      END IF;
      IF COALESCE(r.t_min < v_lo, false) THEN
        IF k_start IS NULL THEN k_start := r.hour; k_n := 0; k_best := NULL; END IF;
        k_n := k_n + r.n;
        v_ex := v_lo - r.t_min;
        IF k_best IS NULL OR v_ex > k_best THEN k_best := v_ex; k_worst := r.t_min; k_limit := v_lo; END IF;
        k_end := r.hour + interval '1 hour';
      END IF;
      v_prev := r.hour + interval '1 hour';
      v_prev_hourly := true;
    END LOOP;
    IF w_start IS NOT NULL THEN
      INSERT INTO pg_temp.sensor_stretch_new VALUES ('too_warm', w_start, w_end, w_worst, w_limit, w_best, w_n, p_out_minutes, 'hourly');
    END IF;
    IF k_start IS NOT NULL THEN
      INSERT INTO pg_temp.sensor_stretch_new VALUES ('too_cold', k_start, k_end, k_worst, k_limit, k_best, k_n, p_out_minutes, 'hourly');
    END IF;
    -- WH-747: the raw readings of these hours are gone, so what comes next goes on from the last of them.
    IF v_prev_hourly THEN
      PERFORM warehouse_maintenance.keep_sensor_mark(p_device_id, 'base', COALESCE(v_first_raw, v_prev), v_prev, true, NULL, NULL, NULL, NULL, NULL, NULL);
    END IF;
  END IF;

  -- The raw readings from v_w on.
  FOR r IN SELECT x.measured_at, x.temperature FROM public.sensor_readings x
            WHERE x.device_id = p_device_id AND x.measured_at >= v_w AND (p_keep_to IS NULL OR x.measured_at < p_keep_to) ORDER BY x.measured_at LOOP
    IF v_near_to > v_w AND r.measured_at >= v_near_to AND p_keep_to IS NULL THEN
      PERFORM warehouse_maintenance.keep_sensor_mark(p_device_id, 'near', v_near_to, v_prev, v_prev_hourly, c_kind, c_start, c_n, c_worst, c_limit, c_best);
      v_near_to := NULL;
    END IF;
    IF v_prev IS NOT NULL AND r.measured_at - v_prev > v_gap THEN
      INSERT INTO pg_temp.sensor_stretch_new VALUES ('no_readings', v_prev, r.measured_at, NULL, NULL, NULL, 0, p_silent_minutes,
        CASE WHEN v_prev_hourly THEN 'hourly' ELSE 'raw' END);
    END IF;
    v_prev := r.measured_at;
    v_prev_hourly := false;
    CONTINUE WHEN r.temperature IS NULL;
    WHILE lim_i < lim_n AND lim_at[lim_i + 1] <= r.measured_at LOOP lim_i := lim_i + 1; END LOOP;
    IF lim_n > 0 THEN v_lo := lim_min[GREATEST(lim_i, 1)]; v_hi := lim_max[GREATEST(lim_i, 1)]; END IF;
    v_k := CASE WHEN r.temperature > v_hi THEN 'too_warm' WHEN r.temperature < v_lo THEN 'too_cold' END;
    IF c_kind IS NOT NULL AND v_k IS DISTINCT FROM c_kind THEN
      INSERT INTO pg_temp.sensor_stretch_new VALUES (c_kind, c_start, r.measured_at, c_worst, c_limit, c_best, c_n, p_out_minutes, 'raw');
      c_kind := NULL;
    END IF;
    IF v_k IS NOT NULL THEN
      IF c_kind IS NULL THEN c_kind := v_k; c_start := r.measured_at; c_n := 0; c_best := NULL; END IF;
      c_n := c_n + 1;
      v_ex := CASE WHEN v_k = 'too_warm' THEN r.temperature - v_hi ELSE v_lo - r.temperature END;
      IF c_best IS NULL OR v_ex > c_best THEN
        c_best := v_ex; c_worst := r.temperature; c_limit := CASE WHEN v_k = 'too_warm' THEN v_hi ELSE v_lo END;
      END IF;
    END IF;
  END LOOP;
  IF p_keep_to IS NOT NULL THEN
    PERFORM warehouse_maintenance.keep_sensor_mark(p_device_id, 'base', p_keep_to, v_prev, v_prev_hourly, c_kind, c_start, c_n, c_worst, c_limit, c_best);
    DELETE FROM warehouse_security.sensor_stretch_marks k WHERE k.device_id = p_device_id AND k.mark = 'near' AND k.through < p_keep_to;
    RETURN 0;
  END IF;
  IF v_near_to > v_w THEN
    PERFORM warehouse_maintenance.keep_sensor_mark(p_device_id, 'near', v_near_to, v_prev, v_prev_hourly, c_kind, c_start, c_n, c_worst, c_limit, c_best);
  END IF;
  IF c_kind IS NOT NULL THEN
    INSERT INTO pg_temp.sensor_stretch_new VALUES (c_kind, c_start, NULL, c_worst, c_limit, c_best, c_n, p_out_minutes, 'raw');
  END IF;
  -- Silent now: an open gap from the last reading of an active sensor.
  IF v_active AND v_prev IS NOT NULL AND v_prev < p_now - v_gap THEN
    INSERT INTO pg_temp.sensor_stretch_new VALUES ('no_readings', v_prev, NULL, NULL, NULL, NULL, 0, p_silent_minutes,
      CASE WHEN v_prev_hourly THEN 'hourly' ELSE 'raw' END);
  END IF;

  -- Replace: the old stretches of the range (and any with a start written again), their alerts carried over.
  TRUNCATE pg_temp.sensor_stretch_old;
  WITH gone AS (
    DELETE FROM warehouse_security.sensor_stretches s
     WHERE s.device_id = p_device_id
       AND (p_full OR (s.source = 'raw' AND s.started_at >= v_w)
            -- WH-747: the gap and the run that were open where this run began are written again from the kept state.
            OR (s.kind = 'no_readings' AND s.started_at = m.last_at) OR (s.kind = m.kind AND s.started_at = m.started_at)
            OR EXISTS (SELECT 1 FROM pg_temp.sensor_stretch_new n WHERE n.kind = s.kind AND n.started_at = s.started_at))
    RETURNING s.kind, s.started_at, s.ended_at, s.alert_posted_at, s.alert_state, s.alert_via
  )
  INSERT INTO pg_temp.sensor_stretch_old SELECT * FROM gone;
  INSERT INTO warehouse_security.sensor_stretches (device_id, kind, started_at, ended_at, worst, limit_value, beyond, readings,
    threshold_minutes, source, alert_posted_at, alert_state, alert_via, derived_at)
  SELECT p_device_id, n.kind, n.started_at, n.ended_at, n.worst, n.limit_value, n.beyond, n.readings, n.threshold_minutes, n.source,
         a.alert_posted_at, a.alert_state, a.alert_via, now()
    FROM pg_temp.sensor_stretch_new n
    LEFT JOIN LATERAL (
      SELECT o.alert_posted_at, o.alert_state, o.alert_via FROM pg_temp.sensor_stretch_old o
       WHERE o.kind = n.kind AND o.alert_state IS NOT NULL
         AND (o.started_at = n.started_at
              OR (o.started_at < COALESCE(n.ended_at, 'infinity') AND COALESCE(o.ended_at, 'infinity') > n.started_at))
       ORDER BY (o.started_at = n.started_at) DESC, (o.alert_posted_at IS NOT NULL) DESC, o.started_at
       LIMIT 1) a ON true;
  GET DIAGNOSTICS v_written = ROW_COUNT;
  RETURN v_written;
END $function$;

ALTER FUNCTION warehouse_maintenance.derive_sensor_stretches(uuid, timestamptz, boolean, timestamptz, integer, integer, timestamptz) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_maintenance.derive_sensor_stretches(uuid, timestamptz, boolean, timestamptz, integer, integer, timestamptz)
  FROM PUBLIC, anon, authenticated, service_role;

DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-747' IN v_def) > 0 THEN
    RETURN;  -- Already patched.
  END IF;
  IF array_length(p_old, 1) IS DISTINCT FROM array_length(p_new, 1) THEN
    RAISE EXCEPTION '%: the marker list and the replacement list differ in length', p_function;
  END IF;
  FOR i IN 1 .. array_length(p_old, 1) LOOP
    v_count := (length(v_def) - length(replace(v_def, p_old[i], ''))) / length(p_old[i]);
    IF v_count <> 1 THEN
      RAISE EXCEPTION '%: expected marker % once, found % times', p_function, i, v_count;
    END IF;
    v_def := replace(v_def, p_old[i], p_new[i]);
  END LOOP;
  EXECUTE v_def;
END $$;

SELECT pg_temp.patch_function('warehouse_maintenance.refresh_sensor_stretches(timestamptz, integer, integer)'::regprocedure, ARRAY[
$m$    SELECT d.id, (SELECT max(x.measured_at) FROM public.sensor_readings x WHERE x.device_id = d.id) AS last_at
$m$
], ARRAY[
$m$    -- WH-747: when its readings are all deleted, from the last of them that is kept as a mark.
    SELECT d.id, COALESCE((SELECT max(x.measured_at) FROM public.sensor_readings x WHERE x.device_id = d.id),
                          (SELECT k.last_at FROM warehouse_security.sensor_stretch_marks k
                            WHERE k.device_id = d.id AND k.mark = 'base' AND NOT k.last_hourly)) AS last_at
$m$
]);

SELECT pg_temp.patch_function('warehouse_maintenance.run_database_retention(timestamptz, boolean)'::regprocedure, ARRAY[
$m$    -- Migration 185 (WH-157): the record of changed readings leaves out what retention deletes (warehouse.sensor_job 'retention').
$m$
], ARRAY[
$m$    -- WH-747: what the readings deleted below leave open (a gap, a time out of range) is kept first, so that its stretch goes on from there.
    -- The times are those of the delete.
    PERFORM warehouse_maintenance.derive_sensor_stretches(k.device_id, NULL, false, p_now, 1, 1, k.keep_to)
       FROM (SELECT h.device_id, LEAST(sensor_cutoff, max(h.hour) + interval '1 hour') AS keep_to
               FROM public.sensor_hourly h GROUP BY h.device_id) k
      WHERE sensor_cutoff IS NOT NULL
        AND EXISTS (SELECT 1 FROM public.sensor_readings r WHERE r.device_id = k.device_id AND r.measured_at < k.keep_to);
    -- Migration 185 (WH-157): the record of changed readings leaves out what retention deletes (warehouse.sensor_job 'retention').
$m$
]);

-- ===== 3. The marks and the lost gaps of today =====
-- Only where stretches were derived before (else the first refresh does all of it). 71047: no check or retention run at the same time.
SELECT pg_advisory_xact_lock(71047);

WITH setting AS (
  SELECT s.silent_minutes, p.days FROM warehouse_security.sensor_record_settings s, warehouse_maintenance.retention_policy p
   WHERE s.id AND s.recorded_through IS NOT NULL AND p.key = 'sensor_readings'
), hours AS (
  SELECT h.device_id, h.hour FROM public.sensor_hourly h
  UNION
  -- the hour of the oldest reading kept, when the hourly rows do not have it yet
  SELECT x.device_id, date_trunc('hour', min(x.measured_at), 'UTC') FROM public.sensor_readings x GROUP BY x.device_id
), holes AS (
  SELECT h.device_id, lag(h.hour) OVER (PARTITION BY h.device_id ORDER BY h.hour) + interval '1 hour' AS from_at, h.hour AS to_at FROM hours h
)
INSERT INTO warehouse_security.sensor_stretches (device_id, kind, started_at, ended_at, readings, threshold_minutes, source)
SELECT o.device_id, 'no_readings', o.from_at, o.to_at, 0, t.silent_minutes, 'hourly'
  FROM holes o CROSS JOIN setting t
 WHERE o.to_at - o.from_at >= make_interval(days => GREATEST(t.days - 1, 1))
   AND NOT EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches s
                    WHERE s.device_id = o.device_id AND s.kind = 'no_readings'
                      AND s.started_at < o.to_at AND COALESCE(s.ended_at, 'infinity') > o.from_at)
ON CONFLICT (device_id, kind, started_at) DO NOTHING;

WITH setting AS (
  SELECT s.recorded_through, p.days FROM warehouse_security.sensor_record_settings s, warehouse_maintenance.retention_policy p
   WHERE s.id AND s.recorded_through IS NOT NULL AND p.key = 'sensor_readings'
), dev AS (
  SELECT d.id AS device_id, t.recorded_through, r.first_raw,
         LEAST(r.first_raw, now() - make_interval(days => t.days)) AS through,
         (SELECT max(h.hour) + interval '1 hour' FROM public.sensor_hourly h
           WHERE h.device_id = d.id AND (r.first_raw IS NULL OR h.hour < date_trunc('hour', r.first_raw, 'UTC'))) AS hourly_end
    FROM public.sensor_devices d CROSS JOIN setting t
    CROSS JOIN LATERAL (SELECT min(x.measured_at) AS first_raw FROM public.sensor_readings x WHERE x.device_id = d.id) r
)
INSERT INTO warehouse_security.sensor_stretch_marks (device_id, mark, through, last_at, last_hourly, kind, started_at, readings, worst, limit_value, beyond)
SELECT v.device_id, 'base', v.through, COALESCE(g.started_at, h.hourly_end),
       COALESCE(g.source = 'hourly', h.hourly_end IS NOT NULL), c.kind, c.started_at,
       -- the readings of the run that are deleted: its stored count less those still there
       CASE WHEN c.kind IS NOT NULL THEN GREATEST(0, c.readings - (SELECT count(*) FROM public.sensor_readings x
          WHERE x.device_id = v.device_id AND x.temperature IS NOT NULL AND x.measured_at >= v.through
            AND x.measured_at < COALESCE(c.ended_at, 'infinity') AND x.recorded_at <= v.recorded_through))::integer END,
       c.worst, c.limit_value, c.beyond
  FROM dev v
  -- the gap open at "through"; without one, the last hourly row when a whole hour is missing after it
  LEFT JOIN LATERAL (SELECT s.started_at, s.source FROM warehouse_security.sensor_stretches s
    WHERE s.device_id = v.device_id AND s.kind = 'no_readings' AND s.started_at < v.through AND (s.ended_at IS NULL OR s.ended_at >= v.through)
    ORDER BY s.started_at DESC LIMIT 1) g ON true
  LEFT JOIN LATERAL (SELECT v.hourly_end WHERE g.started_at IS NULL AND v.hourly_end IS NOT NULL
    AND (v.first_raw IS NULL OR date_trunc('hour', v.first_raw, 'UTC') > v.hourly_end)) h ON true
  -- the time out of range open at "through"
  LEFT JOIN LATERAL (SELECT s.* FROM warehouse_security.sensor_stretches s
    WHERE s.device_id = v.device_id AND s.kind IN ('too_warm', 'too_cold') AND s.source = 'raw'
      AND s.started_at < v.through AND (s.ended_at IS NULL OR s.ended_at > v.through)
    ORDER BY s.started_at DESC LIMIT 1) c ON true
 -- a sensor whose readings are all still there needs no mark
 WHERE v.hourly_end IS NOT NULL OR g.started_at IS NOT NULL OR c.kind IS NOT NULL;

-- ===== 4. The report =====
SELECT pg_temp.patch_function('public.get_temperature_report(uuid, date, date)'::regprocedure, ARRAY[
$m$  ), covering AS (
    SELECT e.id, c.alert_state AS c_state, c.alert_posted_at AS c_posted
      FROM episodes e
      LEFT JOIN LATERAL (
        SELECT p.alert_state, p.alert_posted_at FROM episodes p
         WHERE p.episode = e.episode AND p.started_at < e.started_at AND p.alert_state IS NOT NULL
           AND (p.alert_state <> 'posted' OR p.alert_posted_at <= e.started_at)
         ORDER BY p.started_at DESC LIMIT 1) c ON true
$m$
], ARRAY[
$m$  ), alerted AS (
    -- WH-747: only these can cover another stretch; joined by episode, not looked up once for each stretch.
    SELECT p.episode, p.started_at, p.alert_state, p.alert_posted_at FROM episodes p WHERE p.alert_state IS NOT NULL
  ), covering AS (
    SELECT DISTINCT ON (e.id) e.id, p.alert_state AS c_state, p.alert_posted_at AS c_posted
      FROM episodes e
      JOIN alerted p ON p.episode = e.episode AND p.started_at < e.started_at
                    AND (p.alert_state <> 'posted' OR p.alert_posted_at <= e.started_at)
     ORDER BY e.id, p.started_at DESC
$m$
]);

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

-- ===== 5. The charts of 6 months to 2 years =====
DROP FUNCTION public.get_sensor_hourly(uuid, timestamptz, timestamptz);
CREATE FUNCTION public.get_sensor_hourly(p_device_id uuid, p_from timestamp with time zone, p_to timestamp with time zone, p_bucket text DEFAULT 'hour')
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'extensions', 'utils', 'pg_temp'
AS $function$
DECLARE
  v_device RECORD;
  v_rows jsonb;
  v_bucket text := COALESCE(p_bucket, 'hour');
  v_size integer;
BEGIN
  PERFORM warehouse_security.authorize_rpc('get_sensor_hourly', jsonb_build_object());
  IF v_bucket NOT IN ('hour', 'day', 'week') THEN
    RETURN jsonb_build_object('success', false, 'error', 'The bucket must be hour, day or week', 'error_code', 'INVALID_BUCKET');
  END IF;
  IF p_from IS NULL OR p_to IS NULL OR p_to <= p_from THEN
    RETURN jsonb_build_object('success', false, 'error', 'The end of the range must be after its start', 'error_code', 'INVALID_RANGE');
  END IF;
  -- One value a day or a week is a short answer: the 2 years kept fit in one call.
  IF p_to - p_from > (CASE WHEN v_bucket = 'hour' THEN interval '400 days' ELSE interval '800 days' END) THEN
    RETURN jsonb_build_object('success', false, 'error', format('The range is longer than %s days', CASE WHEN v_bucket = 'hour' THEN 400 ELSE 800 END),
      'error_code', 'RANGE_TOO_LARGE');
  END IF;
  SELECT d.id, d.device_name, d.location INTO v_device FROM public.sensor_devices d WHERE d.id = p_device_id;
  IF v_device.id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Device not found', 'error_code', 'DEVICE_NOT_FOUND');
  END IF;
  IF v_bucket = 'hour' THEN
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
             'hour', to_char(h.hour AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), 'sample_count', h.n,
             'temperature_min', h.t_min, 'temperature_max', h.t_max, 'temperature_avg', h.t_avg,
             'humidity_min', h.h_min, 'humidity_max', h.h_max, 'humidity_avg', h.h_avg
           ) ORDER BY h.hour ASC), '[]'::jsonb)
      INTO v_rows
      FROM public.sensor_hourly h
     WHERE h.device_id = p_device_id AND h.hour >= p_from AND h.hour < p_to;
  ELSE
    -- WH-747 (L44): days and weeks of UTC counted from 1 January 1970, as the app's bucketHourlyRows; an average is weighted by the readings of its hours.
    v_size := CASE WHEN v_bucket = 'day' THEN 86400 ELSE 604800 END;
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
             'hour', to_char(to_timestamp(b.nr * v_size) AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), 'sample_count', b.n,
             'temperature_count', b.t_n, 'temperature_min', b.t_min, 'temperature_max', b.t_max, 'temperature_avg', round(b.t_sum / NULLIF(b.t_n, 0), 4),
             'humidity_count', b.h_n, 'humidity_min', b.h_min, 'humidity_max', b.h_max, 'humidity_avg', round(b.h_sum / NULLIF(b.h_n, 0), 4)
           ) ORDER BY b.nr), '[]'::jsonb)
      INTO v_rows
      FROM (SELECT floor(extract(epoch FROM h.hour) / v_size) AS nr, sum(h.n) AS n,
                   COALESCE(sum(h.n) FILTER (WHERE h.t_avg IS NOT NULL), 0) AS t_n, sum(h.t_avg * h.n) AS t_sum, min(h.t_min) AS t_min, max(h.t_max) AS t_max,
                   COALESCE(sum(h.n) FILTER (WHERE h.h_avg IS NOT NULL), 0) AS h_n, sum(h.h_avg * h.n) AS h_sum, min(h.h_min) AS h_min, max(h.h_max) AS h_max
              FROM public.sensor_hourly h
             WHERE h.device_id = p_device_id AND h.hour >= p_from AND h.hour < p_to
             GROUP BY 1) b;
  END IF;
  RETURN jsonb_build_object(
    'success', true,
    'data', jsonb_build_object(
      'device_id', v_device.id, 'device_name', v_device.device_name, 'location', v_device.location,
      'from', to_char(p_from AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
      'to', to_char(p_to AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'), 'hours', v_rows),
    'metadata', jsonb_build_object('row_count', jsonb_array_length(v_rows), 'bucket', v_bucket, 'timezone', 'UTC'));
END $function$;
ALTER FUNCTION public.get_sensor_hourly(uuid, timestamptz, timestamptz, text) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION public.get_sensor_hourly(uuid, timestamptz, timestamptz, text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_sensor_hourly(uuid, timestamptz, timestamptz, text) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';
