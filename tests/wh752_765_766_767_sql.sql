-- Combined SQL regression suite for WH-752 (migration 314), WH-767 (migration 318),
-- WH-765 (migration 319) and WH-766 (migration 320).
--
-- Covers:
--   1. WH-752: invoice summary 2000-2999 range allowed, inverted/>50y/infinite ranges
--      refused, NULL pagination caps on dispatch list & autocomplete, connection-note
--      daily cap (2,000/user/24h), and service_role-only operator_pdf_take/give_back.
--   2. WH-767: address_line(inet) /64 collapsing (IPv6 vs IPv4 vs IPv4-mapped),
--      per-/64 OTP verify-failure limit (20), full /128 preserved in otp_verifications
--      and otp_send_log, and trusted-source lane recognition across a /64.
--   3. WH-765: search_customer_items_for_order long-number marks without integer
--      overflow + weight/range match, public.customers RLS parity (active, inactive,
--      unassigned, soft-deleted) across admin/supervisor/staff/customer/unassigned/anon,
--      and search_customers parity + customer refusal.
--   4. WH-766: get_own_dispatch_list pagination/search/filter/sort/IDOR/cross-customer
--      line isolation, get_customer_invoice_summary p_with_lines (4-arg compat vs false),
--      and get_grn_dispatches parity with get_grn_item_dispatches + soft-delete & auth.
--
-- Strictly fictional data and documentation IP ranges (2001:db8::/32, 198.51.100.0/24).
-- Runs inside a single rolled-back transaction in migrations.sh.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.t_assert(ok boolean, label text) RETURNS void
  LANGUAGE plpgsql AS $$
BEGIN
  IF NOT COALESCE(ok, false) THEN
    RAISE EXCEPTION 'wh752_765_766_767: %', label;
  END IF;
END $$;

CREATE FUNCTION pg_temp.t_sqlstate(p_sql text) RETURNS text
  LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE p_sql;
  RETURN 'OK';
EXCEPTION WHEN OTHERS THEN
  RETURN SQLSTATE;
END $$;

CREATE FUNCTION pg_temp.t_age_codes(p_phone text) RETURNS void
  LANGUAGE sql AS $$
  UPDATE public.otp_verifications
     SET created_at = created_at - interval '61 seconds'
   WHERE phone_number = warehouse_security.normalize_phone(p_phone);
$$;

CREATE FUNCTION pg_temp.t_send(p_phone text, p_source inet DEFAULT NULL::inet) RETURNS jsonb
  LANGUAGE plpgsql AS $$
DECLARE
  v_challenge jsonb := public.operator_prepare_otp(p_phone, p_source);
BEGIN
  IF v_challenge->>'success' = 'true' THEN
    PERFORM public.operator_finish_otp((v_challenge#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  END IF;
  RETURN v_challenge;
END $$;

CREATE FUNCTION pg_temp.t_wrong(p_code text) RETURNS text
  LANGUAGE sql AS $$
  SELECT lpad(((p_code::integer + 1) % 1000000)::text, 6, '0');
$$;

CREATE FUNCTION pg_temp.t_login(p_phone text, p_source inet DEFAULT NULL::inet) RETURNS jsonb
  LANGUAGE plpgsql AS $$
DECLARE
  v_challenge jsonb;
  v_login jsonb;
  v_claims jsonb;
BEGIN
  v_challenge := pg_temp.t_send(p_phone, p_source);
  PERFORM pg_temp.t_assert(v_challenge->>'success' = 'true', 'challenge prepared for ' || p_phone || ': ' || v_challenge::text);
  v_login := public.operator_verify_otp(p_phone, v_challenge#>>'{data,otp_code}', NULL, NULL, p_source);
  PERFORM pg_temp.t_assert(v_login#>>'{data,action}' = 'login', 'login succeeded for ' || p_phone || ': ' || v_login::text);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id)
    INTO v_claims
    FROM public.user_profiles p
    JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
   WHERE p.mobile = warehouse_security.normalize_phone(p_phone)
   ORDER BY r.created_at DESC
   LIMIT 1;
  RETURN v_claims;
END $$;

-- ---------------------------------------------------------------------------
-- Shared auth, SMS and role setup
-- ---------------------------------------------------------------------------
INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'),
  ('demo_auth_enabled', 'false'),
  ('otp_global_hourly_cap', '500'),
  ('otp_unknown_hourly_cap', '100'),
  ('otp_source_hourly_sends', '30'),
  ('otp_source_hourly_failures', '20'),
  ('otp_phone_daily_cap', '30'),
  ('otp_trusted_daily_reserve', '10')
  ON CONFLICT (key) DO UPDATE SET value = excluded.value;

UPDATE public.sms_config
   SET provider = 'msg91',
       production_mode = true,
       msg91_auth_key = 'isolated-test-key',
       msg91_template_id = '000000000000000000000001',
       msg91_pe_id = '0000000000000000001',
       msg91_sender_id = 'CITEST';

UPDATE warehouse_security.operator_otp_global_limit
   SET hourly_count = 0, unknown_count = 0, window_started = now()
 WHERE id;

SELECT warehouse_security.bootstrap_first_admin('9876000001', 'Batch Test Admin') AS admin_uid \gset

INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
  (gen_random_uuid(), '919876000002', 'Batch Test Supervisor', 'supervisor', true, 'approved'),
  (gen_random_uuid(), '919876000003', 'Batch Test Staff', 'staff', true, 'approved'),
  (gen_random_uuid(), '919876000004', 'Batch Test Customer', 'customer', true, 'approved'),
  (gen_random_uuid(), '919876000005', 'Batch Test Unassigned', 'customer', true, 'approved'),
  -- Dedicated users for WH-767 OTP tests (10 phones for /64 failure-limit test + 2 for audit/trusted tests)
  (gen_random_uuid(), '919876000010', 'OTP Limit 01', 'customer', true, 'approved'),
  (gen_random_uuid(), '919876000011', 'OTP Limit 02', 'customer', true, 'approved'),
  (gen_random_uuid(), '919876000012', 'OTP Limit 03', 'customer', true, 'approved'),
  (gen_random_uuid(), '919876000013', 'OTP Limit 04', 'customer', true, 'approved'),
  (gen_random_uuid(), '919876000014', 'OTP Limit 05', 'customer', true, 'approved'),
  (gen_random_uuid(), '919876000015', 'OTP Limit 06', 'customer', true, 'approved'),
  (gen_random_uuid(), '919876000016', 'OTP Limit 07', 'customer', true, 'approved'),
  (gen_random_uuid(), '919876000017', 'OTP Limit 08', 'customer', true, 'approved'),
  (gen_random_uuid(), '919876000018', 'OTP Limit 09', 'customer', true, 'approved'),
  (gen_random_uuid(), '919876000019', 'OTP Limit 10', 'customer', true, 'approved'),
  (gen_random_uuid(), '919876000020', 'OTP Audit IPv6', 'customer', true, 'approved'),
  (gen_random_uuid(), '919876000021', 'OTP Trusted IPv6', 'customer', true, 'approved');

SELECT id AS admin_profile_id FROM public.user_profiles WHERE mobile = '919876000001' \gset
SELECT auth_user_id AS cust_auth_uid FROM public.user_profiles WHERE mobile = '919876000004' \gset

SELECT pg_temp.t_login('9876000001') AS admin_claims \gset
SELECT pg_temp.t_login('9876000002') AS sup_claims \gset
SELECT pg_temp.t_login('9876000003') AS staff_claims \gset
SELECT pg_temp.t_login('9876000004') AS cust_claims \gset
SELECT pg_temp.t_login('9876000005') AS unassigned_claims \gset

-- ---------------------------------------------------------------------------
-- Shared customers, item, GRNs, dispatches and invoice fixtures
-- ---------------------------------------------------------------------------
INSERT INTO public.customers(name, mobile, active)
  VALUES ('W765 Alpha Traders', '9876100001', true)
  RETURNING id AS cust_alpha \gset

INSERT INTO public.customers(name, mobile, active)
  VALUES ('W765 Beta Inactive', '9876100002', true)
  RETURNING id AS cust_beta \gset

INSERT INTO public.customers(name, mobile, active)
  VALUES ('W765 Gamma Unassigned', '9876100003', true)
  RETURNING id AS cust_gamma \gset

INSERT INTO public.customers(name, mobile, active, deleted_at)
  VALUES ('W765 Delta Deleted', '9876100004', true, now())
  RETURNING id AS cust_delta \gset

-- Assign Alpha, Beta (inactive), and Delta (soft-deleted) to CustomerUser.
-- Gamma stays unassigned. Unassigned user gets zero rows.
INSERT INTO public.users_customers_new(user_profile_id, customer_id, active)
SELECT p.id, c.id, true
  FROM public.user_profiles p
  CROSS JOIN (VALUES (:'cust_alpha'::uuid), (:'cust_beta'::uuid), (:'cust_delta'::uuid)) c(id)
 WHERE p.mobile = '919876000004';

INSERT INTO public.items(name, packaging)
  VALUES ('W765 Test Cumin', 'Bag')
  RETURNING id AS item_id \gset

-- Create GRNs as admin
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;

-- Alpha GRN 1: 3 lots for WH-765 S24 (9-digit mark + weight 50, 10-digit mark, 20-digit mark)
SELECT public.save_grn(
  p_sender_name => 'Fixture Sender',
  p_supervisor_id => :'admin_profile_id'::uuid,
  p_supervisor_name => 'Batch Test Admin',
  p_gr_no => 'W765GA1',
  p_date => '2026-10-01T10:00:00Z'::timestamptz,
  p_customer_id => :'cust_alpha'::uuid,
  p_customer_name => 'W765 Alpha Traders',
  p_pricing_mode => 'MONTHLY',
  p_idempotency_key => 'wh752-766-grn-a1',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_id', 'item_name', 'W765 Test Cumin', 'packaging', 'Bag',
                       'qty', 20, 'weight', 50, 'package_mark', '987654321'),
    jsonb_build_object('item_id', :'item_id', 'item_name', 'W765 Test Cumin', 'packaging', 'Bag',
                       'qty', 20, 'weight', 20, 'package_mark', '9876543210'),
    jsonb_build_object('item_id', :'item_id', 'item_name', 'W765 Test Cumin', 'packaging', 'Bag',
                       'qty', 20, 'weight', 30, 'package_mark', '12345678901234567890')
  )
) AS grn_a1_res \gset
SELECT pg_temp.t_assert(:'grn_a1_res'::jsonb->>'success' = 'true', 'save grn W765GA1: ' || :'grn_a1_res');

-- Alpha GRN 2 (2 lots for WH-766 L39 get_grn_dispatches)
SELECT public.save_grn(
  p_sender_name => 'Fixture Sender',
  p_supervisor_id => :'admin_profile_id'::uuid,
  p_supervisor_name => 'Batch Test Admin',
  p_gr_no => 'W766GA2',
  p_date => '2026-10-05T10:00:00Z'::timestamptz,
  p_customer_id => :'cust_alpha'::uuid,
  p_customer_name => 'W765 Alpha Traders',
  p_pricing_mode => 'MONTHLY',
  p_idempotency_key => 'wh766-grn-a2',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_id', 'item_name', 'W765 Test Cumin', 'packaging', 'Bag',
                       'qty', 30, 'weight', 25, 'package_mark', 'LOT-ONE'),
    jsonb_build_object('item_id', :'item_id', 'item_name', 'W765 Test Cumin', 'packaging', 'Bag',
                       'qty', 30, 'weight', 35, 'package_mark', 'LOT-TWO')
  )
) AS grn_a2_res \gset
SELECT pg_temp.t_assert(:'grn_a2_res'::jsonb->>'success' = 'true', 'save grn W766GA2: ' || :'grn_a2_res');

-- Alpha GRN 3 (will be soft-deleted to test L39 soft-delete refusal for customer)
SELECT public.save_grn(
  p_sender_name => 'Fixture Sender',
  p_supervisor_id => :'admin_profile_id'::uuid,
  p_supervisor_name => 'Batch Test Admin',
  p_gr_no => 'W766GAD',
  p_date => '2026-10-06T10:00:00Z'::timestamptz,
  p_customer_id => :'cust_alpha'::uuid,
  p_customer_name => 'W765 Alpha Traders',
  p_pricing_mode => 'MONTHLY',
  p_idempotency_key => 'wh766-grn-adel',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_id', 'item_name', 'W765 Test Cumin', 'packaging', 'Bag',
                       'qty', 10, 'weight', 15, 'package_mark', 'DEL-LOT')
  )
) AS grn_adel_res \gset
SELECT pg_temp.t_assert(:'grn_adel_res'::jsonb->>'success' = 'true', 'save grn W766GAD: ' || :'grn_adel_res');

-- Beta GRN (inactive customer assigned to CustomerUser)
SELECT public.save_grn(
  p_sender_name => 'Fixture Sender',
  p_supervisor_id => :'admin_profile_id'::uuid,
  p_supervisor_name => 'Batch Test Admin',
  p_gr_no => 'W766GB1',
  p_date => '2026-10-02T10:00:00Z'::timestamptz,
  p_customer_id => :'cust_beta'::uuid,
  p_customer_name => 'W765 Beta Inactive',
  p_pricing_mode => 'MONTHLY',
  p_idempotency_key => 'wh766-grn-b1',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_id', 'item_name', 'W765 Test Cumin', 'packaging', 'Bag',
                       'qty', 25, 'weight', 40, 'package_mark', 'BETA-MARK')
  )
) AS grn_b1_res \gset
SELECT pg_temp.t_assert(:'grn_b1_res'::jsonb->>'success' = 'true', 'save grn W766GB1: ' || :'grn_b1_res');

-- Gamma GRN (unassigned customer)
SELECT public.save_grn(
  p_sender_name => 'Fixture Sender',
  p_supervisor_id => :'admin_profile_id'::uuid,
  p_supervisor_name => 'Batch Test Admin',
  p_gr_no => 'W766GG1',
  p_date => '2026-10-03T10:00:00Z'::timestamptz,
  p_customer_id => :'cust_gamma'::uuid,
  p_customer_name => 'W765 Gamma Unassigned',
  p_pricing_mode => 'MONTHLY',
  p_idempotency_key => 'wh766-grn-g1',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_id', 'item_name', 'W765 Test Cumin', 'packaging', 'Bag',
                       'qty', 40, 'weight', 45, 'package_mark', 'GAMMA-MARK')
  )
) AS grn_g1_res \gset
SELECT pg_temp.t_assert(:'grn_g1_res'::jsonb->>'success' = 'true', 'save grn W766GG1: ' || :'grn_g1_res');

RESET ROLE;

-- Capture GRN and lot IDs
SELECT g.id AS grn_a1_id FROM public.goodsreceived g WHERE g.gr_no = 'W765GA1' \gset
SELECT g.id AS grn_a2_id FROM public.goodsreceived g WHERE g.gr_no = 'W766GA2' \gset
SELECT g.id AS grn_adel_id FROM public.goodsreceived g WHERE g.gr_no = 'W766GAD' \gset
SELECT g.id AS grn_b1_id FROM public.goodsreceived g WHERE g.gr_no = 'W766GB1' \gset
SELECT g.id AS grn_g1_id FROM public.goodsreceived g WHERE g.gr_no = 'W766GG1' \gset

SELECT id AS lot_a2_1 FROM public.goodsreceived_trl WHERE gr_id = :'grn_a2_id'::uuid AND package_mark = 'LOT-ONE' \gset
SELECT id AS lot_a2_2 FROM public.goodsreceived_trl WHERE gr_id = :'grn_a2_id'::uuid AND package_mark = 'LOT-TWO' \gset
SELECT id AS lot_b1 FROM public.goodsreceived_trl WHERE gr_id = :'grn_b1_id'::uuid \gset
SELECT id AS lot_g1 FROM public.goodsreceived_trl WHERE gr_id = :'grn_g1_id'::uuid \gset

-- Confirm save_grn stored package_mark values for WH-765 S24
SELECT pg_temp.t_assert(
  (SELECT count(*) = 3 FROM public.goodsreceived_trl
    WHERE gr_id = :'grn_a1_id'::uuid
      AND package_mark IN ('987654321', '9876543210', '12345678901234567890')),
  'W765GA1 stored all three numeric package_mark values'
);

-- Create dispatches (as admin):
--   DA1 (Alpha, 2026-10-10): takes qty 5 from Alpha's lot_a2_1 AND qty 7 from Gamma's lot_g1 (multi-customer!)
--   DA2 (Alpha, 2026-10-15): takes qty 12 from Alpha's lot_a2_2
--   DB1 (Beta,  2026-10-12): takes qty 3 from Beta's lot_b1
--   DG1 (Gamma, 2026-10-18): takes qty 4 from Gamma's lot_g1
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;

SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object(
    'disp_no', 'W766D1',
    'disp_date', '2026-10-10',
    'customer_id', :'cust_alpha',
    'customer_name', 'W765 Alpha Traders',
    'supervisor_id', :'admin_profile_id',
    'supervisor_name', 'Batch Test Admin'
  ),
  ARRAY[
    jsonb_build_object('gr_trl_id', :'lot_a2_1', 'disp_qty', 5),
    jsonb_build_object('gr_trl_id', :'lot_g1',   'disp_qty', 7)
  ],
  0,
  'wh766-disp-a1'
) AS d_a1_res \gset
SELECT pg_temp.t_assert(:'d_a1_res'::jsonb->>'success' = 'true', 'create dispatch W766D1: ' || :'d_a1_res');

SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object(
    'disp_no', 'W766D2',
    'disp_date', '2026-10-15',
    'customer_id', :'cust_alpha',
    'customer_name', 'W765 Alpha Traders',
    'supervisor_id', :'admin_profile_id',
    'supervisor_name', 'Batch Test Admin'
  ),
  ARRAY[jsonb_build_object('gr_trl_id', :'lot_a2_2', 'disp_qty', 12)],
  0,
  'wh766-disp-a2'
) AS d_a2_res \gset
SELECT pg_temp.t_assert(:'d_a2_res'::jsonb->>'success' = 'true', 'create dispatch W766D2: ' || :'d_a2_res');

SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object(
    'disp_no', 'W766D3',
    'disp_date', '2026-10-12',
    'customer_id', :'cust_beta',
    'customer_name', 'W765 Beta Inactive',
    'supervisor_id', :'admin_profile_id',
    'supervisor_name', 'Batch Test Admin'
  ),
  ARRAY[jsonb_build_object('gr_trl_id', :'lot_b1', 'disp_qty', 3)],
  0,
  'wh766-disp-b1'
) AS d_b1_res \gset
SELECT pg_temp.t_assert(:'d_b1_res'::jsonb->>'success' = 'true', 'create dispatch W766D3: ' || :'d_b1_res');

SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object(
    'disp_no', 'W766D4',
    'disp_date', '2026-10-18',
    'customer_id', :'cust_gamma',
    'customer_name', 'W765 Gamma Unassigned',
    'supervisor_id', :'admin_profile_id',
    'supervisor_name', 'Batch Test Admin'
  ),
  ARRAY[jsonb_build_object('gr_trl_id', :'lot_g1', 'disp_qty', 4)],
  0,
  'wh766-disp-g1'
) AS d_g1_res \gset
SELECT pg_temp.t_assert(:'d_g1_res'::jsonb->>'success' = 'true', 'create dispatch W766D4: ' || :'d_g1_res');

RESET ROLE;

-- Allow partial-dispatch invoicing for the WH-766 L14 invoice fixture (rolled back at end of transaction).
UPDATE warehouse_security.charging_rule SET invoice_as_goods_leave = true WHERE id;

-- Save an invoice for Alpha on W766D1's Alpha line (for WH-752 & WH-766 L14)
SELECT dt.id AS disp_a1_alpha_trl_id
  FROM public.dispatch_trl dt
  JOIN public.dispatch d ON d.id = dt.disp_id
 WHERE d.disp_no = 'W766D1' AND dt.gr_trl_id = :'lot_a2_1'::uuid \gset

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;

SELECT public.save_invoice(
  NULL::uuid,
  jsonb_build_object(
    'inv_no', 76601,
    'inv_fin_year', 2026,
    'gr_id', :'grn_a2_id',
    'gr_no', 'W766GA2',
    'customer_id', :'cust_alpha',
    'customer_name', 'W765 Alpha Traders',
    'inv_date', '2026-10-20T12:00:00Z',
    'discount', 0,
    'duration_mode', 'legacy'
  ),
  ARRAY[
    jsonb_build_object(
      'grn_item_id', :'lot_a2_1',
      'disp_trl_id', :'disp_a1_alpha_trl_id',
      'duration', 1,
      'charge', 10,
      'tax', 5,
      'labour_rate', 2
    )
  ]
) AS inv_a_res \gset
SELECT pg_temp.t_assert(:'inv_a_res'::jsonb->>'success' = 'true', 'save invoice 76601: ' || :'inv_a_res');

RESET ROLE;

-- Deactivate Beta now that its historical GRN and dispatch exist, and soft-delete Alpha GRN 3 for WH-766 L39 soft-delete test
UPDATE public.customers SET active = false WHERE id = :'cust_beta'::uuid;
-- Soft-delete Alpha GRN 3 for WH-766 L39 soft-delete test
UPDATE public.goodsreceived SET deleted_at = now() WHERE id = :'grn_adel_id'::uuid;

-- ===========================================================================
-- 1. WH-752 (migration 314): Request limits
-- ===========================================================================
SELECT set_config('request.jwt.claims', :'cust_claims', true);
SET LOCAL ROLE authenticated;

-- 1a. Mobile app's 2000-01-01 to 2999-12-31 range succeeds for customer invoice summary
SELECT public.get_customer_invoice_summary(:'cust_alpha'::uuid, '2000-01-01'::date, '2999-12-31'::date) AS inv_wide \gset
SELECT pg_temp.t_assert(:'inv_wide'::jsonb->>'success' = 'true',
  'WH-752: 2000-01-01 to 2999-12-31 invoice summary allowed for customer: ' || :'inv_wide');

-- 1b. Inverted past, inverted future, >50-year past, and infinite dates are refused
SELECT pg_temp.t_assert(
  (public.get_customer_invoice_summary(:'cust_alpha'::uuid, '2026-12-20'::date, '2026-12-10'::date)->>'success') = 'false'
  AND (public.get_customer_invoice_summary(:'cust_alpha'::uuid, '2026-12-20'::date, '2026-12-10'::date)->>'error_code') = 'INVALID_INPUT',
  'WH-752: inverted past date range refused');

SELECT pg_temp.t_assert(
  (public.get_customer_invoice_summary(:'cust_alpha'::uuid, '2030-01-01'::date, '2029-01-01'::date)->>'success') = 'false'
  AND (public.get_customer_invoice_summary(:'cust_alpha'::uuid, '2030-01-01'::date, '2029-01-01'::date)->>'error_code') = 'INVALID_INPUT',
  'WH-752: inverted future date range refused');

SELECT pg_temp.t_assert(
  (public.get_customer_invoice_summary(:'cust_alpha'::uuid, '1960-01-01'::date, '2026-12-01'::date)->>'success') = 'false'
  AND (public.get_customer_invoice_summary(:'cust_alpha'::uuid, '1960-01-01'::date, '2026-12-01'::date)->>'error_code') = 'INVALID_INPUT',
  'WH-752: >50-year past date range refused');

SELECT pg_temp.t_assert(
  (public.get_customer_invoice_summary(:'cust_alpha'::uuid, '-infinity'::date, '2026-12-01'::date)->>'success') = 'false'
  AND (public.get_customer_invoice_summary(:'cust_alpha'::uuid, '2026-01-01'::date, 'infinity'::date)->>'success') = 'false',
  'WH-752: infinite date ranges refused');

-- 1c. NULL pagination caps on get_customer_dispatch_list and get_dispatch_autocomplete
SELECT public.get_customer_dispatch_list(:'cust_alpha'::uuid, NULL, NULL) AS dl_null \gset
SELECT pg_temp.t_assert(
  :'dl_null'::jsonb->>'success' = 'true'
  AND (:'dl_null'::jsonb#>>'{data,pagination,limit}')::integer = 100
  AND (:'dl_null'::jsonb#>>'{data,pagination,offset}')::integer = 0,
  'WH-752: get_customer_dispatch_list(cust, NULL, NULL) defaults to limit=100, offset=0: ' || :'dl_null');

SELECT public.get_dispatch_autocomplete(NULL, NULL) AS ac_null \gset
SELECT pg_temp.t_assert(
  COALESCE(jsonb_array_length(:'ac_null'::jsonb#>'{data,dispatches}'), 0) <= 10,
  'WH-752: get_dispatch_autocomplete(NULL, NULL) does not bypass cap: ' || :'ac_null');

RESET ROLE;

-- Create 12 matching dispatches for staff autocomplete cap proof with NULL limit
INSERT INTO public.dispatch(disp_no, disp_date, customer_id, customer_name, supervisor_id, supervisor_name)
SELECT 'W752AC' || lpad(i::text, 2, '0'), '2026-10-01', :'cust_alpha'::uuid, 'W765 Alpha Traders',
       :'admin_profile_id'::uuid, 'Batch Test Admin'
  FROM generate_series(1, 12) i;

SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_dispatch_autocomplete('W752AC', NULL) AS ac_cap \gset
SELECT pg_temp.t_assert(
  :'ac_cap'::jsonb->>'success' = 'true'
  AND jsonb_array_length(:'ac_cap'::jsonb#>'{data,dispatches}') = 10,
  'WH-752: get_dispatch_autocomplete with NULL p_limit caps at 10 when 12 match: ' || :'ac_cap');
RESET ROLE;

-- 1d. submit_connection_notes daily cap (2,000/user/24h)
INSERT INTO warehouse_security.connection_gap_notes(
  user_id, note_id, started_at, day, length_s, saves_tried, lost_answers, device, received_at
)
SELECT :'cust_auth_uid'::uuid,
       gen_random_uuid(),
       now() - interval '1 hour',
       (now() AT TIME ZONE 'Asia/Kolkata')::date,
       10, 1, 0, 'test-device',
       now() - interval '10 minutes'
  FROM generate_series(1, 1998);

SELECT set_config('request.jwt.claims', :'cust_claims', true);
SET LOCAL ROLE authenticated;
DO $$
DECLARE
  v_notes jsonb;
  v_res jsonb;
BEGIN
  v_notes := jsonb_build_array(
    jsonb_build_object('id', gen_random_uuid(), 'age_s', 60, 'length_s', 5, 'saves_tried', 1, 'lost_answers', 0),
    jsonb_build_object('id', gen_random_uuid(), 'age_s', 60, 'length_s', 5, 'saves_tried', 1, 'lost_answers', 0),
    jsonb_build_object('id', gen_random_uuid(), 'age_s', 60, 'length_s', 5, 'saves_tried', 1, 'lost_answers', 0),
    jsonb_build_object('id', gen_random_uuid(), 'age_s', 60, 'length_s', 5, 'saves_tried', 1, 'lost_answers', 0)
  );
  v_res := public.submit_connection_notes(v_notes);
  PERFORM pg_temp.t_assert(
    v_res->>'success' = 'true' AND jsonb_array_length(v_res#>'{data,done}') = 4,
    'WH-752: submit_connection_notes acknowledges all 4 notes so phone drops them: ' || v_res::text
  );
END $$;
RESET ROLE;

SELECT pg_temp.t_assert(
  (SELECT count(*) = 2000 FROM warehouse_security.connection_gap_notes
    WHERE user_id = :'cust_auth_uid'::uuid AND received_at > now() - interval '24 hours'),
  'WH-752: submit_connection_notes stores at most 2,000 notes per user per 24h'
);

-- 1e. operator_pdf_take & operator_pdf_give_back: service_role only, cap + give-back
SELECT pg_temp.t_assert(
  NOT has_function_privilege('anon', 'public.operator_pdf_take(uuid,integer)', 'EXECUTE')
  AND NOT has_function_privilege('authenticated', 'public.operator_pdf_take(uuid,integer)', 'EXECUTE')
  AND has_function_privilege('service_role', 'public.operator_pdf_take(uuid,integer)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.operator_pdf_give_back(uuid)', 'EXECUTE')
  AND NOT has_function_privilege('authenticated', 'public.operator_pdf_give_back(uuid)', 'EXECUTE')
  AND has_function_privilege('service_role', 'public.operator_pdf_give_back(uuid)', 'EXECUTE'),
  'WH-752: operator_pdf_take/give_back granted to service_role only'
);

SET LOCAL ROLE authenticated;
SELECT pg_temp.t_assert(
  pg_temp.t_sqlstate(format('SELECT public.operator_pdf_take(%L::uuid, 2)', :'cust_auth_uid')) = '42501'
  AND pg_temp.t_sqlstate(format('SELECT public.operator_pdf_give_back(%L::uuid)', gen_random_uuid())) = '42501',
  'WH-752: authenticated cannot execute operator_pdf_take/give_back'
);
RESET ROLE;

SET LOCAL ROLE anon;
SELECT pg_temp.t_assert(
  pg_temp.t_sqlstate(format('SELECT public.operator_pdf_take(%L::uuid, 2)', :'cust_auth_uid')) = '42501'
  AND pg_temp.t_sqlstate(format('SELECT public.operator_pdf_give_back(%L::uuid)', gen_random_uuid())) = '42501',
  'WH-752: anon cannot execute operator_pdf_take/give_back'
);
RESET ROLE;

SELECT set_config('test.cust_auth_uid', :'cust_auth_uid', true);
SET LOCAL ROLE service_role;
DO $$
DECLARE
  v_user uuid := current_setting('test.cust_auth_uid')::uuid;
  v_r1 jsonb;
  v_r2 jsonb;
  v_r3 jsonb;
  v_r4 jsonb;
BEGIN
  v_r1 := public.operator_pdf_take(v_user, 2);
  v_r2 := public.operator_pdf_take(v_user, 2);
  v_r3 := public.operator_pdf_take(v_user, 2);
  PERFORM pg_temp.t_assert(
    v_r1->>'success' = 'true' AND (v_r1#>>'{data,id}') IS NOT NULL
    AND v_r2->>'success' = 'true' AND (v_r2#>>'{data,id}') IS NOT NULL
    AND v_r3->>'success' = 'true' AND (v_r3#>>'{data,id}') IS NULL,
    'WH-752: operator_pdf_take allows up to cap (2) and returns null id past cap'
  );
  PERFORM pg_temp.t_assert(
    public.operator_pdf_give_back((v_r1#>>'{data,id}')::uuid)->>'success' = 'true',
    'WH-752: operator_pdf_give_back succeeds'
  );
  v_r4 := public.operator_pdf_take(v_user, 2);
  PERFORM pg_temp.t_assert(
    v_r4->>'success' = 'true' AND (v_r4#>>'{data,id}') IS NOT NULL,
    'WH-752: operator_pdf_give_back returns a slot for the next PDF'
  );
END $$;
RESET ROLE;

-- ===========================================================================
-- 2. WH-767 (migration 318): IPv6 /64 line counts as one source
-- ===========================================================================
SELECT pg_temp.t_assert(
  warehouse_security.address_line('2001:db8:7670:1111::1'::inet) = '2001:db8:7670:1111::/64'::inet
  AND warehouse_security.address_line('2001:db8:7670:1111:abcd::99'::inet) = '2001:db8:7670:1111::/64'::inet
  AND warehouse_security.address_line('2001:db8:7670:1111::1'::inet) = warehouse_security.address_line('2001:db8:7670:1111:abcd::99'::inet)
  AND warehouse_security.address_line('2001:db8:7670:2222::1'::inet) <> warehouse_security.address_line('2001:db8:7670:1111::1'::inet)
  AND warehouse_security.address_line('198.51.100.11'::inet) = '198.51.100.11'::inet
  AND warehouse_security.address_line('198.51.100.11'::inet) <> warehouse_security.address_line('198.51.100.12'::inet)
  AND warehouse_security.address_line('::ffff:198.51.100.11'::inet) = '::ffff:198.51.100.11'::inet
  AND warehouse_security.address_line('::ffff:198.51.100.11'::inet) <> warehouse_security.address_line('::ffff:198.51.100.12'::inet),
  'WH-767: address_line collapses IPv6 /64, preserves distinct /64, IPv4, and IPv4-mapped IPv6'
);

-- 2b. Rotating across 20 IPv6 addresses in one /64 hits the 20/hour verify-failure limit together
DO $$
DECLARE
  v_phone text;
  v_challenge jsonb;
  v_code text;
  v_res jsonb;
  v_ip inet;
  i integer;
  j integer;
  v_idx integer := 0;
  v_extra jsonb;
  v_extra_code text;
BEGIN
  FOR i IN 0..9 LOOP
    v_phone := '98760000' || lpad((10 + i)::text, 2, '0');
    -- Request each code from an unrelated IPv4 so we isolate the verify-failure limit on the /64.
    v_challenge := pg_temp.t_send(v_phone, '198.51.100.200'::inet);
    PERFORM pg_temp.t_assert(v_challenge->>'success' = 'true', 'WH-767 setup send for ' || v_phone);
    v_code := v_challenge#>>'{data,otp_code}';
    -- Two foreign wrong guesses per code -> 20 total failures across 20 distinct host suffixes in one /64.
    FOR j IN 1..2 LOOP
      v_idx := v_idx + 1;
      v_ip := ('2001:db8:7670:3333::' || to_hex(v_idx))::inet;
      v_res := public.operator_verify_otp(v_phone, pg_temp.t_wrong(v_code), NULL, NULL, v_ip);
      PERFORM pg_temp.t_assert(
        v_res->>'code' = 'invalid_otp',
        'WH-767: wrong guess ' || v_idx || ' from ' || v_ip::text || ' returns invalid_otp, got ' || v_res::text
      );
    END LOOP;
  END LOOP;

  -- Fresh code to probe 21st failure from same /64 vs a different /64.
  v_extra := pg_temp.t_send('9876000020', '198.51.100.200'::inet);
  PERFORM pg_temp.t_assert(v_extra->>'success' = 'true', 'WH-767 probe send');
  v_extra_code := v_extra#>>'{data,otp_code}';

  v_res := public.operator_verify_otp('9876000020', pg_temp.t_wrong(v_extra_code), NULL, NULL, '2001:db8:7670:3333::99'::inet);
  PERFORM pg_temp.t_assert(
    v_res->>'code' = 'rate_limited',
    'WH-767: 21st failure from same /64 (::99) is rate_limited, got ' || v_res::text
  );

  v_res := public.operator_verify_otp('9876000020', pg_temp.t_wrong(v_extra_code), NULL, NULL, '2001:db8:7670:4444::1'::inet);
  PERFORM pg_temp.t_assert(
    v_res->>'code' = 'invalid_otp',
    'WH-767: different /64 (4444::1) is NOT rate_limited, got ' || v_res::text
  );
END $$;

-- 2c. Audit/history fidelity: full /128 preserved in otp_verifications and otp_send_log
DO $$
DECLARE
  v_full inet := '2001:db8:7670:6666:abcd::42'::inet;
  v_res jsonb;
  v_req_id uuid;
BEGIN
  PERFORM pg_temp.t_age_codes('9876000020');
  v_res := pg_temp.t_send('9876000020', v_full);
  PERFORM pg_temp.t_assert(v_res->>'success' = 'true', 'WH-767 audit send succeeded');
  v_req_id := (v_res#>>'{data,request_id}')::uuid;
  PERFORM pg_temp.t_assert(
    (SELECT ip_address = v_full AND masklen(ip_address) = 128 FROM public.otp_verifications WHERE id = v_req_id),
    'WH-767: otp_verifications.ip_address retains full /128'
  );
  PERFORM pg_temp.t_assert(
    (SELECT ip_address = v_full AND masklen(ip_address) = 128 FROM warehouse_security.otp_send_log WHERE request_id = v_req_id),
    'WH-767: otp_send_log.ip_address retains full /128'
  );
  PERFORM pg_temp.t_assert(
    EXISTS (SELECT 1 FROM public.ip_rate_limits WHERE ip_address = '2001:db8:7670:6666::/64'::inet),
    'WH-767: ip_rate_limits stores /64 line'
  );
END $$;

-- 2d. Trusted IPv6 recognition: login from ::a trusts ::b in the same /64
DO $$
DECLARE
  v_phone text := '9876000021';
  v_res jsonb;
  v_req_id uuid;
BEGIN
  PERFORM pg_temp.t_login(v_phone, '2001:db8:7670:5555::a'::inet);
  PERFORM pg_temp.t_assert(
    EXISTS (
      SELECT 1 FROM warehouse_security.otp_trusted_sources
       WHERE phone_number = warehouse_security.normalize_phone(v_phone)
         AND ip_address = '2001:db8:7670:5555::/64'::inet
    ),
    'WH-767: otp_trusted_sources stores /64 line after sign-in'
  );
  PERFORM pg_temp.t_age_codes(v_phone);
  v_res := pg_temp.t_send(v_phone, '2001:db8:7670:5555::b'::inet);
  PERFORM pg_temp.t_assert(v_res->>'success' = 'true', 'WH-767 trusted re-send succeeded');
  v_req_id := (v_res#>>'{data,request_id}')::uuid;
  PERFORM pg_temp.t_assert(
    (SELECT quota_lane = 'trusted' FROM public.otp_verifications WHERE id = v_req_id)
    AND (SELECT lane = 'trusted' FROM warehouse_security.otp_send_log WHERE request_id = v_req_id),
    'WH-767: different host in same /64 (::b) gets trusted quota lane'
  );
END $$;

-- ===========================================================================
-- 3. WH-765 (migration 319): S24 long numbers + L25 customers RLS + L45 search_customers
-- ===========================================================================
SELECT set_config('request.jwt.claims', :'cust_claims', true);
SET LOCAL ROLE authenticated;

-- 3a. S24: 9-digit, 10-digit, and 20-digit marks + weight/range searches
SELECT pg_temp.t_assert(
  EXISTS (
    SELECT 1 FROM jsonb_array_elements(public.search_customer_items_for_order('987654321', :'cust_alpha'::uuid)->'items') e
     WHERE e->>'package_mark' = '987654321'
  ),
  'WH-765 S24: 9-digit mark search matches 987654321'
);
SELECT pg_temp.t_assert(
  EXISTS (
    SELECT 1 FROM jsonb_array_elements(public.search_customer_items_for_order('9876543210', :'cust_alpha'::uuid)->'items') e
     WHERE e->>'package_mark' = '9876543210'
  ),
  'WH-765 S24: 10-digit mark search matches 9876543210 without integer overflow'
);
SELECT pg_temp.t_assert(
  EXISTS (
    SELECT 1 FROM jsonb_array_elements(public.search_customer_items_for_order('12345678901234567890', :'cust_alpha'::uuid)->'items') e
     WHERE e->>'package_mark' = '12345678901234567890'
  ),
  'WH-765 S24: 20-digit mark search matches 12345678901234567890 without integer overflow'
);
SELECT pg_temp.t_assert(
  EXISTS (
    SELECT 1 FROM jsonb_array_elements(public.search_customer_items_for_order('50', :'cust_alpha'::uuid)->'items') e
     WHERE (e->>'weight')::numeric = 50
  ),
  'WH-765 S24: exact weight search 50 matches weight 50 lot'
);
SELECT pg_temp.t_assert(
  (SELECT count(*) = 1 AND bool_and((e->>'weight')::numeric = 50)
     FROM jsonb_array_elements(public.search_customer_items_for_order('40-60', :'cust_alpha'::uuid)->'items') e),
  'WH-765 S24: weight range search 40-60 matches weight 50 lot only'
);

RESET ROLE;

-- 3b. L25: public.customers RLS parity across roles
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.t_assert(
  (SELECT count(*) = 4 AND array_agg(id ORDER BY id) = ARRAY(
     SELECT unnest(ARRAY[:'cust_alpha'::uuid, :'cust_beta'::uuid, :'cust_gamma'::uuid, :'cust_delta'::uuid]) ORDER BY 1
   ) FROM public.customers WHERE id IN (:'cust_alpha'::uuid, :'cust_beta'::uuid, :'cust_gamma'::uuid, :'cust_delta'::uuid)),
  'WH-765 L25: admin sees all 4 customers (active, inactive, unassigned, soft-deleted)'
);
SELECT public.search_customers('W765', 50, false) AS sc_admin_active,
       public.search_customers('W765', 50, true)  AS sc_admin_all \gset
RESET ROLE;

SELECT set_config('request.jwt.claims', :'sup_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.t_assert(
  (SELECT count(*) = 4 FROM public.customers WHERE id IN (:'cust_alpha'::uuid, :'cust_beta'::uuid, :'cust_gamma'::uuid, :'cust_delta'::uuid)),
  'WH-765 L25: supervisor sees all 4 customers'
);
SELECT public.search_customers('W765', 50, false) AS sc_sup_active,
       public.search_customers('W765', 50, true)  AS sc_sup_all \gset
RESET ROLE;

SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.t_assert(
  (SELECT count(*) = 4 FROM public.customers WHERE id IN (:'cust_alpha'::uuid, :'cust_beta'::uuid, :'cust_gamma'::uuid, :'cust_delta'::uuid)),
  'WH-765 L25: staff sees all 4 customers'
);
SELECT public.search_customers('W765', 50, false) AS sc_staff_active,
       public.search_customers('W765', 50, true)  AS sc_staff_all \gset
RESET ROLE;

SELECT set_config('request.jwt.claims', :'cust_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.t_assert(
  (SELECT count(*) = 2 AND array_agg(id ORDER BY id) = ARRAY(
     SELECT unnest(ARRAY[:'cust_alpha'::uuid, :'cust_beta'::uuid]) ORDER BY 1
   ) FROM public.customers WHERE id IN (:'cust_alpha'::uuid, :'cust_beta'::uuid, :'cust_gamma'::uuid, :'cust_delta'::uuid)),
  'WH-765 L25: customer sees Alpha and inactive Beta only (excludes unassigned Gamma and deleted Delta)'
);
-- L45: customer refused search_customers (42501)
SELECT pg_temp.t_assert(
  pg_temp.t_sqlstate($q$SELECT public.search_customers('W765', 20, false)$q$) = '42501',
  'WH-765 L45: customer refused search_customers with 42501'
);
RESET ROLE;

SELECT set_config('request.jwt.claims', :'unassigned_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.t_assert(
  (SELECT count(*) = 0 FROM public.customers WHERE id IN (:'cust_alpha'::uuid, :'cust_beta'::uuid, :'cust_gamma'::uuid, :'cust_delta'::uuid)),
  'WH-765 L25: unassigned customer sees 0 rows'
);
RESET ROLE;

SET LOCAL ROLE anon;
SELECT pg_temp.t_assert(
  pg_temp.t_sqlstate('SELECT count(*) FROM public.customers') = '42501',
  'WH-765 L25: anon is refused SELECT on public.customers with 42501'
);
RESET ROLE;

-- 3c. L45: admin, supervisor, staff get identical search_customers results
SELECT pg_temp.t_assert(
  (:'sc_admin_active'::jsonb->'data') = (:'sc_sup_active'::jsonb->'data')
  AND (:'sc_admin_active'::jsonb->'data') = (:'sc_staff_active'::jsonb->'data')
  AND (:'sc_admin_all'::jsonb->'data') = (:'sc_sup_all'::jsonb->'data')
  AND (:'sc_admin_all'::jsonb->'data') = (:'sc_staff_all'::jsonb->'data')
  AND jsonb_array_length(:'sc_admin_active'::jsonb->'data') = 2
  AND jsonb_array_length(:'sc_admin_all'::jsonb->'data') = 3,
  'WH-765 L45: admin/supervisor/staff search_customers parity for active-only (2) and include-inactive (3)'
);

-- ===========================================================================
-- 4. WH-766 (migration 320): M21 get_own_dispatch_list, L14 p_with_lines, L39 get_grn_dispatches
-- ===========================================================================
SELECT set_config('request.jwt.claims', :'cust_claims', true);
SET LOCAL ROLE authenticated;

-- 4a. M21: Own dispatches only (Alpha + Beta; never Gamma), with pagination
SELECT public.get_own_dispatch_list(jsonb_build_object('disp_no_from', 'W766D1', 'disp_no_to', 'W766D4'), 'dispatch_date', 'desc', 10, 0, true) AS own_all \gset
SELECT pg_temp.t_assert(
  :'own_all'::jsonb->>'success' = 'true'
  AND (:'own_all'::jsonb#>>'{data,pagination,total_count}')::integer = 3
  AND (:'own_all'::jsonb#>>'{data,pagination,has_more}')::boolean = false
  AND (SELECT array_agg(e->>'disp_no' ORDER BY ord)
         FROM jsonb_array_elements(:'own_all'::jsonb#>'{data,dispatches}') WITH ORDINALITY t(e, ord))
      = ARRAY['W766D2', 'W766D3', 'W766D1'],
  'WH-766 M21: customer sees Alpha & Beta dispatches only, ordered date desc: ' || :'own_all'
);

SELECT public.get_own_dispatch_list(jsonb_build_object('disp_no_from', 'W766D1', 'disp_no_to', 'W766D4'), 'dispatch_date', 'desc', 1, 0, true) AS own_p0 \gset
SELECT public.get_own_dispatch_list(jsonb_build_object('disp_no_from', 'W766D1', 'disp_no_to', 'W766D4'), 'dispatch_date', 'desc', 1, 1, true) AS own_p1 \gset
SELECT public.get_own_dispatch_list(jsonb_build_object('disp_no_from', 'W766D1', 'disp_no_to', 'W766D4'), 'dispatch_date', 'desc', 1, 2, true) AS own_p2 \gset
SELECT pg_temp.t_assert(
  (:'own_p0'::jsonb#>>'{data,pagination,total_count}')::integer = 3
  AND (:'own_p0'::jsonb#>>'{data,pagination,has_more}')::boolean = true
  AND (:'own_p0'::jsonb#>>'{data,dispatches,0,disp_no}') = 'W766D2'
  AND (:'own_p1'::jsonb#>>'{data,dispatches,0,disp_no}') = 'W766D3'
  AND (:'own_p2'::jsonb#>>'{data,dispatches,0,disp_no}') = 'W766D1'
  AND (:'own_p2'::jsonb#>>'{data,pagination,has_more}')::boolean = false,
  'WH-766 M21: pagination limit=1 offset=0/1/2 returns non-overlapping pages and exact has_more'
);

-- Search, customer_ids filter, disp_qty_min/max filter, sort by disp_no asc vs desc
SELECT pg_temp.t_assert(
  (SELECT count(*) = 1 AND bool_and(e->>'disp_no' = 'W766D3')
     FROM jsonb_array_elements(public.get_own_dispatch_list(jsonb_build_object('search', 'BETA-MARK'), 'dispatch_date', 'desc', 10, 0, true)#>'{data,dispatches}') e),
  'WH-766 M21: search by package mark finds matching dispatch'
);
SELECT pg_temp.t_assert(
  (SELECT array_agg(e->>'disp_no' ORDER BY ord)
     FROM jsonb_array_elements(public.get_own_dispatch_list(jsonb_build_object('disp_no_from', 'W766D1', 'disp_no_to', 'W766D4', 'customer_ids', jsonb_build_array(:'cust_alpha')), 'disp_no', 'asc', 10, 0, true)#>'{data,dispatches}') WITH ORDINALITY t(e, ord))
  = ARRAY['W766D1', 'W766D2'],
  'WH-766 M21: filter by own customer_ids + sort disp_no asc'
);
SELECT pg_temp.t_assert(
  (SELECT array_agg(e->>'disp_no' ORDER BY ord)
     FROM jsonb_array_elements(public.get_own_dispatch_list(jsonb_build_object('disp_no_from', 'W766D1', 'disp_no_to', 'W766D4'), 'disp_no', 'desc', 10, 0, true)#>'{data,dispatches}') WITH ORDINALITY t(e, ord))
  = ARRAY['W766D3', 'W766D2', 'W766D1'],
  'WH-766 M21: sort disp_no desc'
);
SELECT pg_temp.t_assert(
  (SELECT count(*) = 1 AND bool_and(e->>'disp_no' = 'W766D2')
     FROM jsonb_array_elements(public.get_own_dispatch_list(jsonb_build_object('disp_no_from', 'W766D1', 'disp_no_to', 'W766D4', 'disp_qty_min', 10, 'disp_qty_max', 15), 'dispatch_date', 'desc', 10, 0, true)#>'{data,dispatches}') e),
  'WH-766 M21: disp_qty_min/disp_qty_max filters accurately'
);

-- Multi-customer dispatch line isolation on W766D1
SELECT pg_temp.t_assert(
  (SELECT count(*) = 1
      AND bool_and(NOT (item ? 'grn_qty') AND (item->>'can_open_grn')::boolean = false)
     FROM jsonb_array_elements(:'own_all'::jsonb#>'{data,dispatches}') d,
          jsonb_array_elements(d->'items') item
    WHERE d->>'disp_no' = 'W766D1' AND (item->>'grn_customer_id')::uuid = :'cust_gamma'::uuid),
  'WH-766 M21: Gamma line on Alpha dispatch strips grn_qty and sets can_open_grn=false'
);
SELECT pg_temp.t_assert(
  (SELECT count(*) = 1
      AND bool_and((item ? 'grn_qty') AND (item->>'can_open_grn')::boolean = true)
     FROM jsonb_array_elements(:'own_all'::jsonb#>'{data,dispatches}') d,
          jsonb_array_elements(d->'items') item
    WHERE d->>'disp_no' = 'W766D1' AND (item->>'grn_customer_id')::uuid = :'cust_alpha'::uuid),
  'WH-766 M21: Alpha own line on Alpha dispatch keeps grn_qty and sets can_open_grn=true'
);

-- Security / IDOR refusals
SELECT pg_temp.t_assert(
  pg_temp.t_sqlstate(format('SELECT public.get_own_dispatch_list(%L::jsonb)', jsonb_build_object('customer_ids', jsonb_build_array(:'cust_gamma')))) = '42501',
  'WH-766 M21: customer_ids [gamma] refused with 42501'
);
SELECT pg_temp.t_assert(
  pg_temp.t_sqlstate(format('SELECT public.get_own_dispatch_list(%L::jsonb)', jsonb_build_object('customer_ids', jsonb_build_array(:'cust_alpha', :'cust_gamma')))) = '42501',
  'WH-766 M21: customer_ids [alpha, gamma] refused with 42501'
);
SELECT pg_temp.t_assert(
  pg_temp.t_sqlstate($q$SELECT public.get_own_dispatch_list('{"customer_ids":[null]}'::jsonb)$q$) = '42501',
  'WH-766 M21: customer_ids [null] refused with 42501'
);

-- 4b. L14: get_customer_invoice_summary p_with_lines (4-arg N-1 compat vs 5-arg false)
SELECT public.get_customer_invoice_summary(:'cust_alpha'::uuid, '2000-01-01'::date, '2999-12-31'::date, NULL::integer) AS inv_with_lines \gset
SELECT public.get_customer_invoice_summary(:'cust_alpha'::uuid, '2000-01-01'::date, '2999-12-31'::date, NULL::integer, false) AS inv_no_lines \gset

SELECT pg_temp.t_assert(
  (:'inv_with_lines'::jsonb#>'{data,invoices,0}') ? 'line_items'
  AND NOT ((:'inv_no_lines'::jsonb#>'{data,invoices,0}') ? 'line_items')
  AND (:'inv_with_lines'::jsonb#>>'{data,invoices,0,item_count}') = (:'inv_no_lines'::jsonb#>>'{data,invoices,0,item_count}')
  AND (:'inv_with_lines'::jsonb#>>'{data,invoices,0,total_quantity}') = (:'inv_no_lines'::jsonb#>>'{data,invoices,0,total_quantity}'),
  'WH-766 L14: 4-arg includes line_items; p_with_lines=false omits line_items and preserves item_count & total_quantity'
);

-- 4c. L39: get_grn_dispatches matches get_grn_item_dispatches per lot + refuses foreign & soft-deleted GRNs
SELECT public.get_grn_dispatches(:'grn_a2_id'::uuid) AS gd_a2 \gset
SELECT public.get_grn_item_dispatches(:'lot_a2_1'::uuid) AS gid_1 \gset
SELECT public.get_grn_item_dispatches(:'lot_a2_2'::uuid) AS gid_2 \gset

SELECT pg_temp.t_assert(
  :'gd_a2'::jsonb->>'success' = 'true'
  AND jsonb_array_length(:'gd_a2'::jsonb#>'{data,items}') = 2
  AND (SELECT (item - 'grn_item_id') = (:'gid_1'::jsonb->'data')
         FROM jsonb_array_elements(:'gd_a2'::jsonb#>'{data,items}') item
        WHERE (item->>'grn_item_id')::uuid = :'lot_a2_1'::uuid)
  AND (SELECT (item - 'grn_item_id') = (:'gid_2'::jsonb->'data')
         FROM jsonb_array_elements(:'gd_a2'::jsonb#>'{data,items}') item
        WHERE (item->>'grn_item_id')::uuid = :'lot_a2_2'::uuid),
  'WH-766 L39: get_grn_dispatches matches get_grn_item_dispatches for both lots of W766GA2'
);

SELECT pg_temp.t_assert(
  pg_temp.t_sqlstate(format('SELECT public.get_grn_dispatches(%L::uuid)', :'grn_g1_id')) = '42501',
  'WH-766 L39: customer calling get_grn_dispatches on Gamma GRN raises 42501'
);

SELECT public.get_grn_dispatches(:'grn_adel_id'::uuid) AS gd_del \gset
SELECT pg_temp.t_assert(
  :'gd_del'::jsonb->>'success' = 'false'
  AND :'gd_del'::jsonb->>'code' = 'ACCESS_DENIED',
  'WH-766 L39: customer calling get_grn_dispatches on soft-deleted own GRN returns ACCESS_DENIED: ' || :'gd_del'
);

RESET ROLE;

-- Staff refused get_own_dispatch_list (42501), allowed get_grn_dispatches on Gamma GRN
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;

SELECT pg_temp.t_assert(
  pg_temp.t_sqlstate($q$SELECT public.get_own_dispatch_list('{}'::jsonb)$q$) = '42501',
  'WH-766 M21: staff calling get_own_dispatch_list raises 42501'
);

SELECT public.get_grn_dispatches(:'grn_g1_id'::uuid) AS gd_staff_g1 \gset
SELECT pg_temp.t_assert(
  :'gd_staff_g1'::jsonb->>'success' = 'true'
  AND jsonb_array_length(:'gd_staff_g1'::jsonb#>'{data,items}') = 1,
  'WH-766 L39: staff succeeds for get_grn_dispatches on Gamma GRN: ' || :'gd_staff_g1'
);

RESET ROLE;

ROLLBACK;
