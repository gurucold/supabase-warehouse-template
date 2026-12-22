-- WH-771: verify that scripts/watch.mjs's SMS_CEILING_SQL matches
-- public.operator_prepare_otp(text, inet) across all unknown-share cases,
-- that a pre-WH-728 function reports has_share = 0 without error, and that
-- the OPERATOR_INSTALL.md query by address groups IPv6 /64, IPv4 /32, and NULL
-- while excluding known numbers and rows older than 24 hours.
-- Fictional phones & documentation IP ranges; runs only in migrations.sh's
-- disposable, network-disabled database. All rows roll back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.w771_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF NOT COALESCE(ok, false) THEN
    RAISE EXCEPTION 'wh771: %', label;
  END IF;
END $$;

CREATE FUNCTION pg_temp.w771_reset() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  DELETE FROM warehouse_security.otp_provider_attempts;
  DELETE FROM warehouse_security.otp_send_log;
  DELETE FROM public.otp_verifications;
  DELETE FROM public.otp_rate_limits;
  DELETE FROM public.ip_rate_limits;
  UPDATE warehouse_security.operator_otp_global_limit
    SET hourly_count = 0, unknown_count = 0, window_started = now() WHERE id;
END $$;

CREATE FUNCTION pg_temp.w771_set_caps(p_hour text, p_share text, p_day text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_hour IS NULL THEN
    DELETE FROM warehouse_security.auth_config WHERE key = 'otp_global_hourly_cap';
  ELSE
    INSERT INTO warehouse_security.auth_config(key, value) VALUES ('otp_global_hourly_cap', p_hour)
    ON CONFLICT(key) DO UPDATE SET value = excluded.value;
  END IF;
  IF p_share IS NULL THEN
    DELETE FROM warehouse_security.auth_config WHERE key = 'otp_unknown_hourly_cap';
  ELSE
    INSERT INTO warehouse_security.auth_config(key, value) VALUES ('otp_unknown_hourly_cap', p_share)
    ON CONFLICT(key) DO UPDATE SET value = excluded.value;
  END IF;
  IF p_day IS NULL THEN
    DELETE FROM warehouse_security.auth_config WHERE key = 'otp_daily_provider_attempt_cap';
  ELSE
    INSERT INTO warehouse_security.auth_config(key, value) VALUES ('otp_daily_provider_attempt_cap', p_day)
    ON CONFLICT(key) DO UPDATE SET value = excluded.value;
  END IF;
END $$;

CREATE FUNCTION pg_temp.w771_send_unknown(p_prefix text, p_n integer, p_attempts integer DEFAULT 1) RETURNS integer LANGUAGE plpgsql AS $$
DECLARE i integer; ok integer := 0; phone text; ip inet; res jsonb; req uuid;
BEGIN
  FOR i IN 1..p_n LOOP
    phone := p_prefix || lpad(i::text, 4, '0');
    ip := inet '198.18.0.1' + i;
    res := public.operator_prepare_otp(phone, ip);
    IF res->>'success' = 'true' THEN
      ok := ok + 1;
      req := (res#>>'{data,request_id}')::uuid;
      PERFORM public.operator_finish_otp(req, true, 'mock-provider-only', p_attempts);
    END IF;
  END LOOP;
  RETURN ok;
END $$;

CREATE FUNCTION pg_temp.w771_seed_attempts(p_prefix text, p_n integer, p_known boolean, p_age interval, p_attempts integer DEFAULT 1) RETURNS void LANGUAGE plpgsql AS $$
DECLARE i integer; req uuid;
BEGIN
  FOR i IN 1..p_n LOOP
    INSERT INTO public.otp_verifications(phone_number, otp_code, expires_at, created_at, quota_known, purpose)
    VALUES ('91' || p_prefix || lpad(i::text, 4, '0'), '000000', now() + interval '5 minutes', now() - p_age, p_known, 'login')
    RETURNING id INTO req;
    INSERT INTO warehouse_security.otp_provider_attempts(request_id, status, attempts, created_at)
    VALUES (req, 'success', p_attempts, now() - p_age);
  END LOOP;
END $$;

-- Runs the exact SMS_CEILING_SQL query from scripts/watch.mjs (lines 1187-1198)
-- and evaluates watch.mjs's exact boolean alert rules.
CREATE FUNCTION pg_temp.w771_read_watch()
RETURNS TABLE(
  hour_used bigint, hour_cap_text text, day_used bigint, day_cap_text text,
  hour_unknown bigint, hour_share_text text, day_unknown bigint, has_share bigint,
  hour_cap integer, day_cap integer, hour_share integer, day_share integer,
  hour_hit boolean, day_hit boolean,
  ceiling_alert boolean, share_hour_alert boolean, share_day_alert boolean
) LANGUAGE plpgsql AS $$
DECLARE
  v_hour_used bigint;
  v_hour_cap_text text;
  v_day_used bigint;
  v_day_cap_text text;
  v_hour_unknown bigint;
  v_hour_share_text text;
  v_day_unknown bigint;
  v_has_share bigint;
  v_hour_cap integer;
  v_day_cap integer;
  v_stored_share integer;
  v_hour_share integer;
  v_day_share integer;
  v_hour_hit boolean;
  v_day_hit boolean;
BEGIN
  -- WH771_SMS_CEILING_SQL_START
  SELECT COALESCE((SELECT g.hourly_count FROM warehouse_security.operator_otp_global_limit g
    WHERE g.id AND g.window_started >= now() - interval '1 hour'), 0),
  COALESCE((SELECT c.value FROM warehouse_security.auth_config c WHERE c.key = 'otp_global_hourly_cap' AND c.value ~ '^[0-9]{1,6}$'), ''),
  COALESCE((SELECT sum(a.attempts) FROM warehouse_security.otp_provider_attempts a WHERE a.created_at > now() - interval '24 hours'), 0),
  COALESCE((SELECT c.value FROM warehouse_security.auth_config c WHERE c.key = 'otp_daily_provider_attempt_cap' AND c.value ~ '^[0-9]{1,7}$'), ''),
  COALESCE((SELECT g.unknown_count FROM warehouse_security.operator_otp_global_limit g
    WHERE g.id AND g.window_started >= now() - interval '1 hour'), 0),
  COALESCE((SELECT c.value FROM warehouse_security.auth_config c WHERE c.key = 'otp_unknown_hourly_cap' AND c.value ~ '^[0-9]{1,6}$'), ''),
  COALESCE((SELECT sum(a.attempts) FILTER (WHERE v.quota_known IS NOT TRUE) FROM warehouse_security.otp_provider_attempts a
    LEFT JOIN public.otp_verifications v ON v.id = a.request_id WHERE a.created_at > now() - interval '24 hours'), 0),
  (SELECT count(*) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.operator_prepare_otp(text,inet)')
    AND strpos(p.prosrc, 'provider_unknown') > 0)
  -- WH771_SMS_CEILING_SQL_END
  INTO v_hour_used, v_hour_cap_text, v_day_used, v_day_cap_text,
       v_hour_unknown, v_hour_share_text, v_day_unknown, v_has_share;

  v_hour_cap := CASE WHEN v_hour_cap_text ~ '^[0-9]{1,6}$' THEN v_hour_cap_text::integer ELSE 300 END;
  v_day_cap := CASE WHEN v_day_cap_text ~ '^[0-9]{1,7}$' THEN v_day_cap_text::integer ELSE NULL END;
  v_hour_hit := v_hour_used >= v_hour_cap;
  v_day_hit := v_day_cap IS NOT NULL AND v_day_used >= v_day_cap;
  v_stored_share := CASE WHEN v_hour_share_text ~ '^[0-9]{1,6}$' THEN v_hour_share_text::integer ELSE NULL END;
  v_hour_share := CASE WHEN v_stored_share IS NULL OR v_stored_share >= v_hour_cap THEN (v_hour_cap + 1) / 2 ELSE v_stored_share END;
  v_day_share := CASE WHEN v_day_cap IS NULL THEN NULL ELSE (v_day_cap + 1) / 2 END;

  RETURN QUERY SELECT
    v_hour_used, v_hour_cap_text, v_day_used, v_day_cap_text,
    v_hour_unknown, v_hour_share_text, v_day_unknown, v_has_share,
    v_hour_cap, v_day_cap, v_hour_share, v_day_share,
    v_hour_hit, v_day_hit,
    (v_hour_hit OR v_day_hit),
    (v_has_share = 1 AND NOT v_hour_hit AND v_hour_unknown >= v_hour_share),
    (v_has_share = 1 AND v_day_share IS NOT NULL AND NOT v_day_hit AND v_day_unknown >= v_day_share);
END $$;

-- Setup auth_config, sms_config, bootstrap admin, and known approved users.
INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'), ('demo_auth_enabled', 'false'),
  ('otp_phone_daily_cap', '50'), ('otp_trusted_daily_reserve', '10')
  ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
  msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST';

SELECT warehouse_security.bootstrap_first_admin('9666660001', 'WH771 Admin') AS admin_user \gset
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status)
  SELECT gen_random_uuid(), '9196666600' || lpad(n::text, 2, '0'), 'WH771 Known ' || n, 'customer', true, 'approved'
  FROM generate_series(2, 12) AS n;

-- ===========================================================================
-- 1. Hour unknown share reached alone & one below
-- ===========================================================================
DO $$
DECLARE w record; res jsonb;
BEGIN
  PERFORM pg_temp.w771_reset();
  PERFORM pg_temp.w771_set_caps('60', NULL, '300');

  -- One below: 29 unknown -> no alert, 30th unknown allowed.
  PERFORM pg_temp.w771_assert(pg_temp.w771_send_unknown('961001', 29) = 29, 'case 1: 29 unknown succeed');
  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(w.has_share = 1 AND w.hour_unknown = 29 AND w.hour_share = 30
    AND NOT w.ceiling_alert AND NOT w.share_hour_alert AND NOT w.share_day_alert,
    'case 1: one below hour share (29/30) raises no alert');
  res := public.operator_prepare_otp('9610019030', '198.51.100.1');
  PERFORM pg_temp.w771_assert(res->>'success' = 'true', 'case 1: 30th unknown still allowed');
  PERFORM public.operator_finish_otp((res#>>'{data,request_id}')::uuid, true, 'mock-provider-only', 1);

  -- Hour share reached alone: 30/30 -> share_hour_alert true, unknown refused, known succeeds.
  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(w.hour_unknown = 30 AND w.hour_share = 30
    AND NOT w.ceiling_alert AND w.share_hour_alert AND NOT w.share_day_alert,
    'case 1: hour share reached alone fires only share_hour_alert');
  PERFORM pg_temp.w771_assert(public.operator_prepare_otp('9610019999', '198.51.100.2')->>'code' = 'rate_limited',
    'case 1: unknown refused at hour share');
  PERFORM pg_temp.w771_assert(public.operator_prepare_otp('9666660002', '203.0.113.10')->>'success' = 'true',
    'case 1: known approved user still succeeds when hour share reached');
END $$;

-- ===========================================================================
-- 2. Day unknown share reached alone
-- ===========================================================================
DO $$
DECLARE w record;
BEGIN
  PERFORM pg_temp.w771_reset();
  PERFORM pg_temp.w771_set_caps('60', NULL, '300');
  PERFORM pg_temp.w771_seed_attempts('962001', 150, false, interval '3 hours', 1);

  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(w.hour_unknown = 0 AND w.day_unknown = 150 AND w.day_share = 150
    AND NOT w.ceiling_alert AND NOT w.share_hour_alert AND w.share_day_alert,
    'case 2: day share reached alone fires only share_day_alert');
  PERFORM pg_temp.w771_assert(public.operator_prepare_otp('9620019999', '198.51.100.3')->>'code' = 'rate_limited',
    'case 2: unknown refused at day share');
  PERFORM pg_temp.w771_assert(public.operator_prepare_otp('9666660003', '203.0.113.11')->>'success' = 'true',
    'case 2: known approved user still succeeds when day share reached');
END $$;

-- ===========================================================================
-- 3. Both hour and day unknown shares reached
-- ===========================================================================
DO $$
DECLARE w record;
BEGIN
  PERFORM pg_temp.w771_reset();
  PERFORM pg_temp.w771_set_caps('60', NULL, '300');
  PERFORM pg_temp.w771_seed_attempts('963001', 120, false, interval '3 hours', 1);
  PERFORM pg_temp.w771_assert(pg_temp.w771_send_unknown('963002', 30) = 30, 'case 3: 30 unknown this hour');

  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(w.hour_unknown = 30 AND w.day_unknown = 150
    AND NOT w.ceiling_alert AND w.share_hour_alert AND w.share_day_alert,
    'case 3: both hour and day shares fire together without ceiling_alert');
  PERFORM pg_temp.w771_assert(public.operator_prepare_otp('9630029999', '198.51.100.4')->>'code' = 'rate_limited',
    'case 3: unknown refused when both shares reached');
  PERFORM pg_temp.w771_assert(public.operator_prepare_otp('9666660004', '203.0.113.12')->>'success' = 'true',
    'case 3: known user still succeeds when both shares reached');
END $$;

-- ===========================================================================
-- 4. Whole limit reached in the same window (hour and day)
-- ===========================================================================
DO $$
DECLARE w record; i integer; res jsonb;
BEGIN
  -- Hour whole limit: 10 cap, 4 share -> 4 unknown + 6 known = 10/10.
  PERFORM pg_temp.w771_reset();
  PERFORM pg_temp.w771_set_caps('10', '4', '300');
  PERFORM pg_temp.w771_assert(pg_temp.w771_send_unknown('964001', 4) = 4, 'case 4a: 4 unknown');
  FOR i IN 2..7 LOOP
    res := public.operator_prepare_otp('96666600' || lpad(i::text, 2, '0'), ('203.0.113.' || (20 + i))::inet);
    PERFORM pg_temp.w771_assert(res->>'success' = 'true', 'case 4a: known ' || i);
  END LOOP;
  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(w.hour_hit AND NOT w.day_hit
    AND w.ceiling_alert AND NOT w.share_hour_alert AND NOT w.share_day_alert,
    'case 4a: hour ceiling suppresses hour share alert');
  PERFORM pg_temp.w771_assert(public.operator_prepare_otp('9640019999', '198.51.100.5')->>'code' = 'rate_limited'
    AND public.operator_prepare_otp('9666660008', '203.0.113.30')->>'code' = 'rate_limited',
    'case 4a: both unknown and known refused at hour ceiling');

  -- Day whole limit: 60 hour cap, 10 day cap -> 5 unknown + 5 known aged 3h.
  PERFORM pg_temp.w771_reset();
  PERFORM pg_temp.w771_set_caps('60', NULL, '10');
  PERFORM pg_temp.w771_seed_attempts('964002', 5, false, interval '3 hours', 1);
  PERFORM pg_temp.w771_seed_attempts('964003', 5, true, interval '3 hours', 1);
  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(NOT w.hour_hit AND w.day_hit
    AND w.ceiling_alert AND NOT w.share_hour_alert AND NOT w.share_day_alert,
    'case 4b: day ceiling suppresses day share alert');
  PERFORM pg_temp.w771_assert(public.operator_prepare_otp('9640029999', '198.51.100.6')->>'code' = 'rate_limited'
    AND public.operator_prepare_otp('9666660009', '203.0.113.31')->>'code' = 'rate_limited',
    'case 4b: both unknown and known refused at day ceiling');
END $$;

-- ===========================================================================
-- 5. Whole limit reached in the other window (both directions)
-- ===========================================================================
DO $$
DECLARE w record; i integer; res jsonb;
BEGIN
  -- Direction A: hourHit && !dayHit && dayUnknown >= dayShare
  -- Caps 6 / 3 / 10; 5 unknown aged 3h (dayUsed=5<10, dayUnknown=5>=5); 6 known this hour (hourUsed=6>=6, dayUsed=11).
  -- Wait: use day cap 12 so dayShare=6, 6 unknown aged 3h (dayUsed=6<12, dayUnknown=6>=6), 5 known this hour?
  -- Better: 6 unknown aged 3h (dayUsed=6), then 5 known this hour + 1? Total dayUsed=11 < 12!
  PERFORM pg_temp.w771_reset();
  PERFORM pg_temp.w771_set_caps('5', '3', '12');
  PERFORM pg_temp.w771_seed_attempts('965001', 6, false, interval '3 hours', 1);
  FOR i IN 2..6 LOOP
    res := public.operator_prepare_otp('96666600' || lpad(i::text, 2, '0'), ('203.0.113.' || (40 + i))::inet);
    PERFORM pg_temp.w771_assert(res->>'success' = 'true', 'case 5a: known ' || i);
  END LOOP;
  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(w.hour_hit AND NOT w.day_hit AND w.day_unknown = 6 AND w.day_share = 6
    AND w.ceiling_alert AND NOT w.share_hour_alert AND w.share_day_alert,
    'case 5a: hourHit && !dayHit && dayUnknown>=dayShare raises ceiling and share_day_alert');
  PERFORM pg_temp.w771_assert(public.operator_prepare_otp('9650019999', '198.51.100.7')->>'code' = 'rate_limited'
    AND public.operator_prepare_otp('9666660010', '203.0.113.50')->>'code' = 'rate_limited',
    'case 5a: nobody gets a code when hour ceiling is reached');

  -- Direction B: !hourHit && dayHit && hourUnknown >= hourShare
  -- Caps 10 / 3 / 10; 7 known aged 3h + 3 unknown this hour -> hourUsed=3<10, hourUnknown=3>=3, dayUsed=10>=10, dayUnknown=3<5.
  PERFORM pg_temp.w771_reset();
  PERFORM pg_temp.w771_set_caps('10', '3', '10');
  PERFORM pg_temp.w771_seed_attempts('965002', 7, true, interval '3 hours', 1);
  PERFORM pg_temp.w771_assert(pg_temp.w771_send_unknown('965003', 3) = 3, 'case 5b: 3 unknown this hour');
  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(NOT w.hour_hit AND w.day_hit AND w.hour_unknown = 3 AND w.hour_share = 3
    AND w.ceiling_alert AND w.share_hour_alert AND NOT w.share_day_alert,
    'case 5b: !hourHit && dayHit && hourUnknown>=hourShare raises ceiling and share_hour_alert');
  PERFORM pg_temp.w771_assert(public.operator_prepare_otp('9650039999', '198.51.100.8')->>'code' = 'rate_limited'
    AND public.operator_prepare_otp('9666660011', '203.0.113.51')->>'code' = 'rate_limited',
    'case 5b: nobody gets a code when day ceiling is reached');
END $$;

-- ===========================================================================
-- 6. Stored otp_unknown_hourly_cap: below, equal, above, '0', non-numeric
-- ===========================================================================
DO $$
DECLARE w record;
BEGIN
  -- Below hourCap: 10 < 60
  PERFORM pg_temp.w771_reset();
  PERFORM pg_temp.w771_set_caps('60', '10', '300');
  PERFORM pg_temp.w771_assert(pg_temp.w771_send_unknown('966001', 10) = 10, 'case 6a: 10 unknown with stored share 10');
  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(w.hour_share = 10 AND w.share_hour_alert, 'case 6a: stored share below cap used verbatim');
  PERFORM pg_temp.w771_assert(public.operator_prepare_otp('9660019999', '198.51.100.9')->>'code' = 'rate_limited',
    'case 6a: 11th unknown refused');
  PERFORM pg_temp.w771_assert(public.operator_prepare_otp('9666660002', '203.0.113.60')->>'success' = 'true',
    'case 6a: known succeeds');

  -- Equal to hourCap: 60 = 60 -> half(60) = 30
  PERFORM pg_temp.w771_reset();
  PERFORM pg_temp.w771_set_caps('60', '60', '300');
  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(w.hour_share = 30, 'case 6b: stored share equal to cap falls back to 30');
  PERFORM pg_temp.w771_assert(pg_temp.w771_send_unknown('966002', 30) = 30, 'case 6b: 30 unknown succeed');
  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(w.share_hour_alert, 'case 6b: share_hour_alert fires at 30');
  PERFORM pg_temp.w771_assert(public.operator_prepare_otp('9660029999', '198.51.100.10')->>'code' = 'rate_limited',
    'case 6b: 31st unknown refused');

  -- Above hourCap: 90 > 60 -> half(60) = 30
  PERFORM pg_temp.w771_reset();
  PERFORM pg_temp.w771_set_caps('60', '90', '300');
  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(w.hour_share = 30, 'case 6c: stored share above cap falls back to 30');

  -- Stored share '0' with hourCap 60 -> fires at 0 used; known still succeeds.
  PERFORM pg_temp.w771_reset();
  PERFORM pg_temp.w771_set_caps('60', '0', '300');
  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(w.hour_share = 0 AND w.share_hour_alert AND NOT w.ceiling_alert,
    'case 6d: stored share 0 fires immediately when hourCap > 0');
  PERFORM pg_temp.w771_assert(public.operator_prepare_otp('9660030001', '198.51.100.11')->>'code' = 'rate_limited',
    'case 6d: unknown refused at stored share 0');
  PERFORM pg_temp.w771_assert(public.operator_prepare_otp('9666660003', '203.0.113.61')->>'success' = 'true',
    'case 6d: known succeeds at stored share 0');

  -- Stored share '0' with hourCap '0' -> whole ceiling suppresses share alert.
  PERFORM pg_temp.w771_set_caps('0', '0', '300');
  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(w.ceiling_alert AND NOT w.share_hour_alert,
    'case 6e: hourCap=0 suppresses share_hour_alert even with stored share 0');

  -- Non-numeric stored share -> falls back to half(60) = 30.
  PERFORM pg_temp.w771_reset();
  PERFORM pg_temp.w771_set_caps('60', 'not-a-number', '300');
  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(w.hour_share_text = '' AND w.hour_share = 30,
    'case 6f: non-numeric stored share falls back to 30');
END $$;

-- ===========================================================================
-- 7. No daily limit
-- ===========================================================================
DO $$
DECLARE w record;
BEGIN
  PERFORM pg_temp.w771_reset();
  PERFORM pg_temp.w771_set_caps('60', NULL, NULL);
  PERFORM pg_temp.w771_seed_attempts('967001', 200, false, interval '5 hours', 1);
  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(w.day_cap IS NULL AND w.day_share IS NULL
    AND NOT w.ceiling_alert AND NOT w.share_day_alert,
    'case 7: no daily limit leaves share_day_alert off');
  PERFORM pg_temp.w771_assert(public.operator_prepare_otp('9670019999', '198.51.100.12')->>'success' = 'true',
    'case 7: unknown still allowed when daily limit is unset');
END $$;

-- ===========================================================================
-- 8. Limits 1 and odd (5)
-- ===========================================================================
DO $$
DECLARE w record;
BEGIN
  -- Limit 1: half(1) = 1. At 0 used: ok; at 1 used: ceiling suppresses share.
  PERFORM pg_temp.w771_reset();
  PERFORM pg_temp.w771_set_caps('1', NULL, '1');
  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(w.hour_share = 1 AND w.day_share = 1 AND NOT w.ceiling_alert AND NOT w.share_hour_alert,
    'case 8a: limit 1 at 0 used passes');
  PERFORM pg_temp.w771_assert(pg_temp.w771_send_unknown('968001', 1) = 1, 'case 8a: 1st unknown succeeds');
  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(w.ceiling_alert AND NOT w.share_hour_alert AND NOT w.share_day_alert,
    'case 8a: limit 1 at 1 used fires only ceiling_alert');
  PERFORM pg_temp.w771_assert(public.operator_prepare_otp('9680019999', '198.51.100.13')->>'code' = 'rate_limited',
    'case 8a: 2nd unknown refused at limit 1');

  -- Odd limit 5: half(5) = 3.
  PERFORM pg_temp.w771_reset();
  PERFORM pg_temp.w771_set_caps('5', NULL, '5');
  PERFORM pg_temp.w771_assert(pg_temp.w771_send_unknown('968002', 2) = 2, 'case 8b: 2 unknown succeed');
  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(w.hour_share = 3 AND w.day_share = 3 AND NOT w.share_hour_alert AND NOT w.share_day_alert,
    'case 8b: 2/3 raises no alert for odd limit 5');
  PERFORM pg_temp.w771_assert(pg_temp.w771_send_unknown('968003', 1) = 1, 'case 8b: 3rd unknown succeeds');
  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(NOT w.ceiling_alert AND w.share_hour_alert AND w.share_day_alert,
    'case 8b: 3/3 fires both share alerts for odd limit 5');
  PERFORM pg_temp.w771_assert(public.operator_prepare_otp('9680039999', '198.51.100.14')->>'code' = 'rate_limited',
    'case 8b: 4th unknown refused at odd limit 5');
  PERFORM pg_temp.w771_assert(public.operator_prepare_otp('9666660005', '203.0.113.62')->>'success' = 'true',
    'case 8b: known still succeeds at odd limit 5');
END $$;

-- ===========================================================================
-- 9. A code that cost 2 provider attempts
-- ===========================================================================
DO $$
DECLARE w record;
BEGIN
  PERFORM pg_temp.w771_reset();
  PERFORM pg_temp.w771_set_caps('60', NULL, '10');
  PERFORM pg_temp.w771_assert(pg_temp.w771_send_unknown('969001', 2, 2) = 2, 'case 9: 2 unknown codes costing 2 attempts each');
  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(w.hour_unknown = 2 AND w.day_unknown = 4 AND NOT w.share_day_alert,
    'case 9: 2 codes x 2 attempts = 4 day_unknown, 2 hour_unknown');
  PERFORM pg_temp.w771_assert(pg_temp.w771_send_unknown('969002', 1, 1) = 1, 'case 9: 3rd unknown code');
  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(w.hour_unknown = 3 AND w.day_unknown = 5 AND w.share_day_alert AND NOT w.share_hour_alert,
    'case 9: day_unknown=5 reaches half(10) and fires share_day_alert');
  PERFORM pg_temp.w771_assert(public.operator_prepare_otp('9690029999', '198.51.100.15')->>'code' = 'rate_limited',
    'case 9: next unknown refused after retried sends filled daily share');
  PERFORM pg_temp.w771_assert(public.operator_prepare_otp('9666660006', '203.0.113.63')->>'success' = 'true',
    'case 9: known user still succeeds');
END $$;

-- ===========================================================================
-- 10. A deleted sign-in row still counts as unknown in 24h
-- ===========================================================================
DO $$
DECLARE w record; res jsonb; req uuid;
BEGIN
  PERFORM pg_temp.w771_reset();
  PERFORM pg_temp.w771_set_caps('60', NULL, '4');
  res := public.operator_prepare_otp('9691010001', '198.51.100.16');
  req := (res#>>'{data,request_id}')::uuid;
  PERFORM public.operator_finish_otp(req, true, 'mock-provider-only', 2);
  DELETE FROM public.otp_verifications WHERE id = req;

  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(w.day_unknown = 2 AND w.day_share = 2 AND w.share_day_alert,
    'case 10: deleted otp_verifications row still counts as unknown via LEFT JOIN');
  PERFORM pg_temp.w771_assert(public.operator_prepare_otp('9691019999', '198.51.100.17')->>'code' = 'rate_limited',
    'case 10: unknown still refused after sign-in row deletion');
END $$;

-- ===========================================================================
-- 11. A refunded send decrements hour unknown_count while keeping 24h attempts
-- ===========================================================================
DO $$
DECLARE w record; res jsonb; req uuid;
BEGIN
  PERFORM pg_temp.w771_reset();
  PERFORM pg_temp.w771_set_caps('60', NULL, '300');
  res := public.operator_prepare_otp('9692010001', '198.51.100.18');
  req := (res#>>'{data,request_id}')::uuid;
  PERFORM public.operator_finish_otp(req, false, 'provider_unavailable', 1);

  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(w.hour_unknown = 0 AND w.hour_used = 0 AND w.day_unknown = 1 AND w.day_used = 1,
    'case 11: refunded send frees hour counters while keeping 24h provider attempt');
END $$;

-- ===========================================================================
-- 12. An hour that has passed resets hourly counters and allows unknown again
-- ===========================================================================
DO $$
DECLARE w record;
BEGIN
  PERFORM pg_temp.w771_reset();
  PERFORM pg_temp.w771_set_caps('4', NULL, '300');
  PERFORM pg_temp.w771_assert(pg_temp.w771_send_unknown('969301', 2) = 2, 'case 12: 2 unknown fill hour share');
  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(w.share_hour_alert, 'case 12: share_hour_alert active before window passes');
  PERFORM pg_temp.w771_assert(public.operator_prepare_otp('9693019999', '198.51.100.19')->>'code' = 'rate_limited',
    'case 12: unknown refused before hour passes');

  UPDATE warehouse_security.operator_otp_global_limit SET window_started = now() - interval '61 minutes' WHERE id;
  SELECT * INTO w FROM pg_temp.w771_read_watch();
  PERFORM pg_temp.w771_assert(w.hour_used = 0 AND w.hour_unknown = 0 AND NOT w.share_hour_alert AND w.day_unknown = 2,
    'case 12: after 61 minutes hourly counters return 0 while 24h count stays');
  PERFORM pg_temp.w771_assert(public.operator_prepare_otp('9693019999', '198.51.100.19')->>'success' = 'true',
    'case 12: unknown allowed again after hour passes');
END $$;

-- ===========================================================================
-- 13. Pre-WH-728 database reports has_share = 0 with no error
-- ===========================================================================
SAVEPOINT pre_wh728;
CREATE OR REPLACE FUNCTION public.operator_prepare_otp(p_phone_number text, p_ip_address inet DEFAULT NULL::inet)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'pg_catalog', 'public', 'extensions' AS $fn$
BEGIN
  RETURN jsonb_build_object('success', false, 'code', 'unavailable');
END $fn$;
SELECT pg_temp.w771_assert((SELECT has_share = 0 AND NOT share_hour_alert AND NOT share_day_alert FROM pg_temp.w771_read_watch()),
  'case 13: pre-WH-728 operator_prepare_otp reports has_share = 0 with no share alerts');
ROLLBACK TO SAVEPOINT pre_wh728;
RELEASE SAVEPOINT pre_wh728;
SELECT pg_temp.w771_assert((SELECT has_share = 1 FROM pg_temp.w771_read_watch()),
  'case 13: restored WH-728 operator_prepare_otp reports has_share = 1');

-- ===========================================================================
-- 14. Exact OPERATOR_INSTALL.md query by address
-- ===========================================================================
SELECT pg_temp.w771_reset();
INSERT INTO public.otp_verifications(phone_number, otp_code, expires_at, created_at, quota_known, ip_address, purpose) VALUES
  ('919694010001', '000000', now() + interval '5 minutes', now() - interval '1 hour', false, '2001:db8:1:2::1', 'login'),
  ('919694010002', '000000', now() + interval '5 minutes', now() - interval '2 hours', false, '2001:db8:1:2::2', 'login'),
  ('919694010003', '000000', now() + interval '5 minutes', now() - interval '1 hour', false, '198.51.100.77', 'login'),
  ('919694010004', '000000', now() + interval '5 minutes', now() - interval '1 hour', NULL, NULL, 'login'),
  ('919694010005', '000000', now() + interval '5 minutes', now() - interval '1 hour', true, '198.51.100.88', 'login'),
  ('919694010006', '000000', now() + interval '5 minutes', now() - interval '25 hours', false, '198.51.100.99', 'login');

DO $$
DECLARE rows jsonb;
BEGIN
  SELECT jsonb_agg(jsonb_build_object('address', address::text, 'count', count)) INTO rows FROM (
    -- WH771_ADDRESS_QUERY_START
    SELECT warehouse_security.address_line(ip_address) AS address, count(*) FROM public.otp_verifications
    WHERE quota_known IS NOT TRUE AND created_at > now() - interval '24 hours' GROUP BY 1 ORDER BY 2 DESC LIMIT 20
    -- WH771_ADDRESS_QUERY_END
  ) q;

  PERFORM pg_temp.w771_assert(jsonb_array_length(rows) = 3,
    'case 14: expected 3 grouped rows (IPv6 /64, IPv4 /32, NULL), got ' || COALESCE(rows::text, 'null'));
  PERFORM pg_temp.w771_assert(
    EXISTS (SELECT 1 FROM jsonb_array_elements(rows) e WHERE e->>'address' = '2001:db8:1:2::/64' AND (e->>'count')::int = 2),
    'case 14: two IPv6 addresses in same /64 collapse to one row with count 2: ' || rows::text);
  PERFORM pg_temp.w771_assert(
    EXISTS (SELECT 1 FROM jsonb_array_elements(rows) e WHERE e->>'address' = '198.51.100.77/32' AND (e->>'count')::int = 1),
    'case 14: IPv4 address stays host /32 address with count 1: ' || rows::text);
  PERFORM pg_temp.w771_assert(
    EXISTS (SELECT 1 FROM jsonb_array_elements(rows) e WHERE e->>'address' IS NULL AND (e->>'count')::int = 1),
    'case 14: NULL ip_address does not error and has count 1: ' || rows::text);
  PERFORM pg_temp.w771_assert(
    NOT EXISTS (SELECT 1 FROM jsonb_array_elements(rows) e WHERE e->>'address' IN ('198.51.100.88/32', '198.51.100.99/32')),
    'case 14: known numbers and rows older than 24h are excluded: ' || rows::text);
END $$;

ROLLBACK;
\echo 'WH-771 SMS unknown share SQL checks passed.'
