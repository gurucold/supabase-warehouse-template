-- WH-747 (migration 304): sensor record continuity across retention, report covering alerts, and bucketed hourly reads.
--   W1 & L8:
--     1. 120-day silent sensor & 120-day continuously too-warm sensor across nightly retention at day 95 and day 120:
--        BOTH open stretches preserve their original day-0 started_at, worst value, and reading count after old raw readings are deleted.
--     2. Late reading arriving inside the 90-day retention window still updates the open stretch accurately (worst & readings updated, started_at preserved).
--   L24:
--     3. get_temperature_report returns accurate periods and alert markers (including covering alert).
--   L44:
--     4. get_sensor_hourly(dev, from, to, p_bucket):
--        - 'hour' (400-day cap; 401 days -> RANGE_TOO_LARGE),
--        - 'day' & 'week' (800-day cap; 801 days -> RANGE_TOO_LARGE; UTC epoch buckets; weighted avg & *_count; all-NULL bucket safe without div-by-zero),
--        - NULL bucket defaults to 'hour',
--        - invalid bucket returns INVALID_BUCKET,
--        - 3-arg call still works.
-- Fictional data. Runs only in migrations.sh's disposable database. Rolled back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.sr747_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF NOT COALESCE(ok, false) THEN
    RAISE EXCEPTION 'wh747_sensor_record_goes_on: %', label;
  END IF;
END $$;

CREATE FUNCTION pg_temp.sr747_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.sr747_assert(c->>'success' = 'true', 'challenge prepared for ' || phone || ': ' || COALESCE(c::text, 'NULL'));
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.sr747_assert(l#>>'{data,action}' = 'login', 'login for ' || phone || ': ' || COALESCE(l::text, 'NULL'));
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p
    JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
   WHERE p.mobile = warehouse_security.normalize_phone(phone)
   ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
END $$;

-- Check privileges on the new marks table
SELECT pg_temp.sr747_assert(
  NOT has_table_privilege('anon', 'warehouse_security.sensor_stretch_marks', 'SELECT')
  AND NOT has_table_privilege('authenticated', 'warehouse_security.sensor_stretch_marks', 'SELECT')
  AND NOT has_table_privilege('service_role', 'warehouse_security.sensor_stretch_marks', 'SELECT'),
  'API roles must have no privilege on warehouse_security.sensor_stretch_marks');

-- Fixture auth
INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'), ('demo_auth_enabled', 'false')
  ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
  msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST';

SELECT warehouse_security.bootstrap_first_admin('9874700001', 'SR747 Admin') AS admin_user \gset
SELECT pg_temp.sr747_login('9874700001') AS admin_claims \gset

-- Use clean fixed base time relative to UTC hour
SELECT date_trunc('hour', now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC' - interval '120 days' AS t0 \gset

-- ===== 1. W1: 120-day silent & 120-day continuously too-warm across retention at day 95 and day 120 =====
DELETE FROM warehouse_security.sensor_stretches;
DELETE FROM warehouse_security.sensor_stretch_marks;
UPDATE warehouse_security.sensor_record_settings SET recorded_through = NULL, record_started_at = :'t0'::timestamptz;

INSERT INTO public.sensor_devices(id, device_name, active, alert_config) VALUES
  ('00000000-0000-4000-8000-0000000747d1', 'SR747 Silent Chamber', true, '{"temperature_min": 2, "temperature_max": 8}'),
  ('00000000-0000-4000-8000-0000000747d2', 'SR747 Warm Chamber',   true, '{"temperature_min": 2, "temperature_max": 8}'),
  ('00000000-0000-4000-8000-0000000747d3', 'SR747 Report Chamber', true, '{"temperature_min": 2, "temperature_max": 8}'),
  ('00000000-0000-4000-8000-0000000747d4', 'SR747 Hourly Chamber', true, '{"temperature_min": 2, "temperature_max": 8}');

SET LOCAL session_replication_role = replica;
UPDATE warehouse_security.sensor_limit_changes SET changed_at = :'t0'::timestamptz - interval '10 days'
 WHERE device_id IN (
   '00000000-0000-4000-8000-0000000747d1',
   '00000000-0000-4000-8000-0000000747d2',
   '00000000-0000-4000-8000-0000000747d3',
   '00000000-0000-4000-8000-0000000747d4');
SET LOCAL session_replication_role = origin;

-- Device 1 (silent): single initial reading at t0, then silent for 120 days.
INSERT INTO public.sensor_readings(device_id, temperature, measured_at)
VALUES ('00000000-0000-4000-8000-0000000747d1', 5.0, :'t0'::timestamptz);

-- Device 2 (warm): hourly reading above high limit (8) from t0 through t0 + 120 days (inclusive -> 2881 readings).
-- Day 1 (t0 + 24h) has worst = 14.5 so we verify worst from deleted raw readings is preserved!
INSERT INTO public.sensor_readings(device_id, temperature, measured_at)
SELECT '00000000-0000-4000-8000-0000000747d2',
       CASE WHEN h = 24 THEN 14.5 ELSE 10.0 END,
       :'t0'::timestamptz + make_interval(hours => h)
  FROM generate_series(0, 2880) AS g(h);

-- Initial refresh at day 0..95 (before retention): wait, refresh at day 95 first with readings up to day 95?
-- Seed already has all 2881 readings; running refresh_sensor_stretches at t0 + 95 days and retention at day 95 and day 120:
SELECT warehouse_maintenance.refresh_sensor_stretches(:'t0'::timestamptz + interval '120 days', 30, 15);

-- Verify pre-retention baseline: silent starts at t0 (open); warm starts at t0 (open), worst=14.5, readings=2881
SELECT pg_temp.sr747_assert(
  EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches
           WHERE device_id = '00000000-0000-4000-8000-0000000747d1'
             AND kind = 'no_readings' AND started_at = :'t0'::timestamptz AND ended_at IS NULL),
  'pre-retention: silent stretch must start at t0 and be open');
SELECT pg_temp.sr747_assert(
  EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches
           WHERE device_id = '00000000-0000-4000-8000-0000000747d2'
             AND kind = 'too_warm' AND started_at = :'t0'::timestamptz AND ended_at IS NULL
             AND worst = 14.5 AND readings = 2881),
  'pre-retention: warm stretch must start at t0, open, worst 14.5, readings 2881');

-- Run retention at day 95 (deletes raw readings before day 5) and refresh at day 95
SELECT warehouse_maintenance.run_database_retention(:'t0'::timestamptz + interval '95 days', true) AS ret95 \gset
SELECT pg_temp.sr747_assert(
  NOT EXISTS (SELECT 1 FROM public.sensor_readings
               WHERE device_id = '00000000-0000-4000-8000-0000000747d1' AND measured_at = :'t0'::timestamptz),
  'day 95 retention must delete day-0 raw reading of silent device: ' || :'ret95');
SELECT pg_temp.sr747_assert(
  NOT EXISTS (SELECT 1 FROM public.sensor_readings
               WHERE device_id = '00000000-0000-4000-8000-0000000747d2' AND measured_at = :'t0'::timestamptz + interval '24 hours'),
  'day 95 retention must delete day-1 (worst=14.5) raw reading of warm device: ' || :'ret95');

SELECT warehouse_maintenance.refresh_sensor_stretches(:'t0'::timestamptz + interval '95 days', 30, 15);
SELECT pg_temp.sr747_assert(
  EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches
           WHERE device_id = '00000000-0000-4000-8000-0000000747d1'
             AND kind = 'no_readings' AND started_at = :'t0'::timestamptz AND ended_at IS NULL),
  'day 95 after retention: silent stretch MUST preserve day-0 started_at and stay open');
SELECT pg_temp.sr747_assert(
  EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches
           WHERE device_id = '00000000-0000-4000-8000-0000000747d2'
             AND kind = 'too_warm' AND started_at = :'t0'::timestamptz AND ended_at IS NULL
             AND worst = 14.5 AND readings = 2881),
  'day 95 after retention: warm stretch MUST preserve started_at=t0, worst=14.5, readings=2881');

-- Run retention at day 120 (deletes raw readings before day 30) and refresh at day 120
SELECT warehouse_maintenance.run_database_retention(:'t0'::timestamptz + interval '120 days', true) AS ret120 \gset
SELECT pg_temp.sr747_assert(
  NOT EXISTS (SELECT 1 FROM public.sensor_readings
               WHERE device_id = '00000000-0000-4000-8000-0000000747d2' AND measured_at < :'t0'::timestamptz + interval '29 days'),
  'day 120 retention must delete raw readings before day 29: ' || :'ret120');

SELECT warehouse_maintenance.refresh_sensor_stretches(:'t0'::timestamptz + interval '120 days', 30, 15);
SELECT pg_temp.sr747_assert(
  EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches
           WHERE device_id = '00000000-0000-4000-8000-0000000747d1'
             AND kind = 'no_readings' AND started_at = :'t0'::timestamptz AND ended_at IS NULL),
  'day 120 after retention: silent stretch MUST STILL preserve day-0 started_at and stay open');
SELECT pg_temp.sr747_assert(
  EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches
           WHERE device_id = '00000000-0000-4000-8000-0000000747d2'
             AND kind = 'too_warm' AND started_at = :'t0'::timestamptz AND ended_at IS NULL
             AND worst = 14.5 AND readings = 2881),
  'day 120 after retention: warm stretch MUST STILL preserve started_at=t0, worst=14.5, readings=2881');

-- Late reading arriving inside the 90-day retention window (at day 100, +30min, temp 16.0) must update worst & readings, keeping started_at=t0
INSERT INTO public.sensor_readings(device_id, temperature, measured_at)
VALUES ('00000000-0000-4000-8000-0000000747d2', 16.0, :'t0'::timestamptz + interval '100 days 30 minutes');
SELECT warehouse_maintenance.refresh_sensor_stretches(:'t0'::timestamptz + interval '120 days', 30, 15);
SELECT pg_temp.sr747_assert(
  EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches
           WHERE device_id = '00000000-0000-4000-8000-0000000747d2'
             AND kind = 'too_warm' AND started_at = :'t0'::timestamptz AND ended_at IS NULL
             AND worst = 16.0 AND limit_value = 8 AND beyond = 8.0 AND readings = 2882),
  'late reading inside 90-day window must update open stretch (started_at=t0, worst=16.0, readings=2882)');

-- ===== 2. L24: get_temperature_report returns accurate periods and covering alert marker =====
INSERT INTO public.sensor_readings(device_id, temperature, measured_at)
SELECT '00000000-0000-4000-8000-0000000747d3', t, date_trunc('minute', now()) - interval '2 hours' + make_interval(mins => m)
  FROM (VALUES (0, 6), (5, 10), (15, 10), (25, 10), (35, 10), (45, 7), (50, 11), (55, 11), (60, 6), (65, 6)) v(m, t);
SELECT warehouse_maintenance.refresh_sensor_stretches(now(), 30, 15);
SELECT warehouse_maintenance.record_sensor_alert_posts(jsonb_build_array(jsonb_build_object(
  'device_id', '00000000-0000-4000-8000-0000000747d3',
  'alert', 'range',
  'since', date_trunc('minute', now()) - interval '2 hours' + interval '20 minutes',
  'at', date_trunc('minute', now()) - interval '2 hours' + interval '21 minutes',
  'via', 'sensors', 'state', 'posted')));

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_temperature_report(
  '00000000-0000-4000-8000-0000000747d3',
  (now() AT TIME ZONE 'Asia/Kolkata')::date - 1,
  (now() AT TIME ZONE 'Asia/Kolkata')::date) AS report_json \gset
RESET ROLE;

SELECT pg_temp.sr747_assert(
  :'report_json'::jsonb->>'success' = 'true'
  AND (SELECT count(*) FROM jsonb_array_elements(:'report_json'::jsonb#>'{data,stretches}') s WHERE s->>'kind' = 'too_warm') = 2
  AND (SELECT count(*) FROM jsonb_array_elements(:'report_json'::jsonb#>'{data,stretches}') s
        WHERE s->>'kind' = 'too_warm' AND s->'alert'->>'posted_at' IS NULL
          AND (s->>'covering_alert_posted_at')::timestamptz = date_trunc('minute', now()) - interval '2 hours' + interval '21 minutes') = 1,
  'get_temperature_report must report both too_warm stretches with covering alert marker: ' || left(:'report_json', 600));

-- ===== 3. L44: get_sensor_hourly(dev, from, to, p_bucket) =====
-- Seed deterministic hourly rows across two UTC days inside one UTC week (2026-01-05 is Monday):
--   Day 1 (2026-01-05):
--     00:00Z: n=2, t_min=2, t_max=4, t_avg=3.00, h_min=40, h_max=50, h_avg=45.00
--     01:00Z: n=4, t_min=5, t_max=7, t_avg=6.00, h_min=55, h_max=65, h_avg=60.00
--     -> weighted day t_avg = (3*2 + 6*4) / 6 = 30/6 = 5.0000, t_count=6; h_avg = (45*2 + 60*4) / 6 = 330/6 = 55.0000, h_count=6
--   Day 2 (2026-01-06): all NULL temp & humidity (must NOT divide by zero; count=0, avg=null)
--     00:00Z: n=3, t_min=NULL, t_max=NULL, t_avg=NULL, h_min=NULL, h_max=NULL, h_avg=NULL
--   Week bucket containing 2026-01-05 & 2026-01-06 (UTC epoch week starts Thursday 2026-01-01T00:00:00Z):
--     total n=9, t_count=6, t_avg=5.0000, h_count=6, h_avg=55.0000
INSERT INTO public.sensor_hourly(device_id, hour, n, t_min, t_max, t_avg, h_min, h_max, h_avg) VALUES
  ('00000000-0000-4000-8000-0000000747d4', '2026-01-05T00:00:00Z', 2, 2, 4, 3.00, 40, 50, 45.00),
  ('00000000-0000-4000-8000-0000000747d4', '2026-01-05T01:00:00Z', 4, 5, 7, 6.00, 55, 65, 60.00),
  ('00000000-0000-4000-8000-0000000747d4', '2026-01-06T00:00:00Z', 3, NULL, NULL, NULL, NULL, NULL, NULL);

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
-- 3-arg call (defaults to 'hour')
SELECT public.get_sensor_hourly('00000000-0000-4000-8000-0000000747d4', '2026-01-05T00:00:00Z', '2026-01-07T00:00:00Z') AS h3 \gset
-- NULL bucket (defaults to 'hour')
SELECT public.get_sensor_hourly('00000000-0000-4000-8000-0000000747d4', '2026-01-05T00:00:00Z', '2026-01-07T00:00:00Z', NULL) AS h_null \gset
-- Invalid bucket
SELECT public.get_sensor_hourly('00000000-0000-4000-8000-0000000747d4', '2026-01-05T00:00:00Z', '2026-01-07T00:00:00Z', 'month') AS h_bad \gset
-- Range caps: hour 401d -> RANGE_TOO_LARGE; day 401d -> ok, 801d -> RANGE_TOO_LARGE; week 801d -> RANGE_TOO_LARGE
SELECT public.get_sensor_hourly('00000000-0000-4000-8000-0000000747d4', '2024-01-01T00:00:00Z', '2024-01-01T00:00:00Z'::timestamptz + interval '401 days', 'hour') AS cap_h \gset
SELECT public.get_sensor_hourly('00000000-0000-4000-8000-0000000747d4', '2024-01-01T00:00:00Z', '2024-01-01T00:00:00Z'::timestamptz + interval '401 days', 'day') AS cap_d_ok \gset
SELECT public.get_sensor_hourly('00000000-0000-4000-8000-0000000747d4', '2024-01-01T00:00:00Z', '2024-01-01T00:00:00Z'::timestamptz + interval '801 days', 'day') AS cap_d_bad \gset
SELECT public.get_sensor_hourly('00000000-0000-4000-8000-0000000747d4', '2024-01-01T00:00:00Z', '2024-01-01T00:00:00Z'::timestamptz + interval '801 days', 'week') AS cap_w_bad \gset
-- Day bucket
SELECT public.get_sensor_hourly('00000000-0000-4000-8000-0000000747d4', '2026-01-05T00:00:00Z', '2026-01-07T00:00:00Z', 'day') AS h_day \gset
-- Week bucket
SELECT public.get_sensor_hourly('00000000-0000-4000-8000-0000000747d4', '2026-01-05T00:00:00Z', '2026-01-07T00:00:00Z', 'week') AS h_week \gset
RESET ROLE;

SELECT pg_temp.sr747_assert(
  :'h3'::jsonb->>'success' = 'true'
  AND :'h3'::jsonb#>>'{metadata,bucket}' = 'hour'
  AND (:'h3'::jsonb#>>'{metadata,row_count}')::int = 3,
  '3-arg get_sensor_hourly must work and default to hour: ' || :'h3');

SELECT pg_temp.sr747_assert(
  :'h_null'::jsonb->>'success' = 'true'
  AND :'h_null'::jsonb#>>'{metadata,bucket}' = 'hour'
  AND (:'h_null'::jsonb#>>'{metadata,row_count}')::int = 3,
  'NULL p_bucket must default to hour: ' || :'h_null');

SELECT pg_temp.sr747_assert(
  :'h_bad'::jsonb->>'success' = 'false' AND :'h_bad'::jsonb->>'error_code' = 'INVALID_BUCKET',
  'invalid p_bucket must return INVALID_BUCKET: ' || :'h_bad');

SELECT pg_temp.sr747_assert(
  :'cap_h'::jsonb->>'error_code' = 'RANGE_TOO_LARGE'
  AND :'cap_d_ok'::jsonb->>'success' = 'true'
  AND :'cap_d_bad'::jsonb->>'error_code' = 'RANGE_TOO_LARGE'
  AND :'cap_w_bad'::jsonb->>'error_code' = 'RANGE_TOO_LARGE',
  'range caps mismatch: hour=' || :'cap_h' || ' day_ok=' || :'cap_d_ok' || ' day_bad=' || :'cap_d_bad' || ' week_bad=' || :'cap_w_bad');

-- Day bucket assertions (weighted avg on day 1, safe NULL handling on day 2)
SELECT pg_temp.sr747_assert(
  :'h_day'::jsonb->>'success' = 'true'
  AND :'h_day'::jsonb#>>'{metadata,bucket}' = 'day'
  AND jsonb_array_length(:'h_day'::jsonb#>'{data,hours}') = 2
  AND :'h_day'::jsonb#>>'{data,hours,0,hour}' = '2026-01-05T00:00:00Z'
  AND (:'h_day'::jsonb#>>'{data,hours,0,sample_count}')::int = 6
  AND (:'h_day'::jsonb#>>'{data,hours,0,temperature_count}')::int = 6
  AND (:'h_day'::jsonb#>>'{data,hours,0,temperature_avg}')::numeric = 5.0
  AND (:'h_day'::jsonb#>>'{data,hours,0,humidity_count}')::int = 6
  AND (:'h_day'::jsonb#>>'{data,hours,0,humidity_avg}')::numeric = 55.0
  AND :'h_day'::jsonb#>>'{data,hours,1,hour}' = '2026-01-06T00:00:00Z'
  AND (:'h_day'::jsonb#>>'{data,hours,1,sample_count}')::int = 3
  AND (:'h_day'::jsonb#>>'{data,hours,1,temperature_count}')::int = 0
  AND :'h_day'::jsonb#>'{data,hours,1,temperature_avg}' = 'null'::jsonb
  AND (:'h_day'::jsonb#>>'{data,hours,1,humidity_count}')::int = 0
  AND :'h_day'::jsonb#>'{data,hours,1,humidity_avg}' = 'null'::jsonb,
  'day bucket mismatch: ' || :'h_day');

-- Week bucket assertions (UTC epoch week starts Thursday 2026-01-01T00:00:00Z)
SELECT pg_temp.sr747_assert(
  :'h_week'::jsonb->>'success' = 'true'
  AND :'h_week'::jsonb#>>'{metadata,bucket}' = 'week'
  AND jsonb_array_length(:'h_week'::jsonb#>'{data,hours}') = 1
  AND :'h_week'::jsonb#>>'{data,hours,0,hour}' = '2026-01-01T00:00:00Z'
  AND (:'h_week'::jsonb#>>'{data,hours,0,sample_count}')::int = 9
  AND (:'h_week'::jsonb#>>'{data,hours,0,temperature_count}')::int = 6
  AND (:'h_week'::jsonb#>>'{data,hours,0,temperature_avg}')::numeric = 5.0
  AND (:'h_week'::jsonb#>>'{data,hours,0,humidity_count}')::int = 6
  AND (:'h_week'::jsonb#>>'{data,hours,0,humidity_avg}')::numeric = 55.0,
  'week bucket mismatch: ' || :'h_week');

ROLLBACK;
