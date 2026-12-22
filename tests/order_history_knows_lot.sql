-- WH-729 (order_history_knows_lot):
--   1. New entries write grn_item_id in cart_items (record_order_revision, remove_item_from_order,
--      clear_reused_order_lines, delete_grn_safe, including quantity-0 lines).
--   2. Two look-alike lots (same GRN, item, package_mark; different rack/weight): zero phantom swaps,
--      each entry shows its own rack and weight.
--   3. Old entries without grn_item_id: unsure look-alike entries omitted, non-look-alike lines unchanged,
--      first new save shows no false "added"; single-lot entry settled by later dispatch shown properly.
--   4. Two imported GRNs of different customers X and Y sharing gr_no, item_name, package_mark:
--      customer Y never sees X's rack, weight, or received qty (old or new entries); Y asking for X refused.
--   5. Product ruling (overrides plan line 103): an old "Dispatch deleted" entry with no grn_item_id
--      that fits several lots (same GRN or two customers) IS shown, with grn_item_rack = '' and
--      grn_item_weight = 0, and values taken strictly from the entry itself.
--   6. Pagination (pages of 20 sum cleanly to full list including identical timestamps) and filters
--      (p_user_id, p_date_from, p_date_to, p_change_type, alone and combined) as customer, staff, admin.
-- Fictional data; runs only in migrations.sh's disposable, network-disabled database. All rows roll back.
\set ON_ERROR_STOP on
BEGIN;
UPDATE warehouse_security.document_numbering SET "check" = false WHERE document_type <> 'invoice';

CREATE FUNCTION pg_temp.ohl_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'order_history_knows_lot: %', label; END IF; END $$;

CREATE FUNCTION pg_temp.ohl_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.ohl_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.ohl_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
    WHERE p.mobile = warehouse_security.normalize_phone(phone) ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
END $$;

CREATE FUNCTION pg_temp.ohl_try(statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  BEGIN EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN RETURN jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE); END;
  RETURN answer;
END $$;

INSERT INTO warehouse_security.auth_config(key, value) VALUES
 ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
 ('auth_mode', 'operator'), ('demo_auth_enabled', 'false')
 ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
 msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST';

SELECT warehouse_security.bootstrap_first_admin('9888872901', 'OHL Admin') AS admin_user \gset
SELECT id AS admin_profile FROM public.user_profiles WHERE auth_user_id = :'admin_user'::uuid \gset
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
 (gen_random_uuid(), '919888872902', 'OHL Staff', 'staff', true, 'approved'),
 (gen_random_uuid(), '919888872903', 'OHL Customer Y User', 'customer', true, 'approved');
SELECT id AS staff_profile FROM public.user_profiles WHERE mobile = '919888872902' \gset
SELECT pg_temp.ohl_login('9888872901') AS admin_claims \gset
SELECT pg_temp.ohl_login('9888872902') AS staff_claims \gset
SELECT pg_temp.ohl_login('9888872903') AS cust_y_claims \gset

INSERT INTO public.customers(name, mobile) VALUES ('OHL Customer X', '9888872911') RETURNING id AS cust_x \gset
INSERT INTO public.customers(name, mobile) VALUES ('OHL Customer Y', '9888872912') RETURNING id AS cust_y \gset
INSERT INTO public.customers(name, mobile) VALUES ('OHL Customer Old2', '9888872913') RETURNING id AS cust_old2 \gset
INSERT INTO public.customers(name, mobile) VALUES ('OHL Customer Old3', '9888872914') RETURNING id AS cust_old3 \gset
INSERT INTO public.customers(name, mobile) VALUES ('OHL Customer DD5', '9888872915') RETURNING id AS cust_dd5 \gset
INSERT INTO public.customers(name, mobile) VALUES ('OHL Customer Page', '9888872916') RETURNING id AS cust_page \gset
INSERT INTO public.items(name, packaging) VALUES ('OHL Apples', 'Box') RETURNING id AS item_a \gset
INSERT INTO public.items(name, packaging) VALUES ('OHL Pears', 'Box') RETURNING id AS item_p \gset
INSERT INTO public.users_customers_new(user_profile_id, customer_id, active)
  SELECT id, :'cust_y'::uuid, true FROM public.user_profiles WHERE mobile = '919888872903';
INSERT INTO public.users_customers_new(user_profile_id, customer_id, active)
  SELECT id, :'cust_dd5'::uuid, true FROM public.user_profiles WHERE mobile = '919888872903';

-- ===========================================================================
-- Case 1 (S9): Two look-alike lots of one GRN (same item & package_mark, distinct rack & weight)
--   + verify grn_item_id written by record_order_revision, remove_item_from_order,
--     clear_reused_order_lines, and delete_grn_safe (including qty-0 lines).
-- ===========================================================================
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.save_grn(
  p_sender_name => 'Fixture Sender', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'OHL Admin',
  p_gr_no => 'S9G1', p_date => now() - interval '5 days', p_customer_id => :'cust_y'::uuid, p_customer_name => 'OHL Customer Y',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_a', 'item_name', 'OHL Apples', 'packaging', 'Box', 'qty', 50, 'weight', 20, 'rack', 'R-LOT1', 'package_mark', 'SAME'),
    jsonb_build_object('item_id', :'item_a', 'item_name', 'OHL Apples', 'packaging', 'Box', 'qty', 60, 'weight', 35, 'rack', 'R-LOT2', 'package_mark', 'SAME'),
    jsonb_build_object('item_id', :'item_p', 'item_name', 'OHL Pears',  'packaging', 'Box', 'qty', 40, 'weight', 15, 'rack', 'R-PEAR', 'package_mark', 'PM-P')),
  p_idempotency_key => 'ohl-s9g1') AS grn_s9 \gset
-- A second GRN solely to test delete_grn_safe writing grn_item_id on qty-0 lines.
SELECT public.save_grn(
  p_sender_name => 'Fixture Sender', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'OHL Admin',
  p_gr_no => 'S9DEL', p_date => now() - interval '5 days', p_customer_id => :'cust_y'::uuid, p_customer_name => 'OHL Customer Y',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_p', 'item_name', 'OHL Pears', 'packaging', 'Box', 'qty', 10, 'weight', 12, 'rack', 'R-DEL', 'package_mark', 'DEL-M')),
  p_idempotency_key => 'ohl-s9del') AS grn_del \gset
RESET ROLE;

SELECT id AS grn_s9_id FROM public.goodsreceived WHERE gr_no = 'S9G1' \gset
SELECT id AS grn_del_id FROM public.goodsreceived WHERE gr_no = 'S9DEL' \gset
SELECT id AS lot1 FROM public.goodsreceived_trl WHERE gr_id = :'grn_s9_id'::uuid AND rack = 'R-LOT1' \gset
SELECT id AS lot2 FROM public.goodsreceived_trl WHERE gr_id = :'grn_s9_id'::uuid AND rack = 'R-LOT2' \gset
SELECT id AS lot_p FROM public.goodsreceived_trl WHERE gr_id = :'grn_s9_id'::uuid AND rack = 'R-PEAR' \gset
SELECT id AS lot_del FROM public.goodsreceived_trl WHERE gr_id = :'grn_del_id'::uuid \gset

-- Add lot1 (10), lot2 (25), lot_p (5), change lot_p (7), remove lot1, add lot1 again (12),
-- dispatch lot1 (4), edit dispatch lot1 (4->6), delete dispatch.
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_or_create_cart(:'cust_y'::uuid) AS order_s9 \gset
SELECT pg_temp.ohl_assert(public.add_item_to_order(:'order_s9'::uuid, :'lot1'::uuid, 10)->>'success' = 'true', 'add lot1=10');
SELECT pg_temp.ohl_assert(public.add_item_to_order(:'order_s9'::uuid, :'lot2'::uuid, 25)->>'success' = 'true', 'add lot2=25');
SELECT pg_temp.ohl_assert(public.add_item_to_order(:'order_s9'::uuid, :'lot_p'::uuid, 5)->>'success' = 'true', 'add pear=5');
RESET ROLE;

SELECT id AS line_p FROM public.order_items WHERE order_id = :'order_s9'::uuid AND grn_items_id = :'lot_p'::uuid \gset
SELECT id AS line_lot1 FROM public.order_items WHERE order_id = :'order_s9'::uuid AND grn_items_id = :'lot1'::uuid \gset

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.ohl_assert(public.update_order_item_quantity(:'line_p'::uuid, 7)->>'success' = 'true', 'change pear 5->7');
SELECT pg_temp.ohl_assert(public.remove_item_from_order(:'line_lot1'::uuid)->>'success' = 'true', 'remove lot1');
SELECT pg_temp.ohl_assert(public.add_item_to_order(:'order_s9'::uuid, :'lot1'::uuid, 12)->>'success' = 'true', 'add lot1 again=12');
SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object('disp_no', 'S9D1', 'disp_date', now(), 'customer_id', :'cust_y', 'customer_name', 'OHL Customer Y',
    'supervisor_id', :'admin_profile', 'supervisor_name', 'OHL Admin', 'source_order_id', :'order_s9'),
  ARRAY[jsonb_build_object('gr_trl_id', :'lot1', 'disp_qty', 4)], 0, 'ohl-s9d1') AS disp_s9 \gset
SELECT pg_temp.ohl_assert(:'disp_s9'::jsonb->>'success' = 'true', 'dispatch lot1=4');
SELECT public.update_dispatch_smart(
  (:'disp_s9'::jsonb->>'dispatch_id')::uuid,
  jsonb_build_object('disp_no', 'S9D1', 'disp_date', now(), 'customer_id', :'cust_y', 'customer_name', 'OHL Customer Y',
    'supervisor_id', :'admin_profile', 'supervisor_name', 'OHL Admin', 'source_order_id', :'order_s9'),
  ARRAY[jsonb_build_object('gr_trl_id', :'lot1', 'disp_qty', 6)]) AS upd_d \gset
SELECT pg_temp.ohl_assert(:'upd_d'::jsonb->>'success' = 'true', 'edit dispatch lot1 4->6');
SELECT pg_temp.ohl_assert(public.delete_dispatch_with_order_cleanup((:'disp_s9'::jsonb->>'dispatch_id')::uuid, :'admin_profile'::uuid)->>'success' = 'true', 'delete dispatch');
RESET ROLE;

-- Assert every cart_items line written by record_order_revision & remove_item_from_order has grn_item_id.
SELECT pg_temp.ohl_assert(
  NOT EXISTS (
    SELECT 1 FROM public.order_revisions r, jsonb_array_elements(r.entry->'cart_items') ci
    WHERE r.order_id = :'order_s9'::uuid AND r.action = 'UPDATE' AND NOT (ci ? 'grn_item_id')
  ),
  'every UPDATE cart_items line (including qty-0 removed line) carries grn_item_id');

-- Assert ZERO phantom swaps (no 25->10 or 10->25 on OHL Apples) and each Apples entry shows its own lot's rack/weight.
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_order_change_log(p_order_id => :'order_s9'::uuid, p_limit => 100) AS log_s9 \gset
RESET ROLE;
SELECT pg_temp.ohl_assert(:'log_s9'::jsonb->>'success' = 'true', 'order_s9 change log read');
SELECT pg_temp.ohl_assert(
  NOT EXISTS (
    SELECT 1 FROM jsonb_array_elements(:'log_s9'::jsonb#>'{data,changes}') c
    WHERE c->>'change_type' = 'quantity_changed' AND c->>'item_name' LIKE '%OHL Apples'
      AND ((c#>>'{change_details,quantity_change,previous_quantity}' = '25' AND c#>>'{change_details,quantity_change,new_quantity}' = '10')
        OR (c#>>'{change_details,quantity_change,previous_quantity}' = '10' AND c#>>'{change_details,quantity_change,new_quantity}' = '25'))
  ),
  'no phantom 25->10 or 10->25 swap entries for look-alike lots: ' || :'log_s9');
SELECT pg_temp.ohl_assert(
  (SELECT bool_and(
      (c#>>'{change_details,grn_details,grn_item_rack}' = 'R-LOT1' AND (c#>>'{change_details,grn_details,grn_item_weight}')::numeric = 20)
   OR (c#>>'{change_details,grn_details,grn_item_rack}' = 'R-LOT2' AND (c#>>'{change_details,grn_details,grn_item_weight}')::numeric = 35))
   FROM jsonb_array_elements(:'log_s9'::jsonb#>'{data,changes}') c
   WHERE c->>'change_type' = 'quantity_changed' AND c->>'item_name' LIKE '%OHL Apples'),
  'every OHL Apples quantity_changed entry has its exact lot rack and weight');

-- Verify clear_reused_order_lines and delete_grn_safe write grn_item_id on qty-0 lines.
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.ohl_assert(public.add_item_to_order(:'order_s9'::uuid, :'lot_del'::uuid, 3)->>'success' = 'true', 'add lot_del');
SELECT pg_temp.ohl_assert(public.delete_grn_safe(:'grn_del_id'::uuid)->>'success' = 'true', 'delete_grn_safe on S9DEL');
RESET ROLE;
SELECT pg_temp.ohl_assert(
  EXISTS (
    SELECT 1 FROM public.order_revisions r, jsonb_array_elements(r.entry->'cart_items') ci
    WHERE r.order_id = :'order_s9'::uuid AND r.action = 'grn_deleted'
      AND (ci->>'quantity')::int = 0 AND (ci->>'grn_item_id')::uuid = :'lot_del'::uuid
  ),
  'delete_grn_safe writes grn_item_id on qty-0 cart_items line');

SELECT warehouse_security.clear_reused_order_lines(:'order_s9'::uuid, :'admin_profile'::uuid);
SELECT pg_temp.ohl_assert(
  EXISTS (
    SELECT 1 FROM public.order_revisions r, jsonb_array_elements(r.entry->'cart_items') ci
    WHERE r.order_id = :'order_s9'::uuid AND r.action = 'UPDATE'
      AND (ci->>'quantity')::int = 0 AND ci ? 'grn_item_id'
  ),
  'clear_reused_order_lines writes grn_item_id on qty-0 cart_items line');

-- ===========================================================================
-- Case 2: Old entries (grn_item_id stripped) with 2 look-alike lots -> unsure omitted,
--         non-look-alike unchanged, first new save shows no false "added"
-- ===========================================================================
DELETE FROM public.orders WHERE id = :'order_s9'::uuid;
INSERT INTO public.orders(customer_id, customer_name, order_no, order_date, requested_dispatch_date, priority, status, created_by)
  VALUES (:'cust_y'::uuid, 'OHL Customer Y', 'OHL-OLD2', now() - interval '3 days', now() - interval '1 day', 'normal', 'OPEN', :'admin_profile'::uuid) RETURNING id AS order_old2 \gset
INSERT INTO public.order_revisions(order_id, changed_at, changed_by, action, entry) VALUES
  (:'order_old2'::uuid, now() - interval '2 days', :'admin_profile'::uuid, 'UPDATE', jsonb_build_object(
    'at', now() - interval '2 days', 'by', :'admin_profile', 'action', 'UPDATE',
    'cart_items', jsonb_build_array(
      jsonb_build_object('item_id', :'item_a', 'item_name', 'OHL Apples', 'quantity', 10, 'grn_no', 'S9G1', 'package_mark', 'SAME'),
      jsonb_build_object('item_id', :'item_a', 'item_name', 'OHL Apples', 'quantity', 25, 'grn_no', 'S9G1', 'package_mark', 'SAME'),
      jsonb_build_object('item_id', :'item_p', 'item_name', 'OHL Pears',  'quantity', 5,  'grn_no', 'S9G1', 'package_mark', 'PM-P')))),
  -- First new save with grn_item_id present:
  (:'order_old2'::uuid, now() - interval '1 day', :'admin_profile'::uuid, 'UPDATE', jsonb_build_object(
    'at', now() - interval '1 day', 'by', :'admin_profile', 'action', 'UPDATE',
    'cart_items', jsonb_build_array(
      jsonb_build_object('grn_item_id', :'lot1', 'item_id', :'item_a', 'item_name', 'OHL Apples', 'quantity', 10, 'grn_no', 'S9G1', 'package_mark', 'SAME'),
      jsonb_build_object('grn_item_id', :'lot2', 'item_id', :'item_a', 'item_name', 'OHL Apples', 'quantity', 25, 'grn_no', 'S9G1', 'package_mark', 'SAME'),
      jsonb_build_object('grn_item_id', :'lot_p', 'item_id', :'item_p', 'item_name', 'OHL Pears',  'quantity', 5,  'grn_no', 'S9G1', 'package_mark', 'PM-P'))));

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_order_change_log(p_order_id => :'order_old2'::uuid, p_limit => 100) AS log_old2 \gset
RESET ROLE;
SELECT pg_temp.ohl_assert(
  NOT EXISTS (
    SELECT 1 FROM jsonb_array_elements(:'log_old2'::jsonb#>'{data,changes}') c
    WHERE c->>'item_name' LIKE '%OHL Apples'
  ),
  'old unsure look-alike Apples entries omitted AND first new save shows no false added: ' || :'log_old2');
SELECT pg_temp.ohl_assert(
  (SELECT count(*) = 1 FROM jsonb_array_elements(:'log_old2'::jsonb#>'{data,changes}') c
   WHERE c->>'item_name' LIKE '%OHL Pears' AND c#>>'{change_details,quantity_change,change_type}' = 'added'),
  'non-look-alike Pears line unchanged (shown once as added): ' || :'log_old2');

-- ===========================================================================
-- Case 3: Old single-lot entry settled by a later dispatch -> right rack & weight
-- ===========================================================================
DELETE FROM public.orders WHERE id = :'order_old2'::uuid;
INSERT INTO public.orders(customer_id, customer_name, order_no, order_date, requested_dispatch_date, priority, status, created_by)
  VALUES (:'cust_y'::uuid, 'OHL Customer Y', 'OHL-OLD3', now() - interval '3 days', now() - interval '1 day', 'normal', 'OPEN', :'admin_profile'::uuid) RETURNING id AS order_old3 \gset
INSERT INTO public.order_revisions(order_id, changed_at, changed_by, action, entry) VALUES
  (:'order_old3'::uuid, now() - interval '2 days', :'admin_profile'::uuid, 'UPDATE', jsonb_build_object(
    'at', now() - interval '2 days', 'by', :'admin_profile', 'action', 'UPDATE',
    'cart_items', jsonb_build_array(
      jsonb_build_object('item_id', :'item_a', 'item_name', 'OHL Apples', 'quantity', 15, 'grn_no', 'S9G1', 'package_mark', 'SAME')))),
  (:'order_old3'::uuid, now() - interval '1 day', :'admin_profile'::uuid, 'auto_quantity_reduction', jsonb_build_object(
    'at', now() - interval '1 day', 'timestamp', now() - interval '1 day',
    'grn_item_id', :'lot2', 'previous_quantity', 15, 'new_quantity', 5, 'dispatch_no', 'OLD3-D1'));

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_order_change_log(p_order_id => :'order_old3'::uuid, p_limit => 100) AS log_old3 \gset
RESET ROLE;
SELECT pg_temp.ohl_assert(
  EXISTS (
    SELECT 1 FROM jsonb_array_elements(:'log_old3'::jsonb#>'{data,changes}') c
    WHERE c->>'change_type' = 'quantity_changed'
      AND c#>>'{change_details,grn_details,grn_item_rack}' = 'R-LOT2'
      AND (c#>>'{change_details,grn_details,grn_item_weight}')::numeric = 35
  ),
  'old single-lot entry settled by later dispatch shows R-LOT2 weight 35: ' || :'log_old3');

-- ===========================================================================
-- Case 4 (S20): Two imported GRNs of different customers X and Y with SAME gr_no, item_name, package_mark
-- ===========================================================================
INSERT INTO warehouse_security.import_batches(applied_at) VALUES (now()) RETURNING id AS ohl_imp_batch \gset
SELECT set_config('warehouse.import', 'on', true);
INSERT INTO public.goodsreceived(gr_no, customer_id, customer_name, date, registration, sender_name, supervisor_name, pricing_mode, import_batch_id) VALUES
  ('SHARED-IMP', :'cust_x'::uuid, 'OHL Customer X', now() - interval '11 days', 'GJ01XX1111', 'Sender X', 'Sup X', 'MONTHLY', :'ohl_imp_batch'::uuid),
  ('SHARED-IMP', :'cust_y'::uuid, 'OHL Customer Y', now() - interval '10 days', 'GJ01YY2222', 'Sender Y', 'Sup Y', 'MONTHLY', :'ohl_imp_batch'::uuid);
INSERT INTO public.goodsreceived_trl(gr_id, item_id, item_name, packaging, qty, stock, weight, rack, package_mark)
  SELECT g.id, :'item_a'::uuid, 'OHL Apples', 'Box', v.qty, v.qty, v.weight, v.rack, 'IMP-MARK'
  FROM public.goodsreceived g
  JOIN (VALUES
    (:'cust_x'::uuid, 999, 77, 'X-SECRET-RACK'),
    (:'cust_y'::uuid, 50,  40, 'Y-OWN-RACK')
  ) AS v(cid, qty, weight, rack) ON v.cid = g.customer_id
  WHERE g.gr_no = 'SHARED-IMP';
SELECT set_config('warehouse.import', 'off', true);

SELECT t.id AS s20_lot_y FROM public.goodsreceived_trl t JOIN public.goodsreceived g ON g.id = t.gr_id
  WHERE g.gr_no = 'SHARED-IMP' AND g.customer_id = :'cust_y'::uuid \gset

-- Free cust_y's single-order slot (one_cart_per_customer) for Case 4.
DELETE FROM public.orders WHERE id = :'order_old3'::uuid;
INSERT INTO public.orders(customer_id, customer_name, order_no, order_date, requested_dispatch_date, priority, status, created_by)
  VALUES (:'cust_x'::uuid, 'OHL Customer X', 'OHL-S20X', now() - interval '3 days', now() - interval '1 day', 'normal', 'OPEN', :'admin_profile'::uuid) RETURNING id AS order_s20x \gset
INSERT INTO public.orders(customer_id, customer_name, order_no, order_date, requested_dispatch_date, priority, status, created_by)
  VALUES (:'cust_y'::uuid, 'OHL Customer Y', 'OHL-S20Y', now() - interval '3 days', now() - interval '1 day', 'normal', 'OPEN', :'admin_profile'::uuid) RETURNING id AS order_s20y \gset
INSERT INTO public.order_revisions(order_id, changed_at, changed_by, action, entry) VALUES
  -- Old entry without grn_item_id
  (:'order_s20y'::uuid, now() - interval '3 days', :'admin_profile'::uuid, 'UPDATE', jsonb_build_object(
    'at', now() - interval '3 days', 'by', :'admin_profile', 'action', 'UPDATE',
    'cart_items', jsonb_build_array(
      jsonb_build_object('item_id', :'item_a', 'item_name', 'OHL Apples', 'quantity', 8, 'grn_no', 'SHARED-IMP', 'package_mark', 'IMP-MARK')))),
  -- New entry with grn_item_id
  (:'order_s20y'::uuid, now() - interval '2 days', :'admin_profile'::uuid, 'UPDATE', jsonb_build_object(
    'at', now() - interval '2 days', 'by', :'admin_profile', 'action', 'UPDATE',
    'cart_items', jsonb_build_array(
      jsonb_build_object('grn_item_id', :'s20_lot_y', 'item_id', :'item_a', 'item_name', 'OHL Apples', 'quantity', 12, 'grn_no', 'SHARED-IMP', 'package_mark', 'IMP-MARK'))));

SELECT set_config('request.jwt.claims', :'cust_y_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_order_change_log(p_order_id => :'order_s20y'::uuid, p_limit => 100) AS log_s20y \gset
SELECT pg_temp.ohl_try(format('SELECT public.get_order_change_log(p_customer_id => %L::uuid)', :'cust_x')) AS refuse_x_cust \gset
SELECT pg_temp.ohl_try(format('SELECT public.get_order_change_log(p_order_id => %L::uuid)', :'order_s20x')) AS refuse_x_order \gset
RESET ROLE;

SELECT pg_temp.ohl_assert(:'log_s20y'::jsonb->>'success' = 'true', 'customer Y reads own order history');
SELECT pg_temp.ohl_assert(
  (:'log_s20y'::text NOT LIKE '%X-SECRET-RACK%')
  AND NOT EXISTS (
    SELECT 1 FROM jsonb_array_elements(:'log_s20y'::jsonb#>'{data,changes}') c
    WHERE (c#>>'{change_details,grn_details,grn_item_weight}')::numeric = 77
       OR (c#>>'{change_details,grn_details,grn_qty}')::int = 999
  )
  AND (SELECT count(*) > 0 AND bool_and(
         c#>>'{change_details,grn_details,grn_item_rack}' = 'Y-OWN-RACK'
         AND (c#>>'{change_details,grn_details,grn_item_weight}')::numeric = 40
         AND (c#>>'{change_details,grn_details,grn_qty}')::int = 50)
       FROM jsonb_array_elements(:'log_s20y'::jsonb#>'{data,changes}') c
       WHERE c->>'change_type' = 'quantity_changed'),
  'S20: customer Y sees only own rack/weight/qty, never X figures: ' || :'log_s20y');
SELECT pg_temp.ohl_assert(
  COALESCE(:'refuse_x_cust'::jsonb->>'success', 'false') = 'false'
  AND COALESCE(:'refuse_x_order'::jsonb->>'success', 'false') = 'false',
  'S20: customer Y refused when asking for customer X or X order');

-- ===========================================================================
-- Case 5 (Product ruling — overrides plan line 103!):
--   Old "Dispatch deleted" entry with NO grn_item_id that fits several lots
--   (both 2 lots of one GRN, and imported GRNs of two customers) IS shown,
--   with grn_item_rack = '' and grn_item_weight = 0, for staff AND customer.
-- ===========================================================================
DELETE FROM public.orders WHERE id = :'order_s20y'::uuid;
INSERT INTO public.orders(customer_id, customer_name, order_no, order_date, requested_dispatch_date, priority, status, created_by)
  VALUES (:'cust_y'::uuid, 'OHL Customer Y', 'OHL-DD5', now() - interval '3 days', now() - interval '1 day', 'normal', 'OPEN', :'admin_profile'::uuid) RETURNING id AS order_dd5 \gset
INSERT INTO public.order_revisions(order_id, changed_at, changed_by, action, entry) VALUES
  -- Fits 2 look-alike lots of S9G1
  (:'order_dd5'::uuid, now() - interval '2 days', :'staff_profile'::uuid, 'dispatch_deleted', jsonb_build_object(
    'timestamp', now() - interval '2 days', 'at', now() - interval '2 days', 'by', :'staff_profile',
    'dispatch_id', gen_random_uuid()::text, 'dispatch_no', 'OLD-DD-SAME',
    'restored_items', jsonb_build_array(jsonb_build_object(
      'grn_no', 'S9G1', 'item_name', 'OHL Apples', 'package_mark', 'SAME', 'quantity_restored', '4')))),
  -- Fits imported GRNs of two customers X and Y
  (:'order_dd5'::uuid, now() - interval '1 day', :'staff_profile'::uuid, 'dispatch_deleted', jsonb_build_object(
    'timestamp', now() - interval '1 day', 'at', now() - interval '1 day', 'by', :'staff_profile',
    'dispatch_id', gen_random_uuid()::text, 'dispatch_no', 'OLD-DD-IMP',
    'restored_items', jsonb_build_array(jsonb_build_object(
      'grn_no', 'SHARED-IMP', 'item_name', 'OHL Apples', 'package_mark', 'IMP-MARK', 'quantity_restored', '7'))));

-- Check as staff AND as customer Y.
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_order_change_log(p_order_id => :'order_dd5'::uuid, p_limit => 100) AS dd5_staff \gset
RESET ROLE;

SELECT set_config('request.jwt.claims', :'cust_y_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_order_change_log(p_order_id => :'order_dd5'::uuid, p_limit => 100) AS dd5_cust \gset
RESET ROLE;

SELECT pg_temp.ohl_assert(
  (SELECT count(*) = 2 FROM jsonb_array_elements(:'dd5_staff'::jsonb#>'{data,changes}') c
   WHERE c->>'change_type' = 'dispatch_deleted'
     AND COALESCE(c#>>'{change_details,grn_details,grn_item_rack}', '') = ''
     AND (c#>>'{change_details,grn_details,grn_item_weight}')::numeric = 0),
  'Product ruling (staff): both old multi-lot Dispatch deleted entries shown with blank rack and weight 0: ' || :'dd5_staff');
SELECT pg_temp.ohl_assert(
  (SELECT count(*) = 2 FROM jsonb_array_elements(:'dd5_cust'::jsonb#>'{data,changes}') c
   WHERE c->>'change_type' = 'dispatch_deleted'
     AND COALESCE(c#>>'{change_details,grn_details,grn_item_rack}', '') = ''
     AND (c#>>'{change_details,grn_details,grn_item_weight}')::numeric = 0)
  AND (:'dd5_cust'::text NOT LIKE '%X-SECRET-RACK%'),
  'Product ruling (customer): both old multi-lot Dispatch deleted entries shown with blank rack and weight 0, no X leak: ' || :'dd5_cust');

-- ===========================================================================
-- Case 6: Pagination (pages of 20 with identical timestamps) & filters alone and combined
-- ===========================================================================
DELETE FROM public.orders WHERE id = :'order_dd5'::uuid;
INSERT INTO public.orders(customer_id, customer_name, order_no, order_date, requested_dispatch_date, priority, status, created_by)
  VALUES (:'cust_y'::uuid, 'OHL Customer Y', 'OHL-PAGE', now() - interval '3 days', now() - interval '1 day', 'normal', 'OPEN', :'admin_profile'::uuid) RETURNING id AS order_page \gset
DO $$
DECLARE
  v_order uuid;
  v_ts timestamptz := now() - interval '3 days';
  i integer;
BEGIN
  SELECT id INTO v_order FROM public.orders WHERE order_no = 'OHL-PAGE';
  FOR i IN 1..25 LOOP
    -- Alternate admin and staff, and include ties at identical timestamps.
    INSERT INTO public.order_revisions(order_id, changed_at, changed_by, action, entry)
    VALUES (v_order, CASE WHEN i <= 10 THEN v_ts ELSE v_ts + make_interval(mins => i) END,
      CASE WHEN i % 2 = 0 THEN (SELECT id FROM public.user_profiles WHERE mobile = '919888872902')
           ELSE (SELECT id FROM public.user_profiles WHERE role = 'admin' LIMIT 1) END,
      'UPDATE', jsonb_build_object(
        'at', CASE WHEN i <= 10 THEN v_ts ELSE v_ts + make_interval(mins => i) END,
        'by', CASE WHEN i % 2 = 0 THEN (SELECT id FROM public.user_profiles WHERE mobile = '919888872902')
                   ELSE (SELECT id FROM public.user_profiles WHERE role = 'admin' LIMIT 1) END,
        'action', 'UPDATE',
        'cart_items', jsonb_build_array(jsonb_build_object(
          'grn_item_id', (SELECT t.id FROM public.goodsreceived_trl t JOIN public.goodsreceived g ON g.id = t.gr_id WHERE g.gr_no = 'S9G1' AND t.rack = 'R-PEAR'),
          'item_id', (SELECT id FROM public.items WHERE name = 'OHL Pears'),
          'item_name', 'OHL Pears', 'quantity', i, 'grn_no', 'S9G1', 'package_mark', 'PM-P'))));
  END LOOP;
END $$;

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_order_change_log(p_order_id => :'order_page'::uuid, p_limit => 100, p_offset => 0) AS pg_all \gset
SELECT public.get_order_change_log(p_order_id => :'order_page'::uuid, p_limit => 20, p_offset => 0) AS pg_1 \gset
SELECT public.get_order_change_log(p_order_id => :'order_page'::uuid, p_limit => 20, p_offset => 20) AS pg_2 \gset
SELECT public.get_order_change_log(p_order_id => :'order_page'::uuid, p_user_id => :'staff_profile'::uuid, p_limit => 100) AS flt_user \gset
SELECT public.get_order_change_log(p_order_id => :'order_page'::uuid, p_change_type => 'quantity_changed', p_limit => 100) AS flt_type \gset
SELECT public.get_order_change_log(p_order_id => :'order_page'::uuid,
  p_date_from => now() - interval '4 days', p_date_to => now() - interval '2 days',
  p_user_id => :'staff_profile'::uuid, p_change_type => 'quantity_changed', p_limit => 100) AS flt_combo \gset
RESET ROLE;

SELECT pg_temp.ohl_assert(
  (:'pg_all'::jsonb#>>'{data,total_count}')::int = 25
  AND (:'pg_1'::jsonb#>>'{data,has_more}') = 'true'
  AND (:'pg_2'::jsonb#>>'{data,has_more}') = 'false'
  AND (SELECT (:'pg_1'::jsonb#>'{data,changes}') || (:'pg_2'::jsonb#>'{data,changes}') = (:'pg_all'::jsonb#>'{data,changes}')),
  'pages of 20 sum identically to full list including identical timestamp ties');
SELECT pg_temp.ohl_assert(
  (:'flt_user'::jsonb#>>'{data,total_count}')::int = 12
  AND (:'flt_type'::jsonb#>>'{data,total_count}')::int = 25
  AND (:'flt_combo'::jsonb#>>'{data,total_count}')::int = 12,
  'filters (user, type, combined date+user+type) return exact counts as admin');

-- Same combined filter check as staff and as customer Y.
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.ohl_assert(
  (public.get_order_change_log(p_order_id => :'order_page'::uuid, p_user_id => :'staff_profile'::uuid, p_change_type => 'quantity_changed')#>>'{data,total_count}')::int = 12,
  'staff combined filter returns 12');
RESET ROLE;

SELECT set_config('request.jwt.claims', :'cust_y_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.ohl_assert(
  (public.get_order_change_log(p_order_id => :'order_page'::uuid, p_user_id => :'staff_profile'::uuid, p_change_type => 'quantity_changed')#>>'{data,total_count}')::int = 12,
  'customer Y combined filter returns 12');
RESET ROLE;

ROLLBACK;
