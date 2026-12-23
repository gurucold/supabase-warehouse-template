-- WH-723: verify SENSOR_ALERTS_SQL from scripts/sensor-alerts.mjs against Postgres.
-- tests/sensor-alerts.test.mjs asserts that this file contains the exact SENSOR_ALERTS_SQL string verbatim.
-- Runs ONLY in migrations.sh's fresh, network-disabled database. All fixture rows roll back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.w723_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF NOT COALESCE(ok, false) THEN
    RAISE EXCEPTION 'wh723 sensor alerts sql: %', label;
  END IF;
END $$;

DELETE FROM public.sensor_readings;
DELETE FROM public.sensor_devices;
DELETE FROM public.sensor_hubs;

-- Empty tables: returns '[]'::jsonb.
SELECT (
-- WH723_SENSOR_ALERTS_SQL_START
SELECT coalesce(json_agg(json_build_object('id', d.id, 'name', d.device_name, 'location', d.location, 'lo', CASE WHEN jsonb_typeof(d.alert_config -> 'temperature_min') = 'number' THEN (d.alert_config ->> 'temperature_min')::numeric END, 'hi', CASE WHEN jsonb_typeof(d.alert_config -> 'temperature_max') = 'number' THEN (d.alert_config ->> 'temperature_max')::numeric END, 'now_ms', floor(extract(epoch FROM now()) * 1000)::bigint, 'reading_age_s', greatest(0, extract(epoch FROM now() - d.last_reading_at))::bigint, 'hub_online', h.online, 'hub_age_s', greatest(0, extract(epoch FROM now() - h.last_seen_at))::bigint, 'batch_age_s', (SELECT CASE WHEN count(*) = 2 AND max(b.recorded_at) - min(b.recorded_at) < interval '1 minute' THEN greatest(0, extract(epoch FROM now() - max(b.recorded_at)))::bigint END FROM (SELECT r.recorded_at FROM public.sensor_readings r WHERE r.device_id = d.id AND r.recorded_at > now() - interval '10 minutes' ORDER BY r.measured_at DESC LIMIT 2) b), 'readings', CASE WHEN jsonb_typeof(d.alert_config -> 'temperature_min') = 'number' OR jsonb_typeof(d.alert_config -> 'temperature_max') = 'number' THEN coalesce((SELECT json_agg(json_build_object('t', x.temperature, 'age_s', greatest(0, extract(epoch FROM now() - x.measured_at))::bigint) ORDER BY x.measured_at DESC) FROM (SELECT r.temperature, r.measured_at FROM public.sensor_readings r WHERE r.device_id = d.id AND r.temperature IS NOT NULL AND r.recorded_at > now() - interval '2 days' ORDER BY r.recorded_at DESC LIMIT 500) x), '[]'::json) ELSE '[]'::json END) ORDER BY d.device_name, d.id), '[]'::json) FROM public.sensor_devices d LEFT JOIN public.sensor_hubs h ON h.hub_id = d.hub_id WHERE d.active AND d.last_reading_at IS NOT NULL
-- WH723_SENSOR_ALERTS_SQL_END
) AS empty_answer \gset
SELECT pg_temp.w723_assert(:'empty_answer'::jsonb = '[]'::jsonb,
  'empty tables return empty JSON array, got: ' || :'empty_answer');

-- Seed one online hub, one active sensor with limits [2, 8], and two readings recorded < 1 minute apart.
INSERT INTO public.sensor_hubs (hub_id, host, online, last_seen_at, last_change_at)
VALUES ('HUBW72301', '192.0.2.72', true, now() - interval '30 seconds', now() - interval '1 hour');

INSERT INTO public.sensor_devices (id, external_id, device_name, location, hub_id, active, last_reading_at, alert_config)
VALUES (
  '00000000-0000-0000-0000-000000000723',
  repeat('7', 40),
  'WH723 Chamber',
  'Chamber 1',
  'HUBW72301',
  true,
  now() - interval '5 minutes',
  '{"temperature_min": 2, "temperature_max": 8}'::jsonb
);

INSERT INTO public.sensor_readings (device_id, temperature, measured_at, recorded_at) VALUES
  ('00000000-0000-0000-0000-000000000723', 9.5, now() - interval '20 minutes', now() - interval '10 seconds'),
  ('00000000-0000-0000-0000-000000000723', 10.2, now() - interval '5 minutes', now() - interval '5 seconds');

SELECT floor(extract(epoch FROM now()) * 1000)::bigint AS expected_now_ms \gset
SELECT round(extract(epoch FROM (now() - interval '5 minutes')))::bigint AS expected_r0_epoch_s \gset
SELECT round(extract(epoch FROM (now() - interval '20 minutes')))::bigint AS expected_r1_epoch_s \gset

SELECT (
SELECT coalesce(json_agg(json_build_object('id', d.id, 'name', d.device_name, 'location', d.location, 'lo', CASE WHEN jsonb_typeof(d.alert_config -> 'temperature_min') = 'number' THEN (d.alert_config ->> 'temperature_min')::numeric END, 'hi', CASE WHEN jsonb_typeof(d.alert_config -> 'temperature_max') = 'number' THEN (d.alert_config ->> 'temperature_max')::numeric END, 'now_ms', floor(extract(epoch FROM now()) * 1000)::bigint, 'reading_age_s', greatest(0, extract(epoch FROM now() - d.last_reading_at))::bigint, 'hub_online', h.online, 'hub_age_s', greatest(0, extract(epoch FROM now() - h.last_seen_at))::bigint, 'batch_age_s', (SELECT CASE WHEN count(*) = 2 AND max(b.recorded_at) - min(b.recorded_at) < interval '1 minute' THEN greatest(0, extract(epoch FROM now() - max(b.recorded_at)))::bigint END FROM (SELECT r.recorded_at FROM public.sensor_readings r WHERE r.device_id = d.id AND r.recorded_at > now() - interval '10 minutes' ORDER BY r.measured_at DESC LIMIT 2) b), 'readings', CASE WHEN jsonb_typeof(d.alert_config -> 'temperature_min') = 'number' OR jsonb_typeof(d.alert_config -> 'temperature_max') = 'number' THEN coalesce((SELECT json_agg(json_build_object('t', x.temperature, 'age_s', greatest(0, extract(epoch FROM now() - x.measured_at))::bigint) ORDER BY x.measured_at DESC) FROM (SELECT r.temperature, r.measured_at FROM public.sensor_readings r WHERE r.device_id = d.id AND r.temperature IS NOT NULL AND r.recorded_at > now() - interval '2 days' ORDER BY r.recorded_at DESC LIMIT 500) x), '[]'::json) ELSE '[]'::json END) ORDER BY d.device_name, d.id), '[]'::json) FROM public.sensor_devices d LEFT JOIN public.sensor_hubs h ON h.hub_id = d.hub_id WHERE d.active AND d.last_reading_at IS NOT NULL
) AS filled_answer \gset

SELECT pg_temp.w723_assert(
  jsonb_array_length(:'filled_answer'::jsonb) = 1,
  'filled tables return 1 device, got: ' || :'filled_answer'
);

SELECT pg_temp.w723_assert(
  (:'filled_answer'::jsonb #>> '{0,now_ms}') ~ '^[0-9]{13}$'
  AND (:'filled_answer'::jsonb #>> '{0,now_ms}')::bigint = :'expected_now_ms'::bigint,
  'now_ms is a 13-digit bigint matching transaction now(): ' || :'filled_answer'
);

SELECT pg_temp.w723_assert(
  (:'filled_answer'::jsonb #>> '{0,id}') = '00000000-0000-0000-0000-000000000723'
  AND (:'filled_answer'::jsonb #>> '{0,name}') = 'WH723 Chamber'
  AND (:'filled_answer'::jsonb #>> '{0,location}') = 'Chamber 1'
  AND (:'filled_answer'::jsonb #>> '{0,lo}')::numeric = 2
  AND (:'filled_answer'::jsonb #>> '{0,hi}')::numeric = 8
  AND (:'filled_answer'::jsonb #>> '{0,reading_age_s}')::bigint = 300
  AND (:'filled_answer'::jsonb #>> '{0,hub_online}')::boolean = true
  AND (:'filled_answer'::jsonb #>> '{0,hub_age_s}')::bigint = 30
  AND (:'filled_answer'::jsonb #>> '{0,batch_age_s}')::bigint = 5,
  'device fields, ages, hub state, batch_age_s, and limits match: ' || :'filled_answer'
);

SELECT pg_temp.w723_assert(
  jsonb_array_length(:'filled_answer'::jsonb #> '{0,readings}') = 2
  AND (:'filled_answer'::jsonb #>> '{0,readings,0,t}')::numeric = 10.2
  AND (:'filled_answer'::jsonb #>> '{0,readings,0,age_s}')::bigint = 300
  AND (:'filled_answer'::jsonb #>> '{0,readings,1,t}')::numeric = 9.5
  AND (:'filled_answer'::jsonb #>> '{0,readings,1,age_s}')::bigint = 1200,
  'readings array has 2 entries newest-first with exact ages: ' || :'filled_answer'
);

SELECT pg_temp.w723_assert(
  abs(
    round(((:'filled_answer'::jsonb #>> '{0,now_ms}')::numeric / 1000.0) - (:'filled_answer'::jsonb #>> '{0,readings,0,age_s}')::numeric)
    - :'expected_r0_epoch_s'::numeric
  ) <= 1
  AND abs(
    round(((:'filled_answer'::jsonb #>> '{0,now_ms}')::numeric / 1000.0) - (:'filled_answer'::jsonb #>> '{0,readings,1,age_s}')::numeric)
    - :'expected_r1_epoch_s'::numeric
  ) <= 1,
  'now_ms minus age_s reconstructs exact DB measured_at epoch within 1s: ' || :'filled_answer'
);

ROLLBACK;
\echo 'WH-723 sensor alerts SQL checks passed.'
