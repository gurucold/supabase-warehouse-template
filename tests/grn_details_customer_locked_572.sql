-- WH-572 (migration topic "grn details customer locked"): public.get_grn_details(uuid) exposes
-- data.grn.customer_locked (boolean) with exact parity against update_grn / apply_grn_changes's
-- customer-lock predicate (any dispatch_trl row, any invoice row including cancelled/deleted, or
-- an order_items row on a non-deleted order).
-- Covers:
--   Case 1: Fresh GRN (no dispatch, no invoice, no order) -> customer_locked = false (customer change succeeds).
--   Case 2: GRN with ONLY a cancelled invoice (cancelled_at IS NOT NULL, 0 dispatch_trl, 0 order_items) -> true (refused).
--   Case 3: GRN with ONLY a deleted invoice (deleted_at IS NOT NULL, 0 dispatch_trl, 0 order_items) -> true (refused).
--   Case 4: GRN with ONLY a dispatch_trl on a deleted dispatch (dispatch.deleted_at IS NOT NULL) -> true (refused).
--   Case 5: GRN with ONLY an order_items row on a non-deleted order -> true (refused);
--           GRN with ONLY an order_items row on a deleted order (orders.deleted_at IS NOT NULL) -> false (allowed).
--   Case 6: Role/auth checks: admin/supervisor/staff agree; customer sees own GRNs (including deleted-dispatch
--           lock), is refused another customer's GRN, and unauthenticated caller is refused by authorize_rpc.
-- Fictional data; runs only in migrations.sh's disposable, network-disabled database; every row rolls back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.cl_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF NOT COALESCE(ok, false) THEN
    RAISE EXCEPTION 'grn details customer locked 572: %', label;
  END IF;
END $$;

CREATE FUNCTION pg_temp.cl_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE challenge jsonb; login jsonb; claims jsonb;
BEGIN
  challenge := public.operator_prepare_otp(phone);
  PERFORM pg_temp.cl_assert(challenge->>'success' = 'true', 'challenge for ' || phone);
  PERFORM public.operator_finish_otp((challenge#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  login := public.operator_verify_otp(phone, challenge#>>'{data,otp_code}');
  PERFORM pg_temp.cl_assert(login#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', s.id)
    INTO claims
    FROM public.user_profiles p
    JOIN warehouse_security.refresh_sessions s ON s.user_id = p.auth_user_id
   WHERE p.mobile = warehouse_security.normalize_phone(phone)
   ORDER BY s.created_at DESC
   LIMIT 1;
  RETURN claims;
END $$;

CREATE FUNCTION pg_temp.cl_as(claims jsonb, statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  PERFORM set_config('request.jwt.claims', COALESCE(claims::text, ''), true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN
    EXECUTE 'RESET ROLE';
    RETURN jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE);
  END;
  EXECUTE 'RESET ROLE';
  RETURN answer;
END $$;

CREATE FUNCTION pg_temp.cl_details(claims jsonb, grn_id uuid) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.cl_as(claims, format('SELECT public.get_grn_details(%L::uuid)', grn_id))
$$;

CREATE FUNCTION pg_temp.cl_locked(answer jsonb) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.cl_assert(
    answer->>'success' = 'true'
    AND (answer#>'{data,grn}') ? 'customer_locked'
    AND jsonb_typeof(answer#>'{data,grn,customer_locked}') = 'boolean',
    'customer_locked must be a JSON boolean on success: ' || left(answer::text, 300));
  RETURN (answer#>>'{data,grn,customer_locked}')::boolean;
END $$;

CREATE FUNCTION pg_temp.cl_try_update_customer(claims jsonb, grn_id uuid, target_cust uuid, target_name text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.cl_as(claims, format(
    'SELECT public.update_grn(p_grn_id => %L::uuid, p_customer_id => %L::uuid, p_customer_name => %L, p_items => %L::jsonb)',
    grn_id, target_cust, target_name,
    (SELECT jsonb_agg(jsonb_build_object('id', t.id, 'item_id', t.item_id, 'item_name', t.item_name,
                                         'packaging', t.packaging, 'qty', t.qty, 'weight', t.weight) ORDER BY t.id)
       FROM public.goodsreceived_trl t WHERE t.gr_id = grn_id)::text))
$$;

CREATE FUNCTION pg_temp.cl_try_apply_customer(claims jsonb, grn_id uuid, from_cust uuid, from_name text, to_cust uuid, to_name text, req_key text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.cl_as(claims, format(
    'SELECT public.apply_grn_changes(%L::uuid, %L::jsonb, %L)',
    grn_id,
    jsonb_build_object(
      'v', 1, 'grnId', grn_id,
      'loadedAt', (SELECT updated_at FROM public.goodsreceived WHERE id = grn_id),
      'recordedAt', now(),
      'header', jsonb_build_object('customer_id', jsonb_build_object(
        'from', jsonb_build_object('id', from_cust, 'name', from_name),
        'to', jsonb_build_object('id', to_cust, 'name', to_name)))),
    req_key))
$$;

-- ---------------------------------------------------------------------------
-- 1. Function metadata & grants
-- ---------------------------------------------------------------------------
SELECT pg_temp.cl_assert(
  count(*) = 1
  AND bool_and(p.prosecdef)
  AND bool_and(pg_get_functiondef(p.oid) ~ 'BEGIN\s+PERFORM warehouse_security\.authorize_rpc\(''get_grn_details'',')
  AND bool_and(has_function_privilege('authenticated', p.oid, 'EXECUTE'))
  AND bool_and(has_function_privilege('service_role', p.oid, 'EXECUTE'))
  AND bool_and(NOT has_function_privilege('anon', p.oid, 'EXECUTE'))
  AND bool_and(NOT has_function_privilege('public', p.oid, 'EXECUTE')),
  'get_grn_details keeps SECURITY DEFINER, authorize_rpc, and grants')
  FROM pg_proc p
 WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'get_grn_details';

-- ---------------------------------------------------------------------------
-- 2. Fixture
-- ---------------------------------------------------------------------------
INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'),
  ('demo_auth_enabled', 'false')
  ON CONFLICT (key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config
   SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
       msg91_template_id = '0000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST'
 WHERE id = (SELECT id FROM public.sms_config ORDER BY id DESC LIMIT 1);

SELECT warehouse_security.bootstrap_first_admin('9888885721', 'Lock572 Admin') AS admin_user \gset
SELECT id AS admin_profile FROM public.user_profiles WHERE auth_user_id = :'admin_user'::uuid \gset
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
  (gen_random_uuid(), '919888885722', 'Lock572 Supervisor', 'supervisor', true, 'approved'),
  (gen_random_uuid(), '919888885723', 'Lock572 Staff', 'staff', true, 'approved'),
  (gen_random_uuid(), '919888885724', 'Lock572 Cust A', 'customer', true, 'approved'),
  (gen_random_uuid(), '919888885725', 'Lock572 Cust B', 'customer', true, 'approved');

SELECT pg_temp.cl_login('9888885721') AS admin_claims \gset
SELECT pg_temp.cl_login('919888885722') AS sup_claims \gset
SELECT pg_temp.cl_login('919888885723') AS staff_claims \gset
SELECT pg_temp.cl_login('919888885724') AS cust_a_claims \gset
SELECT pg_temp.cl_login('919888885725') AS cust_b_claims \gset

SELECT warehouse_security.apply_document_numbering('grn', '{"scheme":"free"}', NULL) AS _ \gset
INSERT INTO public.customers(name, mobile) VALUES ('Lock572 Alpha', '9888885731') RETURNING id AS alpha \gset
INSERT INTO public.customers(name, mobile) VALUES ('Lock572 Beta', '9888885732') RETURNING id AS beta \gset
INSERT INTO public.items(name, packaging) VALUES ('Lock572 Pepper', 'Bag') RETURNING id AS pepper \gset
INSERT INTO public.users_customers_new(user_profile_id, customer_id, active)
  SELECT id, :'alpha'::uuid, true FROM public.user_profiles WHERE mobile = '919888885724';
INSERT INTO public.users_customers_new(user_profile_id, customer_id, active)
  SELECT id, :'beta'::uuid, true FROM public.user_profiles WHERE mobile = '919888885725';

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;

SELECT pg_temp.cl_assert(public.save_grn(
  p_gr_no => r.gr_no, p_date => '2026-04-01T12:00:00+05:30'::timestamptz,
  p_customer_id => r.cust_id, p_customer_name => r.cust_name,
  p_sender_name => 'Lock572 Sender', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'Lock572 Admin',
  p_pricing_mode => 'MONTHLY', p_idempotency_key => 'wh572-' || r.gr_no,
  p_items => jsonb_build_array(jsonb_build_object(
    'item_id', :'pepper', 'item_name', 'Lock572 Pepper', 'packaging', 'Bag', 'qty', 10, 'weight', 5, 'package_mark', r.gr_no || '-1'
  )))->>'success' = 'true', 'save ' || r.gr_no)
FROM (VALUES
  ('G572F', :'alpha'::uuid, 'Lock572 Alpha'),
  ('G572C', :'alpha'::uuid, 'Lock572 Alpha'),
  ('G572DI', :'alpha'::uuid, 'Lock572 Alpha'),
  ('G572DD', :'alpha'::uuid, 'Lock572 Alpha'),
  ('G572OL', :'alpha'::uuid, 'Lock572 Alpha'),
  ('G572OD', :'beta'::uuid, 'Lock572 Beta')
) AS r(gr_no, cust_id, cust_name);

RESET ROLE;

SELECT id AS g_fresh FROM public.goodsreceived WHERE gr_no = 'G572F' \gset
SELECT id AS g_canc FROM public.goodsreceived WHERE gr_no = 'G572C' \gset
SELECT id AS g_del_inv FROM public.goodsreceived WHERE gr_no = 'G572DI' \gset
SELECT id AS g_del_disp FROM public.goodsreceived WHERE gr_no = 'G572DD' \gset
SELECT id AS g_ord_live FROM public.goodsreceived WHERE gr_no = 'G572OL' \gset
SELECT id AS g_ord_del FROM public.goodsreceived WHERE gr_no = 'G572OD' \gset

SELECT id AS lot_dd FROM public.goodsreceived_trl WHERE gr_id = :'g_del_disp'::uuid \gset
SELECT id AS lot_ol FROM public.goodsreceived_trl WHERE gr_id = :'g_ord_live'::uuid \gset
SELECT id AS lot_od FROM public.goodsreceived_trl WHERE gr_id = :'g_ord_del'::uuid \gset

-- Case 2 setup: G572C gets ONLY a cancelled invoice (no dispatch_trl, no order_items).
INSERT INTO public.invoice (inv_fin_year, inv_no, gr_id, gr_no, customer_id, customer_name, inv_date, total, tax_amount, discount, duration_mode)
VALUES (2026, 95721, :'g_canc'::uuid, 'G572C', :'alpha'::uuid, 'Lock572 Alpha', '2026-04-02T12:00:00+05:30', 0, 0, 0, 'legacy')
RETURNING id AS inv_canc \gset
SELECT pg_temp.cl_assert(
  pg_temp.cl_as(:'admin_claims'::jsonb, format('SELECT public.cancel_invoice(%L::uuid, %L, NULL)', :'inv_canc', 'WH-572 cancel test'))->>'success' = 'true',
  'cancel G572C invoice');

-- Case 3 setup: G572DI gets ONLY a deleted invoice (no dispatch_trl, no order_items).
INSERT INTO public.invoice (inv_fin_year, inv_no, gr_id, gr_no, customer_id, customer_name, inv_date, total, tax_amount, discount, duration_mode, deleted_at, deleted_by)
VALUES (2026, 95722, :'g_del_inv'::uuid, 'G572DI', :'alpha'::uuid, 'Lock572 Alpha', '2026-04-02T12:00:00+05:30', 0, 0, 0, 'legacy', now(), :'admin_profile'::uuid);

-- Case 4 setup: G572DD gets ONLY a dispatch_trl row on a deleted dispatch (no invoice, no order_items).
SELECT pg_temp.cl_assert(
  pg_temp.cl_as(:'admin_claims'::jsonb, format(
    'SELECT public.create_dispatch_with_stock_check(%L::jsonb, ARRAY[%L::jsonb], false, 0, %L)',
    jsonb_build_object('disp_no', 'D572DD', 'disp_date', '2026-04-03T12:00:00+05:30',
      'customer_id', :'alpha', 'customer_name', 'Lock572 Alpha', 'supervisor_id', :'admin_profile', 'supervisor_name', 'Lock572 Admin'),
    jsonb_build_object('gr_trl_id', :'lot_dd', 'disp_qty', 3),
    'wh572-disp-dd'))->>'success' = 'true',
  'create dispatch D572DD');
UPDATE public.dispatch SET deleted_at = now(), deleted_by = :'admin_profile'::uuid WHERE disp_no = 'D572DD';

-- Case 5a setup: G572OL gets ONLY an order item on a non-deleted order (no dispatch_trl, no invoice).
SELECT pg_temp.cl_assert(
  pg_temp.cl_as(:'admin_claims'::jsonb, format(
    'SELECT public.add_item_to_order(p_grn_item_id => %L::uuid, p_quantity => 2, p_customer_id => %L::uuid)',
    :'lot_ol', :'alpha'))->>'success' = 'true',
  'add G572OL to live order');

-- Case 5b setup: G572OD gets ONLY an order item on a deleted order (no dispatch_trl, no invoice).
SELECT pg_temp.cl_assert(
  pg_temp.cl_as(:'admin_claims'::jsonb, format(
    'SELECT public.add_item_to_order(p_grn_item_id => %L::uuid, p_quantity => 2, p_customer_id => %L::uuid)',
    :'lot_od', :'beta'))->>'success' = 'true',
  'add G572OD to Beta order');
UPDATE public.orders SET deleted_at = now(), deleted_by = :'admin_profile'::uuid WHERE customer_id = :'beta'::uuid;

-- Verify each fixture isolates its exact single predicate.
SELECT pg_temp.cl_assert(
  NOT EXISTS (SELECT 1 FROM public.dispatch_trl WHERE gr_id IN (:'g_fresh'::uuid, :'g_canc'::uuid, :'g_del_inv'::uuid, :'g_ord_live'::uuid, :'g_ord_del'::uuid))
  AND NOT EXISTS (SELECT 1 FROM public.invoice WHERE gr_id IN (:'g_fresh'::uuid, :'g_del_disp'::uuid, :'g_ord_live'::uuid, :'g_ord_del'::uuid))
  AND EXISTS (SELECT 1 FROM public.invoice WHERE gr_id = :'g_canc'::uuid AND cancelled_at IS NOT NULL AND deleted_at IS NULL)
  AND EXISTS (SELECT 1 FROM public.invoice WHERE gr_id = :'g_del_inv'::uuid AND deleted_at IS NOT NULL AND cancelled_at IS NULL)
  AND EXISTS (SELECT 1 FROM public.dispatch_trl dt JOIN public.dispatch d ON d.id = dt.disp_id WHERE dt.gr_id = :'g_del_disp'::uuid AND d.deleted_at IS NOT NULL)
  AND EXISTS (SELECT 1 FROM public.order_items oi JOIN public.orders o ON o.id = oi.order_id WHERE oi.grn_items_id = :'lot_ol'::uuid AND o.deleted_at IS NULL)
  AND EXISTS (SELECT 1 FROM public.order_items oi JOIN public.orders o ON o.id = oi.order_id WHERE oi.grn_items_id = :'lot_od'::uuid AND o.deleted_at IS NOT NULL),
  'fixture predicates are strictly isolated');

-- ---------------------------------------------------------------------------
-- 3. Case 1: Fresh GRN -> customer_locked = false, update_grn & apply_grn_changes allow change
-- ---------------------------------------------------------------------------
SELECT pg_temp.cl_assert(
  NOT pg_temp.cl_locked(pg_temp.cl_details(:'admin_claims'::jsonb, :'g_fresh'::uuid)),
  'Case 1: fresh GRN reports customer_locked = false');

SAVEPOINT sp_fresh_upd;
SELECT pg_temp.cl_try_update_customer(:'admin_claims'::jsonb, :'g_fresh'::uuid, :'beta'::uuid, 'Lock572 Beta') AS upd_fresh \gset
SELECT pg_temp.cl_assert(
  :'upd_fresh'::jsonb->>'success' = 'true'
  AND (SELECT customer_id = :'beta'::uuid FROM public.goodsreceived WHERE id = :'g_fresh'::uuid),
  'Case 1 parity: update_grn allows customer change when customer_locked = false: ' || :'upd_fresh');
ROLLBACK TO SAVEPOINT sp_fresh_upd;

SAVEPOINT sp_fresh_app;
SELECT pg_temp.cl_try_apply_customer(:'admin_claims'::jsonb, :'g_fresh'::uuid, :'alpha'::uuid, 'Lock572 Alpha', :'beta'::uuid, 'Lock572 Beta', 'wh572-app-fresh') AS app_fresh \gset
SELECT pg_temp.cl_assert(
  :'app_fresh'::jsonb->>'success' = 'true'
  AND (SELECT customer_id = :'beta'::uuid FROM public.goodsreceived WHERE id = :'g_fresh'::uuid),
  'Case 1 parity: apply_grn_changes allows customer change when customer_locked = false: ' || :'app_fresh');
ROLLBACK TO SAVEPOINT sp_fresh_app;

-- ---------------------------------------------------------------------------
-- 4. Case 2: Cancelled invoice only -> customer_locked = true, customer change refused
-- ---------------------------------------------------------------------------
SELECT pg_temp.cl_assert(
  pg_temp.cl_locked(pg_temp.cl_details(:'admin_claims'::jsonb, :'g_canc'::uuid)),
  'Case 2: GRN with only a cancelled invoice reports customer_locked = true');

SELECT pg_temp.cl_try_update_customer(:'admin_claims'::jsonb, :'g_canc'::uuid, :'beta'::uuid, 'Lock572 Beta') AS upd_canc \gset
SELECT pg_temp.cl_try_apply_customer(:'admin_claims'::jsonb, :'g_canc'::uuid, :'alpha'::uuid, 'Lock572 Alpha', :'beta'::uuid, 'Lock572 Beta', 'wh572-app-canc') AS app_canc \gset
SELECT pg_temp.cl_assert(
  :'upd_canc'::jsonb->>'raised' = 'Cannot change the customer of a GRN that has dispatches, invoices or order items'
  AND :'app_canc'::jsonb->>'success' = 'false'
  AND :'app_canc'::jsonb->>'reason' = 'GRN_CUSTOMER_LOCKED'
  AND :'app_canc'::jsonb#>>'{refused,0,code}' = 'GRN_CUSTOMER_LOCKED'
  AND (SELECT customer_id = :'alpha'::uuid FROM public.goodsreceived WHERE id = :'g_canc'::uuid),
  'Case 2 parity: cancelled invoice locks customer in update_grn and apply_grn_changes');

-- ---------------------------------------------------------------------------
-- 5. Case 3: Deleted invoice only -> customer_locked = true, customer change refused
-- ---------------------------------------------------------------------------
SELECT pg_temp.cl_assert(
  pg_temp.cl_locked(pg_temp.cl_details(:'admin_claims'::jsonb, :'g_del_inv'::uuid)),
  'Case 3: GRN with only a deleted invoice reports customer_locked = true');

SELECT pg_temp.cl_try_update_customer(:'admin_claims'::jsonb, :'g_del_inv'::uuid, :'beta'::uuid, 'Lock572 Beta') AS upd_di \gset
SELECT pg_temp.cl_try_apply_customer(:'admin_claims'::jsonb, :'g_del_inv'::uuid, :'alpha'::uuid, 'Lock572 Alpha', :'beta'::uuid, 'Lock572 Beta', 'wh572-app-di') AS app_di \gset
SELECT pg_temp.cl_assert(
  :'upd_di'::jsonb->>'raised' = 'Cannot change the customer of a GRN that has dispatches, invoices or order items'
  AND :'app_di'::jsonb->>'success' = 'false'
  AND :'app_di'::jsonb->>'reason' = 'GRN_CUSTOMER_LOCKED'
  AND :'app_di'::jsonb#>>'{refused,0,code}' = 'GRN_CUSTOMER_LOCKED'
  AND (SELECT customer_id = :'alpha'::uuid FROM public.goodsreceived WHERE id = :'g_del_inv'::uuid),
  'Case 3 parity: deleted invoice locks customer in update_grn and apply_grn_changes');

-- ---------------------------------------------------------------------------
-- 6. Case 4: Deleted dispatch only (dispatch_trl present) -> customer_locked = true, refused
-- ---------------------------------------------------------------------------
SELECT pg_temp.cl_assert(
  pg_temp.cl_locked(pg_temp.cl_details(:'admin_claims'::jsonb, :'g_del_disp'::uuid)),
  'Case 4: GRN with only a dispatch_trl on a deleted dispatch reports customer_locked = true');

SELECT pg_temp.cl_try_update_customer(:'admin_claims'::jsonb, :'g_del_disp'::uuid, :'beta'::uuid, 'Lock572 Beta') AS upd_dd \gset
SELECT pg_temp.cl_try_apply_customer(:'admin_claims'::jsonb, :'g_del_disp'::uuid, :'alpha'::uuid, 'Lock572 Alpha', :'beta'::uuid, 'Lock572 Beta', 'wh572-app-dd') AS app_dd \gset
SELECT pg_temp.cl_assert(
  :'upd_dd'::jsonb->>'raised' = 'Cannot change the customer of a GRN that has dispatches, invoices or order items'
  AND :'app_dd'::jsonb->>'success' = 'false'
  AND :'app_dd'::jsonb->>'reason' = 'GRN_CUSTOMER_LOCKED'
  AND :'app_dd'::jsonb#>>'{refused,0,code}' = 'GRN_CUSTOMER_LOCKED'
  AND (SELECT customer_id = :'alpha'::uuid FROM public.goodsreceived WHERE id = :'g_del_disp'::uuid),
  'Case 4 parity: deleted dispatch line locks customer in update_grn and apply_grn_changes');

-- ---------------------------------------------------------------------------
-- 7. Case 5: Live order locks (true, refused); deleted order does NOT lock (false, allowed)
-- ---------------------------------------------------------------------------
SELECT pg_temp.cl_assert(
  pg_temp.cl_locked(pg_temp.cl_details(:'admin_claims'::jsonb, :'g_ord_live'::uuid)),
  'Case 5a: GRN with order item on non-deleted order reports customer_locked = true');

SELECT pg_temp.cl_try_update_customer(:'admin_claims'::jsonb, :'g_ord_live'::uuid, :'beta'::uuid, 'Lock572 Beta') AS upd_ol \gset
SELECT pg_temp.cl_try_apply_customer(:'admin_claims'::jsonb, :'g_ord_live'::uuid, :'alpha'::uuid, 'Lock572 Alpha', :'beta'::uuid, 'Lock572 Beta', 'wh572-app-ol') AS app_ol \gset
SELECT pg_temp.cl_assert(
  :'upd_ol'::jsonb->>'raised' = 'Cannot change the customer of a GRN that has dispatches, invoices or order items'
  AND :'app_ol'::jsonb->>'success' = 'false'
  AND :'app_ol'::jsonb->>'reason' = 'GRN_CUSTOMER_LOCKED'
  AND :'app_ol'::jsonb#>>'{refused,0,code}' = 'GRN_CUSTOMER_LOCKED'
  AND (SELECT customer_id = :'alpha'::uuid FROM public.goodsreceived WHERE id = :'g_ord_live'::uuid),
  'Case 5a parity: live order locks customer in update_grn and apply_grn_changes');

SELECT pg_temp.cl_assert(
  NOT pg_temp.cl_locked(pg_temp.cl_details(:'admin_claims'::jsonb, :'g_ord_del'::uuid)),
  'Case 5b: GRN with order item only on a deleted order reports customer_locked = false');

SAVEPOINT sp_ord_del_upd;
SELECT pg_temp.cl_try_update_customer(:'admin_claims'::jsonb, :'g_ord_del'::uuid, :'alpha'::uuid, 'Lock572 Alpha') AS upd_od \gset
SELECT pg_temp.cl_assert(
  :'upd_od'::jsonb->>'success' = 'true'
  AND (SELECT customer_id = :'alpha'::uuid FROM public.goodsreceived WHERE id = :'g_ord_del'::uuid),
  'Case 5b parity: update_grn allows customer change when only a deleted order references the GRN: ' || :'upd_od');
ROLLBACK TO SAVEPOINT sp_ord_del_upd;

SAVEPOINT sp_ord_del_app;
SELECT pg_temp.cl_try_apply_customer(:'admin_claims'::jsonb, :'g_ord_del'::uuid, :'beta'::uuid, 'Lock572 Beta', :'alpha'::uuid, 'Lock572 Alpha', 'wh572-app-od') AS app_od \gset
SELECT pg_temp.cl_assert(
  :'app_od'::jsonb->>'success' = 'true'
  AND (SELECT customer_id = :'alpha'::uuid FROM public.goodsreceived WHERE id = :'g_ord_del'::uuid),
  'Case 5b parity: apply_grn_changes allows customer change when only a deleted order references the GRN: ' || :'app_od');
ROLLBACK TO SAVEPOINT sp_ord_del_app;

-- ---------------------------------------------------------------------------
-- 8. Case 6: Role and authorization checks
-- ---------------------------------------------------------------------------
SELECT pg_temp.cl_assert(
  NOT pg_temp.cl_locked(pg_temp.cl_details(:'sup_claims'::jsonb, :'g_fresh'::uuid))
  AND pg_temp.cl_locked(pg_temp.cl_details(:'sup_claims'::jsonb, :'g_canc'::uuid))
  AND pg_temp.cl_locked(pg_temp.cl_details(:'sup_claims'::jsonb, :'g_del_inv'::uuid))
  AND pg_temp.cl_locked(pg_temp.cl_details(:'sup_claims'::jsonb, :'g_del_disp'::uuid))
  AND pg_temp.cl_locked(pg_temp.cl_details(:'sup_claims'::jsonb, :'g_ord_live'::uuid))
  AND NOT pg_temp.cl_locked(pg_temp.cl_details(:'sup_claims'::jsonb, :'g_ord_del'::uuid))
  AND NOT pg_temp.cl_locked(pg_temp.cl_details(:'staff_claims'::jsonb, :'g_fresh'::uuid))
  AND pg_temp.cl_locked(pg_temp.cl_details(:'staff_claims'::jsonb, :'g_canc'::uuid))
  AND pg_temp.cl_locked(pg_temp.cl_details(:'staff_claims'::jsonb, :'g_del_inv'::uuid))
  AND pg_temp.cl_locked(pg_temp.cl_details(:'staff_claims'::jsonb, :'g_del_disp'::uuid))
  AND pg_temp.cl_locked(pg_temp.cl_details(:'staff_claims'::jsonb, :'g_ord_live'::uuid))
  AND NOT pg_temp.cl_locked(pg_temp.cl_details(:'staff_claims'::jsonb, :'g_ord_del'::uuid)),
  'supervisor and staff read exact customer_locked for every case');

-- Customer A sees customer_locked on all Alpha GRNs (including deleted-dispatch lock).
SELECT pg_temp.cl_assert(
  NOT pg_temp.cl_locked(pg_temp.cl_details(:'cust_a_claims'::jsonb, :'g_fresh'::uuid))
  AND pg_temp.cl_locked(pg_temp.cl_details(:'cust_a_claims'::jsonb, :'g_canc'::uuid))
  AND pg_temp.cl_locked(pg_temp.cl_details(:'cust_a_claims'::jsonb, :'g_del_inv'::uuid))
  AND pg_temp.cl_locked(pg_temp.cl_details(:'cust_a_claims'::jsonb, :'g_del_disp'::uuid))
  AND pg_temp.cl_locked(pg_temp.cl_details(:'cust_a_claims'::jsonb, :'g_ord_live'::uuid)),
  'customer A sees customer_locked on own GRNs');

-- Customer B sees customer_locked on own Beta GRN, and cross-customer + unauthenticated calls are refused.
SELECT pg_temp.cl_assert(
  NOT pg_temp.cl_locked(pg_temp.cl_details(:'cust_b_claims'::jsonb, :'g_ord_del'::uuid)),
  'customer B sees customer_locked = false on own Beta GRN');

SELECT pg_temp.cl_details(:'cust_a_claims'::jsonb, :'g_ord_del'::uuid) AS cross_a \gset
SELECT pg_temp.cl_details(:'cust_b_claims'::jsonb, :'g_canc'::uuid) AS cross_b \gset
SELECT pg_temp.cl_details(NULL::jsonb, :'g_fresh'::uuid) AS unauth \gset

SELECT pg_temp.cl_assert(
  :'cross_a'::jsonb->>'success' = 'false' AND jsonb_typeof(:'cross_a'::jsonb->'data') = 'null'
  AND :'cross_a'::jsonb->>'message' LIKE '%Customer access denied%'
  AND :'cross_b'::jsonb->>'success' = 'false' AND jsonb_typeof(:'cross_b'::jsonb->'data') = 'null'
  AND :'cross_b'::jsonb->>'message' LIKE '%Customer access denied%'
  AND :'unauth'::jsonb->>'success' = 'false' AND jsonb_typeof(:'unauth'::jsonb->'data') = 'null'
  AND :'unauth'::jsonb->>'message' LIKE '%Active account required%',
  'cross-customer and unauthenticated callers are refused by authorize_rpc');

ROLLBACK;
SELECT 'grn details customer locked 572: passed' AS result;
