-- WH-549, topic migration "dispatch_trl hides order columns from direct reads":
-- A direct dispatch of customer X's lot made for customer Y consumes X's open order and records
-- source_order_item_id and cart_quantity_consumed on Y's dispatch_trl row. Because authenticated
-- previously held table-wide SELECT on public.dispatch_trl, Y's customer account could read those two
-- columns directly and learn X's open order line and consumed quantity.
-- Replacing table-wide SELECT with column-level SELECT (id, gr_id, gr_trl_id, disp_id, disp_qty, source_type)
-- blocks direct authenticated reads of source_order_item_id, cart_quantity_consumed and SELECT *, while
-- keeping allowed-column reads, count(*), staff RPCs (get_dispatch_details) and order bookkeeping
-- cleanup (delete_dispatch_with_order_cleanup) working as before.
-- Fictional data (98888893xx); runs only in migrations.sh's disposable, network-disabled database. All rows roll back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.doh_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF NOT COALESCE(ok, false) THEN
    RAISE EXCEPTION 'dispatch_trl hide order columns: %', label;
  END IF;
END $$;

CREATE FUNCTION pg_temp.doh_refusal(statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE statement;
  EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_array(SQLSTATE, SQLERRM);
  END;
  RETURN NULL;
END $$;

CREATE FUNCTION pg_temp.doh_rows(statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  answer jsonb;
BEGIN
  EXECUTE format('SELECT COALESCE(jsonb_agg(to_jsonb(r)), ''[]''::jsonb) FROM (%s) r', statement) INTO answer;
  RETURN answer;
END $$;

CREATE FUNCTION pg_temp.doh_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  c jsonb;
  l jsonb;
  claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.doh_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.doh_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id)
  INTO claims
  FROM public.user_profiles p
  JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
  WHERE p.mobile = warehouse_security.normalize_phone(phone)
  ORDER BY r.created_at DESC
  LIMIT 1;
  RETURN claims;
END $$;

-- 1. Privilege assertions on public.dispatch_trl.
SELECT pg_temp.doh_assert(
  NOT has_table_privilege('authenticated', 'public.dispatch_trl', 'SELECT'),
  'authenticated must not have table-wide SELECT on public.dispatch_trl'
);
SELECT pg_temp.doh_assert(
  NOT has_column_privilege('authenticated', 'public.dispatch_trl', 'source_order_item_id', 'SELECT'),
  'authenticated must not have SELECT on source_order_item_id'
);
SELECT pg_temp.doh_assert(
  NOT has_column_privilege('authenticated', 'public.dispatch_trl', 'cart_quantity_consumed', 'SELECT'),
  'authenticated must not have SELECT on cart_quantity_consumed'
);
SELECT pg_temp.doh_assert(
  (SELECT string_agg(attname, ',' ORDER BY attname COLLATE "C")
   FROM pg_attribute
   WHERE attrelid = 'public.dispatch_trl'::regclass
     AND attnum > 0
     AND NOT attisdropped
     AND has_column_privilege('authenticated', 'public.dispatch_trl', attname, 'SELECT'))
    = 'disp_id,disp_qty,gr_id,gr_trl_id,id,source_type',
  'authenticated selectable columns on public.dispatch_trl must equal disp_id,disp_qty,gr_id,gr_trl_id,id,source_type'
);
SELECT pg_temp.doh_assert(
  NOT has_any_column_privilege('anon', 'public.dispatch_trl', 'SELECT'),
  'anon must not have SELECT on any column of public.dispatch_trl'
);
SELECT pg_temp.doh_assert(
  has_table_privilege('service_role', 'public.dispatch_trl', 'SELECT'),
  'service_role must keep table-wide SELECT on public.dispatch_trl'
);

-- 2. Auth setup and fictional actors (98888893xx range).
INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'),
  ('demo_auth_enabled', 'false')
ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
  msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST';

SELECT warehouse_security.bootstrap_first_admin('9888889301', 'Dispatch Order Hide Admin') AS admin_user \gset
SELECT id AS admin_profile FROM public.user_profiles WHERE auth_user_id = :'admin_user'::uuid \gset
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
  (gen_random_uuid(), '919888889302', 'Dispatch Order Hide Staff', 'staff', true, 'approved'),
  (gen_random_uuid(), '919888889303', 'Dispatch Order Hide Account X', 'customer', true, 'approved'),
  (gen_random_uuid(), '919888889304', 'Dispatch Order Hide Account Y', 'customer', true, 'approved');
SELECT pg_temp.doh_login('9888889301') AS admin_claims \gset
SELECT pg_temp.doh_login('9888889302') AS staff_claims \gset
SELECT pg_temp.doh_login('9888889303') AS x_claims \gset
SELECT pg_temp.doh_login('9888889304') AS y_claims \gset

-- 3. Fixture: customer X (GRN with 50 bags + open order for 20 bags of that lot), customer Y.
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.doh_assert(public.create_customer('Dispatch Order Owner X', '9888889311')->>'success' = 'true', 'customer X');
SELECT pg_temp.doh_assert(public.create_customer('Dispatch Order Receiver Y', '9888889312')->>'success' = 'true', 'customer Y');
SELECT pg_temp.doh_assert(public.create_item('Dispatch Order Potatoes', 'Bag')->>'success' = 'true', 'catalog item');
SELECT id AS cust_x FROM public.customers WHERE name = 'Dispatch Order Owner X' \gset
SELECT id AS cust_y FROM public.customers WHERE name = 'Dispatch Order Receiver Y' \gset
SELECT id AS item_id FROM public.items WHERE name = 'Dispatch Order Potatoes' \gset
SELECT pg_temp.doh_assert(public.assign_customer_to_user('919888889303', :'cust_x'::uuid, 'WH-549 fixture')
  AND public.assign_customer_to_user('919888889304', :'cust_y'::uuid, 'WH-549 fixture'), 'customer logins assigned');

SELECT pg_temp.doh_assert(public.save_grn(
  p_sender_name => 'Fixture Sender',
  p_supervisor_id => :'admin_profile'::uuid,
  p_supervisor_name => 'Dispatch Order Hide Admin',
  p_gr_no => 'DOH1',
  p_date => '2026-04-01T12:00:00Z',
  p_customer_id => :'cust_x'::uuid,
  p_customer_name => 'Dispatch Order Owner X',
  p_pricing_mode => 'MONTHLY',
  p_idempotency_key => 'wh549-grn-x',
  p_items => jsonb_build_array(jsonb_build_object(
    'item_id', :'item_id',
    'item_name', 'Dispatch Order Potatoes',
    'packaging', 'Bag',
    'qty', 50,
    'weight', 10,
    'rack', 'RD1',
    'package_mark', 'MDOH1'
  ))
)->>'success' = 'true', 'receipt DOH1');
SELECT id AS grn_x FROM public.goodsreceived WHERE gr_no = 'DOH1' \gset
SELECT id AS lot_x FROM public.goodsreceived_trl WHERE gr_id = :'grn_x'::uuid \gset

SELECT public.get_or_create_cart(:'cust_x'::uuid) AS cart_x \gset
SELECT pg_temp.doh_assert(public.add_item_to_order(:'cart_x'::uuid, :'lot_x'::uuid, 20)->>'success' = 'true', 'X orders 20 bags');
SELECT id AS order_item_x FROM public.order_items WHERE order_id = :'cart_x'::uuid AND grn_items_id = :'lot_x'::uuid \gset
RESET ROLE;

-- 4. Staff creates a direct dispatch made for Y taking 10 bags of X's lot via the real RPC.
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.doh_assert(warehouse_security.active_role() = 'staff', 'actual staff role');
SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object(
    'disp_no', 'DOHD1',
    'disp_date', '2026-05-02T12:00:00Z',
    'customer_id', :'cust_y',
    'customer_name', 'Dispatch Order Receiver Y',
    'supervisor_id', :'admin_profile',
    'supervisor_name', 'Dispatch Order Hide Admin'
  ),
  ARRAY[jsonb_build_object('gr_trl_id', :'lot_x', 'disp_qty', 10)],
  false,
  0,
  'wh549-direct-y'
) AS disp_res \gset
RESET ROLE;

SELECT pg_temp.doh_assert(:'disp_res'::jsonb->>'success' = 'true', 'direct dispatch for Y created: ' || :'disp_res');
SELECT (:'disp_res'::jsonb->>'dispatch_id')::uuid AS disp_id \gset

-- As superuser: bookkeeping actually wrote X's order item id and consumed quantity onto Y's dispatch_trl row.
SELECT pg_temp.doh_assert(
  (SELECT count(*) = 1
     AND bool_and(source_order_item_id = :'order_item_x'::uuid
       AND source_order_item_id IS NOT NULL
       AND cart_quantity_consumed = 10
       AND source_type = 'direct'
       AND disp_qty = 10)
   FROM public.dispatch_trl WHERE disp_id = :'disp_id'::uuid)
  AND (SELECT requested_quantity = 10 FROM public.order_items WHERE id = :'order_item_x'::uuid)
  AND (SELECT stock = 40 FROM public.goodsreceived_trl WHERE id = :'lot_x'::uuid),
  'superuser sees source_order_item_id and cart_quantity_consumed = 10 written on Y''s dispatch_trl row, X''s order reduced to 10, stock = 40'
);

-- 5. Customer account Y: allowed columns and count(*) succeed; SELECT * and the two order columns fail with 42501.
SELECT set_config('request.jwt.claims', :'y_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.doh_assert(warehouse_security.active_role() = 'customer' AND warehouse_security.owns_customer(:'cust_y'::uuid), 'account Y active');
SELECT pg_temp.doh_rows(format(
  'SELECT id, gr_id, gr_trl_id, disp_id, disp_qty, source_type FROM public.dispatch_trl WHERE disp_id = %L::uuid',
  :'disp_id'
)) AS y_rows \gset
SELECT count(*) AS y_count FROM public.dispatch_trl WHERE disp_id = :'disp_id'::uuid \gset
SELECT pg_temp.doh_assert(
  jsonb_array_length(:'y_rows'::jsonb) = 1
  AND (:'y_rows'::jsonb#>>'{0,disp_qty}')::int = 10
  AND :'y_rows'::jsonb#>>'{0,source_type}' = 'direct'
  AND :'y_rows'::jsonb#>>'{0,gr_id}' = :'grn_x'
  AND :'y_rows'::jsonb#>>'{0,gr_trl_id}' = :'lot_x'
  AND :'y_rows'::jsonb#>>'{0,disp_id}' = :'disp_id'
  AND :y_count = 1,
  'account Y reads allowed columns and count(*) = 1: ' || :'y_rows'
);
SELECT pg_temp.doh_assert(
  pg_temp.doh_refusal(format('SELECT * FROM public.dispatch_trl WHERE disp_id = %L::uuid', :'disp_id'))->>0 = '42501',
  'account Y is refused SELECT * FROM public.dispatch_trl with 42501'
);
SELECT pg_temp.doh_assert(
  pg_temp.doh_refusal('SELECT source_order_item_id FROM public.dispatch_trl')->>0 = '42501',
  'account Y is refused SELECT source_order_item_id FROM public.dispatch_trl with 42501'
);
SELECT pg_temp.doh_assert(
  pg_temp.doh_refusal('SELECT cart_quantity_consumed FROM public.dispatch_trl')->>0 = '42501',
  'account Y is refused SELECT cart_quantity_consumed FROM public.dispatch_trl with 42501'
);
RESET ROLE;

-- 6. Customer account X: allowed-column SELECT sees 0 rows of Y's dispatch (RLS), and the two order columns fail with 42501.
SELECT set_config('request.jwt.claims', :'x_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.doh_assert(warehouse_security.active_role() = 'customer' AND warehouse_security.owns_customer(:'cust_x'::uuid), 'account X active');
SELECT pg_temp.doh_rows(format(
  'SELECT id, gr_id, gr_trl_id, disp_id, disp_qty, source_type FROM public.dispatch_trl WHERE disp_id = %L::uuid',
  :'disp_id'
)) AS x_rows \gset
SELECT count(*) AS x_count FROM public.dispatch_trl WHERE disp_id = :'disp_id'::uuid \gset
SELECT pg_temp.doh_assert(
  :'x_rows'::jsonb = '[]'::jsonb AND :x_count = 0,
  'account X sees 0 rows of Y''s dispatch via RLS'
);
SELECT pg_temp.doh_assert(
  pg_temp.doh_refusal('SELECT source_order_item_id FROM public.dispatch_trl')->>0 = '42501',
  'account X is refused SELECT source_order_item_id FROM public.dispatch_trl with 42501'
);
SELECT pg_temp.doh_assert(
  pg_temp.doh_refusal('SELECT cart_quantity_consumed FROM public.dispatch_trl')->>0 = '42501',
  'account X is refused SELECT cart_quantity_consumed FROM public.dispatch_trl with 42501'
);
RESET ROLE;

-- 7. Staff: direct SELECT of the two order columns (and SELECT *) fail with 42501; allowed-column SELECT and get_dispatch_details succeed.
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.doh_assert(warehouse_security.active_role() = 'staff', 'staff active');
SELECT pg_temp.doh_assert(
  pg_temp.doh_refusal('SELECT source_order_item_id FROM public.dispatch_trl')->>0 = '42501',
  'staff is refused SELECT source_order_item_id FROM public.dispatch_trl with 42501'
);
SELECT pg_temp.doh_assert(
  pg_temp.doh_refusal('SELECT cart_quantity_consumed FROM public.dispatch_trl')->>0 = '42501',
  'staff is refused SELECT cart_quantity_consumed FROM public.dispatch_trl with 42501'
);
SELECT pg_temp.doh_assert(
  pg_temp.doh_refusal(format('SELECT * FROM public.dispatch_trl WHERE disp_id = %L::uuid', :'disp_id'))->>0 = '42501',
  'staff is refused SELECT * FROM public.dispatch_trl with 42501'
);
SELECT pg_temp.doh_rows(format(
  'SELECT id, gr_id, gr_trl_id, disp_id, disp_qty, source_type FROM public.dispatch_trl WHERE disp_id = %L::uuid',
  :'disp_id'
)) AS staff_rows \gset
SELECT pg_temp.doh_assert(
  jsonb_array_length(:'staff_rows'::jsonb) = 1
  AND (:'staff_rows'::jsonb#>>'{0,disp_qty}')::int = 10,
  'staff allowed-column SELECT succeeds: ' || :'staff_rows'
);
SELECT public.get_dispatch_details(:'disp_id'::uuid) AS staff_details \gset
SELECT pg_temp.doh_assert(
  :'staff_details'::jsonb->>'success' = 'true'
  AND (:'staff_details'::jsonb#>>'{data,dispatch,items,0,disp_qty}')::int = 10,
  'staff get_dispatch_details succeeds: ' || :'staff_details'
);
RESET ROLE;

-- 8. Admin: delete_dispatch_with_order_cleanup succeeds and restores X's order bookkeeping and stock cleanly.
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.delete_dispatch_with_order_cleanup(:'disp_id'::uuid, :'admin_profile'::uuid) AS del_res \gset
RESET ROLE;

SELECT pg_temp.doh_assert(
  :'del_res'::jsonb->>'success' = 'true',
  'delete_dispatch_with_order_cleanup succeeds: ' || :'del_res'
);
SELECT pg_temp.doh_assert(
  (SELECT requested_quantity = 20 FROM public.order_items WHERE id = :'order_item_x'::uuid)
  AND (SELECT stock = 50 FROM public.goodsreceived_trl WHERE id = :'lot_x'::uuid)
  AND (SELECT count(*) = 0 FROM public.dispatch_trl WHERE disp_id = :'disp_id'::uuid),
  'delete_dispatch_with_order_cleanup restores X''s order line to 20 and lot stock to 50'
);

ROLLBACK;
\echo 'dispatch_trl hide order columns checks passed.'
