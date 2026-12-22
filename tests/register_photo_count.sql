-- Migration 288 (WH-706): register_photo_check, register_photo_take, daily limits and retention.
-- Fictional data only; runs inside a rolled-back transaction in tests/migrations.sh.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.rp_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'register_photo_count: %', label; END IF; END $$;

CREATE FUNCTION pg_temp.rp_refused(statement text) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE answer text;
BEGIN
  BEGIN
    EXECUTE format('SELECT (SELECT to_jsonb(q) FROM (%s) q LIMIT 1)::text', statement) INTO answer;
  EXCEPTION WHEN insufficient_privilege THEN RETURN true;
    WHEN OTHERS THEN RAISE EXCEPTION 'register_photo_count: unexpected error % in %', SQLERRM, statement;
  END;
  RETURN answer ~ '(Staff access required|Administrator required|Customer access denied|Active account required)';
END $$;

CREATE FUNCTION pg_temp.rp_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.rp_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.rp_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
  FROM public.user_profiles p JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
  WHERE p.mobile = warehouse_security.normalize_phone(phone) ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
END $$;

-- Table privileges: no app role or service_role may read/write register_photo_reads directly.
SELECT pg_temp.rp_assert(NOT has_table_privilege('anon', 'warehouse_security.register_photo_reads', 'SELECT'), 'anon denied table SELECT');
SELECT pg_temp.rp_assert(NOT has_table_privilege('authenticated', 'warehouse_security.register_photo_reads', 'SELECT'), 'authenticated denied table SELECT');
SELECT pg_temp.rp_assert(NOT has_table_privilege('service_role', 'warehouse_security.register_photo_reads', 'SELECT'), 'service_role denied table SELECT');
SELECT pg_temp.rp_assert(NOT has_function_privilege('anon', 'public.register_photo_check(text)', 'EXECUTE'), 'anon denied register_photo_check');
SELECT pg_temp.rp_assert(NOT has_function_privilege('anon', 'public.register_photo_take()', 'EXECUTE'), 'anon denied register_photo_take');
SELECT pg_temp.rp_assert(NOT has_function_privilege('service_role', 'public.register_photo_check(text)', 'EXECUTE'), 'service_role denied register_photo_check');
SELECT pg_temp.rp_assert(NOT has_function_privilege('service_role', 'public.register_photo_take()', 'EXECUTE'), 'service_role denied register_photo_take');

-- Fictional fixtures (one customer, two GRNs: one active, one soft-deleted).
INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-70601'),
  ('auth_mode', 'operator'),
  ('demo_auth_enabled', 'false')
ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
  msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST'
WHERE id = (SELECT id FROM public.sms_config ORDER BY id DESC LIMIT 1);

INSERT INTO public.user_profiles(id, auth_user_id, name, display_name, mobile, role, active, enrollment_status) VALUES
  ('70600000-0000-4000-8000-000000000001', '70600000-0000-4000-9000-000000000001', 'Demo Admin', 'Demo Admin', '919000070601', 'admin', true, 'approved'),
  ('70600000-0000-4000-8000-000000000002', '70600000-0000-4000-9000-000000000002', 'Demo Supervisor', 'Demo Supervisor', '919000070602', 'supervisor', true, 'approved'),
  ('70600000-0000-4000-8000-000000000003', '70600000-0000-4000-9000-000000000003', 'Demo Staff', 'Demo Staff', '919000070603', 'staff', true, 'approved'),
  ('70600000-0000-4000-8000-000000000004', '70600000-0000-4000-9000-000000000004', 'Demo Customer', 'Demo Customer', '919000070604', 'customer', true, 'approved');

INSERT INTO public.customers(id, name, mobile) VALUES
  ('70600000-0000-4000-7000-000000000001', 'Sample Farms', '9000070610');

INSERT INTO public.goodsreceived(id, gr_no, date, customer_id, customer_name, deleted_at) VALUES
  ('70600000-0000-4000-6000-000000000001', 'RP-ACTIVE-1', current_date, '70600000-0000-4000-7000-000000000001', 'Sample Farms', NULL),
  ('70600000-0000-4000-6000-000000000002', 'RP-DELETED-1', current_date, '70600000-0000-4000-7000-000000000001', 'Sample Farms', now());

-- Pre-login tokens as postgres before switching roles.
SELECT pg_temp.rp_login('9000070601')::text AS admin_claims,
       pg_temp.rp_login('9000070602')::text AS sup_claims,
       pg_temp.rp_login('9000070603')::text AS staff_claims,
       pg_temp.rp_login('9000070604')::text AS cust_claims \gset

-- Customer is refused both RPCs via warehouse_security.authorize_rpc.
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claims', :'cust_claims', true);
SELECT pg_temp.rp_assert(pg_temp.rp_refused('SELECT public.register_photo_check(NULL)'), 'customer refused register_photo_check');
SELECT pg_temp.rp_assert(pg_temp.rp_refused('SELECT public.register_photo_take()'), 'customer refused register_photo_take');

-- Default limit is 60; active and soft-deleted GRN numbers are both detected.
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SELECT public.register_photo_check() AS chk_default,
       public.register_photo_check('RP-UNUSED-999') AS chk_unused,
       public.register_photo_check('RP-ACTIVE-1') AS chk_active,
       public.register_photo_check('RP-DELETED-1') AS chk_deleted \gset
SELECT pg_temp.rp_assert((:'chk_default'::jsonb#>>'{data,limit}')::int = 60, 'default limit is 60');
SELECT pg_temp.rp_assert((:'chk_default'::jsonb#>>'{data,used}')::int = 0, 'initial used is 0');
SELECT pg_temp.rp_assert((:'chk_default'::jsonb#>>'{data,reached}')::boolean = false, 'initial reached is false');
SELECT pg_temp.rp_assert((:'chk_default'::jsonb#>'{data,number_used}') = 'null'::jsonb, 'number_used is null without arg');
SELECT pg_temp.rp_assert((:'chk_unused'::jsonb#>>'{data,number_used}')::boolean = false, 'unused GRN number returns false');
SELECT pg_temp.rp_assert((:'chk_active'::jsonb#>>'{data,number_used}')::boolean = true, 'active GRN number returns true');
SELECT pg_temp.rp_assert((:'chk_deleted'::jsonb#>>'{data,number_used}')::boolean = true, 'soft-deleted GRN number returns true');

-- Admin and supervisor are allowed to check too.
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SELECT pg_temp.rp_assert((public.register_photo_check()->>'success')::boolean, 'admin allowed register_photo_check');
SELECT set_config('request.jwt.claims', :'sup_claims', true);
SELECT pg_temp.rp_assert((public.register_photo_check()->>'success')::boolean, 'supervisor allowed register_photo_check');

-- Set custom daily limit = 2 and test per-person isolation & refusal on 3rd call.
RESET ROLE;
INSERT INTO warehouse_security.auth_config(key, value) VALUES ('register_photo_daily_limit', '2')
ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SELECT public.register_photo_take() AS t1, public.register_photo_take() AS t2, public.register_photo_take() AS t3 \gset
-- Separate statement so STABLE register_photo_check() sees the committed statement snapshot from the takes above.
SELECT public.register_photo_check() AS after_hit \gset
SELECT pg_temp.rp_assert((:'t1'::jsonb#>>'{data,taken}')::boolean = true AND (:'t1'::jsonb#>>'{data,used}')::int = 1, 'staff take 1 succeeds');
SELECT pg_temp.rp_assert((:'t2'::jsonb#>>'{data,taken}')::boolean = true AND (:'t2'::jsonb#>>'{data,used}')::int = 2, 'staff take 2 succeeds');
SELECT pg_temp.rp_assert((:'t3'::jsonb#>>'{data,taken}')::boolean = false AND (:'t3'::jsonb#>>'{data,used}')::int = 2, 'staff take 3 refused at limit');
SELECT pg_temp.rp_assert((:'after_hit'::jsonb#>>'{data,reached}')::boolean = true AND (:'after_hit'::jsonb#>>'{data,used}')::int = 2, 'check reports reached and used=2 after limit');

-- Second person (supervisor) still succeeds!
SELECT set_config('request.jwt.claims', :'sup_claims', true);
SELECT public.register_photo_take() AS sup_t1 \gset
SELECT pg_temp.rp_assert((:'sup_t1'::jsonb#>>'{data,taken}')::boolean = true AND (:'sup_t1'::jsonb#>>'{data,used}')::int = 1, 'supervisor unaffected by staff limit');

-- Limit = 0 refuses even the first take.
RESET ROLE;
UPDATE warehouse_security.auth_config SET value = '0' WHERE key = 'register_photo_daily_limit';
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SELECT public.register_photo_take() AS zero_t1 \gset
SELECT pg_temp.rp_assert((:'zero_t1'::jsonb#>>'{data,taken}')::boolean = false AND (:'zero_t1'::jsonb#>>'{data,limit}')::int = 0, 'limit 0 refuses take');

-- Retention: run_database_retention prunes old rows and keeps today's rows.
RESET ROLE;
INSERT INTO warehouse_security.register_photo_reads(user_id, day, reads) VALUES
  ('70600000-0000-4000-9000-000000000001', warehouse_security.business_date(now()) - 30, 5);
SELECT warehouse_maintenance.run_database_retention(now(), false) AS ret_preview \gset
SELECT pg_temp.rp_assert((:'ret_preview'::jsonb#>>'{rows,register_photo_reads}')::int >= 1, 'retention preview reports old row');
SELECT warehouse_maintenance.run_database_retention(now(), true) AS ret_apply \gset
SELECT pg_temp.rp_assert((:'ret_apply'::jsonb#>>'{rows,register_photo_reads}')::int >= 1, 'retention apply removes old row');
SELECT pg_temp.rp_assert(NOT EXISTS (
  SELECT 1 FROM warehouse_security.register_photo_reads
  WHERE user_id = '70600000-0000-4000-9000-000000000001' AND day = warehouse_security.business_date(now()) - 30
), 'old row deleted');
SELECT pg_temp.rp_assert(EXISTS (
  SELECT 1 FROM warehouse_security.register_photo_reads
  WHERE user_id = '70600000-0000-4000-9000-000000000003' AND day = warehouse_security.business_date(now())
), 'today row kept');

ROLLBACK;
