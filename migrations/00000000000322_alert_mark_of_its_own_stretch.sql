-- Migration 322 (topic "alert_mark_of_its_own_stretch", WH-800): the alert written on a stretch of the temperature record (alert_posted_at,
-- alert_state, alert_via; migration 186) stays with the stretch it was for.
--
-- The fault: when stretches are derived again, each took the alert of any old one it overlapped. One that was still open has no end, so when
-- readings of a longer time arrived together (after a stop), every later stretch in them got its alert: the temperature report showed an alert time
-- at a stretch nobody was alerted for, and the monitor took an excursion that was over for told and never posted it.
--
--  1. derive_sensor_stretches: an alert ('posted', 'failed' or 'no_channel' alike) goes over only to
--       a) the new stretch of the same kind that holds the start of the old one: the same stretch, longer, shorter or closed, or with an
--          earlier start because older readings arrived; and
--       b) a new stretch that begins later inside the old one, when it had begun by the time of the alert. For a time out of range it must also be
--          the same excursion: never back inside for the alert minutes since the start of the old one, as the report counts it. For a time without
--          readings that is what late readings leave of the gap.
--     The time of a post is alert_posted_at. For 'failed' and 'no_channel' no time is kept: it was at the earliest when the old stretch had
--     lasted its threshold_minutes, and only that is counted on. A gap taken from hourly rows begins at the end of the hour of its last reading,
--     so its start is looked for in that hour.
--     A later part of the same excursion that began after the post has no mark of its own: the report says which alert covered it, as before.
--  2. The marks already stored: where the posting time lies before the start of the stretch, it was another stretch's. It is taken away
--       - from a time out of range, when the excursion that was alerted was surely over before this one began: after the posting time, and
--         before this stretch or an earlier one, there is a reading back inside at least threshold_minutes after the first one back inside (or an hourly
--         row that lies wholly after that);
--       - from a time without readings, always: it begins with a reading, which came after the alert.
--     In every other case the mark stays. No reading and no stretch is removed, and nothing else of a stretch changes. A second run finds nothing to do.
--  3. No old excursion is posted because of this. The monitor (endedExcursions in scripts/sensor-alerts.mjs) counted these stretches as told and
--     has passed over them; it keeps how far it has looked in its state file, which can be missing or old, and then alert_state alone says what
--     was told. So a time out of range that was over by the last refresh keeps alert_state 'posted' without a time: told for the monitor, no alert
--     in the report, which reads the time. One that still goes on loses the mark whole: its alert is recorded when it is posted, and one that ends
--     unseen is posted afterwards like any other.

DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-800' IN v_def) > 0 THEN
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

-- ===== 1. Which new stretch an alert goes over to =====
SELECT pg_temp.patch_function('warehouse_maintenance.derive_sensor_stretches(uuid, timestamptz, boolean, timestamptz, integer, integer, timestamptz)'::regprocedure, ARRAY[
$m$      kind text, started_at timestamptz, ended_at timestamptz, alert_posted_at timestamptz, alert_state text, alert_via text) ON COMMIT DROP;$m$,
$m$    RETURNING s.kind, s.started_at, s.ended_at, s.alert_posted_at, s.alert_state, s.alert_via
$m$,
$m$         AND (o.started_at = n.started_at
              OR (o.started_at < COALESCE(n.ended_at, 'infinity') AND COALESCE(o.ended_at, 'infinity') > n.started_at))
$m$
], ARRAY[
$m$      kind text, started_at timestamptz, ended_at timestamptz, alert_posted_at timestamptz, alert_state text, alert_via text,
      threshold_minutes integer) ON COMMIT DROP;$m$,
$m$    RETURNING s.kind, s.started_at, s.ended_at, s.alert_posted_at, s.alert_state, s.alert_via, s.threshold_minutes
$m$,
$m$         -- WH-800 (migration 322): not to every stretch the old one overlaps: one that was still open has no end and overlaps all later ones.
         AND CASE
           -- a) The new stretch holds the start of the old one (a gap from hourly rows begins at the end of the hour of its last reading).
           WHEN n.started_at - CASE WHEN n.kind = 'no_readings' AND n.source = 'hourly' THEN interval '1 hour' ELSE interval '0' END <= o.started_at
             THEN COALESCE(n.ended_at, 'infinity') > o.started_at
           -- b) It begins inside the old one, and had begun by the time of the alert (without a time: when the old one had lasted its minutes).
           ELSE n.started_at < COALESCE(o.ended_at, 'infinity')
             AND n.started_at <= COALESCE(o.alert_posted_at, o.started_at + make_interval(mins => o.threshold_minutes))
             -- Out of range: still the same excursion, never back inside for the alert minutes in between.
             AND (n.kind = 'no_readings' OR NOT EXISTS (
               SELECT 1 FROM (SELECT y.started_at, lag(y.ended_at) OVER (ORDER BY y.started_at) AS inside_from
                                FROM pg_temp.sensor_stretch_new y WHERE y.kind <> 'no_readings') e
                WHERE e.started_at > o.started_at AND e.started_at <= n.started_at
                  AND e.started_at - e.inside_from >= make_interval(mins => p_out_minutes)))
         END
$m$
]);
DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

COMMENT ON TABLE warehouse_security.sensor_stretches IS
  'Out-of-range (too_warm, too_cold) and no_readings stretches per sensor (WH-157, migration 186), derived by warehouse_maintenance.refresh_sensor_stretches; ended_at NULL = still continuing; source hourly = from hourly rows (whole UTC hours). alert_state posted (alert_posted_at set), no_channel or failed; NULL = no alert recorded. posted without alert_posted_at (WH-800, migration 322): it carried the time of another stretch''s alert, which was taken away; the report shows no alert, and the monitor does not post it any more. Kept 2 years after they end (retention key sensor_stretches).';

-- ===== 2. The marks already stored =====
-- 71047: no check or retention run at the same time.
SELECT pg_advisory_xact_lock(71047);

WITH early AS (
  SELECT s.id, s.device_id, s.kind, s.started_at, s.ended_at, s.source, s.alert_posted_at
    FROM warehouse_security.sensor_stretches s WHERE s.alert_posted_at < s.started_at
), alerts AS (
  SELECT e.device_id, e.alert_posted_at, max(e.started_at) AS last_start FROM early e WHERE e.kind <> 'no_readings' GROUP BY e.device_id, e.alert_posted_at
), apart AS (
  -- For each alert the first stretch after it that is surely another excursion: the sensor had been back inside for the alert minutes before it.
  SELECT a.device_id, a.alert_posted_at, min(y.started_at) AS from_at
    FROM alerts a
    JOIN warehouse_security.sensor_stretches y ON y.device_id = a.device_id AND y.kind <> 'no_readings'
                                              AND y.started_at > a.alert_posted_at AND y.started_at <= a.last_start
    CROSS JOIN LATERAL (SELECT x.ended_at + make_interval(mins => y.threshold_minutes) AS over_at FROM warehouse_security.sensor_stretches x
                         WHERE x.device_id = y.device_id AND x.kind <> 'no_readings' AND x.started_at < y.started_at
                         ORDER BY x.started_at DESC LIMIT 1) x
   WHERE x.over_at < y.started_at
     AND (EXISTS (SELECT 1 FROM public.sensor_readings r WHERE r.device_id = y.device_id AND r.measured_at >= x.over_at AND r.measured_at < y.started_at
                     AND r.temperature IS NOT NULL AND r.recorded_at <= y.derived_at)
          OR EXISTS (SELECT 1 FROM public.sensor_hourly h WHERE h.device_id = y.device_id AND h.hour >= x.over_at AND h.hour <= y.started_at - interval '1 hour'
                        AND h.t_avg IS NOT NULL))
   GROUP BY a.device_id, a.alert_posted_at
)
UPDATE warehouse_security.sensor_stretches s
   SET alert_posted_at = NULL, alert_via = NULL,
       alert_state = CASE WHEN e.kind <> 'no_readings' AND e.ended_at IS NOT NULL THEN 'posted' END
  FROM early e LEFT JOIN apart a ON a.device_id = e.device_id AND a.alert_posted_at = e.alert_posted_at
 WHERE s.id = e.id
   AND CASE WHEN e.kind = 'no_readings' THEN e.source = 'raw' OR e.alert_posted_at < e.started_at - interval '1 hour'
            ELSE e.started_at >= a.from_at END;
