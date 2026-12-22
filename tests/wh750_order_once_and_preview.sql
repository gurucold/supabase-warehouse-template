-- WH-750 (migration 309):
--   1. Multi-line dispatch from an OPEN order (3 lines) writes at most 1 audit_log UPDATE on orders,
--      reduces all order_items quantities & stock accurately, and records order_revisions with grn_item_id.
--   2. Direct dispatch touching lots from two customers' open orders reduces both accurately
--      (partial fulfillment on one, full fulfillment on the other).
--   3. preview_create_dispatch / preview_update_dispatch fast-path:
--      - no lot on an open order -> {success: true, preview: true, order_effects: []}
--      - lot on an open order -> exact non-empty order_effects
-- Fictional data; runs only in migrations.sh's disposable database. All rows roll back.
\set ON_ERROR_STOP on
BEGIN;
UPDATE warehouse_security.document_numbering SET "check" = false WHERE document_type <> 'invoice';

CREATE FUNCTION pg_temp.owo_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'wh750_order_once_and_preview: %', label; END IF; END $$;

CREATE FUNCTION pg_temp.owo_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.owo_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.owo_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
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

SELECT warehouse_security.bootstrap_first_admin('9875000001', 'OWO Admin') AS admin_user \gset
SELECT id AS admin_profile FROM public.user_profiles WHERE auth_user_id = :'admin_user'::uuid \gset
SELECT pg_temp.owo_login('9875000001') AS admin_claims \gset

INSERT INTO public.customers(name, mobile) VALUES ('OWO Customer One', '9875000011') RETURNING id AS cust1 \gset
INSERT INTO public.customers(name, mobile) VALUES ('OWO Customer Two', '9875000012') RETURNING id AS cust2 \gset
INSERT INTO public.items(name, packaging) VALUES ('OWO Item A', 'Box') RETURNING id AS item_a \gset
INSERT INTO public.items(name, packaging) VALUES ('OWO Item B', 'Box') RETURNING id AS item_b \gset
INSERT INTO public.items(name, packaging) VALUES ('OWO Item C', 'Box') RETURNING id AS item_c \gset

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
-- 3 lots for cust1 + 1 free lot (not on any order) for fast-path preview
SELECT public.save_grn(
  p_sender_name => 'OWO Sender', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'OWO Admin',
  p_gr_no => 'OWO-G1', p_date => '2026-05-01T10:00:00Z'::timestamptz,
  p_customer_id => :'cust1'::uuid, p_customer_name => 'OWO Customer One', p_pricing_mode => 'ONE_TIME',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_a', 'item_name', 'OWO Item A', 'packaging', 'Box', 'qty', 50, 'weight', 20, 'rack', 'OW1', 'package_mark', 'M1'),
    jsonb_build_object('item_id', :'item_b', 'item_name', 'OWO Item B', 'packaging', 'Box', 'qty', 50, 'weight', 20, 'rack', 'OW2', 'package_mark', 'M2'),
    jsonb_build_object('item_id', :'item_c', 'item_name', 'OWO Item C', 'packaging', 'Box', 'qty', 50, 'weight', 20, 'rack', 'OW3', 'package_mark', 'M3')),
  p_idempotency_key => 'owo-g1') AS grn1_res \gset
SELECT pg_temp.owo_assert(:'grn1_res'::jsonb->>'success' = 'true', 'save GRN OWO-G1: ' || :'grn1_res');
SELECT public.save_grn(
  p_sender_name => 'OWO Sender', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'OWO Admin',
  p_gr_no => 'OWO-G2', p_date => '2026-05-01T10:00:00Z'::timestamptz,
  p_customer_id => :'cust2'::uuid, p_customer_name => 'OWO Customer Two', p_pricing_mode => 'ONE_TIME',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_a', 'item_name', 'OWO Item A', 'packaging', 'Box', 'qty', 40, 'weight', 20, 'rack', 'OW4', 'package_mark', 'M4'),
    jsonb_build_object('item_id', :'item_b', 'item_name', 'OWO Item B', 'packaging', 'Box', 'qty', 40, 'weight', 20, 'rack', 'OW5', 'package_mark', 'M5')),
  p_idempotency_key => 'owo-g2') AS grn2_res \gset
SELECT pg_temp.owo_assert(:'grn2_res'::jsonb->>'success' = 'true', 'save GRN OWO-G2: ' || :'grn2_res');
RESET ROLE;

SELECT id AS grn1 FROM public.goodsreceived WHERE gr_no = 'OWO-G1' \gset
SELECT id AS grn2 FROM public.goodsreceived WHERE gr_no = 'OWO-G2' \gset
SELECT id AS lot1a FROM public.goodsreceived_trl WHERE gr_id = :'grn1'::uuid AND item_name = 'OWO Item A' \gset
SELECT id AS lot1b FROM public.goodsreceived_trl WHERE gr_id = :'grn1'::uuid AND item_name = 'OWO Item B' \gset
SELECT id AS lot1c FROM public.goodsreceived_trl WHERE gr_id = :'grn1'::uuid AND item_name = 'OWO Item C' \gset
SELECT id AS lot2a FROM public.goodsreceived_trl WHERE gr_id = :'grn2'::uuid AND item_name = 'OWO Item A' \gset
SELECT id AS lot2free FROM public.goodsreceived_trl WHERE gr_id = :'grn2'::uuid AND item_name = 'OWO Item B' \gset

-- ===========================================================================
-- Case 1: 3-line order + 3-line dispatch -> at most 1 audit_log UPDATE on orders
-- ===========================================================================
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_or_create_cart(:'cust1'::uuid) AS ord1 \gset
SELECT pg_temp.owo_assert(public.add_item_to_order(:'ord1'::uuid, :'lot1a'::uuid, 20)->>'success' = 'true', 'add lot1a=20');
SELECT pg_temp.owo_assert(public.add_item_to_order(:'ord1'::uuid, :'lot1b'::uuid, 20)->>'success' = 'true', 'add lot1b=20');
SELECT pg_temp.owo_assert(public.add_item_to_order(:'ord1'::uuid, :'lot1c'::uuid, 20)->>'success' = 'true', 'add lot1c=20');
RESET ROLE;

-- Snapshot existing audit_log ids (id is uuid)
CREATE TEMP TABLE seen_audit(id uuid PRIMARY KEY);
INSERT INTO pg_temp.seen_audit SELECT id FROM public.audit_log WHERE table_name = 'orders';

-- Dispatch all 3 lines partially (10 each) from ord1 -> order stays OPEN, so only updated_at/updated_by change -> 0 audit UPDATEs!
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object('disp_no', 'OWO-D1', 'disp_date', '2026-05-02', 'customer_id', :'cust1', 'customer_name', 'OWO Customer One',
    'supervisor_id', :'admin_profile', 'supervisor_name', 'OWO Admin', 'source_order_id', :'ord1'),
  ARRAY[
    jsonb_build_object('gr_trl_id', :'lot1a', 'disp_qty', 10),
    jsonb_build_object('gr_trl_id', :'lot1b', 'disp_qty', 10),
    jsonb_build_object('gr_trl_id', :'lot1c', 'disp_qty', 10)],
  0, 'owo-d1') AS d1_res \gset
RESET ROLE;

SELECT pg_temp.owo_assert(:'d1_res'::jsonb->>'success' = 'true', 'dispatch OWO-D1 (3 lines): ' || :'d1_res');
SELECT pg_temp.owo_assert(
  (SELECT count(*) <= 1 FROM public.audit_log a WHERE NOT EXISTS (SELECT 1 FROM pg_temp.seen_audit s WHERE s.id = a.id) AND a.table_name = 'orders' AND a.action = 'UPDATE' AND a.new_data->>'id' = :'ord1'),
  'WH-750 M18: 3-line dispatch writes at most 1 audit_log UPDATE on orders (not 2 per line)');
SELECT pg_temp.owo_assert(
  (SELECT bool_and(requested_quantity = 10) AND count(*) = 3 FROM public.order_items WHERE order_id = :'ord1'::uuid)
  AND (SELECT bool_and(stock = 40) FROM public.goodsreceived_trl WHERE gr_id = :'grn1'::uuid),
  'WH-750: 3-line dispatch reduces all 3 order_items to 10 and all 3 lot stocks to 40');
SELECT pg_temp.owo_assert(
  (SELECT count(*) >= 3 FROM public.order_revisions r WHERE r.order_id = :'ord1'::uuid
    AND r.action = 'auto_quantity_reduction' AND r.entry ? 'grn_item_id'),
  'WH-750/WH-729: order_revisions carry grn_item_id for all 3 reduced lines');

-- ===========================================================================
-- Case 2: Direct dispatch touching lots from two customers' open orders
--         (partial fulfillment on ord1, full fulfillment on ord2)
-- ===========================================================================
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_or_create_cart(:'cust2'::uuid) AS ord2 \gset
SELECT pg_temp.owo_assert(public.add_item_to_order(:'ord2'::uuid, :'lot2a'::uuid, 15)->>'success' = 'true', 'add lot2a=15 to ord2');
RESET ROLE;

TRUNCATE pg_temp.seen_audit;
INSERT INTO pg_temp.seen_audit SELECT id FROM public.audit_log WHERE table_name = 'orders';

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object('disp_no', 'OWO-D2', 'disp_date', '2026-05-03', 'customer_id', :'cust2', 'customer_name', 'OWO Customer Two',
    'supervisor_id', :'admin_profile', 'supervisor_name', 'OWO Admin'),
  ARRAY[
    jsonb_build_object('gr_trl_id', :'lot1a', 'disp_qty', 4),
    jsonb_build_object('gr_trl_id', :'lot2a', 'disp_qty', 15)],
  0, 'owo-d2') AS d2_res \gset
RESET ROLE;

SELECT pg_temp.owo_assert(:'d2_res'::jsonb->>'success' = 'true', 'direct dispatch OWO-D2: ' || :'d2_res');
SELECT pg_temp.owo_assert(
  (SELECT requested_quantity = 6 FROM public.order_items WHERE order_id = :'ord1'::uuid AND grn_items_id = :'lot1a'::uuid)
  AND (SELECT status = 'OPEN' FROM public.orders WHERE id = :'ord1'::uuid)
  AND NOT EXISTS (SELECT 1 FROM public.order_items WHERE order_id = :'ord2'::uuid AND grn_items_id = :'lot2a'::uuid)
  AND (SELECT stock = 36 FROM public.goodsreceived_trl WHERE id = :'lot1a'::uuid)
  AND (SELECT stock = 25 FROM public.goodsreceived_trl WHERE id = :'lot2a'::uuid),
  'WH-750: direct dispatch across two customers orders: ' || (
    SELECT jsonb_build_object(
      'ord1_qty', (SELECT requested_quantity FROM public.order_items WHERE order_id = :'ord1'::uuid AND grn_items_id = :'lot1a'::uuid),
      'ord1_status', (SELECT status FROM public.orders WHERE id = :'ord1'::uuid),
      'ord2_qty', (SELECT requested_quantity FROM public.order_items WHERE order_id = :'ord2'::uuid AND grn_items_id = :'lot2a'::uuid),
      'ord2_status', (SELECT status FROM public.orders WHERE id = :'ord2'::uuid),
      'lot1a_stock', (SELECT stock FROM public.goodsreceived_trl WHERE id = :'lot1a'::uuid),
      'lot2a_stock', (SELECT stock FROM public.goodsreceived_trl WHERE id = :'lot2a'::uuid)
    )::text));
SELECT pg_temp.owo_assert(
  (SELECT count(*) <= 1 FROM public.audit_log a WHERE NOT EXISTS (SELECT 1 FROM pg_temp.seen_audit s WHERE s.id = a.id) AND a.table_name = 'orders' AND a.action = 'UPDATE' AND a.new_data->>'id' = :'ord2'),
  'WH-750 M18: fulfilling ord2 writes at most 1 audit_log UPDATE on ord2');

-- ===========================================================================
-- Case 3: preview_create_dispatch & preview_update_dispatch fast-path
-- ===========================================================================
-- Create a dispatch on the FREE lot (lot2free, not on any open order)
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object('disp_no', 'OWO-DFREE', 'disp_date', '2026-05-04', 'customer_id', :'cust2', 'customer_name', 'OWO Customer Two',
    'supervisor_id', :'admin_profile', 'supervisor_name', 'OWO Admin'),
  ARRAY[jsonb_build_object('gr_trl_id', :'lot2free', 'disp_qty', 5)],
  0, 'owo-dfree') AS dfree_res \gset

SELECT public.preview_create_dispatch(
  jsonb_build_object('disp_no', 'OWO-PFREE', 'disp_date', '2026-05-04', 'customer_id', :'cust2', 'customer_name', 'OWO Customer Two',
    'supervisor_id', :'admin_profile', 'supervisor_name', 'OWO Admin'),
  ARRAY[jsonb_build_object('gr_trl_id', :'lot2free', 'disp_qty', 5)]) AS prev_create_free \gset

SELECT public.preview_update_dispatch(
  (:'dfree_res'::jsonb->>'dispatch_id')::uuid,
  jsonb_build_object('disp_no', 'OWO-DFREE', 'disp_date', '2026-05-04', 'customer_id', :'cust2', 'customer_name', 'OWO Customer Two',
    'supervisor_id', :'admin_profile', 'supervisor_name', 'OWO Admin'),
  ARRAY[jsonb_build_object('gr_trl_id', :'lot2free', 'disp_qty', 7)]) AS prev_upd_free \gset

SELECT public.preview_create_dispatch(
  jsonb_build_object('disp_no', 'OWO-PORD', 'disp_date', '2026-05-04', 'customer_id', :'cust1', 'customer_name', 'OWO Customer One',
    'supervisor_id', :'admin_profile', 'supervisor_name', 'OWO Admin'),
  ARRAY[jsonb_build_object('gr_trl_id', :'lot1b', 'disp_qty', 3)]) AS prev_create_ord \gset
RESET ROLE;

SELECT pg_temp.owo_assert(
  (:'prev_create_free'::jsonb->>'success') = 'true'
  AND (:'prev_create_free'::jsonb->>'preview') = 'true'
  AND (:'prev_create_free'::jsonb->'order_effects') = '[]'::jsonb,
  'WH-750 L4: preview_create_dispatch fast-path returns {success:true, preview:true, order_effects:[]}: ' || :'prev_create_free');

SELECT pg_temp.owo_assert(
  (:'prev_upd_free'::jsonb->>'success') = 'true'
  AND (:'prev_upd_free'::jsonb->>'preview') = 'true'
  AND (:'prev_upd_free'::jsonb->'order_effects') = '[]'::jsonb,
  'WH-750 L4: preview_update_dispatch fast-path returns {success:true, preview:true, order_effects:[]}: ' || :'prev_upd_free');

SELECT pg_temp.owo_assert(
  (:'prev_create_ord'::jsonb->>'success') = 'true'
  AND (:'prev_create_ord'::jsonb->>'preview') = 'true'
  AND jsonb_array_length(:'prev_create_ord'::jsonb->'order_effects') = 1
  AND (:'prev_create_ord'::jsonb#>>'{order_effects,0,order_id}') = :'ord1',
  'WH-750 L4: preview_create_dispatch on lot with open order returns exact order_effects: ' || :'prev_create_ord');

ROLLBACK;
