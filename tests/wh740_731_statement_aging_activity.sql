-- WH-740 (migration 295) & WH-731 (migration 294):
--   WH-740: get_customer_statement, get_customer_dues_for, and get_stock_aging_report read only the
--           target customer's rows (LATERAL / own_grns), keep exact figures, isolate other customers,
--           handle empty customers, and enforce authorization.
--   WH-731: get_customer_grn_activity reads only the target customer's GRNs via LATERAL joins,
--           computes exact qty/weight/dispatch/invoice summaries, orders items by (item_name, id),
--           handles empty ranges/customers, and refuses cross-customer reads.
-- Fictional data; runs only in migrations.sh's disposable database. All rows roll back.
\set ON_ERROR_STOP on
BEGIN;
UPDATE warehouse_security.document_numbering SET "check" = false WHERE document_type <> 'invoice';
UPDATE warehouse_security.charging_rule SET invoice_as_goods_leave = true WHERE id;

CREATE FUNCTION pg_temp.saa_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'wh740_731_statement_aging_activity: %', label; END IF; END $$;

CREATE FUNCTION pg_temp.saa_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.saa_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.saa_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
    WHERE p.mobile = warehouse_security.normalize_phone(phone) ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
END $$;

CREATE FUNCTION pg_temp.saa_as(claims jsonb, statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  PERFORM set_config('request.jwt.claims', claims::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN
    answer := jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE);
  END;
  EXECUTE 'RESET ROLE';
  RETURN answer;
END $$;

INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'), ('demo_auth_enabled', 'false')
  ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
  msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST';
UPDATE public.system_settings SET value = 'true' WHERE key = 'record_payments_enabled';

SELECT warehouse_security.bootstrap_first_admin('9874031001', 'SAA Admin') AS admin_user \gset
SELECT id AS admin_profile FROM public.user_profiles WHERE auth_user_id = :'admin_user'::uuid \gset
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
  (gen_random_uuid(), '919874031002', 'SAA Staff', 'staff', true, 'approved'),
  (gen_random_uuid(), '919874031003', 'SAA Cust A User', 'customer', true, 'approved');
SELECT pg_temp.saa_login('9874031001') AS admin_claims \gset
SELECT pg_temp.saa_login('9874031002') AS staff_claims \gset
SELECT pg_temp.saa_login('9874031003') AS cust_a_claims \gset

INSERT INTO public.customers(name, mobile) VALUES ('SAA Customer Alpha', '9874031011') RETURNING id AS cust_a \gset
INSERT INTO public.customers(name, mobile) VALUES ('SAA Customer Beta',  '9874031012') RETURNING id AS cust_b \gset
INSERT INTO public.customers(name, mobile) VALUES ('SAA Customer Empty', '9874031013') RETURNING id AS cust_c \gset
INSERT INTO public.users_customers_new(user_profile_id, customer_id, active)
  SELECT id, :'cust_a'::uuid, true FROM public.user_profiles WHERE mobile = '919874031003';

INSERT INTO public.items(name, packaging) VALUES ('SAA Apples', 'Box') RETURNING id AS item_a \gset
INSERT INTO public.items(name, packaging) VALUES ('SAA Berries', 'Crate') RETURNING id AS item_b \gset

-- Customer A GRN (two items, B then A to check item_name ordering in get_customer_grn_activity)
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.saa_assert(public.set_record_payments(true)->>'success' = 'true', 'enable record_payments');
SELECT public.save_grn(
  p_sender_name => 'SAA Sender A', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'SAA Admin',
  p_gr_no => 'SAA-GA1', p_date => '2026-05-01T10:00:00Z'::timestamptz,
  p_customer_id => :'cust_a'::uuid, p_customer_name => 'SAA Customer Alpha', p_pricing_mode => 'ONE_TIME',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_b', 'item_name', 'SAA Berries', 'packaging', 'Crate', 'qty', 20, 'weight', 10, 'rack', 'A-R2', 'package_mark', 'AM2'),
    jsonb_build_object('item_id', :'item_a', 'item_name', 'SAA Apples',  'packaging', 'Box',   'qty', 50, 'weight', 20, 'rack', 'A-R1', 'package_mark', 'AM1')),
  p_rates => jsonb_build_array(
    jsonb_build_object('scope', 'grn', 'item_id', :'item_a', 'weight_min', 0, 'weight_max', 100, 'unit_price', 10, 'labour_rate', 2, 'tax_percent', 0),
    jsonb_build_object('scope', 'grn', 'item_id', :'item_b', 'weight_min', 0, 'weight_max', 100, 'unit_price', 15, 'labour_rate', 3, 'tax_percent', 0)),
  p_idempotency_key => 'saa-ga1') AS grn_a_res \gset
SELECT pg_temp.saa_assert(:'grn_a_res'::jsonb->>'success' = 'true', 'save GRN SAA-GA1: ' || :'grn_a_res');

-- Customer B GRN (must never leak into Customer A)
SELECT public.save_grn(
  p_sender_name => 'SAA Sender B', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'SAA Admin',
  p_gr_no => 'SAA-GB1', p_date => '2026-05-02T10:00:00Z'::timestamptz,
  p_customer_id => :'cust_b'::uuid, p_customer_name => 'SAA Customer Beta', p_pricing_mode => 'ONE_TIME',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_a', 'item_name', 'SAA Apples', 'packaging', 'Box', 'qty', 99, 'weight', 30, 'rack', 'B-SECRET', 'package_mark', 'BM1')),
  p_rates => jsonb_build_array(
    jsonb_build_object('scope', 'grn', 'item_id', :'item_a', 'weight_min', 0, 'weight_max', 100, 'unit_price', 50, 'labour_rate', 5, 'tax_percent', 0)),
  p_idempotency_key => 'saa-gb1') AS grn_b_res \gset
SELECT pg_temp.saa_assert(:'grn_b_res'::jsonb->>'success' = 'true', 'save GRN SAA-GB1: ' || :'grn_b_res');
RESET ROLE;

SELECT id AS grn_a FROM public.goodsreceived WHERE gr_no = 'SAA-GA1' \gset
SELECT id AS grn_b FROM public.goodsreceived WHERE gr_no = 'SAA-GB1' \gset
SELECT id AS lot_a1 FROM public.goodsreceived_trl WHERE gr_id = :'grn_a'::uuid AND item_name = 'SAA Apples' \gset
SELECT id AS lot_a2 FROM public.goodsreceived_trl WHERE gr_id = :'grn_a'::uuid AND item_name = 'SAA Berries' \gset
SELECT id AS lot_b1 FROM public.goodsreceived_trl WHERE gr_id = :'grn_b'::uuid \gset

-- Dispatches for A (partial on lot_a1: 20 dispatched, 30 left) and B (40 dispatched)
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object('disp_no', 'SAA-DA1', 'disp_date', '2026-05-05', 'customer_id', :'cust_a', 'customer_name', 'SAA Customer Alpha',
    'supervisor_id', :'admin_profile', 'supervisor_name', 'SAA Admin'),
  ARRAY[jsonb_build_object('gr_trl_id', :'lot_a1', 'disp_qty', 20)], 0, 'saa-da1') AS da1_res \gset
SELECT pg_temp.saa_assert(:'da1_res'::jsonb->>'success' = 'true', 'dispatch SAA-DA1: ' || :'da1_res');
SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object('disp_no', 'SAA-DB1', 'disp_date', '2026-05-06', 'customer_id', :'cust_b', 'customer_name', 'SAA Customer Beta',
    'supervisor_id', :'admin_profile', 'supervisor_name', 'SAA Admin'),
  ARRAY[jsonb_build_object('gr_trl_id', :'lot_b1', 'disp_qty', 40)], 0, 'saa-db1') AS db1_res \gset
SELECT pg_temp.saa_assert(:'db1_res'::jsonb->>'success' = 'true', 'dispatch SAA-DB1: ' || :'db1_res');

-- Invoice for Customer A's dispatch and Customer B's dispatch
SELECT public.save_invoice(NULL::uuid,
  jsonb_build_object('inv_fin_year', 2026, 'inv_no', 74001, 'customer_id', :'cust_a', 'customer_name', 'SAA Customer Alpha',
    'inv_date', '2026-05-06T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', :'grn_a', 'gr_no', 'SAA-GA1'),
  ARRAY(SELECT jsonb_build_object('disp_trl_id', dt.id, 'grn_item_id', dt.gr_trl_id, 'duration', 1, 'charge', 10, 'tax', 0, 'labour_rate', 2)
        FROM public.dispatch_trl dt WHERE dt.gr_id = :'grn_a'::uuid)) AS inv_a_res \gset
SELECT pg_temp.saa_assert(:'inv_a_res'::jsonb->>'success' = 'true', 'save inv A: ' || :'inv_a_res');

SELECT public.save_invoice(NULL::uuid,
  jsonb_build_object('inv_fin_year', 2026, 'inv_no', 74002, 'customer_id', :'cust_b', 'customer_name', 'SAA Customer Beta',
    'inv_date', '2026-05-07T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', :'grn_b', 'gr_no', 'SAA-GB1'),
  ARRAY(SELECT jsonb_build_object('disp_trl_id', dt.id, 'grn_item_id', dt.gr_trl_id, 'duration', 1, 'charge', 50, 'tax', 0, 'labour_rate', 5)
        FROM public.dispatch_trl dt WHERE dt.gr_id = :'grn_b'::uuid)) AS inv_b_res \gset
SELECT pg_temp.saa_assert(:'inv_b_res'::jsonb->>'success' = 'true', 'save inv B: ' || :'inv_b_res');
RESET ROLE;

SELECT id AS inv_a_id, total AS inv_a_total FROM public.invoice WHERE inv_no = 74001 AND inv_fin_year = 2026 \gset
SELECT id AS inv_b_id, total AS inv_b_total FROM public.invoice WHERE inv_no = 74002 AND inv_fin_year = 2026 \gset

-- Partial payment on A (100) and large payment on B (500)
INSERT INTO public.payments(payment_no, payment_date, customer_id, invoice_id, amount, payment_mode) VALUES
  ('SAA-PA1', '2026-05-08T00:00:00Z', :'cust_a'::uuid, :'inv_a_id'::uuid, 100, 'cash'),
  ('SAA-PB1', '2026-05-08T00:00:00Z', :'cust_b'::uuid, :'inv_b_id'::uuid, 500, 'cash');

-- ===========================================================================
-- WH-740: get_customer_statement, get_customer_dues_for, get_stock_aging_report
-- ===========================================================================
SELECT pg_temp.saa_as(:'admin_claims'::jsonb, format('SELECT public.get_customer_statement(%L::uuid)', :'cust_a')) AS stmt_a \gset
SELECT pg_temp.saa_as(:'admin_claims'::jsonb, format('SELECT public.get_customer_dues_for(%L::uuid)', :'cust_a')) AS dues_a \gset
SELECT pg_temp.saa_as(:'admin_claims'::jsonb, format('SELECT public.get_customer_statement(%L::uuid)', :'cust_c')) AS stmt_c \gset
SELECT pg_temp.saa_as(:'admin_claims'::jsonb, format('SELECT public.get_stock_aging_report(%L::uuid)', :'cust_a')) AS aging_a \gset
SELECT pg_temp.saa_as(:'admin_claims'::jsonb, format('SELECT public.get_stock_aging_report(%L::uuid)', :'cust_c')) AS aging_c \gset

SELECT pg_temp.saa_assert(
  (:'stmt_a'::jsonb->>'success') = 'true'
  AND (:'stmt_a'::jsonb#>>'{customer,id}') = :'cust_a'
  AND jsonb_array_length(:'stmt_a'::jsonb->'invoices') = 1
  AND (:'stmt_a'::jsonb#>>'{invoices,0,id}') = :'inv_a_id'
  AND (:'stmt_a'::jsonb#>>'{invoices,0,paid_amount}')::numeric = 100
  AND (:'stmt_a'::jsonb#>>'{invoices,0,due_amount}')::numeric = (:'inv_a_total'::numeric - 100)
  AND (:'stmt_a'::jsonb#>>'{figures,invoices_amount}')::numeric = (:'inv_a_total'::numeric - 100)
  AND :'stmt_a' NOT LIKE '%SAA-GB1%'
  AND :'stmt_a' NOT LIKE '%SAA Customer Beta%',
  'WH-740: statement A isolates customer A and reports exact invoice/payment/due: ' || :'stmt_a');

SELECT pg_temp.saa_assert(
  (:'dues_a'::jsonb->>'success') = 'true'
  AND (:'dues_a'::jsonb#>>'{customer,invoices_amount}')::numeric = (:'stmt_a'::jsonb#>>'{figures,invoices_amount}')::numeric
  AND (:'dues_a'::jsonb#>>'{customer,not_invoiced_in_store}')::numeric = (:'stmt_a'::jsonb#>>'{figures,not_invoiced_in_store}')::numeric
  AND (:'dues_a'::jsonb#>>'{customer,not_invoiced_left}')::numeric = (:'stmt_a'::jsonb#>>'{figures,not_invoiced_left}')::numeric,
  'WH-740: get_customer_dues_for agrees with get_customer_statement for A');

SELECT pg_temp.saa_assert(
  (:'stmt_c'::jsonb->>'success') = 'true'
  AND jsonb_array_length(:'stmt_c'::jsonb->'invoices') = 0
  AND jsonb_array_length(:'stmt_c'::jsonb->'left') = 0
  AND jsonb_array_length(:'stmt_c'::jsonb->'in_store') = 0
  AND (:'stmt_c'::jsonb#>>'{figures,invoices_amount}')::numeric = 0,
  'WH-740: empty customer statement has zero balances and empty arrays');

SELECT pg_temp.saa_assert(
  (:'aging_a'::jsonb->>'success') = 'true'
  AND jsonb_array_length(:'aging_a'::jsonb#>'{data,items}') = 2
  AND :'aging_a' NOT LIKE '%SAA-GB1%'
  AND :'aging_a' NOT LIKE '%B-SECRET%'
  AND EXISTS (
    SELECT 1 FROM jsonb_array_elements(:'aging_a'::jsonb#>'{data,items}') x
    WHERE x->>'gr_no' = 'SAA-GA1' AND x->>'item_name' = 'SAA Apples'
      AND (x->>'original_qty')::int = 50 AND (x->>'current_stock')::int = 30
      AND (x#>>'{dispatch_info,total_dispatched}')::int = 20
      AND (x#>>'{dispatch_info,dispatch_count}')::int = 1)
  AND EXISTS (
    SELECT 1 FROM jsonb_array_elements(:'aging_a'::jsonb#>'{data,items}') x
    WHERE x->>'gr_no' = 'SAA-GA1' AND x->>'item_name' = 'SAA Berries'
      AND (x->>'original_qty')::int = 20 AND (x->>'current_stock')::int = 20
      AND (x#>>'{dispatch_info,total_dispatched}')::int = 0),
  'WH-740: stock aging A returns only A lots with exact dispatched/current stock: ' || :'aging_a');

SELECT pg_temp.saa_assert(
  (:'aging_c'::jsonb->>'success') = 'true'
  AND jsonb_array_length(:'aging_c'::jsonb#>'{data,items}') = 0,
  'WH-740: empty customer stock aging returns empty items array');

-- Authorization checks
SELECT pg_temp.saa_assert(
  (pg_temp.saa_as(:'cust_a_claims'::jsonb, format('SELECT public.get_customer_statement(%L::uuid)', :'cust_b')) ? 'raised')
  OR (pg_temp.saa_as(:'cust_a_claims'::jsonb, format('SELECT public.get_customer_statement(%L::uuid)', :'cust_b'))->>'success') = 'false',
  'WH-740: customer A refused statement for customer B');
SELECT pg_temp.saa_assert(
  (pg_temp.saa_as(:'staff_claims'::jsonb, format('SELECT public.get_customer_statement(%L::uuid)', :'cust_a')) ? 'raised')
  OR (pg_temp.saa_as(:'staff_claims'::jsonb, format('SELECT public.get_customer_statement(%L::uuid)', :'cust_a'))->>'success') = 'false',
  'WH-740: staff refused get_customer_statement');
SELECT pg_temp.saa_assert(
  (pg_temp.saa_as(:'cust_a_claims'::jsonb, format('SELECT public.get_stock_aging_report(%L::uuid)', :'cust_b')) ? 'raised')
  OR (pg_temp.saa_as(:'cust_a_claims'::jsonb, format('SELECT public.get_stock_aging_report(%L::uuid)', :'cust_b'))->>'success') = 'false',
  'WH-740: customer A refused stock aging for customer B');

-- ===========================================================================
-- WH-731: get_customer_grn_activity
-- ===========================================================================
SELECT pg_temp.saa_as(:'admin_claims'::jsonb, format('SELECT public.get_customer_grn_activity(%L::uuid, %L::date, %L::date)', :'cust_a', '2026-04-01', '2026-05-31')) AS act_a \gset
SELECT pg_temp.saa_as(:'admin_claims'::jsonb, format('SELECT public.get_customer_grn_activity(%L::uuid, %L::date, %L::date)', :'cust_a', '2025-01-01', '2025-01-31')) AS act_empty_range \gset
SELECT pg_temp.saa_as(:'admin_claims'::jsonb, format('SELECT public.get_customer_grn_activity(%L::uuid, %L::date, %L::date)', :'cust_c', '2026-04-01', '2026-05-31')) AS act_c \gset

SELECT pg_temp.saa_assert(
  (:'act_a'::jsonb->>'success') = 'true'
  AND (:'act_a'::jsonb#>>'{data,summary,total_grns}')::int = 1
  AND (:'act_a'::jsonb#>>'{data,summary,total_quantity}')::int = 70
  AND (:'act_a'::jsonb#>>'{data,summary,total_weight_kg}')::numeric = (50*20 + 20*10)
  AND (:'act_a'::jsonb#>>'{data,summary,total_invoiced_grns}')::int = 1
  AND (:'act_a'::jsonb#>>'{data,grns,0,gr_no}') = 'SAA-GA1'
  AND (:'act_a'::jsonb#>>'{data,grns,0,dispatch_summary,total_dispatched}')::int = 20
  AND (:'act_a'::jsonb#>>'{data,grns,0,dispatch_summary,current_stock}')::int = 50
  AND (:'act_a'::jsonb#>>'{data,grns,0,dispatch_summary,dispatch_count}')::int = 1
  AND (:'act_a'::jsonb#>>'{data,grns,0,dispatch_summary,is_fully_dispatched}') = 'false'
  AND (:'act_a'::jsonb#>>'{data,grns,0,items,0,item_name}') = 'SAA Apples'
  AND (:'act_a'::jsonb#>>'{data,grns,0,items,1,item_name}') = 'SAA Berries'
  AND :'act_a' NOT LIKE '%SAA-GB1%'
  AND :'act_a' NOT LIKE '%B-SECRET%',
  'WH-731: GRN activity A returns exact qty/weight/dispatch/invoice, ordered items, zero B leak: ' || :'act_a');

SELECT pg_temp.saa_assert(
  (:'act_empty_range'::jsonb->>'success') = 'true'
  AND (:'act_empty_range'::jsonb#>>'{data,summary,total_grns}')::int = 0
  AND jsonb_array_length(:'act_empty_range'::jsonb#>'{data,grns}') = 0,
  'WH-731: empty date range returns 0 GRNs');

SELECT pg_temp.saa_assert(
  (:'act_c'::jsonb->>'success') = 'true'
  AND (:'act_c'::jsonb#>>'{data,summary,total_grns}')::int = 0
  AND jsonb_array_length(:'act_c'::jsonb#>'{data,grns}') = 0,
  'WH-731: empty customer returns 0 GRNs');

SELECT pg_temp.saa_assert(
  (pg_temp.saa_as(:'cust_a_claims'::jsonb, format('SELECT public.get_customer_grn_activity(%L::uuid, %L::date, %L::date)', :'cust_b', '2026-04-01', '2026-05-31')) ? 'raised')
  OR (pg_temp.saa_as(:'cust_a_claims'::jsonb, format('SELECT public.get_customer_grn_activity(%L::uuid, %L::date, %L::date)', :'cust_b', '2026-04-01', '2026-05-31'))->>'success') = 'false',
  'WH-731: customer A refused GRN activity for customer B');

ROLLBACK;
