-- WH-800 (migration 322): an alert mark stays with the temperature stretch it was posted for.
--   1. Open alerted stretch + backlog with two later stretches (one < 15 min, one >= 15 min):
--      only S1 keeps its mark; S2 and S3 stay unmarked in both sensor_stretches and get_temperature_report.
--   2. Same rule for 'failed', 'no_channel', and no_readings (silent sensor) marks.
--   3. Stretch continuing through backlog keeps its mark; stretch split by a short (< 15 min) return inside
--      before alert_posted_at carries the mark to both parts (rule a + b), while a split beginning after
--      alert_posted_at leaves the later part unmarked with covering_alert_posted_at in the report.
--   4. Historical backfill UPDATE (migration 322 section 2) on pre-upgrade bad rows:
--      ended stretch with proven >= 15 min inside gap -> ('posted', NULL, NULL);
--      open stretch with proven >= 15 min inside gap -> (NULL, NULL, NULL);
--      stretch without proven >= 15 min inside gap -> keeps its mark;
--      no_readings raw stretch with alert_posted_at < started_at -> (NULL, NULL, NULL);
--      second run is a 100% no-op; no reading or stretch deleted or bounds changed.
--   5. Sentinel ('posted', NULL, NULL): report shows posted_at NULL & reason 'not_posted';
--      re-running derive/refresh preserves the sentinel and does not copy it to later stretches.
-- Fictional data. Runs only in migrations.sh's disposable database. Rolled back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.w800_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF NOT COALESCE(ok, false) THEN
    RAISE EXCEPTION 'wh800_alert_mark_of_its_own_stretch: %', label;
  END IF;
END $$;

CREATE FUNCTION pg_temp.w800_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.w800_assert(c->>'success' = 'true', 'challenge prepared for ' || phone || ': ' || COALESCE(c::text, 'NULL'));
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.w800_assert(l#>>'{data,action}' = 'login', 'login for ' || phone || ': ' || COALESCE(l::text, 'NULL'));
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p
    JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
   WHERE p.mobile = warehouse_security.normalize_phone(phone)
   ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
END $$;

-- Fixture auth
INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'), ('demo_auth_enabled', 'false')
  ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
  msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST';

SELECT warehouse_security.bootstrap_first_admin('9880000001', 'W800 Admin') AS admin_user \gset
SELECT pg_temp.w800_login('9880000001') AS admin_claims \gset

-- Anchor base time t0 4 hours ago on a clean minute boundary (same calendar day in IST or adjacent day, covered by current_date - 1 .. current_date)
SELECT date_trunc('minute', now()) - interval '4 hours' AS t0 \gset

DELETE FROM warehouse_security.sensor_stretches;
DELETE FROM warehouse_security.sensor_stretch_marks;
UPDATE warehouse_security.sensor_record_settings SET recorded_through = NULL, record_started_at = :'t0'::timestamptz - interval '1 day';

INSERT INTO public.sensor_devices(id, device_name, active, alert_config) VALUES
  ('00000000-0000-4000-8000-0000000800d1', 'W800 Backlog Posted',     true, '{"temperature_min": 2, "temperature_max": 8}'),
  ('00000000-0000-4000-8000-0000000800d2', 'W800 Backlog Failed',     true, '{"temperature_min": 2, "temperature_max": 8}'),
  ('00000000-0000-4000-8000-0000000800d3', 'W800 Backlog NoChannel',  true, '{"temperature_min": 2, "temperature_max": 8}'),
  ('00000000-0000-4000-8000-0000000800d4', 'W800 Silent Gap',         true, '{"temperature_min": 2, "temperature_max": 8}'),
  ('00000000-0000-4000-8000-0000000800d5', 'W800 Continues',          true, '{"temperature_min": 2, "temperature_max": 8}'),
  ('00000000-0000-4000-8000-0000000800d6', 'W800 Split Before Post',  true, '{"temperature_min": 2, "temperature_max": 8}'),
  ('00000000-0000-4000-8000-0000000800d7', 'W800 Split After Post',   true, '{"temperature_min": 2, "temperature_max": 8}'),
  ('00000000-0000-4000-8000-0000000800d8', 'W800 Backfill Ended',     true, '{"temperature_min": 2, "temperature_max": 8}'),
  ('00000000-0000-4000-8000-0000000800d9', 'W800 Backfill Open',      true, '{"temperature_min": 2, "temperature_max": 8}'),
  ('00000000-0000-4000-8000-0000000800da', 'W800 Backfill SameExc',   true, '{"temperature_min": 2, "temperature_max": 8}'),
  ('00000000-0000-4000-8000-0000000800db', 'W800 Backfill Silent',    true, '{"temperature_min": 2, "temperature_max": 8}');

SET LOCAL session_replication_role = replica;
UPDATE warehouse_security.sensor_limit_changes SET changed_at = :'t0'::timestamptz - interval '10 days'
 WHERE device_id IN (
   '00000000-0000-4000-8000-0000000800d1',
   '00000000-0000-4000-8000-0000000800d2',
   '00000000-0000-4000-8000-0000000800d3',
   '00000000-0000-4000-8000-0000000800d4',
   '00000000-0000-4000-8000-0000000800d5',
   '00000000-0000-4000-8000-0000000800d6',
   '00000000-0000-4000-8000-0000000800d7',
   '00000000-0000-4000-8000-0000000800d8',
   '00000000-0000-4000-8000-0000000800d9',
   '00000000-0000-4000-8000-0000000800da',
   '00000000-0000-4000-8000-0000000800db');
SET LOCAL session_replication_role = origin;

-- ===== 1. Open alerted stretch + backlog with two later stretches (< 15 min and >= 15 min) =====
-- Phase 1: open warm stretch S1 starting at t0+5m
INSERT INTO public.sensor_readings(device_id, temperature, measured_at)
SELECT '00000000-0000-4000-8000-0000000800d1', t, :'t0'::timestamptz + make_interval(mins => m)
  FROM (VALUES (0, 6), (5, 10), (15, 10), (20, 10)) v(m, t);

SELECT warehouse_maintenance.refresh_sensor_stretches(:'t0'::timestamptz + interval '25 minutes', 30, 15);
SELECT warehouse_maintenance.record_sensor_alert_posts(jsonb_build_array(jsonb_build_object(
  'device_id', '00000000-0000-4000-8000-0000000800d1',
  'alert', 'range',
  'since', :'t0'::timestamptz + interval '5 minutes',
  'at', :'t0'::timestamptz + interval '21 minutes',
  'via', 'sensors', 'state', 'posted')));

SELECT pg_temp.w800_assert(
  EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches
           WHERE device_id = '00000000-0000-4000-8000-0000000800d1'
             AND kind = 'too_warm' AND started_at = :'t0'::timestamptz + interval '5 minutes'
             AND ended_at IS NULL AND alert_state = 'posted'
             AND alert_posted_at = :'t0'::timestamptz + interval '21 minutes' AND alert_via = 'sensors'),
  'case 1 setup: S1 must be open and posted');

-- Phase 2: backlog closes S1 (back inside at t0+30..t0+45), adds S2 (10-min: t0+50..t0+60),
--          15m back inside (t0+60..t0+75), adds S3 (25-min: t0+80..t0+105), back inside t0+120
INSERT INTO public.sensor_readings(device_id, temperature, measured_at)
SELECT '00000000-0000-4000-8000-0000000800d1', t, :'t0'::timestamptz + make_interval(mins => m)
  FROM (VALUES (30, 6), (45, 6), (50, 9.5), (55, 9.5), (60, 6), (75, 6), (80, 11), (90, 11), (100, 11), (105, 6), (120, 6)) v(m, t);

SELECT warehouse_maintenance.refresh_sensor_stretches(:'t0'::timestamptz + interval '125 minutes', 30, 15);

SELECT pg_temp.w800_assert(
  (SELECT count(*) FROM warehouse_security.sensor_stretches
    WHERE device_id = '00000000-0000-4000-8000-0000000800d1' AND kind = 'too_warm') = 3,
  'case 1: expected exactly 3 too_warm stretches (S1, S2, S3)');
SELECT pg_temp.w800_assert(
  EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches
           WHERE device_id = '00000000-0000-4000-8000-0000000800d1'
             AND kind = 'too_warm' AND started_at = :'t0'::timestamptz + interval '5 minutes'
             AND ended_at = :'t0'::timestamptz + interval '30 minutes'
             AND alert_state = 'posted' AND alert_posted_at = :'t0'::timestamptz + interval '21 minutes' AND alert_via = 'sensors'),
  'case 1: S1 must keep its alert mark after backlog');
SELECT pg_temp.w800_assert(
  (SELECT count(*) FROM warehouse_security.sensor_stretches
    WHERE device_id = '00000000-0000-4000-8000-0000000800d1'
      AND kind = 'too_warm' AND started_at IN (:'t0'::timestamptz + interval '50 minutes', :'t0'::timestamptz + interval '80 minutes')
      AND alert_state IS NULL AND alert_posted_at IS NULL AND alert_via IS NULL) = 2,
  'case 1: neither S2 (10-min) nor S3 (25-min) may inherit S1 alert mark');

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_temperature_report(
  '00000000-0000-4000-8000-0000000800d1',
  (now() AT TIME ZONE 'Asia/Kolkata')::date - 1,
  (now() AT TIME ZONE 'Asia/Kolkata')::date) AS r_case1 \gset
RESET ROLE;

SELECT pg_temp.w800_assert(
  :'r_case1'::jsonb->>'success' = 'true'
  AND (SELECT count(*) FROM jsonb_array_elements(:'r_case1'::jsonb#>'{data,stretches}') s
        WHERE s->>'kind' = 'too_warm' AND (s->'alert'->>'posted_at')::timestamptz = :'t0'::timestamptz + interval '21 minutes') = 1
  AND (SELECT count(*) FROM jsonb_array_elements(:'r_case1'::jsonb#>'{data,stretches}') s
        WHERE s->>'kind' = 'too_warm' AND s->'alert'->>'posted_at' IS NULL
          AND (s->>'started_at')::timestamptz = :'t0'::timestamptz + interval '50 minutes'
          AND s->'alert'->>'reason' = 'shorter') = 1
  AND (SELECT count(*) FROM jsonb_array_elements(:'r_case1'::jsonb#>'{data,stretches}') s
        WHERE s->>'kind' = 'too_warm' AND s->'alert'->>'posted_at' IS NULL
          AND (s->>'started_at')::timestamptz = :'t0'::timestamptz + interval '80 minutes'
          AND s->'alert'->>'reason' = 'not_posted') = 1,
  'case 1 report: posted_at only on S1; S2 shorter; S3 not_posted: ' || left(:'r_case1', 800));

-- ===== 2. Same rule for 'failed', 'no_channel', and no_readings (silent sensor) =====
INSERT INTO public.sensor_readings(device_id, temperature, measured_at)
SELECT d, t, :'t0'::timestamptz + make_interval(mins => m)
  FROM (VALUES ('00000000-0000-4000-8000-0000000800d2'::uuid), ('00000000-0000-4000-8000-0000000800d3'::uuid)) dev(d)
  CROSS JOIN (VALUES (0, 6), (5, 10), (15, 10), (20, 10)) v(m, t);

SELECT warehouse_maintenance.refresh_sensor_stretches(:'t0'::timestamptz + interval '25 minutes', 30, 15);
SELECT warehouse_maintenance.record_sensor_alert_posts(jsonb_build_array(
  jsonb_build_object('device_id', '00000000-0000-4000-8000-0000000800d2', 'alert', 'range',
    'since', :'t0'::timestamptz + interval '5 minutes', 'at', :'t0'::timestamptz + interval '21 minutes', 'via', 'sensors', 'state', 'failed'),
  jsonb_build_object('device_id', '00000000-0000-4000-8000-0000000800d3', 'alert', 'range',
    'since', :'t0'::timestamptz + interval '5 minutes', 'at', :'t0'::timestamptz + interval '21 minutes', 'via', NULL, 'state', 'no_channel')));

INSERT INTO public.sensor_readings(device_id, temperature, measured_at)
SELECT d, t, :'t0'::timestamptz + make_interval(mins => m)
  FROM (VALUES ('00000000-0000-4000-8000-0000000800d2'::uuid), ('00000000-0000-4000-8000-0000000800d3'::uuid)) dev(d)
  CROSS JOIN (VALUES (30, 6), (45, 6), (50, 11), (60, 11), (70, 11), (75, 6)) v(m, t);

SELECT warehouse_maintenance.refresh_sensor_stretches(:'t0'::timestamptz + interval '80 minutes', 30, 15);

SELECT pg_temp.w800_assert(
  EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches
           WHERE device_id = '00000000-0000-4000-8000-0000000800d2' AND started_at = :'t0'::timestamptz + interval '5 minutes'
             AND alert_state = 'failed' AND alert_posted_at IS NULL)
  AND EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches
           WHERE device_id = '00000000-0000-4000-8000-0000000800d2' AND started_at = :'t0'::timestamptz + interval '50 minutes'
             AND alert_state IS NULL AND alert_posted_at IS NULL AND alert_via IS NULL),
  'case 2: failed mark stays on S1 and is NOT copied to later stretch');

SELECT pg_temp.w800_assert(
  EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches
           WHERE device_id = '00000000-0000-4000-8000-0000000800d3' AND started_at = :'t0'::timestamptz + interval '5 minutes'
             AND alert_state = 'no_channel' AND alert_posted_at IS NULL)
  AND EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches
           WHERE device_id = '00000000-0000-4000-8000-0000000800d3' AND started_at = :'t0'::timestamptz + interval '50 minutes'
             AND alert_state IS NULL AND alert_posted_at IS NULL AND alert_via IS NULL),
  'case 2: no_channel mark stays on S1 and is NOT copied to later stretch');

-- Silent sensor (no_readings): first gap alerted, backlog closes it and introduces a second separate gap
INSERT INTO public.sensor_readings(device_id, temperature, measured_at)
VALUES ('00000000-0000-4000-8000-0000000800d4', 5, :'t0'::timestamptz);
SELECT warehouse_maintenance.refresh_sensor_stretches(:'t0'::timestamptz + interval '45 minutes', 30, 15);
SELECT warehouse_maintenance.record_sensor_alert_posts(jsonb_build_array(
  jsonb_build_object('device_id', '00000000-0000-4000-8000-0000000800d4', 'alert', 'silent',
    'since', :'t0'::timestamptz, 'at', :'t0'::timestamptz + interval '35 minutes', 'via', 'sensors', 'state', 'posted')));

INSERT INTO public.sensor_readings(device_id, temperature, measured_at)
SELECT '00000000-0000-4000-8000-0000000800d4', 5, :'t0'::timestamptz + make_interval(mins => m)
  FROM (VALUES (60), (120), (125)) v(m);
SELECT warehouse_maintenance.refresh_sensor_stretches(:'t0'::timestamptz + interval '130 minutes', 30, 15);

SELECT pg_temp.w800_assert(
  EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches
           WHERE device_id = '00000000-0000-4000-8000-0000000800d4' AND kind = 'no_readings'
             AND started_at = :'t0'::timestamptz AND ended_at = :'t0'::timestamptz + interval '60 minutes'
             AND alert_state = 'posted' AND alert_posted_at = :'t0'::timestamptz + interval '35 minutes')
  AND EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches
           WHERE device_id = '00000000-0000-4000-8000-0000000800d4' AND kind = 'no_readings'
             AND started_at = :'t0'::timestamptz + interval '60 minutes' AND ended_at = :'t0'::timestamptz + interval '120 minutes'
             AND alert_state IS NULL AND alert_posted_at IS NULL AND alert_via IS NULL),
  'case 2: no_readings mark stays on first gap and is NOT copied to second gap');

-- ===== 3. Continuing stretch & split by short (< 15 min) return inside =====
-- d5: continues through backlog
INSERT INTO public.sensor_readings(device_id, temperature, measured_at)
SELECT '00000000-0000-4000-8000-0000000800d5', t, :'t0'::timestamptz + make_interval(mins => m)
  FROM (VALUES (0, 6), (5, 10), (15, 10), (20, 10)) v(m, t);
SELECT warehouse_maintenance.refresh_sensor_stretches(:'t0'::timestamptz + interval '25 minutes', 30, 15);
SELECT warehouse_maintenance.record_sensor_alert_posts(jsonb_build_array(
  jsonb_build_object('device_id', '00000000-0000-4000-8000-0000000800d5', 'alert', 'range',
    'since', :'t0'::timestamptz + interval '5 minutes', 'at', :'t0'::timestamptz + interval '21 minutes', 'via', 'sensors', 'state', 'posted')));
INSERT INTO public.sensor_readings(device_id, temperature, measured_at)
SELECT '00000000-0000-4000-8000-0000000800d5', t, :'t0'::timestamptz + make_interval(mins => m)
  FROM (VALUES (35, 11), (50, 12), (65, 6)) v(m, t);
SELECT warehouse_maintenance.refresh_sensor_stretches(:'t0'::timestamptz + interval '70 minutes', 30, 15);

SELECT pg_temp.w800_assert(
  EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches
           WHERE device_id = '00000000-0000-4000-8000-0000000800d5' AND kind = 'too_warm'
             AND started_at = :'t0'::timestamptz + interval '5 minutes'
             AND ended_at = :'t0'::timestamptz + interval '65 minutes'
             AND worst = 12 AND alert_state = 'posted'
             AND alert_posted_at = :'t0'::timestamptz + interval '21 minutes'),
  'case 3a: stretch continuing through backlog keeps its alert mark');

-- d6: split BEFORE alert_posted_at (second part starts at t0+20m <= alert_posted_at t0+21m, 5-min gap inside)
INSERT INTO public.sensor_readings(device_id, temperature, measured_at)
SELECT '00000000-0000-4000-8000-0000000800d6', t, :'t0'::timestamptz + make_interval(mins => m)
  FROM (VALUES (0, 6), (5, 10), (10, 10), (25, 10), (35, 10)) v(m, t);
SELECT warehouse_maintenance.refresh_sensor_stretches(:'t0'::timestamptz + interval '40 minutes', 30, 15);
SELECT warehouse_maintenance.record_sensor_alert_posts(jsonb_build_array(
  jsonb_build_object('device_id', '00000000-0000-4000-8000-0000000800d6', 'alert', 'range',
    'since', :'t0'::timestamptz + interval '5 minutes', 'at', :'t0'::timestamptz + interval '21 minutes', 'via', 'sensors', 'state', 'posted')));
INSERT INTO public.sensor_readings(device_id, temperature, measured_at)
SELECT '00000000-0000-4000-8000-0000000800d6', t, :'t0'::timestamptz + make_interval(mins => m)
  FROM (VALUES (15, 7), (20, 10), (45, 7)) v(m, t);
SELECT warehouse_maintenance.refresh_sensor_stretches(:'t0'::timestamptz + interval '50 minutes', 30, 15);

SELECT pg_temp.w800_assert(
  (SELECT count(*) FROM warehouse_security.sensor_stretches
    WHERE device_id = '00000000-0000-4000-8000-0000000800d6' AND kind = 'too_warm'
      AND alert_state = 'posted' AND alert_posted_at = :'t0'::timestamptz + interval '21 minutes') = 2,
  'case 3b: both halves of stretch split before alert_posted_at keep the alert mark (rules a & b)');

-- d7: split AFTER alert_posted_at (second part starts at t0+30m > alert_posted_at t0+21m, 5-min gap inside)
INSERT INTO public.sensor_readings(device_id, temperature, measured_at)
SELECT '00000000-0000-4000-8000-0000000800d7', t, :'t0'::timestamptz + make_interval(mins => m)
  FROM (VALUES (0, 6), (5, 10), (15, 10), (35, 10), (45, 7)) v(m, t);
SELECT warehouse_maintenance.refresh_sensor_stretches(:'t0'::timestamptz + interval '50 minutes', 30, 15);
SELECT warehouse_maintenance.record_sensor_alert_posts(jsonb_build_array(
  jsonb_build_object('device_id', '00000000-0000-4000-8000-0000000800d7', 'alert', 'range',
    'since', :'t0'::timestamptz + interval '5 minutes', 'at', :'t0'::timestamptz + interval '21 minutes', 'via', 'sensors', 'state', 'posted')));
INSERT INTO public.sensor_readings(device_id, temperature, measured_at)
SELECT '00000000-0000-4000-8000-0000000800d7', t, :'t0'::timestamptz + make_interval(mins => m)
  FROM (VALUES (25, 7), (30, 10)) v(m, t);
SELECT warehouse_maintenance.refresh_sensor_stretches(:'t0'::timestamptz + interval '50 minutes', 30, 15);

SELECT pg_temp.w800_assert(
  EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches
           WHERE device_id = '00000000-0000-4000-8000-0000000800d7' AND kind = 'too_warm'
             AND started_at = :'t0'::timestamptz + interval '5 minutes'
             AND alert_state = 'posted' AND alert_posted_at = :'t0'::timestamptz + interval '21 minutes')
  AND EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches
           WHERE device_id = '00000000-0000-4000-8000-0000000800d7' AND kind = 'too_warm'
             AND started_at = :'t0'::timestamptz + interval '30 minutes'
             AND alert_state IS NULL AND alert_posted_at IS NULL AND alert_via IS NULL),
  'case 3c: second part starting after alert_posted_at must not carry the earlier mark');

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_temperature_report(
  '00000000-0000-4000-8000-0000000800d7',
  (now() AT TIME ZONE 'Asia/Kolkata')::date - 1,
  (now() AT TIME ZONE 'Asia/Kolkata')::date) AS r_case3c \gset
RESET ROLE;

SELECT pg_temp.w800_assert(
  EXISTS (SELECT 1 FROM jsonb_array_elements(:'r_case3c'::jsonb#>'{data,stretches}') s
           WHERE s->>'kind' = 'too_warm'
             AND (s->>'started_at')::timestamptz = :'t0'::timestamptz + interval '30 minutes'
             AND s->'alert'->>'posted_at' IS NULL
             AND (s->>'covering_alert_posted_at')::timestamptz = :'t0'::timestamptz + interval '21 minutes'),
  'case 3c report: second part shows covering_alert_posted_at without bogus own posted_at: ' || left(:'r_case3c', 800));

-- ===== 4. Historical backfill UPDATE (exact migration 322 section 2 SQL) =====
-- d8: ended stretch after proven >= 15 min inside reading
INSERT INTO public.sensor_readings(device_id, temperature, measured_at)
SELECT '00000000-0000-4000-8000-0000000800d8', t, :'t0'::timestamptz + make_interval(mins => m)
  FROM (VALUES (0, 6), (5, 10), (20, 10), (25, 6), (40, 6), (50, 11), (60, 11), (70, 6)) v(m, t);
-- d9: open stretch after proven >= 15 min inside reading
INSERT INTO public.sensor_readings(device_id, temperature, measured_at)
SELECT '00000000-0000-4000-8000-0000000800d9', t, :'t0'::timestamptz + make_interval(mins => m)
  FROM (VALUES (0, 6), (5, 10), (20, 10), (25, 6), (40, 6), (50, 11), (60, 11)) v(m, t);
-- d10: stretch with NO proven >= 15 min inside reading (same excursion: only 5 min back inside)
INSERT INTO public.sensor_readings(device_id, temperature, measured_at)
SELECT '00000000-0000-4000-8000-0000000800da', t, :'t0'::timestamptz + make_interval(mins => m)
  FROM (VALUES (0, 6), (5, 10), (20, 10), (25, 6), (30, 11), (45, 11), (55, 6)) v(m, t);
-- d11: silent raw stretch
INSERT INTO public.sensor_readings(device_id, temperature, measured_at)
SELECT '00000000-0000-4000-8000-0000000800db', 5, :'t0'::timestamptz + make_interval(mins => m)
  FROM (VALUES (0), (60), (120)) v(m);

SELECT warehouse_maintenance.refresh_sensor_stretches(:'t0'::timestamptz + interval '125 minutes', 30, 15);

-- Simulate pre-upgrade corrupted alert marks (alert_posted_at < started_at)
UPDATE warehouse_security.sensor_stretches
   SET alert_posted_at = :'t0'::timestamptz + interval '21 minutes', alert_state = 'posted', alert_via = 'sensors'
 WHERE device_id IN ('00000000-0000-4000-8000-0000000800d8', '00000000-0000-4000-8000-0000000800d9')
   AND kind = 'too_warm' AND started_at IN (:'t0'::timestamptz + interval '5 minutes', :'t0'::timestamptz + interval '50 minutes');
UPDATE warehouse_security.sensor_stretches
   SET alert_posted_at = :'t0'::timestamptz + interval '21 minutes', alert_state = 'posted', alert_via = 'sensors'
 WHERE device_id = '00000000-0000-4000-8000-0000000800da'
   AND kind = 'too_warm' AND started_at IN (:'t0'::timestamptz + interval '5 minutes', :'t0'::timestamptz + interval '30 minutes');
UPDATE warehouse_security.sensor_stretches
   SET alert_posted_at = :'t0'::timestamptz + interval '35 minutes', alert_state = 'posted', alert_via = 'sensors'
 WHERE device_id = '00000000-0000-4000-8000-0000000800db'
   AND kind = 'no_readings' AND started_at = :'t0'::timestamptz + interval '60 minutes';

SELECT count(*) AS readings_before FROM public.sensor_readings
 WHERE device_id IN ('00000000-0000-4000-8000-0000000800d8', '00000000-0000-4000-8000-0000000800d9',
                     '00000000-0000-4000-8000-0000000800da', '00000000-0000-4000-8000-0000000800db') \gset
SELECT count(*) AS stretches_before FROM warehouse_security.sensor_stretches
 WHERE device_id IN ('00000000-0000-4000-8000-0000000800d8', '00000000-0000-4000-8000-0000000800d9',
                     '00000000-0000-4000-8000-0000000800da', '00000000-0000-4000-8000-0000000800db') \gset

-- Run migration 322 section 2 cleanup UPDATE (first pass)
WITH early AS (
  SELECT s.id, s.device_id, s.kind, s.started_at, s.ended_at, s.source, s.alert_posted_at
    FROM warehouse_security.sensor_stretches s WHERE s.alert_posted_at < s.started_at
), alerts AS (
  SELECT e.device_id, e.alert_posted_at, max(e.started_at) AS last_start FROM early e WHERE e.kind <> 'no_readings' GROUP BY e.device_id, e.alert_posted_at
), apart AS (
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

SELECT pg_temp.w800_assert(
  EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches
           WHERE device_id = '00000000-0000-4000-8000-0000000800d8' AND started_at = :'t0'::timestamptz + interval '50 minutes'
             AND alert_state = 'posted' AND alert_posted_at IS NULL AND alert_via IS NULL),
  'case 4a: ended stretch with proven >=15m inside gap gets sentinel (posted, NULL, NULL)');

SELECT pg_temp.w800_assert(
  EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches
           WHERE device_id = '00000000-0000-4000-8000-0000000800d9' AND started_at = :'t0'::timestamptz + interval '50 minutes'
             AND ended_at IS NULL AND alert_state IS NULL AND alert_posted_at IS NULL AND alert_via IS NULL),
  'case 4b: open stretch with proven >=15m inside gap gets (NULL, NULL, NULL)');

SELECT pg_temp.w800_assert(
  EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches
           WHERE device_id = '00000000-0000-4000-8000-0000000800da' AND started_at = :'t0'::timestamptz + interval '30 minutes'
             AND alert_state = 'posted' AND alert_posted_at = :'t0'::timestamptz + interval '21 minutes' AND alert_via = 'sensors'),
  'case 4c: stretch without proven >=15m inside gap keeps its mark');

SELECT pg_temp.w800_assert(
  EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches
           WHERE device_id = '00000000-0000-4000-8000-0000000800db' AND kind = 'no_readings'
             AND started_at = :'t0'::timestamptz + interval '60 minutes'
             AND alert_state IS NULL AND alert_posted_at IS NULL AND alert_via IS NULL),
  'case 4d: no_readings raw stretch with alert_posted_at < started_at loses its mark cleanly');

-- Second run must be a 100% no-op
DO $$
DECLARE v_updated integer;
BEGIN
  WITH early AS (
    SELECT s.id, s.device_id, s.kind, s.started_at, s.ended_at, s.source, s.alert_posted_at
      FROM warehouse_security.sensor_stretches s WHERE s.alert_posted_at < s.started_at
  ), alerts AS (
    SELECT e.device_id, e.alert_posted_at, max(e.started_at) AS last_start FROM early e WHERE e.kind <> 'no_readings' GROUP BY e.device_id, e.alert_posted_at
  ), apart AS (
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
  GET DIAGNOSTICS v_updated = ROW_COUNT;
  PERFORM pg_temp.w800_assert(v_updated = 0, 'case 4e: second backfill run must update 0 rows, got ' || v_updated);
END $$;

SELECT pg_temp.w800_assert(
  (SELECT count(*) FROM public.sensor_readings
    WHERE device_id IN ('00000000-0000-4000-8000-0000000800d8', '00000000-0000-4000-8000-0000000800d9',
                        '00000000-0000-4000-8000-0000000800da', '00000000-0000-4000-8000-0000000800db')) = :readings_before
  AND (SELECT count(*) FROM warehouse_security.sensor_stretches
    WHERE device_id IN ('00000000-0000-4000-8000-0000000800d8', '00000000-0000-4000-8000-0000000800d9',
                        '00000000-0000-4000-8000-0000000800da', '00000000-0000-4000-8000-0000000800db')) = :stretches_before,
  'case 4f: no reading or stretch deleted by backfill');

-- ===== 5. Sentinel ('posted', NULL, NULL) compatibility =====
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_temperature_report(
  '00000000-0000-4000-8000-0000000800d8',
  (now() AT TIME ZONE 'Asia/Kolkata')::date - 1,
  (now() AT TIME ZONE 'Asia/Kolkata')::date) AS r_case5 \gset
RESET ROLE;

SELECT pg_temp.w800_assert(
  EXISTS (SELECT 1 FROM jsonb_array_elements(:'r_case5'::jsonb#>'{data,stretches}') s
           WHERE s->>'kind' = 'too_warm'
             AND (s->>'started_at')::timestamptz = :'t0'::timestamptz + interval '50 minutes'
             AND s->'alert'->>'posted_at' IS NULL
             AND s->'alert'->>'reason' = 'not_posted'),
  'case 5 report: sentinel stretch shows posted_at NULL and reason not_posted: ' || left(:'r_case5', 800));

-- Add a later separate stretch on d8 and refresh: sentinel must stay on t0+50m and NOT copy to t0+90m
INSERT INTO public.sensor_readings(device_id, temperature, measured_at)
SELECT '00000000-0000-4000-8000-0000000800d8', t, :'t0'::timestamptz + make_interval(mins => m)
  FROM (VALUES (85, 6), (90, 12), (105, 12), (115, 6)) v(m, t);
SELECT warehouse_maintenance.refresh_sensor_stretches(:'t0'::timestamptz + interval '125 minutes', 30, 15);

SELECT pg_temp.w800_assert(
  EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches
           WHERE device_id = '00000000-0000-4000-8000-0000000800d8' AND started_at = :'t0'::timestamptz + interval '50 minutes'
             AND alert_state = 'posted' AND alert_posted_at IS NULL AND alert_via IS NULL)
  AND EXISTS (SELECT 1 FROM warehouse_security.sensor_stretches
           WHERE device_id = '00000000-0000-4000-8000-0000000800d8' AND started_at = :'t0'::timestamptz + interval '90 minutes'
             AND alert_state IS NULL AND alert_posted_at IS NULL AND alert_via IS NULL),
  'case 5: sentinel (posted, NULL, NULL) is preserved on its stretch and NOT copied to later stretch');

ROLLBACK;
