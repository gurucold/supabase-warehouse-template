-- WH-728 (otp_unknown_share):
--   Product ruled Way A: same rate_limited answer when the unknown-number share is exhausted.
--   Unknown numbers get at most half of the hourly cap (unless a stored otp_unknown_hourly_cap < global_cap)
--   and at most half of the daily provider attempt cap (rounded up). Known phones continue to be served.
--   Refusals charge no counter. No daily cap means no daily share.
-- Fictional phones & documentation IP ranges; runs only in migrations.sh's disposable, network-disabled database. All rows roll back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.ous_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'otp_unknown_share: %', label; END IF; END $$;

CREATE FUNCTION pg_temp.ous_reset() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  DELETE FROM warehouse_security.otp_provider_attempts;
  DELETE FROM warehouse_security.otp_send_log;
  DELETE FROM public.otp_verifications;
  DELETE FROM public.otp_rate_limits;
  DELETE FROM public.ip_rate_limits;
  UPDATE warehouse_security.operator_otp_global_limit SET hourly_count = 0, unknown_count = 0, window_started = now() WHERE id;
END $$;

CREATE FUNCTION pg_temp.ous_set_caps(p_hour text, p_share text, p_day text) RETURNS void LANGUAGE plpgsql AS $$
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

-- Sends p_n distinct unknown phones with unique IPs and returns how many succeeded.
CREATE FUNCTION pg_temp.ous_send_unknown(p_prefix text, p_n integer, p_attempts integer DEFAULT 1) RETURNS integer LANGUAGE plpgsql AS $$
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

-- Setup auth config and known phones.
INSERT INTO warehouse_security.auth_config(key, value) VALUES
 ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
 ('auth_mode', 'operator'), ('demo_auth_enabled', 'false'),
 ('otp_phone_daily_cap', '30'), ('otp_trusted_daily_reserve', '10')
 ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
 msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST';

SELECT warehouse_security.bootstrap_first_admin('9777770001', 'Share Administrator') AS admin_user \gset
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
 (gen_random_uuid(), '919777770002', 'Share Known User', 'customer', true, 'approved');

-- ===========================================================================
-- 1. 60/60/300 hourly: 30 unknown succeed, 31st refused (charges nothing), known succeeds
-- ===========================================================================
DO $$
DECLARE
  before_g record;
  after_g record;
  res jsonb;
  before_att bigint;
  after_att bigint;
BEGIN
  PERFORM pg_temp.ous_reset();
  PERFORM pg_temp.ous_set_caps('60', '60', '300');
  PERFORM pg_temp.ous_assert(pg_temp.ous_send_unknown('971001', 30) = 30, '60/60/300 hourly: 30 unknown phones succeed');

  SELECT hourly_count, unknown_count INTO before_g FROM warehouse_security.operator_otp_global_limit WHERE id;
  SELECT COALESCE(sum(attempts), 0) INTO before_att FROM warehouse_security.otp_provider_attempts;

  res := public.operator_prepare_otp('9710019999', '198.51.100.200');
  PERFORM pg_temp.ous_assert(res->>'success' = 'false' AND res->>'code' = 'rate_limited',
    '60/60/300 hourly: 31st unknown returns rate_limited: ' || res::text);

  SELECT hourly_count, unknown_count INTO after_g FROM warehouse_security.operator_otp_global_limit WHERE id;
  SELECT COALESCE(sum(attempts), 0) INTO after_att FROM warehouse_security.otp_provider_attempts;
  PERFORM pg_temp.ous_assert(
    after_g.hourly_count = before_g.hourly_count
    AND after_g.unknown_count = before_g.unknown_count
    AND after_att = before_att
    AND NOT EXISTS (SELECT 1 FROM public.otp_verifications WHERE phone_number = '919710019999')
    AND NOT EXISTS (SELECT 1 FROM warehouse_security.otp_send_log WHERE phone_number = '919710019999')
    AND NOT EXISTS (SELECT 1 FROM public.ip_rate_limits WHERE ip_address = '198.51.100.200'),
    '60/60/300 hourly: refusal charges no counter or log');

  res := public.operator_prepare_otp('9777770002', '203.0.113.10');
  PERFORM pg_temp.ous_assert(res->>'success' = 'true',
    '60/60/300 hourly: known phone STILL succeeds after unknown share exhausted: ' || res::text);
END $$;

-- ===========================================================================
-- 2. 60/60/300 daily: 150 unknown provider attempts in 24h -> unknown rate_limited, known succeeds
-- ===========================================================================
DO $$
DECLARE res jsonb; i integer; req uuid;
BEGIN
  PERFORM pg_temp.ous_reset();
  PERFORM pg_temp.ous_set_caps('60', '60', '300');
  -- Insert 150 unknown attempts spread over the last 20 hours so hourly limit is not hit.
  FOR i IN 1..150 LOOP
    INSERT INTO public.otp_verifications(phone_number, otp_code, expires_at, created_at, quota_known, purpose)
    VALUES ('91972000' || lpad(i::text, 4, '0'), '123456', now() + interval '5 minutes', now() - interval '3 hours', false, 'login')
    RETURNING id INTO req;
    INSERT INTO warehouse_security.otp_provider_attempts(request_id, status, attempts, created_at)
    VALUES (req, 'success', 1, now() - interval '3 hours');
  END LOOP;

  res := public.operator_prepare_otp('9720099999', '198.51.100.201');
  PERFORM pg_temp.ous_assert(res->>'success' = 'false' AND res->>'code' = 'rate_limited',
    '60/60/300 daily: 151st unknown in 24h returns rate_limited: ' || res::text);

  res := public.operator_prepare_otp('9777770002', '203.0.113.11');
  PERFORM pg_temp.ous_assert(res->>'success' = 'true',
    '60/60/300 daily: known phone STILL succeeds after 150 unknown attempts: ' || res::text);
END $$;

-- ===========================================================================
-- 3. 300/60/300: stored share 60 (< 300) caps unknown at 60/hr and 150/day while known succeeds
-- ===========================================================================
DO $$
DECLARE res jsonb; i integer; req uuid;
BEGIN
  PERFORM pg_temp.ous_reset();
  PERFORM pg_temp.ous_set_caps('300', '60', '300');
  PERFORM pg_temp.ous_assert(pg_temp.ous_send_unknown('973001', 60) = 60, '300/60/300: 60 unknown succeed in one hour');
  res := public.operator_prepare_otp('9730019999', '198.51.100.202');
  PERFORM pg_temp.ous_assert(res->>'code' = 'rate_limited', '300/60/300: 61st unknown refused by stored share 60: ' || res::text);
  res := public.operator_prepare_otp('9777770002', '203.0.113.12');
  PERFORM pg_temp.ous_assert(res->>'success' = 'true', '300/60/300: known succeeds when hourly stored share 60 full: ' || res::text);

  -- Reset hourly window and fill daily unknown attempts to 150.
  UPDATE warehouse_security.operator_otp_global_limit SET hourly_count = 0, unknown_count = 0, window_started = now() WHERE id;
  FOR i IN 1..90 LOOP
    INSERT INTO public.otp_verifications(phone_number, otp_code, expires_at, created_at, quota_known, purpose)
    VALUES ('91973002' || lpad(i::text, 4, '0'), '123456', now() + interval '5 minutes', now() - interval '4 hours', false, 'login')
    RETURNING id INTO req;
    INSERT INTO warehouse_security.otp_provider_attempts(request_id, status, attempts, created_at)
    VALUES (req, 'success', 1, now() - interval '4 hours');
  END LOOP;
  res := public.operator_prepare_otp('9730029999', '198.51.100.203');
  PERFORM pg_temp.ous_assert(res->>'code' = 'rate_limited', '300/60/300: 151st unknown in 24h refused by daily half 150: ' || res::text);
  res := public.operator_prepare_otp('9777770002', '203.0.113.13');
  PERFORM pg_temp.ous_assert(res->>'success' = 'true', '300/60/300: known succeeds when daily half 150 full: ' || res::text);
END $$;

-- ===========================================================================
-- 4. 300/60/none: no daily cap -> no daily share blocks unknown numbers
-- ===========================================================================
DO $$
DECLARE res jsonb; i integer; req uuid;
BEGIN
  PERFORM pg_temp.ous_reset();
  PERFORM pg_temp.ous_set_caps('300', '60', NULL);
  FOR i IN 1..200 LOOP
    INSERT INTO public.otp_verifications(phone_number, otp_code, expires_at, created_at, quota_known, purpose)
    VALUES ('91974000' || lpad(i::text, 4, '0'), '123456', now() + interval '5 minutes', now() - interval '5 hours', false, 'login')
    RETURNING id INTO req;
    INSERT INTO warehouse_security.otp_provider_attempts(request_id, status, attempts, created_at)
    VALUES (req, 'success', 1, now() - interval '5 hours');
  END LOOP;
  res := public.operator_prepare_otp('9740099999', '198.51.100.204');
  PERFORM pg_temp.ous_assert(res->>'success' = 'true',
    '300/60/none: no daily cap means no daily share blocks unknown: ' || res::text);
END $$;

-- ===========================================================================
-- 5. Stored share cases: 60/20/300, 60/0/none, 60/80/300 (> total), absent share
-- ===========================================================================
DO $$
DECLARE res jsonb;
BEGIN
  -- 60/20/300 -> 20 unknown, known succeeds
  PERFORM pg_temp.ous_reset();
  PERFORM pg_temp.ous_set_caps('60', '20', '300');
  PERFORM pg_temp.ous_assert(pg_temp.ous_send_unknown('975001', 20) = 20, '60/20/300: 20 unknown succeed');
  PERFORM pg_temp.ous_assert(public.operator_prepare_otp('9750019999', '198.51.100.205')->>'code' = 'rate_limited',
    '60/20/300: 21st unknown refused');
  PERFORM pg_temp.ous_assert(public.operator_prepare_otp('9777770002', '203.0.113.14')->>'success' = 'true',
    '60/20/300: known succeeds');

  -- 60/0/none -> 0 unknown, known succeeds
  PERFORM pg_temp.ous_reset();
  PERFORM pg_temp.ous_set_caps('60', '0', NULL);
  PERFORM pg_temp.ous_assert(public.operator_prepare_otp('9750020001', '198.51.100.206')->>'code' = 'rate_limited',
    '60/0/none: 1st unknown refused');
  PERFORM pg_temp.ous_assert(public.operator_prepare_otp('9777770002', '203.0.113.15')->>'success' = 'true',
    '60/0/none: known succeeds');

  -- 60/80/300 (share > total) -> half rounded up = 30
  PERFORM pg_temp.ous_reset();
  PERFORM pg_temp.ous_set_caps('60', '80', '300');
  PERFORM pg_temp.ous_assert(pg_temp.ous_send_unknown('975003', 30) = 30, '60/80/300: 30 unknown succeed (half of 60)');
  PERFORM pg_temp.ous_assert(public.operator_prepare_otp('9750039999', '198.51.100.207')->>'code' = 'rate_limited',
    '60/80/300: 31st unknown refused');
  PERFORM pg_temp.ous_assert(public.operator_prepare_otp('9777770002', '203.0.113.16')->>'success' = 'true',
    '60/80/300: known succeeds');

  -- Absent otp_unknown_hourly_cap -> half rounded up = 30
  PERFORM pg_temp.ous_reset();
  PERFORM pg_temp.ous_set_caps('60', NULL, '300');
  PERFORM pg_temp.ous_assert(pg_temp.ous_send_unknown('975004', 30) = 30, '60/absent/300: 30 unknown succeed');
  PERFORM pg_temp.ous_assert(public.operator_prepare_otp('9750049999', '198.51.100.208')->>'code' = 'rate_limited',
    '60/absent/300: 31st unknown refused');
  PERFORM pg_temp.ous_assert(public.operator_prepare_otp('9777770002', '203.0.113.17')->>'success' = 'true',
    '60/absent/300: known succeeds');
END $$;

-- ===========================================================================
-- 6. Odd limits 5/60/7 and limit 1 (half rounded up)
-- ===========================================================================
DO $$
BEGIN
  -- Hourly 5 -> unknown gets (5+1)/2 = 3; known gets remaining 2
  PERFORM pg_temp.ous_reset();
  PERFORM pg_temp.ous_set_caps('5', '60', '7');
  PERFORM pg_temp.ous_assert(pg_temp.ous_send_unknown('976001', 3) = 3, '5/60/7 hourly: 3 unknown succeed');
  PERFORM pg_temp.ous_assert(public.operator_prepare_otp('9760019999', '198.51.100.209')->>'code' = 'rate_limited',
    '5/60/7 hourly: 4th unknown refused');
  PERFORM pg_temp.ous_assert(public.operator_prepare_otp('9777770002', '203.0.113.18')->>'success' = 'true',
    '5/60/7 hourly: known succeeds');

  -- Daily 7 -> unknown gets (7+1)/2 = 4; reset hourly window and verify 4th succeeds and 5th is refused
  UPDATE warehouse_security.operator_otp_global_limit SET hourly_count = 0, unknown_count = 0, window_started = now() WHERE id;
  PERFORM pg_temp.ous_assert(pg_temp.ous_send_unknown('976002', 1) = 1, '5/60/7 daily: 4th unknown succeeds');
  PERFORM pg_temp.ous_assert(public.operator_prepare_otp('9760029999', '198.51.100.210')->>'code' = 'rate_limited',
    '5/60/7 daily: 5th unknown refused');
  PERFORM pg_temp.ous_assert(public.operator_prepare_otp('9777770002', '203.0.113.19')->>'success' = 'true',
    '5/60/7 daily: known still succeeds');

  -- Limit 1 -> unknown gets (1+1)/2 = 1
  PERFORM pg_temp.ous_reset();
  PERFORM pg_temp.ous_set_caps('1', '60', '1');
  PERFORM pg_temp.ous_assert(pg_temp.ous_send_unknown('976003', 1) = 1, '1/60/1: 1 unknown succeeds');
  PERFORM pg_temp.ous_assert(public.operator_prepare_otp('9760039999', '198.51.100.211')->>'code' = 'rate_limited',
    '1/60/1: 2nd unknown refused');
END $$;

-- ===========================================================================
-- 7. Two provider attempts per code (day = 20): 5 unknown codes (= 10 attempts) exhaust unknown daily share
-- ===========================================================================
DO $$
BEGIN
  PERFORM pg_temp.ous_reset();
  PERFORM pg_temp.ous_set_caps('60', '60', '20');
  PERFORM pg_temp.ous_assert(pg_temp.ous_send_unknown('977001', 5, 2) = 5,
    'day=20 with 2 attempts/code: 5 unknown codes (10 attempts) succeed');
  PERFORM pg_temp.ous_assert(public.operator_prepare_otp('9770019999', '198.51.100.212')->>'code' = 'rate_limited',
    'day=20 with 2 attempts/code: 6th unknown refused');
  PERFORM pg_temp.ous_assert(public.operator_prepare_otp('9777770002', '203.0.113.20')->>'success' = 'true',
    'day=20 with 2 attempts/code: known phone still gets codes');
END $$;

ROLLBACK;
