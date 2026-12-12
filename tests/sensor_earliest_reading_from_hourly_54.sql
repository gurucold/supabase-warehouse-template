-- WH-54 (migration 00000000000276_sensor_earliest_reading_from_hourly.sql and definitions/get_sensor_polling_data.sql):
-- first_reading_at (get_sensor_device) and earliest_reading_at (get_sensor_device, get_sensor_polling_data) read both
-- 24-month sensor_hourly and 90-day sensor_readings via NULL-safe LEAST so sensors older than 90 days keep their
-- earliest timestamp for the 6 months, 1 year and 2 years chips.
-- Fictional data; runs only in migrations.sh's disposable, network-disabled database; rolls back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.se_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'sensor earliest 54: %', label; END IF; END $$;

CREATE FUNCTION pg_temp.se_call(statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  BEGIN EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN RETURN jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE); END;
  RETURN answer;
END $$;

CREATE FUNCTION pg_temp.se_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.se_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.se_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
    WHERE p.mobile = warehouse_security.normalize_phone(phone) ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
END $$;

CREATE FUNCTION pg_temp.se_row(arr jsonb, device_id uuid) RETURNS jsonb LANGUAGE sql AS $$
  SELECT x FROM jsonb_array_elements(arr) AS t(x) WHERE x->>'id' = device_id::text $$;

-- Structure, grants and security attributes preserved.
SELECT pg_temp.se_assert(
    count(*) = 2
    AND bool_and(p.prosecdef
      AND pg_get_functiondef(p.oid) ~ ('BEGIN\s+PERFORM warehouse_security\.authorize_rpc\(''' || p.proname || ''',')
      AND p.proconfig = ARRAY['search_path=pg_catalog, public, extensions, utils, pg_temp']
      AND has_function_privilege('authenticated', p.oid, 'EXECUTE')
      AND NOT has_function_privilege('anon', p.oid, 'EXECUTE')),
    'get_sensor_device and get_sensor_polling_data keep SECURITY DEFINER, authorize_rpc first, search_path and grants')
  FROM pg_proc p
  WHERE p.pronamespace = 'public'::regnamespace
    AND p.proname IN ('get_sensor_device', 'get_sensor_polling_data');

SELECT pg_temp.se_assert(
    to_regprocedure('public.get_sensor_device(uuid)') IS NOT NULL
    AND to_regprocedure('public.get_sensor_polling_data(timestamptz)') IS NOT NULL
    AND (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'get_sensor_device') = 1
    AND (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'get_sensor_polling_data') = 1,
    'both RPCs keep their exact signatures with no overload');

-- Auth setup (fictional users).
INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'),
  ('demo_auth_enabled', 'false')
  ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
  msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST';

SELECT warehouse_security.bootstrap_first_admin('9888885401', 'Sensor Earliest Administrator');
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
  (gen_random_uuid(), '919888885402', 'Sensor Earliest Staff', 'staff', true, 'approved'),
  (gen_random_uuid(), '919888885403', 'Sensor Earliest Customer', 'customer', true, 'approved');
SELECT pg_temp.se_login('9888885401') AS admin_claims \gset
SELECT pg_temp.se_login('9888885402') AS staff_claims \gset
SELECT pg_temp.se_login('9888885403') AS customer_claims \gset

-- Fixture sensors covering all 5 cases.
SELECT
  '00000000-0000-4000-8000-000000005401'::uuid AS d1,
  '00000000-0000-4000-8000-000000005402'::uuid AS d2,
  '00000000-0000-4000-8000-000000005403'::uuid AS d3,
  '00000000-0000-4000-8000-000000005404'::uuid AS d4,
  '00000000-0000-4000-8000-000000005405'::uuid AS d5,
  date_trunc('hour', now() - interval '14 months', 'UTC') AS h1_old,
  date_trunc('hour', now() - interval '4 months', 'UTC')  AS h1_mid,
  now() - interval '25 days'                               AS r1_old,
  now() - interval '5 days'                                AS r1_new,
  date_trunc('hour', now() - interval '10 days', 'UTC')    AS h2_new,
  now() - interval '45 days'                               AS r2_old,
  now() - interval '2 days'                                AS r2_new,
  date_trunc('hour', now() - interval '12 months', 'UTC') AS h3_old,
  date_trunc('hour', now() - interval '6 months', 'UTC')  AS h3_mid,
  now() - interval '15 days'                               AS r4_old,
  now() - interval '1 day'                                 AS r4_new \gset

INSERT INTO public.sensor_devices(id, device_name, location, active) VALUES
  (:'d1', 'Earliest Hourly Older', 'Chamber 54-1', true),
  (:'d2', 'Earliest Raw Older',    'Chamber 54-2', true),
  (:'d3', 'Earliest Hourly Only',  'Chamber 54-3', true),
  (:'d4', 'Earliest Raw Only',     'Chamber 54-4', true),
  (:'d5', 'Earliest Empty',        'Chamber 54-5', true);

-- Case 1 (d1): hourly older than 90 days (14 months ago) + raw readings only in last 30 days.
INSERT INTO public.sensor_hourly(device_id, hour, n, t_min, t_max, t_avg, h_min, h_max, h_avg) VALUES
  (:'d1', :'h1_old', 4, 2.00, 4.00, 3.00, 60.00, 65.00, 62.50),
  (:'d1', :'h1_mid', 3, 2.50, 3.50, 3.00, 61.00, 64.00, 62.50);
INSERT INTO public.sensor_readings(device_id, temperature, humidity, measured_at) VALUES
  (:'d1', 3.10, 62.00, :'r1_old'),
  (:'d1', 3.20, 63.00, :'r1_new');

-- Case 2 (d2): raw reading older (45 days ago) than hourly summary (10 days ago).
INSERT INTO public.sensor_hourly(device_id, hour, n, t_min, t_max, t_avg, h_min, h_max, h_avg) VALUES
  (:'d2', :'h2_new', 2, 4.00, 5.00, 4.50, 55.00, 57.00, 56.00);
INSERT INTO public.sensor_readings(device_id, temperature, humidity, measured_at) VALUES
  (:'d2', 4.10, 55.00, :'r2_old'),
  (:'d2', 4.20, 56.00, :'r2_new');

-- Case 3 (d3): hourly rows ONLY (0 rows in sensor_readings) -> NULL-safe LEAST returns min(hour).
INSERT INTO public.sensor_hourly(device_id, hour, n, t_min, t_max, t_avg, h_min, h_max, h_avg) VALUES
  (:'d3', :'h3_old', 5, 1.00, 2.00, 1.50, 70.00, 72.00, 71.00),
  (:'d3', :'h3_mid', 5, 1.20, 2.20, 1.70, 70.00, 73.00, 71.50);

-- Case 4 (d4): raw rows ONLY (0 rows in sensor_hourly) -> NULL-safe LEAST returns min(measured_at).
INSERT INTO public.sensor_readings(device_id, temperature, humidity, measured_at) VALUES
  (:'d4', 6.00, 50.00, :'r4_old'),
  (:'d4', 6.50, 51.00, :'r4_new');

-- Case 5 (d5): 0 rows in both tables -> NULL.

-- Staff role reads both RPCs.
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_sensor_polling_data() AS staff_poll \gset
SELECT public.get_sensor_device(:'d1'::uuid) AS dev1 \gset
SELECT public.get_sensor_device(:'d2'::uuid) AS dev2 \gset
SELECT public.get_sensor_device(:'d3'::uuid) AS dev3 \gset
SELECT public.get_sensor_device(:'d4'::uuid) AS dev4 \gset
SELECT public.get_sensor_device(:'d5'::uuid) AS dev5 \gset
RESET ROLE;

-- Admin role also succeeds.
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_sensor_polling_data() AS admin_poll \gset
SELECT public.get_sensor_device(:'d1'::uuid) AS admin_dev1 \gset
RESET ROLE;

SELECT pg_temp.se_assert(:'staff_poll'::jsonb->>'success' = 'true' AND :'admin_poll'::jsonb->>'success' = 'true'
    AND :'admin_dev1'::jsonb->>'success' = 'true'
    AND (:'admin_dev1'::jsonb#>>'{data,first_reading_at}')::timestamptz = :'h1_old'::timestamptz,
  'both staff and admin read polling data and device details');

SELECT pg_temp.se_row(:'staff_poll'::jsonb->'devices', :'d1'::uuid) AS p1 \gset
SELECT pg_temp.se_row(:'staff_poll'::jsonb->'devices', :'d2'::uuid) AS p2 \gset
SELECT pg_temp.se_row(:'staff_poll'::jsonb->'devices', :'d3'::uuid) AS p3 \gset
SELECT pg_temp.se_row(:'staff_poll'::jsonb->'devices', :'d4'::uuid) AS p4 \gset
SELECT pg_temp.se_row(:'staff_poll'::jsonb->'devices', :'d5'::uuid) AS p5 \gset

-- Case 1 assertions: hourly (14m ago) wins over readings (25d ago).
SELECT pg_temp.se_assert(
    :'dev1'::jsonb->>'success' = 'true'
    AND (:'dev1'::jsonb#>>'{data,first_reading_at}')::timestamptz = :'h1_old'::timestamptz
    AND (:'dev1'::jsonb#>>'{data,earliest_reading_at}')::timestamptz = :'h1_old'::timestamptz
    AND (:'dev1'::jsonb#>>'{data,first_reading_at}')::timestamptz < now() - interval '180 days'
    AND (:'p1'::jsonb->>'earliest_reading_at')::timestamptz = :'h1_old'::timestamptz,
  'Case 1: older sensor_hourly (14m ago) beats newer sensor_readings (25d ago): dev=' || :'dev1' || ' poll=' || :'p1');

-- Case 2 assertions: readings (45d ago) wins over newer hourly (10d ago).
SELECT pg_temp.se_assert(
    :'dev2'::jsonb->>'success' = 'true'
    AND (:'dev2'::jsonb#>>'{data,first_reading_at}')::timestamptz = :'r2_old'::timestamptz
    AND (:'dev2'::jsonb#>>'{data,earliest_reading_at}')::timestamptz = :'r2_old'::timestamptz
    AND (:'p2'::jsonb->>'earliest_reading_at')::timestamptz = :'r2_old'::timestamptz,
  'Case 2: older sensor_readings (45d ago) beats newer sensor_hourly (10d ago): dev=' || :'dev2' || ' poll=' || :'p2');

-- Case 3 assertions: hourly-only sensor returns min(sensor_hourly.hour), NOT NULL.
SELECT pg_temp.se_assert(
    :'dev3'::jsonb->>'success' = 'true'
    AND :'dev3'::jsonb#>>'{data,first_reading_at}' IS NOT NULL
    AND (:'dev3'::jsonb#>>'{data,first_reading_at}')::timestamptz = :'h3_old'::timestamptz
    AND (:'dev3'::jsonb#>>'{data,earliest_reading_at}')::timestamptz = :'h3_old'::timestamptz
    AND :'p3'::jsonb->>'earliest_reading_at' IS NOT NULL
    AND (:'p3'::jsonb->>'earliest_reading_at')::timestamptz = :'h3_old'::timestamptz,
  'Case 3: hourly-only sensor returns min(hour), not NULL: dev=' || :'dev3' || ' poll=' || :'p3');

-- Case 4 assertions: readings-only sensor returns min(sensor_readings.measured_at), NOT NULL.
SELECT pg_temp.se_assert(
    :'dev4'::jsonb->>'success' = 'true'
    AND :'dev4'::jsonb#>>'{data,first_reading_at}' IS NOT NULL
    AND (:'dev4'::jsonb#>>'{data,first_reading_at}')::timestamptz = :'r4_old'::timestamptz
    AND (:'dev4'::jsonb#>>'{data,earliest_reading_at}')::timestamptz = :'r4_old'::timestamptz
    AND :'p4'::jsonb->>'earliest_reading_at' IS NOT NULL
    AND (:'p4'::jsonb->>'earliest_reading_at')::timestamptz = :'r4_old'::timestamptz,
  'Case 4: readings-only sensor returns min(measured_at), not NULL: dev=' || :'dev4' || ' poll=' || :'p4');

-- Case 5 assertions: empty sensor returns JSON null in both RPCs.
SELECT pg_temp.se_assert(
    :'dev5'::jsonb->>'success' = 'true'
    AND :'dev5'::jsonb->'data' ? 'first_reading_at'
    AND :'dev5'::jsonb#>'{data,first_reading_at}' = 'null'::jsonb
    AND :'dev5'::jsonb->'data' ? 'earliest_reading_at'
    AND :'dev5'::jsonb#>'{data,earliest_reading_at}' = 'null'::jsonb
    AND :'p5'::jsonb ? 'earliest_reading_at'
    AND :'p5'::jsonb->'earliest_reading_at' = 'null'::jsonb,
  'Case 5: empty sensor returns null: dev=' || :'dev5' || ' poll=' || :'p5');

-- Case 6: authorize_rpc refuses customer and anon on both RPCs.
SELECT set_config('request.jwt.claims', :'customer_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.se_call(format('SELECT public.get_sensor_device(%L::uuid)', :'d1')) AS cust_dev \gset
SELECT pg_temp.se_call('SELECT public.get_sensor_polling_data()') AS cust_poll \gset
RESET ROLE;

SELECT set_config('request.jwt.claims', '{"role":"anon"}', true);
SET LOCAL ROLE anon;
SELECT pg_temp.se_call(format('SELECT public.get_sensor_device(%L::uuid)', :'d1')) AS anon_dev \gset
SELECT pg_temp.se_call('SELECT public.get_sensor_polling_data()') AS anon_poll \gset
RESET ROLE;

SELECT pg_temp.se_assert(
    :'cust_dev'::jsonb->>'state' = '42501'
    AND :'cust_poll'::jsonb->>'state' = '42501'
    AND :'anon_dev'::jsonb->>'state' = '42501'
    AND :'anon_poll'::jsonb->>'state' = '42501',
  'Case 6: customer and anon refused by authorize_rpc: cust_dev=' || :'cust_dev' || ' cust_poll=' || :'cust_poll'
    || ' anon_dev=' || :'anon_dev' || ' anon_poll=' || :'anon_poll');

ROLLBACK;
