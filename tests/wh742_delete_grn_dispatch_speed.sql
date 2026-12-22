-- WH-742 (migration 310 + migrations/definitions/delete_grn_safe.sql):
--   1. The 3 partial indexes on public.idempotency_keys exist in pg_indexes:
--      idx_idempotency_dispatch_created, idx_idempotency_grn_created, idx_idempotency_grn_edited.
--   2. delete_grn_safe refuses with exact invoiced_dispatches & total_dispatches counts when invoiced,
--      and exact dispatches count when dispatched (not invoiced).
--   3. delete_dispatch_with_order_cleanup deletes the dispatch's saved idempotency_keys answer while
--      preserving rack-change idempotency_keys answers.
--   4. delete_grn_safe succeeds when clean, deletes the GRN's save_grn and update_grn idempotency_keys
--      answers, and preserves rack-change idempotency_keys answers.
-- Fictional data; runs only in migrations.sh's disposable database. All rows roll back.
\set ON_ERROR_STOP on
BEGIN;
UPDATE warehouse_security.charging_rule SET invoice_as_goods_leave = true WHERE id;
UPDATE warehouse_security.document_numbering SET "check" = false WHERE document_type <> 'invoice';

CREATE FUNCTION pg_temp.dgd_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'wh742_delete_grn_dispatch_speed: %', label; END IF; END $$;

CREATE FUNCTION pg_temp.dgd_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.dgd_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.dgd_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
    WHERE p.mobile = warehouse_security.normalize_phone(phone) ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
END $$;

INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'), ('demo_auth_enabled', 'false')
  ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
  msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST';

-- 1. Confirm all 3 partial indexes exist in pg_indexes
SELECT pg_temp.dgd_assert(
  (SELECT count(*) = 3 FROM pg_indexes
   WHERE schemaname = 'public' AND tablename = 'idempotency_keys'
     AND indexname IN ('idx_idempotency_dispatch_created', 'idx_idempotency_grn_created', 'idx_idempotency_grn_edited')),
  'WH-742: all 3 partial indexes exist on public.idempotency_keys');

SELECT warehouse_security.bootstrap_first_admin('9874200001', 'DGD Admin') AS admin_user \gset
SELECT id AS admin_profile FROM public.user_profiles WHERE auth_user_id = :'admin_user'::uuid \gset
SELECT pg_temp.dgd_login('9874200001') AS admin_claims \gset

INSERT INTO public.customers(name, mobile) VALUES ('DGD Customer One', '9874200011') RETURNING id AS cust1 \gset
INSERT INTO public.items(name, packaging) VALUES ('DGD Apples', 'Box') RETURNING id AS item_a \gset
INSERT INTO public.items(name, packaging) VALUES ('DGD Pears', 'Box') RETURNING id AS item_b \gset

-- Create GRN with 2 lots + idempotency key 'dgd-grn-1'
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.save_grn(
  p_sender_name => 'DGD Sender', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'DGD Admin',
  p_gr_no => 'DGD-G1', p_date => '2026-05-01T10:00:00Z'::timestamptz,
  p_customer_id => :'cust1'::uuid, p_customer_name => 'DGD Customer One', p_pricing_mode => 'ONE_TIME',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_a', 'item_name', 'DGD Apples', 'packaging', 'Box', 'qty', 50, 'weight', 20, 'rack', 'DGD1', 'package_mark', 'M1'),
    jsonb_build_object('item_id', :'item_b', 'item_name', 'DGD Pears',  'packaging', 'Box', 'qty', 50, 'weight', 20, 'rack', 'DGD2', 'package_mark', 'M2')),
  p_idempotency_key => 'dgd-grn-1') AS grn_res \gset
RESET ROLE;

SELECT pg_temp.dgd_assert(:'grn_res'::jsonb->>'success' = 'true', 'save GRN DGD-G1: ' || :'grn_res');
SELECT id AS grn1 FROM public.goodsreceived WHERE gr_no = 'DGD-G1' \gset
SELECT id AS lot_a FROM public.goodsreceived_trl WHERE gr_id = :'grn1'::uuid AND item_name = 'DGD Apples' \gset
SELECT id AS lot_b FROM public.goodsreceived_trl WHERE gr_id = :'grn1'::uuid AND item_name = 'DGD Pears' \gset

-- Record a rack-change idempotency_keys row (must NEVER be deleted by dispatch/GRN delete!)
INSERT INTO public.idempotency_keys(idempotency_key, rpc_function, created_by, response, expires_at)
VALUES ('dgd-rack-keep', 'set_lot_rack_and_mark', :'admin_profile'::uuid,
  jsonb_build_object('success', true, 'grn_id', :'grn1', 'lot_id', :'lot_a'), now() + interval '365 days');

-- Record an update_grn idempotency_keys row pointing at grn1
INSERT INTO public.idempotency_keys(idempotency_key, rpc_function, created_by, response, expires_at)
VALUES ('dgd-grn-edit-1', 'update_grn', :'admin_profile'::uuid,
  jsonb_build_object('success', true, 'grn', jsonb_build_object('id', :'grn1')), now() + interval '7 days');

-- Create 2 dispatches: DGD-D1 (2 lines: lot_a & lot_b) and DGD-D2 (1 line: lot_a)
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object('disp_no', 'DGD-D1', 'disp_date', '2026-05-02', 'customer_id', :'cust1', 'customer_name', 'DGD Customer One',
    'supervisor_id', :'admin_profile', 'supervisor_name', 'DGD Admin'),
  ARRAY[
    jsonb_build_object('gr_trl_id', :'lot_a', 'disp_qty', 10),
    jsonb_build_object('gr_trl_id', :'lot_b', 'disp_qty', 10)],
  0, 'dgd-disp-1') AS d1_res \gset
SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object('disp_no', 'DGD-D2', 'disp_date', '2026-05-03', 'customer_id', :'cust1', 'customer_name', 'DGD Customer One',
    'supervisor_id', :'admin_profile', 'supervisor_name', 'DGD Admin'),
  ARRAY[jsonb_build_object('gr_trl_id', :'lot_a', 'disp_qty', 5)],
  0, 'dgd-disp-2') AS d2_res \gset
RESET ROLE;

SELECT (:'d1_res'::jsonb->>'dispatch_id')::uuid AS d1_id \gset
SELECT (:'d2_res'::jsonb->>'dispatch_id')::uuid AS d2_id \gset

-- Invoice only DGD-D1's 2 lines (so 2 invoiced out of 3 total dispatch lines)
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.save_invoice(NULL::uuid,
  jsonb_build_object('inv_fin_year', 2026, 'inv_no', 74201, 'customer_id', :'cust1', 'customer_name', 'DGD Customer One',
    'inv_date', '2026-05-04T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', :'grn1', 'gr_no', 'DGD-G1'),
  ARRAY(SELECT jsonb_build_object('disp_trl_id', dt.id, 'grn_item_id', dt.gr_trl_id, 'duration', 1, 'charge', 10, 'tax', 0, 'labour_rate', 2)
        FROM public.dispatch_trl dt WHERE dt.disp_id = :'d1_id'::uuid)) AS inv_res \gset
RESET ROLE;
SELECT pg_temp.dgd_assert(:'inv_res'::jsonb->>'success' = 'true', 'save invoice 74201: ' || :'inv_res');
SELECT id AS inv1 FROM public.invoice WHERE inv_no = 74201 AND inv_fin_year = 2026 \gset

-- 2a. delete_grn_safe refuses with exact invoiced_dispatches=2 and total_dispatches=3
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.delete_grn_safe(:'grn1'::uuid) AS del_invoiced \gset
SELECT public.preview_delete_grn(:'grn1'::uuid) AS prev_invoiced \gset
RESET ROLE;
SELECT pg_temp.dgd_assert(
  (:'del_invoiced'::jsonb->>'success') = 'false'
  AND (:'del_invoiced'::jsonb#>>'{blocking_dependencies,invoiced_dispatches}')::int = 2
  AND (:'del_invoiced'::jsonb#>>'{blocking_dependencies,total_dispatches}')::int = 3,
  'WH-742: delete_grn_safe reports exact invoiced=2 and total_dispatches=3: ' || :'del_invoiced');
SELECT pg_temp.dgd_assert(
  (:'prev_invoiced'::jsonb->>'success') = 'false'
  AND (:'prev_invoiced'::jsonb->>'preview') = 'true',
  'WH-742: preview_delete_grn refuses when GRN has invoiced dispatches: ' || :'prev_invoiced');

-- Delete the invoice -> now 3 uninvoiced dispatch lines remain
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.delete_invoice(:'inv1'::uuid) AS del_inv_res \gset
SELECT pg_temp.dgd_assert(:'del_inv_res'::jsonb->>'success' = 'true', 'delete invoice 74201: ' || :'del_inv_res');
SELECT public.delete_grn_safe(:'grn1'::uuid) AS del_dispatched \gset
RESET ROLE;
SELECT pg_temp.dgd_assert(
  (:'del_dispatched'::jsonb->>'success') = 'false'
  AND (:'del_dispatched'::jsonb#>>'{blocking_dependencies,dispatches}')::int = 3,
  'WH-742: delete_grn_safe reports exact dispatches=3 when uninvoiced: ' || :'del_dispatched');

-- 3. Delete both dispatches -> their idempotency_keys go, rack-change key stays!
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.delete_dispatch_with_order_cleanup(:'d1_id'::uuid, :'admin_profile'::uuid) AS del_d1_res \gset
SELECT pg_temp.dgd_assert(:'del_d1_res'::jsonb->>'success' = 'true', 'delete DGD-D1: ' || :'del_d1_res');
SELECT public.delete_dispatch_with_order_cleanup(:'d2_id'::uuid, :'admin_profile'::uuid) AS del_d2_res \gset
SELECT pg_temp.dgd_assert(:'del_d2_res'::jsonb->>'success' = 'true', 'delete DGD-D2: ' || :'del_d2_res');
RESET ROLE;

SELECT pg_temp.dgd_assert(
  NOT EXISTS (SELECT 1 FROM public.idempotency_keys WHERE idempotency_key IN ('dgd-disp-1', 'dgd-disp-2'))
  AND EXISTS (SELECT 1 FROM public.idempotency_keys WHERE idempotency_key = 'dgd-rack-keep')
  AND EXISTS (SELECT 1 FROM public.idempotency_keys WHERE idempotency_key = 'dgd-grn-1'),
  'WH-742: delete_dispatch_with_order_cleanup removes dispatch idempotency keys and preserves rack-change & GRN keys');

-- 4. Now GRN is clean -> delete_grn_safe succeeds, removes save_grn & update_grn keys, preserves rack-change key!
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.delete_grn_safe(:'grn1'::uuid) AS del_clean_res \gset
SELECT pg_temp.dgd_assert(:'del_clean_res'::jsonb->>'success' = 'true', 'delete clean GRN DGD-G1: ' || :'del_clean_res');
RESET ROLE;

SELECT pg_temp.dgd_assert(
  NOT EXISTS (SELECT 1 FROM public.goodsreceived WHERE id = :'grn1'::uuid)
  AND NOT EXISTS (SELECT 1 FROM public.idempotency_keys WHERE idempotency_key IN ('dgd-grn-1', 'dgd-grn-edit-1'))
  AND EXISTS (SELECT 1 FROM public.idempotency_keys WHERE idempotency_key = 'dgd-rack-keep'),
  'WH-742: delete_grn_safe removes save_grn & update_grn idempotency keys and preserves rack-change key');

ROLLBACK;
