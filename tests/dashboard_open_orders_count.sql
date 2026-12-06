-- WH-502, backend topic "dashboard open orders count" (migration 258, dashboard_open_orders_count):
-- public.get_operations_dashboard(date, date) counts kpis.pending_orders with the exact same predicate as
-- public.get_orders_list(..., p_has_items => true) (orders.deleted_at IS NULL, customers.deleted_at IS NULL,
-- and at least one order_items row with item_status = 'pending').
-- What the suite guards (label prefix):
--   C1  Empty OPEN carts (no order_items) and OPEN orders whose only order_items are non-'pending' (fulfilled/cancelled) are NOT counted
--   C2  Orders with >= 1 pending item ARE counted: normal OPEN (with mixed pending/cancelled lines counted once), deactivated customer
--       (active = false, deleted_at IS NULL), ignored order (is_ignored = true), and non-OPEN status ('DISPATCHED')
--   C3  Soft-deleted orders (orders.deleted_at IS NOT NULL) with pending items are NOT counted
--   C4  Orders whose customer is soft-deleted (customers.deleted_at IS NOT NULL) with pending items are NOT counted
--   C5  Exact parity between ((get_operations_dashboard->'kpis'->>'pending_orders')::int) and
--       ((get_orders_list(p_has_items => true)->'data'->'pagination'->>'total_count')::int) across the full fixture set (admin & supervisor)
--   C6  Existing authorization guard on get_operations_dashboard refuses staff and customer roles (SQLSTATE 42501)
-- Fictional data; runs only in migrations.sh's disposable, network-disabled database. Every row rolls back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.do_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF NOT COALESCE(ok, false) THEN
    RAISE EXCEPTION 'dashboard open orders count: %', label;
  END IF;
END $$;

CREATE FUNCTION pg_temp.do_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.do_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.do_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p
    JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
   WHERE p.mobile = warehouse_security.normalize_phone(phone)
   ORDER BY r.created_at DESC
   LIMIT 1;
  RETURN claims;
END $$;

-- Runs a statement returning jsonb as the signed-in caller, or returns {"raised": message, "state": sqlstate}.
CREATE FUNCTION pg_temp.do_as(claims jsonb, statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  PERFORM set_config('request.jwt.claims', claims::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN
    RESET ROLE;
    RETURN jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE);
  END;
  RESET ROLE;
  RETURN answer;
END $$;

CREATE FUNCTION pg_temp.do_list_customer_ids(answer jsonb) RETURNS uuid[] LANGUAGE sql IMMUTABLE AS $$
  SELECT COALESCE(array_agg((o->>'customer_id')::uuid ORDER BY (o->>'customer_id')::uuid), '{}')
    FROM jsonb_array_elements(answer#>'{data,orders}') AS o
$$;

-- ===== Auth, SMS and profiles =====
INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'),
  ('demo_auth_enabled', 'false')
  ON CONFLICT (key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config
   SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
       msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST'
 WHERE id = (SELECT id FROM public.sms_config ORDER BY id DESC LIMIT 1);

SELECT warehouse_security.bootstrap_first_admin('9888885021', 'Dash502 Admin') AS admin_user \gset
SELECT id AS admin_profile FROM public.user_profiles WHERE auth_user_id = :'admin_user'::uuid \gset
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
  (gen_random_uuid(), '919888885022', 'Dash502 Supervisor', 'supervisor', true, 'approved'),
  (gen_random_uuid(), '919888885023', 'Dash502 Staff', 'staff', true, 'approved'),
  (gen_random_uuid(), '919888885024', 'Dash502 Customer Account', 'customer', true, 'approved');
SELECT id AS cust_profile FROM public.user_profiles WHERE mobile = '919888885024' \gset

SELECT pg_temp.do_login('9888885021') AS admin_claims \gset
SELECT pg_temp.do_login('919888885022') AS sup_claims \gset
SELECT pg_temp.do_login('919888885023') AS staff_claims \gset
SELECT pg_temp.do_login('919888885024') AS cust_claims \gset

SELECT pg_temp.do_assert((SELECT count(*) = 0 FROM public.orders), 'fixture precondition: orders starts empty');

-- ===== Fictional customers, assignment, catalog item, and GRNs =====
INSERT INTO public.customers(name, mobile) VALUES
  ('Dash502 Empty Cart', '9888885031'),
  ('Dash502 NonPending', '9888885032'),
  ('Dash502 Deleted Order', '9888885033'),
  ('Dash502 Deleted Customer', '9888885034'),
  ('Dash502 Open', '9888885035'),
  ('Dash502 Deactivated', '9888885036'),
  ('Dash502 Ignored', '9888885037'),
  ('Dash502 Dispatched', '9888885038');

SELECT id AS c_empty FROM public.customers WHERE name = 'Dash502 Empty Cart' \gset
SELECT id AS c_nonpend FROM public.customers WHERE name = 'Dash502 NonPending' \gset
SELECT id AS c_del_order FROM public.customers WHERE name = 'Dash502 Deleted Order' \gset
SELECT id AS c_del_cust FROM public.customers WHERE name = 'Dash502 Deleted Customer' \gset
SELECT id AS c_open FROM public.customers WHERE name = 'Dash502 Open' \gset
SELECT id AS c_deact FROM public.customers WHERE name = 'Dash502 Deactivated' \gset
SELECT id AS c_ignored FROM public.customers WHERE name = 'Dash502 Ignored' \gset
SELECT id AS c_dispatched FROM public.customers WHERE name = 'Dash502 Dispatched' \gset

INSERT INTO public.users_customers_new(user_profile_id, customer_id, active)
  VALUES (:'cust_profile'::uuid, :'c_open'::uuid, true);

INSERT INTO public.items(name, packaging) VALUES ('Dash502 Cumin', 'Bag') RETURNING id AS item_id \gset

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.do_assert(public.save_grn(
  p_sender_name => 'Fixture Sender', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'Dash502 Admin',
  p_gr_no => 'D502-NP', p_date => now(), p_customer_id => :'c_nonpend'::uuid, p_customer_name => 'Dash502 NonPending',
  p_idempotency_key => 'd502-np',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_id', 'item_name', 'Dash502 Cumin', 'packaging', 'Bag', 'qty', 10, 'weight', 20, 'package_mark', 'M502-NP1', 'rack', 'R1'),
    jsonb_build_object('item_id', :'item_id', 'item_name', 'Dash502 Cumin', 'packaging', 'Bag', 'qty', 10, 'weight', 20, 'package_mark', 'M502-NP2', 'rack', 'R2')
  ))->>'success' = 'true', 'fixture GRN non-pending');
SELECT pg_temp.do_assert(public.save_grn(
  p_sender_name => 'Fixture Sender', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'Dash502 Admin',
  p_gr_no => 'D502-OP', p_date => now(), p_customer_id => :'c_open'::uuid, p_customer_name => 'Dash502 Open',
  p_idempotency_key => 'd502-op',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_id', 'item_name', 'Dash502 Cumin', 'packaging', 'Bag', 'qty', 10, 'weight', 20, 'package_mark', 'M502-OP1', 'rack', 'R1'),
    jsonb_build_object('item_id', :'item_id', 'item_name', 'Dash502 Cumin', 'packaging', 'Bag', 'qty', 10, 'weight', 20, 'package_mark', 'M502-OP2', 'rack', 'R2')
  ))->>'success' = 'true', 'fixture GRN open');
SELECT pg_temp.do_assert(public.save_grn(
  p_sender_name => 'Fixture Sender', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'Dash502 Admin',
  p_gr_no => n.gr_no::varchar, p_date => now(), p_customer_id => n.cid::uuid, p_customer_name => n.cname::varchar,
  p_idempotency_key => 'd502-' || n.gr_no,
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_id', 'item_name', 'Dash502 Cumin', 'packaging', 'Bag', 'qty', 10, 'weight', 20, 'package_mark', n.mark, 'rack', 'R1')
  ))->>'success' = 'true', 'fixture GRN ' || n.gr_no)
FROM (VALUES
  ('D502-DO', :'c_del_order', 'Dash502 Deleted Order', 'M502-DO'),
  ('D502-DC', :'c_del_cust', 'Dash502 Deleted Customer', 'M502-DC'),
  ('D502-DA', :'c_deact', 'Dash502 Deactivated', 'M502-DA'),
  ('D502-IG', :'c_ignored', 'Dash502 Ignored', 'M502-IG'),
  ('D502-DS', :'c_dispatched', 'Dash502 Dispatched', 'M502-DS')
) AS n(gr_no, cid, cname, mark);
RESET ROLE;

SELECT id AS lot_np1 FROM public.goodsreceived_trl WHERE package_mark = 'M502-NP1' \gset
SELECT id AS lot_np2 FROM public.goodsreceived_trl WHERE package_mark = 'M502-NP2' \gset
SELECT id AS lot_op1 FROM public.goodsreceived_trl WHERE package_mark = 'M502-OP1' \gset
SELECT id AS lot_op2 FROM public.goodsreceived_trl WHERE package_mark = 'M502-OP2' \gset
SELECT id AS lot_do FROM public.goodsreceived_trl WHERE package_mark = 'M502-DO' \gset
SELECT id AS lot_dc FROM public.goodsreceived_trl WHERE package_mark = 'M502-DC' \gset
SELECT id AS lot_da FROM public.goodsreceived_trl WHERE package_mark = 'M502-DA' \gset
SELECT id AS lot_ig FROM public.goodsreceived_trl WHERE package_mark = 'M502-IG' \gset
SELECT id AS lot_ds FROM public.goodsreceived_trl WHERE package_mark = 'M502-DS' \gset

-- ===== C1. Empty OPEN cart (no items) and OPEN order with only non-pending items are NOT counted =====
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_or_create_cart(:'c_empty'::uuid) AS ord_empty \gset
SELECT pg_temp.do_assert(
  public.add_item_to_order(p_grn_item_id => :'lot_np1'::uuid, p_quantity => 4, p_customer_id => :'c_nonpend'::uuid)->>'success' = 'true'
  AND public.add_item_to_order(p_grn_item_id => :'lot_np2'::uuid, p_quantity => 4, p_customer_id => :'c_nonpend'::uuid)->>'success' = 'true',
  'fixture non-pending order lines added');
RESET ROLE;

SELECT id AS ord_nonpend FROM public.orders WHERE customer_id = :'c_nonpend'::uuid \gset
UPDATE public.order_items SET fulfilled_quantity = 4 WHERE order_id = :'ord_nonpend'::uuid AND grn_items_id = :'lot_np1'::uuid;
UPDATE public.order_items SET item_status = 'cancelled' WHERE order_id = :'ord_nonpend'::uuid AND grn_items_id = :'lot_np2'::uuid;

SELECT pg_temp.do_assert(
  (SELECT status = 'OPEN' AND NOT is_ignored AND deleted_at IS NULL FROM public.orders WHERE id = :'ord_empty'::uuid)
  AND (SELECT count(*) = 0 FROM public.order_items WHERE order_id = :'ord_empty'::uuid)
  AND (SELECT status = 'OPEN' AND NOT is_ignored AND deleted_at IS NULL FROM public.orders WHERE id = :'ord_nonpend'::uuid)
  AND (SELECT count(*) = 2 AND count(*) FILTER (WHERE item_status = 'pending') = 0
         AND count(*) FILTER (WHERE item_status IN ('fulfilled', 'cancelled')) = 2
         FROM public.order_items WHERE order_id = :'ord_nonpend'::uuid),
  'fixture C1: empty OPEN cart and non-pending OPEN order state');

SELECT pg_temp.do_as(:'admin_claims'::jsonb, 'SELECT public.get_operations_dashboard(CURRENT_DATE - 30, CURRENT_DATE)') AS dash_c1,
       pg_temp.do_as(:'admin_claims'::jsonb, 'SELECT public.get_orders_list(p_has_items => true)') AS list_c1 \gset
SELECT pg_temp.do_assert(
  (:'dash_c1'::jsonb->'kpis'->>'pending_orders')::int = 0
  AND (:'list_c1'::jsonb->'data'->'pagination'->>'total_count')::int = 0,
  'C1: empty OPEN cart and order with only fulfilled/cancelled items are NOT counted: dash='
  || (:'dash_c1'::jsonb->'kpis'->>'pending_orders') || ', list=' || (:'list_c1'::jsonb->'data'->'pagination'->>'total_count'));

-- ===== C3. Soft-deleted order with pending item is NOT counted =====
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.do_assert(
  public.add_item_to_order(p_grn_item_id => :'lot_do'::uuid, p_quantity => 2, p_customer_id => :'c_del_order'::uuid)->>'success' = 'true',
  'fixture deleted-order line added');
RESET ROLE;

SELECT id AS ord_del_order FROM public.orders WHERE customer_id = :'c_del_order'::uuid \gset
UPDATE public.orders SET deleted_at = now(), deleted_by = :'admin_profile'::uuid WHERE id = :'ord_del_order'::uuid;

SELECT pg_temp.do_as(:'admin_claims'::jsonb, 'SELECT public.get_operations_dashboard(CURRENT_DATE - 30, CURRENT_DATE)') AS dash_c3,
       pg_temp.do_as(:'admin_claims'::jsonb, 'SELECT public.get_orders_list(p_has_items => true)') AS list_c3 \gset
SELECT pg_temp.do_assert(
  (SELECT deleted_at IS NOT NULL FROM public.orders WHERE id = :'ord_del_order'::uuid)
  AND (SELECT count(*) = 1 AND bool_and(item_status = 'pending') FROM public.order_items WHERE order_id = :'ord_del_order'::uuid)
  AND (:'dash_c3'::jsonb->'kpis'->>'pending_orders')::int = 0
  AND (:'list_c3'::jsonb->'data'->'pagination'->>'total_count')::int = 0,
  'C3: soft-deleted order with pending item is NOT counted: dash='
  || (:'dash_c3'::jsonb->'kpis'->>'pending_orders') || ', list=' || (:'list_c3'::jsonb->'data'->'pagination'->>'total_count'));

-- ===== C4. Order whose customer is soft-deleted with pending item is NOT counted =====
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.do_assert(
  public.add_item_to_order(p_grn_item_id => :'lot_dc'::uuid, p_quantity => 2, p_customer_id => :'c_del_cust'::uuid)->>'success' = 'true',
  'fixture deleted-customer line added');
RESET ROLE;

SELECT id AS ord_del_cust FROM public.orders WHERE customer_id = :'c_del_cust'::uuid \gset
UPDATE public.customers SET active = false, deleted_at = now(), deleted_by = :'admin_profile'::uuid WHERE id = :'c_del_cust'::uuid;

SELECT pg_temp.do_as(:'admin_claims'::jsonb, 'SELECT public.get_operations_dashboard(CURRENT_DATE - 30, CURRENT_DATE)') AS dash_c4,
       pg_temp.do_as(:'admin_claims'::jsonb, 'SELECT public.get_orders_list(p_has_items => true)') AS list_c4 \gset
SELECT pg_temp.do_assert(
  (SELECT deleted_at IS NOT NULL FROM public.customers WHERE id = :'c_del_cust'::uuid)
  AND (SELECT deleted_at IS NULL FROM public.orders WHERE id = :'ord_del_cust'::uuid)
  AND (SELECT count(*) = 1 AND bool_and(item_status = 'pending') FROM public.order_items WHERE order_id = :'ord_del_cust'::uuid)
  AND (:'dash_c4'::jsonb->'kpis'->>'pending_orders')::int = 0
  AND (:'list_c4'::jsonb->'data'->'pagination'->>'total_count')::int = 0,
  'C4: order of soft-deleted customer with pending item is NOT counted: dash='
  || (:'dash_c4'::jsonb->'kpis'->>'pending_orders') || ', list=' || (:'list_c4'::jsonb->'data'->'pagination'->>'total_count'));

-- ===== C2. Orders with >= 1 pending item ARE counted (deactivated customer, ignored order, non-OPEN status, active mixed order) =====
-- C2b: deactivated customer (active = false, deleted_at IS NULL)
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.do_assert(
  public.add_item_to_order(p_grn_item_id => :'lot_da'::uuid, p_quantity => 2, p_customer_id => :'c_deact'::uuid)->>'success' = 'true',
  'fixture deactivated-customer line added');
RESET ROLE;
UPDATE public.customers SET active = false WHERE id = :'c_deact'::uuid;

SELECT pg_temp.do_as(:'admin_claims'::jsonb, 'SELECT public.get_operations_dashboard(CURRENT_DATE - 30, CURRENT_DATE)') AS dash_c2b,
       pg_temp.do_as(:'admin_claims'::jsonb, 'SELECT public.get_orders_list(p_has_items => true)') AS list_c2b \gset
SELECT pg_temp.do_assert(
  (SELECT NOT active AND deleted_at IS NULL FROM public.customers WHERE id = :'c_deact'::uuid)
  AND (:'dash_c2b'::jsonb->'kpis'->>'pending_orders')::int = 1
  AND (:'list_c2b'::jsonb->'data'->'pagination'->>'total_count')::int = 1,
  'C2: deactivated customer order with pending item IS counted: dash='
  || (:'dash_c2b'::jsonb->'kpis'->>'pending_orders') || ', list=' || (:'list_c2b'::jsonb->'data'->'pagination'->>'total_count'));

-- C2c: orders.is_ignored = true with pending item
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.do_assert(
  public.add_item_to_order(p_grn_item_id => :'lot_ig'::uuid, p_quantity => 2, p_customer_id => :'c_ignored'::uuid)->>'success' = 'true',
  'fixture ignored-order line added');
RESET ROLE;
UPDATE public.orders
   SET is_ignored = true, ignored_at = now(), ignored_by = :'admin_profile'::uuid, ignored_reason = 'Ignored in dashboard fixture'
 WHERE customer_id = :'c_ignored'::uuid;

SELECT pg_temp.do_as(:'admin_claims'::jsonb, 'SELECT public.get_operations_dashboard(CURRENT_DATE - 30, CURRENT_DATE)') AS dash_c2c,
       pg_temp.do_as(:'admin_claims'::jsonb, 'SELECT public.get_orders_list(p_has_items => true)') AS list_c2c \gset
SELECT pg_temp.do_assert(
  (SELECT is_ignored AND deleted_at IS NULL FROM public.orders WHERE customer_id = :'c_ignored'::uuid)
  AND (:'dash_c2c'::jsonb->'kpis'->>'pending_orders')::int = 2
  AND (:'list_c2c'::jsonb->'data'->'pagination'->>'total_count')::int = 2,
  'C2: ignored order (is_ignored = true) with pending item IS counted: dash='
  || (:'dash_c2c'::jsonb->'kpis'->>'pending_orders') || ', list=' || (:'list_c2c'::jsonb->'data'->'pagination'->>'total_count'));

-- C2d: orders.status <> 'OPEN' ('DISPATCHED') with pending item
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.do_assert(
  public.add_item_to_order(p_grn_item_id => :'lot_ds'::uuid, p_quantity => 2, p_customer_id => :'c_dispatched'::uuid)->>'success' = 'true',
  'fixture non-OPEN-order line added');
RESET ROLE;
UPDATE public.orders SET status = 'DISPATCHED' WHERE customer_id = :'c_dispatched'::uuid;

SELECT pg_temp.do_as(:'admin_claims'::jsonb, 'SELECT public.get_operations_dashboard(CURRENT_DATE - 30, CURRENT_DATE)') AS dash_c2d,
       pg_temp.do_as(:'admin_claims'::jsonb, 'SELECT public.get_orders_list(p_has_items => true)') AS list_c2d \gset
SELECT pg_temp.do_assert(
  (SELECT status = 'DISPATCHED' AND deleted_at IS NULL FROM public.orders WHERE customer_id = :'c_dispatched'::uuid)
  AND (:'dash_c2d'::jsonb->'kpis'->>'pending_orders')::int = 3
  AND (:'list_c2d'::jsonb->'data'->'pagination'->>'total_count')::int = 3,
  'C2: non-OPEN order (status = DISPATCHED) with pending item IS counted: dash='
  || (:'dash_c2d'::jsonb->'kpis'->>'pending_orders') || ', list=' || (:'list_c2d'::jsonb->'data'->'pagination'->>'total_count'));

-- C2a: active customer OPEN order with one pending and one cancelled line (counted once)
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.do_assert(
  public.add_item_to_order(p_grn_item_id => :'lot_op1'::uuid, p_quantity => 2, p_customer_id => :'c_open'::uuid)->>'success' = 'true'
  AND public.add_item_to_order(p_grn_item_id => :'lot_op2'::uuid, p_quantity => 2, p_customer_id => :'c_open'::uuid)->>'success' = 'true',
  'fixture active open-order lines added');
RESET ROLE;
SELECT id AS ord_open FROM public.orders WHERE customer_id = :'c_open'::uuid \gset
UPDATE public.order_items SET item_status = 'cancelled' WHERE order_id = :'ord_open'::uuid AND grn_items_id = :'lot_op2'::uuid;

-- ===== C5. Exact parity across the full 8-customer fixture set (administrator and supervisor) =====
SELECT pg_temp.do_as(:'admin_claims'::jsonb, 'SELECT public.get_operations_dashboard(CURRENT_DATE - 30, CURRENT_DATE)') AS dash_admin,
       pg_temp.do_as(:'admin_claims'::jsonb, $q$SELECT public.get_operations_dashboard(DATE '2020-01-01', DATE '2020-01-02')$q$) AS dash_admin_past,
       pg_temp.do_as(:'admin_claims'::jsonb, 'SELECT public.get_orders_list(p_has_items => true)') AS list_admin,
       pg_temp.do_as(:'sup_claims'::jsonb, 'SELECT public.get_operations_dashboard(CURRENT_DATE - 30, CURRENT_DATE)') AS dash_sup,
       pg_temp.do_as(:'sup_claims'::jsonb, 'SELECT public.get_orders_list(p_has_items => true)') AS list_sup \gset

SELECT pg_temp.do_assert(
  (:'dash_admin'::jsonb->'kpis'->>'pending_orders')::int = 4
  AND (:'dash_admin_past'::jsonb->'kpis'->>'pending_orders')::int = 4
  AND (:'dash_admin'::jsonb->'kpis'->>'pending_orders')::int = (:'list_admin'::jsonb->'data'->'pagination'->>'total_count')::int
  AND pg_temp.do_list_customer_ids(:'list_admin'::jsonb) = (
    SELECT array_agg(id ORDER BY id) FROM (VALUES (:'c_open'::uuid), (:'c_deact'::uuid), (:'c_ignored'::uuid), (:'c_dispatched'::uuid)) v(id)
  ),
  'C5: administrator parity across full fixture set (expected 4): dash='
  || (:'dash_admin'::jsonb->'kpis'->>'pending_orders')
  || ', past=' || (:'dash_admin_past'::jsonb->'kpis'->>'pending_orders')
  || ', list=' || (:'list_admin'::jsonb->'data'->'pagination'->>'total_count'));

SELECT pg_temp.do_assert(
  (:'dash_sup'::jsonb->'kpis'->>'pending_orders')::int = 4
  AND (:'dash_sup'::jsonb->'kpis'->>'pending_orders')::int = (:'list_sup'::jsonb->'data'->'pagination'->>'total_count')::int
  AND pg_temp.do_list_customer_ids(:'list_sup'::jsonb) = (
    SELECT array_agg(id ORDER BY id) FROM (VALUES (:'c_open'::uuid), (:'c_deact'::uuid), (:'c_ignored'::uuid), (:'c_dispatched'::uuid)) v(id)
  ),
  'C5: supervisor parity across full fixture set (expected 4): dash='
  || (:'dash_sup'::jsonb->'kpis'->>'pending_orders')
  || ', list=' || (:'list_sup'::jsonb->'data'->'pagination'->>'total_count'));

-- ===== C6. Existing authorization guard on get_operations_dashboard refuses staff and customer roles =====
SELECT pg_temp.do_as(:'staff_claims'::jsonb, 'SELECT public.get_operations_dashboard(CURRENT_DATE - 30, CURRENT_DATE)') AS dash_staff,
       pg_temp.do_as(:'cust_claims'::jsonb, 'SELECT public.get_operations_dashboard(CURRENT_DATE - 30, CURRENT_DATE)') AS dash_cust \gset

SELECT pg_temp.do_assert(
  :'dash_staff'::jsonb->>'state' = '42501'
  AND :'dash_cust'::jsonb->>'state' = '42501',
  'C6: unauthorized roles (staff, customer) refused by authorize_rpc (42501): staff='
  || :'dash_staff' || ', cust=' || :'dash_cust');

ROLLBACK;
\echo 'WH-502 dashboard open orders count checks passed.'
