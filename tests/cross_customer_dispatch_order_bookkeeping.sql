-- WH-555, topic migration 00000000000268_cross_customer_dispatch_order_bookkeeping.sql:
-- A direct dispatch made for customer Y may take goods from a GRN of customer X (WH-537). When creating a
-- direct dispatch, create_dispatch_with_stock_check_internal consumes X's OPEN order (by gr.customer_id).
-- If X's order line is deleted on full consumption (ON DELETE SET NULL clears dispatch_trl.source_order_item_id)
-- or X has no OPEN order, deleting or editing down Y's direct dispatch must restore X's lot to X's order
-- (never Y's), and editing up / adding a line on Y's direct dispatch must consume from X's OPEN order.
-- Fictional data (98888894xx); runs only in migrations.sh's disposable, network-disabled database. All rows roll back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.ccod_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF NOT COALESCE(ok, false) THEN
    RAISE EXCEPTION 'cross_customer_dispatch_order_bookkeeping: %', label;
  END IF;
END $$;

CREATE FUNCTION pg_temp.ccod_refused(statement text) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
  answer jsonb;
BEGIN
  BEGIN
    EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN
    RETURN SQLSTATE = '42501';
  END;
  RETURN answer IS NOT NULL AND answer->>'success' = 'false'
    AND (answer->>'error_code' = '42501'
         OR answer->>'error' ~* '(access required|denied|unauthorized|not authorized|permission)');
END $$;

CREATE FUNCTION pg_temp.ccod_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  c jsonb;
  l jsonb;
  claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.ccod_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.ccod_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id)
  INTO claims
  FROM public.user_profiles p
  JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
  WHERE p.mobile = warehouse_security.normalize_phone(phone)
  ORDER BY r.created_at DESC
  LIMIT 1;
  RETURN claims;
END $$;

-- 1. Privilege assertions on patched helpers/RPCs.
SELECT pg_temp.ccod_assert(
  NOT has_function_privilege('authenticated', 'warehouse_security.restore_to_order(uuid,uuid,uuid,uuid,uuid,integer,uuid)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'warehouse_security.restore_to_order(uuid,uuid,uuid,uuid,uuid,integer,uuid)', 'EXECUTE'),
  'warehouse_security.restore_to_order is not directly executable by authenticated or anon'
);
SELECT pg_temp.ccod_assert(
  has_function_privilege('authenticated', 'public.delete_dispatch_with_order_cleanup(uuid,uuid)', 'EXECUTE')
  AND has_function_privilege('authenticated', 'public.update_dispatch_smart(uuid,jsonb,jsonb[])', 'EXECUTE'),
  'authenticated keeps EXECUTE on dispatch cleanup/update RPCs'
);

-- 2. Auth setup and fictional actors (98888894xx range).
INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'),
  ('demo_auth_enabled', 'false')
ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
  msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST';

SELECT warehouse_security.bootstrap_first_admin('9888889401', 'CCOD Admin') AS admin_user \gset
SELECT id AS admin_profile FROM public.user_profiles WHERE auth_user_id = :'admin_user'::uuid \gset
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
  (gen_random_uuid(), '919888889402', 'CCOD Staff', 'staff', true, 'approved'),
  (gen_random_uuid(), '919888889403', 'CCOD Account X', 'customer', true, 'approved'),
  (gen_random_uuid(), '919888889404', 'CCOD Account Y', 'customer', true, 'approved');
SELECT pg_temp.ccod_login('9888889401') AS admin_claims \gset
SELECT pg_temp.ccod_login('9888889402') AS staff_claims \gset
SELECT pg_temp.ccod_login('9888889403') AS x_claims \gset
SELECT pg_temp.ccod_login('9888889404') AS y_claims \gset

-- 3. Fixture:
--    Customer X: GRN CCODX1 with lot_x (50 bags) and lot_x2 (30 bags), OPEN order cart_x holding 20 of lot_x and 10 of lot_x2.
--    Customer Y: GRN CCODY1 with lot_y (40 bags), OPEN order cart_y holding 15 of lot_y.
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.ccod_assert(public.create_customer('CCOD Customer X', '9888889411')->>'success' = 'true', 'customer X');
SELECT pg_temp.ccod_assert(public.create_customer('CCOD Customer Y', '9888889412')->>'success' = 'true', 'customer Y');
SELECT pg_temp.ccod_assert(public.create_item('CCOD Potatoes', 'Bag')->>'success' = 'true', 'catalog item');
SELECT id AS cust_x FROM public.customers WHERE name = 'CCOD Customer X' \gset
SELECT id AS cust_y FROM public.customers WHERE name = 'CCOD Customer Y' \gset
SELECT id AS item_id FROM public.items WHERE name = 'CCOD Potatoes' \gset
SELECT pg_temp.ccod_assert(public.assign_customer_to_user('919888889403', :'cust_x'::uuid, 'WH-555 fixture')
  AND public.assign_customer_to_user('919888889404', :'cust_y'::uuid, 'WH-555 fixture'), 'customer logins assigned');

SELECT pg_temp.ccod_assert(public.save_grn(
  p_sender_name => 'Fixture Sender',
  p_supervisor_id => :'admin_profile'::uuid,
  p_supervisor_name => 'CCOD Admin',
  p_gr_no => 'CCODX1',
  p_date => '2026-04-01T12:00:00Z',
  p_customer_id => :'cust_x'::uuid,
  p_customer_name => 'CCOD Customer X',
  p_pricing_mode => 'MONTHLY',
  p_idempotency_key => 'wh555-grn-x',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_id', 'item_name', 'CCOD Potatoes', 'packaging', 'Bag', 'qty', 50, 'weight', 10, 'rack', 'RC1', 'package_mark', 'MCCX1'),
    jsonb_build_object('item_id', :'item_id', 'item_name', 'CCOD Potatoes', 'packaging', 'Bag', 'qty', 30, 'weight', 10, 'rack', 'RC2', 'package_mark', 'MCCX2')
  )
)->>'success' = 'true', 'receipt CCODX1');

SELECT pg_temp.ccod_assert(public.save_grn(
  p_sender_name => 'Fixture Sender',
  p_supervisor_id => :'admin_profile'::uuid,
  p_supervisor_name => 'CCOD Admin',
  p_gr_no => 'CCODY1',
  p_date => '2026-04-01T12:00:00Z',
  p_customer_id => :'cust_y'::uuid,
  p_customer_name => 'CCOD Customer Y',
  p_pricing_mode => 'MONTHLY',
  p_idempotency_key => 'wh555-grn-y',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_id', 'item_name', 'CCOD Potatoes', 'packaging', 'Bag', 'qty', 40, 'weight', 10, 'rack', 'RC3', 'package_mark', 'MCCY1')
  )
)->>'success' = 'true', 'receipt CCODY1');

SELECT id AS grn_x FROM public.goodsreceived WHERE gr_no = 'CCODX1' \gset
SELECT id AS grn_y FROM public.goodsreceived WHERE gr_no = 'CCODY1' \gset
SELECT id AS lot_x FROM public.goodsreceived_trl WHERE gr_id = :'grn_x'::uuid AND package_mark = 'MCCX1' \gset
SELECT id AS lot_x2 FROM public.goodsreceived_trl WHERE gr_id = :'grn_x'::uuid AND package_mark = 'MCCX2' \gset
SELECT id AS lot_y FROM public.goodsreceived_trl WHERE gr_id = :'grn_y'::uuid AND package_mark = 'MCCY1' \gset

SELECT public.get_or_create_cart(:'cust_x'::uuid) AS cart_x \gset
SELECT pg_temp.ccod_assert(public.add_item_to_order(:'cart_x'::uuid, :'lot_x'::uuid, 20)->>'success' = 'true', 'X orders 20 bags of lot_x');
SELECT pg_temp.ccod_assert(public.add_item_to_order(:'cart_x'::uuid, :'lot_x2'::uuid, 10)->>'success' = 'true', 'X orders 10 bags of lot_x2');
SELECT public.get_or_create_cart(:'cust_y'::uuid) AS cart_y \gset
SELECT pg_temp.ccod_assert(public.add_item_to_order(:'cart_y'::uuid, :'lot_y'::uuid, 15)->>'success' = 'true', 'Y orders 15 bags of lot_y');
RESET ROLE;

-- =============================================================================
-- Case 1: Full consumption -> ON DELETE SET NULL -> delete_dispatch_with_order_cleanup
-- =============================================================================
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.ccod_assert(warehouse_security.active_role() = 'staff', 'staff active for CCOD1');
SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object(
    'disp_no', 'CCOD1',
    'disp_date', '2026-05-02T12:00:00Z',
    'customer_id', :'cust_y',
    'customer_name', 'CCOD Customer Y',
    'supervisor_id', :'admin_profile',
    'supervisor_name', 'CCOD Admin'
  ),
  ARRAY[jsonb_build_object('gr_trl_id', :'lot_x', 'disp_qty', 20)],
  false,
  0,
  'wh555-ccod1'
) AS disp1_res \gset
RESET ROLE;

SELECT pg_temp.ccod_assert(:'disp1_res'::jsonb->>'success' = 'true', 'CCOD1 created: ' || :'disp1_res');
SELECT (:'disp1_res'::jsonb->>'dispatch_id')::uuid AS disp1_id \gset

SELECT pg_temp.ccod_assert(
  (SELECT count(*) = 0 FROM public.order_items WHERE order_id = :'cart_x'::uuid AND grn_items_id = :'lot_x'::uuid)
  AND (SELECT count(*) = 1 AND bool_and(source_order_item_id IS NULL AND cart_quantity_consumed = 20 AND source_type = 'direct' AND disp_qty = 20)
       FROM public.dispatch_trl WHERE disp_id = :'disp1_id'::uuid)
  AND (SELECT stock = 30 FROM public.goodsreceived_trl WHERE id = :'lot_x'::uuid),
  'Case 1 pre-delete: lot_x order_item deleted (ON DELETE SET NULL cleared source_order_item_id), cart_quantity_consumed = 20, stock = 30'
);

-- Refusals on delete_dispatch_with_order_cleanup (customer Y and staff).
SELECT set_config('request.jwt.claims', :'y_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.ccod_assert(
  pg_temp.ccod_refused(format('SELECT public.delete_dispatch_with_order_cleanup(%L::uuid, %L::uuid)', :'disp1_id', :'admin_profile')),
  'customer Y is refused delete_dispatch_with_order_cleanup'
);
RESET ROLE;
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.ccod_assert(
  pg_temp.ccod_refused(format('SELECT public.delete_dispatch_with_order_cleanup(%L::uuid, %L::uuid)', :'disp1_id', :'admin_profile')),
  'staff is refused delete_dispatch_with_order_cleanup'
);
RESET ROLE;
SELECT pg_temp.ccod_assert(
  (SELECT count(*) = 1 FROM public.dispatch WHERE id = :'disp1_id'::uuid AND deleted_at IS NULL),
  'CCOD1 stays intact after customer Y and staff delete refusals'
);

-- Admin deletes CCOD1.
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.delete_dispatch_with_order_cleanup(:'disp1_id'::uuid, :'admin_profile'::uuid) AS del1_res \gset
RESET ROLE;

SELECT pg_temp.ccod_assert(:'del1_res'::jsonb->>'success' = 'true', 'Case 1 delete CCOD1 succeeds: ' || :'del1_res');
SELECT pg_temp.ccod_assert(
  (SELECT count(*) = 1
      AND bool_and(requested_quantity = 20 AND fulfilled_quantity = 0 AND item_status = 'pending'
                   AND grns_customer_id = :'cust_x'::uuid AND grns_customer_name = 'CCOD Customer X')
   FROM public.order_items WHERE order_id = :'cart_x'::uuid AND grn_items_id = :'lot_x'::uuid)
  AND (SELECT stock = 50 FROM public.goodsreceived_trl WHERE id = :'lot_x'::uuid),
  'Case 1: lot_x (20) restored to cart_x with X''s GRN customer details and stock = 50'
);
SELECT pg_temp.ccod_assert(
  (SELECT count(*) = 0 FROM public.order_items WHERE order_id = :'cart_y'::uuid AND grn_items_id = :'lot_x'::uuid)
  AND (SELECT count(*) = 1 AND bool_and(grn_items_id = :'lot_y'::uuid AND requested_quantity = 15)
       FROM public.order_items WHERE order_id = :'cart_y'::uuid),
  'Case 1: cart_y has 0 rows for lot_x and keeps only lot_y = 15'
);
SELECT pg_temp.ccod_assert(
  (SELECT count(*) = 1
      AND bool_and(entry->>'dispatch_no' = 'CCOD1' AND (entry->>'total_quantity_restored')::int = 20)
   FROM public.order_revisions
   WHERE order_id = :'cart_x'::uuid AND action = 'dispatch_deleted' AND entry->>'dispatch_id' = :'disp1_id')
  AND (SELECT count(*) = 0
       FROM public.order_revisions
       WHERE order_id = :'cart_y'::uuid AND entry->>'dispatch_id' = :'disp1_id'),
  'Case 1: order_revisions records dispatch_deleted for CCOD1 on cart_x and 0 rows on cart_y'
);

-- Customer Y calling get_order_with_items(cart_y) sees no lot_x and no X GRN.
SELECT set_config('request.jwt.claims', :'y_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.ccod_assert(warehouse_security.active_role() = 'customer' AND warehouse_security.owns_customer(:'cust_y'::uuid), 'account Y active');
SELECT public.get_order_with_items(:'cart_y'::uuid) AS y_order1 \gset
RESET ROLE;

SELECT pg_temp.ccod_assert(
  :'y_order1'::jsonb->>'success' = 'true'
  AND jsonb_array_length(:'y_order1'::jsonb#>'{data,items}') = 1
  AND :'y_order1'::jsonb#>>'{data,items,0,grn_items_id}' = :'lot_y'
  AND :'y_order1'::jsonb#>>'{data,items,0,grns_customer_id}' = :'cust_y'
  AND NOT EXISTS (
    SELECT 1 FROM jsonb_array_elements(:'y_order1'::jsonb#>'{data,items}') AS it
    WHERE it->>'grn_items_id' = :'lot_x' OR it->>'grns_customer_id' = :'cust_x' OR it->>'grns_id' = :'grn_x'
  ),
  'Case 1: Y get_order_with_items(cart_y) sees no lot_x / no X GRN: ' || :'y_order1'
);

-- =============================================================================
-- Case 2: Full consumption -> update_dispatch_smart edit-down
-- =============================================================================
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object(
    'disp_no', 'CCOD2',
    'disp_date', '2026-05-02T12:00:00Z',
    'customer_id', :'cust_y',
    'customer_name', 'CCOD Customer Y',
    'supervisor_id', :'admin_profile',
    'supervisor_name', 'CCOD Admin'
  ),
  ARRAY[jsonb_build_object('gr_trl_id', :'lot_x', 'disp_qty', 20)],
  false,
  0,
  'wh555-ccod2'
) AS disp2_res \gset
RESET ROLE;

SELECT pg_temp.ccod_assert(:'disp2_res'::jsonb->>'success' = 'true', 'CCOD2 created: ' || :'disp2_res');
SELECT (:'disp2_res'::jsonb->>'dispatch_id')::uuid AS disp2_id \gset

SELECT pg_temp.ccod_assert(
  (SELECT count(*) = 0 FROM public.order_items WHERE order_id = :'cart_x'::uuid AND grn_items_id = :'lot_x'::uuid)
  AND (SELECT count(*) = 1 AND bool_and(source_order_item_id IS NULL AND cart_quantity_consumed = 20)
       FROM public.dispatch_trl WHERE disp_id = :'disp2_id'::uuid)
  AND (SELECT stock = 30 FROM public.goodsreceived_trl WHERE id = :'lot_x'::uuid),
  'Case 2 pre-edit: lot_x fully consumed (source_order_item_id IS NULL, cart_quantity_consumed = 20)'
);

-- Customer Y cannot call update_dispatch_smart.
SELECT set_config('request.jwt.claims', :'y_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.ccod_assert(
  pg_temp.ccod_refused(format(
    'SELECT public.update_dispatch_smart(%L::uuid, NULL, ARRAY[jsonb_build_object(''gr_trl_id'', %L, ''disp_qty'', 8)])',
    :'disp2_id', :'lot_x'
  )),
  'customer Y is refused update_dispatch_smart'
);
RESET ROLE;

-- Staff lowers lot_x on CCOD2 from 20 to 8 bags.
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.update_dispatch_smart(
  :'disp2_id'::uuid,
  NULL,
  ARRAY[jsonb_build_object('gr_trl_id', :'lot_x', 'disp_qty', 8)]
) AS edit_down_res \gset
RESET ROLE;

SELECT pg_temp.ccod_assert(:'edit_down_res'::jsonb->>'success' = 'true', 'Case 2 edit-down succeeds: ' || :'edit_down_res');
SELECT pg_temp.ccod_assert(
  (SELECT count(*) = 1 AND bool_and(requested_quantity = 12 AND grns_customer_id = :'cust_x'::uuid AND grns_customer_name = 'CCOD Customer X')
   FROM public.order_items WHERE order_id = :'cart_x'::uuid AND grn_items_id = :'lot_x'::uuid)
  AND (SELECT requested_quantity = 10 FROM public.order_items WHERE order_id = :'cart_x'::uuid AND grn_items_id = :'lot_x2'::uuid)
  AND (SELECT cart_quantity_consumed = 8 AND disp_qty = 8 FROM public.dispatch_trl WHERE disp_id = :'disp2_id'::uuid AND gr_trl_id = :'lot_x'::uuid)
  AND (SELECT stock = 42 FROM public.goodsreceived_trl WHERE id = :'lot_x'::uuid)
  AND (SELECT count(*) = 0 FROM public.order_items WHERE order_id = :'cart_y'::uuid AND grn_items_id = :'lot_x'::uuid)
  AND (SELECT count(*) = 1 AND bool_and(grn_items_id = :'lot_y'::uuid AND requested_quantity = 15) FROM public.order_items WHERE order_id = :'cart_y'::uuid),
  'Case 2: 12 bags of lot_x restored to cart_x, cart_quantity_consumed = 8, stock = 42, cart_y has 0 rows of lot_x'
);

-- =============================================================================
-- Case 3: update_dispatch_smart edit-up & add line on direct dispatch
-- =============================================================================
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.update_dispatch_smart(
  :'disp2_id'::uuid,
  NULL,
  ARRAY[
    jsonb_build_object('gr_trl_id', :'lot_x', 'disp_qty', 14),
    jsonb_build_object('gr_trl_id', :'lot_x2', 'disp_qty', 4)
  ]
) AS edit_up_add_res \gset
RESET ROLE;

SELECT pg_temp.ccod_assert(:'edit_up_add_res'::jsonb->>'success' = 'true', 'Case 3 edit-up & add succeeds: ' || :'edit_up_add_res');
SELECT pg_temp.ccod_assert(
  (SELECT requested_quantity = 6 FROM public.order_items WHERE order_id = :'cart_x'::uuid AND grn_items_id = :'lot_x'::uuid)
  AND (SELECT requested_quantity = 6 FROM public.order_items WHERE order_id = :'cart_x'::uuid AND grn_items_id = :'lot_x2'::uuid)
  AND (SELECT cart_quantity_consumed = 14 AND disp_qty = 14 FROM public.dispatch_trl WHERE disp_id = :'disp2_id'::uuid AND gr_trl_id = :'lot_x'::uuid)
  AND (SELECT cart_quantity_consumed = 4 AND disp_qty = 4 FROM public.dispatch_trl WHERE disp_id = :'disp2_id'::uuid AND gr_trl_id = :'lot_x2'::uuid)
  AND (SELECT stock = 36 FROM public.goodsreceived_trl WHERE id = :'lot_x'::uuid)
  AND (SELECT stock = 26 FROM public.goodsreceived_trl WHERE id = :'lot_x2'::uuid)
  AND (SELECT count(*) = 1 AND bool_and(grn_items_id = :'lot_y'::uuid AND requested_quantity = 15) FROM public.order_items WHERE order_id = :'cart_y'::uuid),
  'Case 3: cart_x drops lot_x 12->6 and lot_x2 10->6; dispatch_trl consumed is 14 and 4; cart_y untouched'
);

-- =============================================================================
-- Case 4: No OPEN order for X when Y's dispatch is deleted -> new OPEN order created for X, never Y
-- =============================================================================
-- Remove X's order (cascades its order_items and sets dispatch_trl.source_order_item_id = NULL via ON DELETE SET NULL,
-- leaving X with no orders row under one_cart_per_customer while cart_y stays OPEN).
DELETE FROM public.orders WHERE id = :'cart_x'::uuid;
SELECT pg_temp.ccod_assert(
  (SELECT count(*) = 0 FROM public.orders WHERE customer_id = :'cust_x'::uuid)
  AND (SELECT count(*) = 2 AND bool_and(source_order_item_id IS NULL) FROM public.dispatch_trl WHERE disp_id = :'disp2_id'::uuid)
  AND (SELECT status = 'OPEN' AND deleted_at IS NULL FROM public.orders WHERE id = :'cart_y'::uuid),
  'Case 4 pre-delete: X has no order, CCOD2 source_order_item_id cleared, cart_y stays OPEN'
);

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.delete_dispatch_with_order_cleanup(:'disp2_id'::uuid, :'admin_profile'::uuid) AS del2_res \gset
RESET ROLE;

SELECT pg_temp.ccod_assert(:'del2_res'::jsonb->>'success' = 'true', 'Case 4 delete CCOD2 succeeds: ' || :'del2_res');
SELECT COALESCE((SELECT o.id FROM public.orders o WHERE o.customer_id = :'cust_x'::uuid), '00000000-0000-0000-0000-000000000000'::uuid) AS cart_x_new \gset
SELECT pg_temp.ccod_assert(
  :'cart_x_new'::uuid <> '00000000-0000-0000-0000-000000000000'::uuid
  AND :'cart_x_new'::uuid <> :'cart_x'::uuid
  AND (SELECT status = 'OPEN' AND deleted_at IS NULL AND customer_id = :'cust_x'::uuid FROM public.orders WHERE id = :'cart_x_new'::uuid)
  AND (SELECT requested_quantity = 14 AND grns_customer_id = :'cust_x'::uuid AND grns_customer_name = 'CCOD Customer X'
       FROM public.order_items WHERE order_id = :'cart_x_new'::uuid AND grn_items_id = :'lot_x'::uuid)
  AND (SELECT requested_quantity = 4 AND grns_customer_id = :'cust_x'::uuid AND grns_customer_name = 'CCOD Customer X'
       FROM public.order_items WHERE order_id = :'cart_x_new'::uuid AND grn_items_id = :'lot_x2'::uuid)
  AND (SELECT stock = 50 FROM public.goodsreceived_trl WHERE id = :'lot_x'::uuid)
  AND (SELECT stock = 30 FROM public.goodsreceived_trl WHERE id = :'lot_x2'::uuid),
  'Case 4: new OPEN order created for cust_x holding lot_x (14) and lot_x2 (4)'
);
SELECT pg_temp.ccod_assert(
  (SELECT count(*) = 0
   FROM public.order_items oi
   JOIN public.orders o ON o.id = oi.order_id
   WHERE o.customer_id = :'cust_y'::uuid AND oi.grn_items_id IN (:'lot_x'::uuid, :'lot_x2'::uuid))
  AND (SELECT count(*) = 1 AND bool_and(grn_items_id = :'lot_y'::uuid AND requested_quantity = 15)
       FROM public.order_items WHERE order_id = :'cart_y'::uuid),
  'Case 4: cart_y and every order of cust_y hold 0 rows of lot_x / lot_x2'
);

-- =============================================================================
-- Case 5: Defense-in-depth on warehouse_security.restore_to_order
-- =============================================================================
SELECT COALESCE(warehouse_security.restore_to_order(
  :'disp1_id'::uuid,
  :'cart_y'::uuid,
  NULL::uuid,
  :'cust_y'::uuid,
  :'lot_x'::uuid,
  2,
  :'admin_profile'::uuid
), '00000000-0000-0000-0000-000000000000'::uuid) AS direct_restore_cart \gset

SELECT pg_temp.ccod_assert(
  :'direct_restore_cart'::uuid = :'cart_x_new'::uuid
  AND :'direct_restore_cart'::uuid <> :'cart_y'::uuid
  AND (SELECT requested_quantity = 16 FROM public.order_items WHERE order_id = :'cart_x_new'::uuid AND grn_items_id = :'lot_x'::uuid)
  AND (SELECT count(*) = 1 AND bool_and(grn_items_id = :'lot_y'::uuid AND requested_quantity = 15)
       FROM public.order_items WHERE order_id = :'cart_y'::uuid),
  'Case 5: restore_to_order ignores p_customer_id = cust_y and p_source_order_id = cart_y, returns cart_x_new, adds 2 to X (14->16), leaves cart_y untouched'
);

ROLLBACK;
\echo 'cross_customer_dispatch_order_bookkeeping checks passed.'
