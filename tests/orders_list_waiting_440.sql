-- WH-440: get_orders_list returns waiting_since (earliest pending line's created_at) and live short_items,
-- and sorts longest-waiting first for warehouse roles while keeping newest-first and nulls for customers.
-- Labels:
--   W1 Warehouse sort oldest pending first (admin, supervisor, staff; ignores non-pending lines & newer orders.updated_at)
--   W2 Quantity edit (update_order_item_quantity) never restarts waiting_since
--   W3 Live short_items matches get_order_with_items when goodsreceived_trl.stock drops without updating stale order_items.current_stock,
--      respects strict >, ignores non-pending lines, and falls back to order_items.current_stock when grn_items_id has no GRN row
--   W4 Customer account keeps newest-first (sort_key / updated_at DESC) and gets JSON null for both waiting_since and short_items
--   W5 Paging stability with ties (p_limit = 1 across offsets 0..2 with tied waiting_since, plus cross-page waiting_since order)
--   W6 p_has_items = false / no pending lines: waiting_since = null, short_items = null, sorts NULLS LAST after pending orders
-- Fictional data; runs only in migrations.sh's disposable, network-disabled database; every row rolls back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.ow_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF NOT COALESCE(ok, false) THEN
    RAISE EXCEPTION 'orders list waiting 440: %', label;
  END IF;
END $$;

CREATE FUNCTION pg_temp.ow_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE challenge jsonb; login jsonb; claims jsonb;
BEGIN
  challenge := public.operator_prepare_otp(phone);
  PERFORM pg_temp.ow_assert(challenge->>'success' = 'true', 'challenge for ' || phone);
  PERFORM public.operator_finish_otp((challenge#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  login := public.operator_verify_otp(phone, challenge#>>'{data,otp_code}');
  PERFORM pg_temp.ow_assert(login#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', s.id)
    INTO claims
    FROM public.user_profiles p
    JOIN warehouse_security.refresh_sessions s ON s.user_id = p.auth_user_id
   WHERE p.mobile = warehouse_security.normalize_phone(phone)
   ORDER BY s.created_at DESC
   LIMIT 1;
  RETURN claims;
END $$;

CREATE FUNCTION pg_temp.ow_as(claims jsonb, statement text, target_role text DEFAULT 'authenticated') RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  PERFORM set_config('request.jwt.claims', claims::text, true);
  EXECUTE format('SET LOCAL ROLE %I', target_role);
  BEGIN
    EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN
    RESET ROLE;
    RETURN jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE);
  END;
  RESET ROLE;
  RETURN answer;
END $$;

CREATE FUNCTION pg_temp.ow_ids(answer jsonb) RETURNS uuid[] LANGUAGE sql IMMUTABLE AS $$
  SELECT COALESCE(array_agg((o->>'id')::uuid ORDER BY n), '{}')
    FROM jsonb_array_elements(answer#>'{data,orders}') WITH ORDINALITY AS t(o, n)
$$;

CREATE FUNCTION pg_temp.ow_live_short_count(detail_answer jsonb) RETURNS integer LANGUAGE sql IMMUTABLE AS $$
  SELECT COALESCE(count(*)::integer, 0)
    FROM jsonb_array_elements(detail_answer#>'{data,items}') AS it
   WHERE it->>'item_status' = 'pending'
     AND (it->>'requested_quantity')::integer > (it->>'current_stock')::integer
$$;

-- Auth & SMS setup for ordinary OTP login
INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'),
  ('demo_auth_enabled', 'false')
  ON CONFLICT (key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config
   SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
       msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST'
 WHERE id = (SELECT id FROM public.sms_config ORDER BY id DESC LIMIT 1);

SELECT warehouse_security.bootstrap_first_admin('9888886441', 'Orders Waiting Admin') AS admin_user \gset
SELECT id AS admin_profile FROM public.user_profiles WHERE auth_user_id = :'admin_user'::uuid \gset
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
  (gen_random_uuid(), '919888886442', 'Orders Waiting Supervisor', 'supervisor', true, 'approved'),
  (gen_random_uuid(), '919888886443', 'Orders Waiting Staff', 'staff', true, 'approved'),
  (gen_random_uuid(), '919888886444', 'Orders Waiting Customer', 'customer', true, 'approved');
SELECT id AS cust_profile FROM public.user_profiles WHERE mobile = '919888886444' \gset

SELECT pg_temp.ow_login('9888886441') AS admin_claims \gset
SELECT pg_temp.ow_login('919888886442') AS sup_claims \gset
SELECT pg_temp.ow_login('919888886443') AS staff_claims \gset
SELECT pg_temp.ow_login('919888886444') AS cust_claims \gset

-- Fictional customers & catalog item
INSERT INTO public.customers(name, mobile, city) VALUES
  ('Ow440 Main Alpha', '9888886451', 'Anand'),
  ('Ow440 Main Beta', '9888886452', 'Surat'),
  ('Ow440 Main Gamma', '9888886453', 'Rajkot'),
  ('Ow440 Main Closed', '9888886454', 'Vadodara'),
  ('Ow440 Tie One', '9888886455', 'Bhavnagar'),
  ('Ow440 Tie Two', '9888886456', 'Jamnagar'),
  ('Ow440 Tie Three', '9888886457', 'Junagadh'),
  ('Ow440Fallback', '9888886458', 'Morbi');

SELECT id AS c_alpha FROM public.customers WHERE name = 'Ow440 Main Alpha' \gset
SELECT id AS c_beta FROM public.customers WHERE name = 'Ow440 Main Beta' \gset
SELECT id AS c_gamma FROM public.customers WHERE name = 'Ow440 Main Gamma' \gset
SELECT id AS c_closed FROM public.customers WHERE name = 'Ow440 Main Closed' \gset
SELECT id AS c_tie1 FROM public.customers WHERE name = 'Ow440 Tie One' \gset
SELECT id AS c_tie2 FROM public.customers WHERE name = 'Ow440 Tie Two' \gset
SELECT id AS c_tie3 FROM public.customers WHERE name = 'Ow440 Tie Three' \gset
SELECT id AS c_fallback FROM public.customers WHERE name = 'Ow440Fallback' \gset

INSERT INTO public.users_customers_new(user_profile_id, customer_id, active) VALUES
  (:'cust_profile'::uuid, :'c_alpha'::uuid, true),
  (:'cust_profile'::uuid, :'c_beta'::uuid, true),
  (:'cust_profile'::uuid, :'c_gamma'::uuid, true),
  (:'cust_profile'::uuid, :'c_closed'::uuid, true);

INSERT INTO public.items(name, packaging) VALUES ('Ow440 Onion', 'Bag') RETURNING id AS item_id \gset

-- Receive real GRN lots as admin
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.ow_assert(public.save_grn(
  p_sender_name => 'Fixture Sender', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'Orders Waiting Admin',
  p_gr_no => 'OW440A', p_date => now(), p_customer_id => :'c_alpha'::uuid, p_customer_name => 'Ow440 Main Alpha',
  p_idempotency_key => 'ow440-grn-alpha',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_id', 'item_name', 'Ow440 Onion', 'packaging', 'Bag', 'qty', 10, 'weight', 20, 'package_mark', 'M-A1', 'rack', 'R1'),
    jsonb_build_object('item_id', :'item_id', 'item_name', 'Ow440 Onion', 'packaging', 'Bag', 'qty', 10, 'weight', 20, 'package_mark', 'M-A2', 'rack', 'R2'),
    jsonb_build_object('item_id', :'item_id', 'item_name', 'Ow440 Onion', 'packaging', 'Bag', 'qty', 10, 'weight', 20, 'package_mark', 'M-A3', 'rack', 'R3')
  ))->>'success' = 'true', 'GRN alpha');
SELECT pg_temp.ow_assert(public.save_grn(
  p_sender_name => 'Fixture Sender', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'Orders Waiting Admin',
  p_gr_no => 'OW440B', p_date => now(), p_customer_id => :'c_beta'::uuid, p_customer_name => 'Ow440 Main Beta',
  p_idempotency_key => 'ow440-grn-beta',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_id', 'item_name', 'Ow440 Onion', 'packaging', 'Bag', 'qty', 10, 'weight', 20, 'package_mark', 'M-B1', 'rack', 'R1')
  ))->>'success' = 'true', 'GRN beta');
SELECT pg_temp.ow_assert(public.save_grn(
  p_sender_name => 'Fixture Sender', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'Orders Waiting Admin',
  p_gr_no => 'OW440G', p_date => now(), p_customer_id => :'c_gamma'::uuid, p_customer_name => 'Ow440 Main Gamma',
  p_idempotency_key => 'ow440-grn-gamma',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_id', 'item_name', 'Ow440 Onion', 'packaging', 'Bag', 'qty', 10, 'weight', 20, 'package_mark', 'M-G1', 'rack', 'R1')
  ))->>'success' = 'true', 'GRN gamma');
SELECT pg_temp.ow_assert(public.save_grn(
  p_sender_name => 'Fixture Sender', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'Orders Waiting Admin',
  p_gr_no => 'OW440C', p_date => now(), p_customer_id => :'c_closed'::uuid, p_customer_name => 'Ow440 Main Closed',
  p_idempotency_key => 'ow440-grn-closed',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_id', 'item_name', 'Ow440 Onion', 'packaging', 'Bag', 'qty', 10, 'weight', 20, 'package_mark', 'M-C1', 'rack', 'R1')
  ))->>'success' = 'true', 'GRN closed');
SELECT pg_temp.ow_assert(public.save_grn(
  p_sender_name => 'Fixture Sender', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'Orders Waiting Admin',
  p_gr_no => 'OW440T1', p_date => now(), p_customer_id => :'c_tie1'::uuid, p_customer_name => 'Ow440 Tie One',
  p_idempotency_key => 'ow440-grn-tie1',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_id', 'item_name', 'Ow440 Onion', 'packaging', 'Bag', 'qty', 10, 'weight', 20, 'package_mark', 'M-T1', 'rack', 'R1')
  ))->>'success' = 'true', 'GRN tie1');
SELECT pg_temp.ow_assert(public.save_grn(
  p_sender_name => 'Fixture Sender', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'Orders Waiting Admin',
  p_gr_no => 'OW440T2', p_date => now(), p_customer_id => :'c_tie2'::uuid, p_customer_name => 'Ow440 Tie Two',
  p_idempotency_key => 'ow440-grn-tie2',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_id', 'item_name', 'Ow440 Onion', 'packaging', 'Bag', 'qty', 10, 'weight', 20, 'package_mark', 'M-T2', 'rack', 'R1')
  ))->>'success' = 'true', 'GRN tie2');
SELECT pg_temp.ow_assert(public.save_grn(
  p_sender_name => 'Fixture Sender', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'Orders Waiting Admin',
  p_gr_no => 'OW440T3', p_date => now(), p_customer_id => :'c_tie3'::uuid, p_customer_name => 'Ow440 Tie Three',
  p_idempotency_key => 'ow440-grn-tie3',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_id', 'item_name', 'Ow440 Onion', 'packaging', 'Bag', 'qty', 10, 'weight', 20, 'package_mark', 'M-T3', 'rack', 'R1')
  ))->>'success' = 'true', 'GRN tie3');
RESET ROLE;

SELECT id AS lot_a1 FROM public.goodsreceived_trl WHERE package_mark = 'M-A1' \gset
SELECT id AS lot_a2 FROM public.goodsreceived_trl WHERE package_mark = 'M-A2' \gset
SELECT id AS lot_a3 FROM public.goodsreceived_trl WHERE package_mark = 'M-A3' \gset
SELECT id AS lot_b1 FROM public.goodsreceived_trl WHERE package_mark = 'M-B1' \gset
SELECT id AS lot_g1 FROM public.goodsreceived_trl WHERE package_mark = 'M-G1' \gset
SELECT id AS lot_c1 FROM public.goodsreceived_trl WHERE package_mark = 'M-C1' \gset
SELECT id AS lot_t1 FROM public.goodsreceived_trl WHERE package_mark = 'M-T1' \gset
SELECT id AS lot_t2 FROM public.goodsreceived_trl WHERE package_mark = 'M-T2' \gset
SELECT id AS lot_t3 FROM public.goodsreceived_trl WHERE package_mark = 'M-T3' \gset

-- Create orders and items through RPCs
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_or_create_cart(:'c_alpha'::uuid) AS ord_alpha \gset
SELECT public.get_or_create_cart(:'c_beta'::uuid) AS ord_beta \gset
SELECT public.get_or_create_cart(:'c_gamma'::uuid) AS ord_gamma \gset
SELECT public.get_or_create_cart(:'c_closed'::uuid) AS ord_closed \gset
SELECT public.get_or_create_cart(:'c_tie1'::uuid) AS ord_tie1 \gset
SELECT public.get_or_create_cart(:'c_tie2'::uuid) AS ord_tie2 \gset
SELECT public.get_or_create_cart(:'c_tie3'::uuid) AS ord_tie3 \gset

SELECT pg_temp.ow_assert(public.add_item_to_order(:'ord_alpha'::uuid, :'lot_a1'::uuid, 8)->>'success' = 'true', 'add a1');
SELECT pg_temp.ow_assert(public.add_item_to_order(:'ord_alpha'::uuid, :'lot_a2'::uuid, 3)->>'success' = 'true', 'add a2');
SELECT pg_temp.ow_assert(public.add_item_to_order(:'ord_alpha'::uuid, :'lot_a3'::uuid, 4)->>'success' = 'true', 'add a3');
SELECT pg_temp.ow_assert(public.add_item_to_order(:'ord_beta'::uuid, :'lot_b1'::uuid, 2)->>'success' = 'true', 'add b1');
SELECT pg_temp.ow_assert(public.add_item_to_order(:'ord_gamma'::uuid, :'lot_g1'::uuid, 2)->>'success' = 'true', 'add g1');
SELECT pg_temp.ow_assert(public.add_item_to_order(:'ord_closed'::uuid, :'lot_c1'::uuid, 5)->>'success' = 'true', 'add c1');
SELECT pg_temp.ow_assert(public.add_item_to_order(:'ord_tie1'::uuid, :'lot_t1'::uuid, 1)->>'success' = 'true', 'add t1');
SELECT pg_temp.ow_assert(public.add_item_to_order(:'ord_tie2'::uuid, :'lot_t2'::uuid, 1)->>'success' = 'true', 'add t2');
SELECT pg_temp.ow_assert(public.add_item_to_order(:'ord_tie3'::uuid, :'lot_t3'::uuid, 1)->>'success' = 'true', 'add t3');
RESET ROLE;

SELECT id AS line_a1 FROM public.order_items WHERE order_id = :'ord_alpha'::uuid AND grn_items_id = :'lot_a1'::uuid \gset
SELECT id AS line_a2 FROM public.order_items WHERE order_id = :'ord_alpha'::uuid AND grn_items_id = :'lot_a2'::uuid \gset
SELECT id AS line_a3 FROM public.order_items WHERE order_id = :'ord_alpha'::uuid AND grn_items_id = :'lot_a3'::uuid \gset
SELECT id AS line_b1 FROM public.order_items WHERE order_id = :'ord_beta'::uuid AND grn_items_id = :'lot_b1'::uuid \gset
SELECT id AS line_g1 FROM public.order_items WHERE order_id = :'ord_gamma'::uuid AND grn_items_id = :'lot_g1'::uuid \gset
SELECT id AS line_c1 FROM public.order_items WHERE order_id = :'ord_closed'::uuid AND grn_items_id = :'lot_c1'::uuid \gset
SELECT id AS line_t1 FROM public.order_items WHERE order_id = :'ord_tie1'::uuid AND grn_items_id = :'lot_t1'::uuid \gset
SELECT id AS line_t2 FROM public.order_items WHERE order_id = :'ord_tie2'::uuid AND grn_items_id = :'lot_t2'::uuid \gset
SELECT id AS line_t3 FROM public.order_items WHERE order_id = :'ord_tie3'::uuid AND grn_items_id = :'lot_t3'::uuid \gset

-- Backdate timestamps and statuses cleanly without update_updated_at triggers rewriting orders.updated_at.
-- ord_alpha: fulfilled line 10d ago (ignored), oldest pending line 6h ago, newer pending line 2h ago; orders.updated_at 5h ago.
-- ord_beta:  pending line 3h ago, orders.updated_at 10m ago (MORE recent updated_at than ord_alpha!).
-- ord_gamma: pending line 1h ago, orders.updated_at 30m ago.
-- ord_closed: only fulfilled line + dispatch 5m ago (newest sort_key overall, but no pending line -> waiting_since NULL).
SET LOCAL session_replication_role = replica;
UPDATE public.order_items SET item_status = 'fulfilled', fulfilled_quantity = 8, created_at = now() - interval '10 days' WHERE id = :'line_a1'::uuid;
UPDATE public.order_items SET created_at = now() - interval '6 hours' WHERE id = :'line_a2'::uuid;
UPDATE public.order_items SET created_at = now() - interval '2 hours' WHERE id = :'line_a3'::uuid;
UPDATE public.order_items SET created_at = now() - interval '3 hours' WHERE id = :'line_b1'::uuid;
UPDATE public.order_items SET created_at = now() - interval '1 hour' WHERE id = :'line_g1'::uuid;
UPDATE public.order_items SET item_status = 'fulfilled', fulfilled_quantity = 5, created_at = now() - interval '20 days' WHERE id = :'line_c1'::uuid;

-- Even if the fulfilled line's lot has low stock (1 < 8), non-pending lines never count toward short_items.
UPDATE public.goodsreceived_trl SET stock = 1 WHERE id = :'lot_a1'::uuid;

UPDATE public.orders SET created_at = now() - interval '30 days', updated_at = now() - interval '5 hours' WHERE id = :'ord_alpha'::uuid;
UPDATE public.orders SET created_at = now() - interval '20 days', updated_at = now() - interval '10 minutes' WHERE id = :'ord_beta'::uuid;
UPDATE public.orders SET created_at = now() - interval '15 days', updated_at = now() - interval '30 minutes' WHERE id = :'ord_gamma'::uuid;
UPDATE public.orders SET created_at = now() - interval '12 days', updated_at = now() - interval '5 minutes', status = 'DISPATCHED' WHERE id = :'ord_closed'::uuid;

INSERT INTO public.dispatch(disp_no, disp_date, customer_id, customer_name, source_order_id, created_at)
VALUES ('OW440D1', now() - interval '5 minutes', :'c_closed'::uuid, 'Ow440 Main Closed', :'ord_closed'::uuid, now() - interval '5 minutes');

-- Tie orders share exact waiting_since; tie2 and tie3 also share updated_at and created_at so tie-breaking reaches order_id.
UPDATE public.order_items SET created_at = date_trunc('second', now() - interval '4 hours') WHERE id IN (:'line_t1'::uuid, :'line_t2'::uuid, :'line_t3'::uuid);
UPDATE public.orders SET created_at = now() - interval '10 days', updated_at = now() - interval '1 hour' WHERE id = :'ord_tie1'::uuid;
UPDATE public.orders SET created_at = now() - interval '10 days', updated_at = now() - interval '2 hours' WHERE id IN (:'ord_tie2'::uuid, :'ord_tie3'::uuid);

-- Synthetic fallback order whose grn_items_id has no matching goodsreceived_trl row (tests COALESCE(grt.stock, oi.current_stock)).
SELECT gen_random_uuid() AS ord_fallback \gset
INSERT INTO public.orders(id, order_no, order_date, requested_dispatch_date, status, priority, customer_id, customer_name, created_at, updated_at, created_by)
VALUES (:'ord_fallback'::uuid, 'OW440-FB', now(), now(), 'OPEN', 'normal', :'c_fallback'::uuid, 'Ow440Fallback', now() - interval '1 day', now() - interval '1 hour', :'admin_profile'::uuid);
INSERT INTO public.order_items(order_id, order_no, requested_quantity, fulfilled_quantity, grn_items_id, grn_items_item_id, grn_items_item_name,
  grn_items_package_mark, grn_items_packaging, grn_items_rack, grn_items_weight, grns_id, grns_gr_no, grns_date, grns_customer_id, grns_customer_name,
  available_stock_at_order, current_stock, item_status, sort_order, created_at, updated_at)
VALUES (:'ord_fallback'::uuid, 'OW440-FB', 5, 0, gen_random_uuid(), :'item_id'::uuid, 'Ow440 Onion',
  'M-FB', 'Bag', 'R1', 20, gen_random_uuid(), 'OW440FB', now(), :'c_fallback'::uuid, 'Ow440Fallback',
  2, 2, 'pending', 1, now() - interval '7 hours', now());
SET LOCAL session_replication_role = origin;

SELECT created_at AS orig_wait_alpha, updated_at AS orig_line_upd_alpha FROM public.order_items WHERE id = :'line_a2'::uuid \gset
SELECT updated_at AS orig_ord_upd_alpha FROM public.orders WHERE id = :'ord_alpha'::uuid \gset

-- ===== W1. Warehouse sort oldest pending first (admin, supervisor, staff) =====
SELECT pg_temp.ow_as(:'admin_claims'::jsonb, $$SELECT public.get_orders_list(p_customer_name => 'Ow440 Main', p_has_items => true)$$) AS w1_adm \gset
SELECT pg_temp.ow_as(:'sup_claims'::jsonb, $$SELECT public.get_orders_list(p_customer_name => 'Ow440 Main', p_has_items => true)$$) AS w1_sup \gset
SELECT pg_temp.ow_as(:'staff_claims'::jsonb, $$SELECT public.get_orders_list(p_customer_name => 'Ow440 Main', p_has_items => true)$$) AS w1_stf \gset

SELECT pg_temp.ow_assert(
  pg_temp.ow_ids(:'w1_adm'::jsonb) = ARRAY[:'ord_alpha'::uuid, :'ord_beta'::uuid, :'ord_gamma'::uuid]
  AND pg_temp.ow_ids(:'w1_sup'::jsonb) = ARRAY[:'ord_alpha'::uuid, :'ord_beta'::uuid, :'ord_gamma'::uuid]
  AND pg_temp.ow_ids(:'w1_stf'::jsonb) = ARRAY[:'ord_alpha'::uuid, :'ord_beta'::uuid, :'ord_gamma'::uuid],
  'W1: admin, supervisor, and staff get longest-waiting pending order first despite newer updated_at on ord_beta'
);

SELECT pg_temp.ow_assert(
  (:'w1_stf'::jsonb#>>'{data,orders,0,waiting_since}')::timestamptz = :'orig_wait_alpha'::timestamptz
  AND (:'w1_stf'::jsonb#>>'{data,orders,1,waiting_since}')::timestamptz = (SELECT created_at FROM public.order_items WHERE id = :'line_b1'::uuid)
  AND (:'w1_stf'::jsonb#>>'{data,orders,2,waiting_since}')::timestamptz = (SELECT created_at FROM public.order_items WHERE id = :'line_g1'::uuid),
  'W1: waiting_since equals each order''s earliest pending order_items.created_at (fulfilled line ignored)'
);

-- Paged with p_limit = 1 across offsets 0..2 must ALSO respect waiting_since ASC (not sort_key DESC)
SELECT pg_temp.ow_as(:'staff_claims'::jsonb, $$SELECT public.get_orders_list(p_customer_name => 'Ow440 Main', p_has_items => true, p_limit => 1, p_offset => 0)$$) AS w1_p0 \gset
SELECT pg_temp.ow_as(:'staff_claims'::jsonb, $$SELECT public.get_orders_list(p_customer_name => 'Ow440 Main', p_has_items => true, p_limit => 1, p_offset => 1)$$) AS w1_p1 \gset
SELECT pg_temp.ow_as(:'staff_claims'::jsonb, $$SELECT public.get_orders_list(p_customer_name => 'Ow440 Main', p_has_items => true, p_limit => 1, p_offset => 2)$$) AS w1_p2 \gset
SELECT pg_temp.ow_assert(
  pg_temp.ow_ids(:'w1_p0'::jsonb) = ARRAY[:'ord_alpha'::uuid]
  AND pg_temp.ow_ids(:'w1_p1'::jsonb) = ARRAY[:'ord_beta'::uuid]
  AND pg_temp.ow_ids(:'w1_p2'::jsonb) = ARRAY[:'ord_gamma'::uuid],
  'W1: p_limit=1 paging for warehouse role returns oldest-waiting first on every page: p0=' || (pg_temp.ow_ids(:'w1_p0'::jsonb))::text
);

-- ===== W4. Customer account keeps newest-first and gets both NULL =====
SELECT pg_temp.ow_as(:'cust_claims'::jsonb, $$SELECT public.get_orders_list(p_customer_name => 'Ow440 Main', p_has_items => true)$$) AS w4_cust \gset
SELECT pg_temp.ow_assert(
  pg_temp.ow_ids(:'w4_cust'::jsonb) = ARRAY[:'ord_beta'::uuid, :'ord_gamma'::uuid, :'ord_alpha'::uuid],
  'W4: customer keeps newest-changed (updated_at DESC) first: ' || (pg_temp.ow_ids(:'w4_cust'::jsonb))::text
);
SELECT pg_temp.ow_assert(
  (SELECT bool_and(
      o ? 'waiting_since' AND o->'waiting_since' = 'null'::jsonb
      AND o ? 'short_items' AND o->'short_items' = 'null'::jsonb
    )
    FROM jsonb_array_elements(:'w4_cust'::jsonb#>'{data,orders}') o),
  'W4: customer receives JSON null for both waiting_since and short_items'
);

-- ===== W2. Quantity edit never restarts waiting_since =====
SELECT pg_temp.ow_as(:'staff_claims'::jsonb, format(
  $$SELECT public.update_order_item_quantity(%L::uuid, 5)$$, :'line_a2')) AS w2_upd \gset
SELECT pg_temp.ow_assert(:'w2_upd'::jsonb->>'success' = 'true', 'W2: quantity edit succeeds: ' || :'w2_upd');
SELECT pg_temp.ow_assert(
  (SELECT requested_quantity = 5 AND created_at = :'orig_wait_alpha'::timestamptz FROM public.order_items WHERE id = :'line_a2'::uuid)
  AND (SELECT updated_at > :'orig_ord_upd_alpha'::timestamptz FROM public.orders WHERE id = :'ord_alpha'::uuid),
  'W2: order_items.created_at preserved while orders.updated_at advanced'
);

SELECT pg_temp.ow_as(:'staff_claims'::jsonb, $$SELECT public.get_orders_list(p_customer_name => 'Ow440 Main', p_has_items => true)$$) AS w2_stf \gset
SELECT pg_temp.ow_assert(
  pg_temp.ow_ids(:'w2_stf'::jsonb) = ARRAY[:'ord_alpha'::uuid, :'ord_beta'::uuid, :'ord_gamma'::uuid]
  AND (:'w2_stf'::jsonb#>>'{data,orders,0,waiting_since}')::timestamptz = :'orig_wait_alpha'::timestamptz,
  'W2: waiting_since stays equal to original created_at after quantity edit'
);

-- Customer now sees ord_alpha first because its updated_at advanced, and still gets null for waiting_since/short_items
SELECT pg_temp.ow_as(:'cust_claims'::jsonb, $$SELECT public.get_orders_list(p_customer_name => 'Ow440 Main', p_has_items => true)$$) AS w2_cust \gset
SELECT pg_temp.ow_assert(
  pg_temp.ow_ids(:'w2_cust'::jsonb) = ARRAY[:'ord_alpha'::uuid, :'ord_beta'::uuid, :'ord_gamma'::uuid]
  AND (:'w2_cust'::jsonb#>'{data,orders,0,waiting_since}') = 'null'::jsonb
  AND (:'w2_cust'::jsonb#>'{data,orders,0,short_items}') = 'null'::jsonb,
  'W4: customer order follows new updated_at after edit and keeps both fields null'
);

-- ===== W3. Live short_items matches get_order_with_items =====
-- Initial: line_a2 req 5 <= stock 10, line_a3 req 4 <= stock 10 (and fulfilled line_a1 has stock 1 < req 8, ignored) -> short_items = 0
SELECT pg_temp.ow_as(:'staff_claims'::jsonb, format($$SELECT public.get_orders_list(p_customer_id => %L::uuid)$$, :'c_alpha')) AS w3_list0 \gset
SELECT pg_temp.ow_as(:'staff_claims'::jsonb, format($$SELECT public.get_order_with_items(%L::uuid)$$, :'ord_alpha')) AS w3_det0 \gset
SELECT pg_temp.ow_assert(
  (:'w3_list0'::jsonb#>>'{data,orders,0,short_items}')::integer = 0
  AND pg_temp.ow_live_short_count(:'w3_det0'::jsonb) = 0,
  'W3: initially 0 short_items in list and get_order_with_items'
);

-- Lower lot_a2 stock to 3 (< req 5) WITHOUT updating stale order_items.current_stock (still 10)
UPDATE public.goodsreceived_trl SET stock = 3 WHERE id = :'lot_a2'::uuid;
SELECT pg_temp.ow_assert(
  (SELECT current_stock = 10 FROM public.order_items WHERE id = :'line_a2'::uuid),
  'W3 precondition: stale order_items.current_stock remains 10'
);
SELECT pg_temp.ow_as(:'staff_claims'::jsonb, format($$SELECT public.get_orders_list(p_customer_id => %L::uuid)$$, :'c_alpha')) AS w3_list1 \gset
SELECT pg_temp.ow_as(:'staff_claims'::jsonb, format($$SELECT public.get_order_with_items(%L::uuid)$$, :'ord_alpha')) AS w3_det1 \gset
SELECT pg_temp.ow_as(:'cust_claims'::jsonb, format($$SELECT public.get_orders_list(p_customer_id => %L::uuid)$$, :'c_alpha')) AS w3_cust1 \gset
SELECT pg_temp.ow_assert(
  (:'w3_list1'::jsonb#>>'{data,orders,0,short_items}')::integer = 1
  AND (SELECT (it->>'current_stock')::integer = 10
         FROM jsonb_array_elements(:'w3_list1'::jsonb#>'{data,orders,0,items}') it
        WHERE (it->>'id')::uuid = :'line_a2'::uuid)
  AND pg_temp.ow_live_short_count(:'w3_det1'::jsonb) = 1
  AND (:'w3_cust1'::jsonb#>'{data,orders,0,short_items}') = 'null'::jsonb,
  'W3: short_items = 1 matches get_order_with_items when live stock drops below requested_quantity (ignoring stale items[].current_stock); customer still sees null'
);

-- Boundary: lot_a3 stock = 4 (= req 4) -> NOT short, short_items stays 1
UPDATE public.goodsreceived_trl SET stock = 4 WHERE id = :'lot_a3'::uuid;
SELECT pg_temp.ow_as(:'staff_claims'::jsonb, format($$SELECT public.get_orders_list(p_customer_id => %L::uuid)$$, :'c_alpha')) AS w3_list_eq \gset
SELECT pg_temp.ow_assert(
  (:'w3_list_eq'::jsonb#>>'{data,orders,0,short_items}')::integer = 1,
  'W3: exact tie (requested_quantity = live stock) is not counted as short'
);

-- Lower lot_a3 stock to 2 (< req 4) -> 2 short pending items
UPDATE public.goodsreceived_trl SET stock = 2 WHERE id = :'lot_a3'::uuid;
SELECT pg_temp.ow_as(:'staff_claims'::jsonb, format($$SELECT public.get_orders_list(p_customer_id => %L::uuid)$$, :'c_alpha')) AS w3_list2 \gset
SELECT pg_temp.ow_as(:'staff_claims'::jsonb, format($$SELECT public.get_order_with_items(%L::uuid)$$, :'ord_alpha')) AS w3_det2 \gset
SELECT pg_temp.ow_assert(
  (:'w3_list2'::jsonb#>>'{data,orders,0,short_items}')::integer = 2
  AND pg_temp.ow_live_short_count(:'w3_det2'::jsonb) = 2,
  'W3: short_items = 2 matches get_order_with_items when 2 pending items are short'
);

-- Fallback when goodsreceived_trl row is absent: COALESCE(grt.stock, oi.current_stock)
SELECT pg_temp.ow_as(:'staff_claims'::jsonb, $$SELECT public.get_orders_list(p_customer_name => 'Ow440Fallback')$$) AS w3_fb_list \gset
SELECT pg_temp.ow_as(:'staff_claims'::jsonb, format($$SELECT public.get_order_with_items(%L::uuid)$$, :'ord_fallback')) AS w3_fb_det \gset
SELECT pg_temp.ow_assert(
  (:'w3_fb_list'::jsonb#>>'{data,orders,0,short_items}')::integer = 1
  AND pg_temp.ow_live_short_count(:'w3_fb_det'::jsonb) = 1,
  'W3: missing GRN lot row falls back to order_items.current_stock (short_items = 1) matching get_order_with_items'
);

-- ===== W5. Paging stability with ties =====
SELECT pg_temp.ow_as(:'staff_claims'::jsonb, $$SELECT public.get_orders_list(p_customer_name => 'Ow440 Tie', p_has_items => true, p_limit => 50)$$) AS w5_all \gset
SELECT pg_temp.ow_as(:'staff_claims'::jsonb, $$SELECT public.get_orders_list(p_customer_name => 'Ow440 Tie', p_has_items => true, p_limit => 1, p_offset => 0)$$) AS w5_p0 \gset
SELECT pg_temp.ow_as(:'staff_claims'::jsonb, $$SELECT public.get_orders_list(p_customer_name => 'Ow440 Tie', p_has_items => true, p_limit => 1, p_offset => 1)$$) AS w5_p1 \gset
SELECT pg_temp.ow_as(:'staff_claims'::jsonb, $$SELECT public.get_orders_list(p_customer_name => 'Ow440 Tie', p_has_items => true, p_limit => 1, p_offset => 2)$$) AS w5_p2 \gset
SELECT pg_temp.ow_as(:'staff_claims'::jsonb, $$SELECT public.get_orders_list(p_customer_name => 'Ow440 Tie', p_has_items => true, p_limit => 1, p_offset => 3)$$) AS w5_p3 \gset

SELECT pg_temp.ow_assert(
  jsonb_array_length(:'w5_all'::jsonb#>'{data,orders}') = 3
  AND (pg_temp.ow_ids(:'w5_all'::jsonb))[1] = :'ord_tie1'::uuid
  AND (pg_temp.ow_ids(:'w5_all'::jsonb))[2:3] = ARRAY(SELECT id FROM public.orders WHERE id IN (:'ord_tie2'::uuid, :'ord_tie3'::uuid) ORDER BY id)
  AND (pg_temp.ow_ids(:'w5_p0'::jsonb) || pg_temp.ow_ids(:'w5_p1'::jsonb) || pg_temp.ow_ids(:'w5_p2'::jsonb)) = pg_temp.ow_ids(:'w5_all'::jsonb)
  AND (:'w5_p0'::jsonb#>>'{data,pagination,has_more}')::boolean
  AND (:'w5_p1'::jsonb#>>'{data,pagination,has_more}')::boolean
  AND NOT (:'w5_p2'::jsonb#>>'{data,pagination,has_more}')::boolean
  AND jsonb_array_length(:'w5_p3'::jsonb#>'{data,orders}') = 0
  AND (:'w5_p2'::jsonb#>>'{data,pagination,total_count}')::integer = 3,
  'W5: tied waiting_since orders page cleanly with p_limit=1, zero duplicates and zero gaps'
);

-- ===== W6. p_has_items = false / no pending lines =====
SELECT pg_temp.ow_as(:'staff_claims'::jsonb, $$SELECT public.get_orders_list(p_customer_name => 'Ow440 Main', p_has_items => false)$$) AS w6_false \gset
SELECT pg_temp.ow_assert(
  pg_temp.ow_ids(:'w6_false'::jsonb) = ARRAY[:'ord_closed'::uuid]
  AND (:'w6_false'::jsonb#>'{data,orders,0}') ? 'waiting_since'
  AND (:'w6_false'::jsonb#>'{data,orders,0,waiting_since}') = 'null'::jsonb
  AND (:'w6_false'::jsonb#>'{data,orders,0}') ? 'short_items'
  AND (:'w6_false'::jsonb#>'{data,orders,0,short_items}') = 'null'::jsonb,
  'W6: p_has_items=false returns order with waiting_since=null and short_items=null'
);

SELECT pg_temp.ow_as(:'admin_claims'::jsonb, $$SELECT public.get_orders_list(p_customer_name => 'Ow440 Main')$$) AS w6_all_adm \gset
SELECT pg_temp.ow_as(:'staff_claims'::jsonb, $$SELECT public.get_orders_list(p_customer_name => 'Ow440 Main')$$) AS w6_all_stf \gset
SELECT pg_temp.ow_assert(
  pg_temp.ow_ids(:'w6_all_adm'::jsonb) = ARRAY[:'ord_alpha'::uuid, :'ord_beta'::uuid, :'ord_gamma'::uuid, :'ord_closed'::uuid]
  AND pg_temp.ow_ids(:'w6_all_stf'::jsonb) = ARRAY[:'ord_alpha'::uuid, :'ord_beta'::uuid, :'ord_gamma'::uuid, :'ord_closed'::uuid],
  'W6: order with no pending lines sorts NULLS LAST after all pending orders despite newest dispatch sort_key'
);

\echo 'WH-440 orders list waiting and live stock (W1 to W6) checks passed.'
ROLLBACK;
