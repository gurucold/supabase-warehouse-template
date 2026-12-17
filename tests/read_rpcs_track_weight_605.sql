-- WH-605 follow-up (migration: per-unit lines say track_weight): every read RPC that returns a line's weight also says whether the lot's
-- item tracks weight, so the app can hide the stored weight of a per-unit line.
--   * 17 read RPCs: get_all_grn_items, get_customer_grn_items, get_dispatch_details, get_dispatch_list_with_items, get_all_dispatch_items,
--     get_customer_dispatch_list, get_customer_dispatch_items, get_recent_dispatched_orders, get_invoice_items_detailed,
--     build_invoice_form_lines, get_customer_stock_summary (key item_track_weight), get_order_with_items, get_orders_list,
--     search_customer_items_for_order, get_customer_items_for_order_selection, get_invoice_data, get_invoice_detail.
--   * For each: every JSON object that carries a line weight carries the key as well; a line of the per-unit item says false, a line of the
--     weight-tracked item says true; both kinds are present in the answer (so the check cannot pass on an empty answer).
-- Fictional data; runs only in migrations.sh's disposable, network-disabled database; rolls back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.tw_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'read rpcs track weight (WH-605): %', label; END IF; END $$;

CREATE FUNCTION pg_temp.tw_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.tw_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.tw_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
    WHERE p.mobile = warehouse_security.normalize_phone(phone) ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
END $$;

-- Run one statement as the signed-in user (as_owner: as the database owner, for a helper no app role may call) and read its jsonb answer (or the error).
CREATE FUNCTION pg_temp.tw_as(claims jsonb, statement text, as_owner boolean DEFAULT false) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  PERFORM set_config('request.jwt.claims', claims::text, true);
  IF NOT as_owner THEN EXECUTE 'SET LOCAL ROLE authenticated'; END IF;
  BEGIN EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN answer := jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE); END;
  EXECUTE 'RESET ROLE';
  RETURN answer;
END $$;

-- The lines of an answer: every object with a weight key, at any depth, with the item it belongs to ('egg' for TW Egg, 'potato' for TW Potato,
-- NULL if unknown). An object that names only one of the two items belongs to it; one that names neither (or both) keeps its parent's.
CREATE FUNCTION pg_temp.tw_lines(j jsonb, inherited text) RETURNS TABLE(o jsonb, who text) LANGUAGE plpgsql AS $$
DECLARE own text; k text; child jsonb;
BEGIN
  IF jsonb_typeof(j) = 'array' THEN
    FOR child IN SELECT value FROM jsonb_array_elements(j) LOOP RETURN QUERY SELECT * FROM pg_temp.tw_lines(child, inherited); END LOOP;
  ELSIF jsonb_typeof(j) = 'object' THEN
    own := CASE WHEN position('TW Egg' IN j::text) > 0 AND position('TW Potato' IN j::text) = 0 THEN 'egg'
                WHEN position('TW Potato' IN j::text) > 0 AND position('TW Egg' IN j::text) = 0 THEN 'potato'
                ELSE inherited END;
    IF j ?| ARRAY['weight', 'item_weight', 'grn_items_weight'] THEN RETURN QUERY SELECT j, own; END IF;
    FOR child IN SELECT value FROM jsonb_each(j) LOOP RETURN QUERY SELECT * FROM pg_temp.tw_lines(child, own); END LOOP;
  END IF;
END $$;

-- Every line (an object with a weight key, at any depth) of an answer must say track_weight / item_track_weight; the lines of the
-- per-unit item ("TW Egg") must say false, the lines of the weight-tracked item ("TW Potato") true; both must be present.
CREATE FUNCTION pg_temp.tw_read(claims jsonb, label text, statement text, as_owner boolean DEFAULT false) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  answer jsonb := pg_temp.tw_as(claims, statement, as_owner);
  n_lines integer; n_missing integer; n_egg integer; n_potato integer; n_egg_wrong integer; n_potato_wrong integer;
BEGIN
  WITH lines AS (
    SELECT l.o, COALESCE(l.o->>'track_weight', l.o->>'item_track_weight') AS tw, l.who = 'egg' AS is_egg, l.who = 'potato' AS is_potato
    FROM pg_temp.tw_lines(answer, NULL) l
  )
  SELECT count(*), count(*) FILTER (WHERE NOT (o ?| ARRAY['track_weight', 'item_track_weight']) OR tw NOT IN ('true', 'false')),
         count(*) FILTER (WHERE is_egg AND NOT is_potato), count(*) FILTER (WHERE is_potato AND NOT is_egg),
         count(*) FILTER (WHERE is_egg AND NOT is_potato AND tw IS DISTINCT FROM 'false'),
         count(*) FILTER (WHERE is_potato AND NOT is_egg AND tw IS DISTINCT FROM 'true')
    INTO n_lines, n_missing, n_egg, n_potato, n_egg_wrong, n_potato_wrong FROM lines;
  PERFORM pg_temp.tw_assert(n_lines > 0 AND n_egg > 0 AND n_potato > 0,
    label || ': the answer has lines of both items (lines ' || n_lines || ', egg ' || n_egg || ', potato ' || n_potato || '): ' || left(answer::text, 600));
  PERFORM pg_temp.tw_assert(n_missing = 0, label || ': ' || n_missing || ' line(s) without a true/false track_weight');
  PERFORM pg_temp.tw_assert(n_egg_wrong = 0, label || ': a per-unit (TW Egg) line does not say track_weight false');
  PERFORM pg_temp.tw_assert(n_potato_wrong = 0, label || ': a weight-tracked (TW Potato) line does not say track_weight true');
END $$;

INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'),
  ('demo_auth_enabled', 'false')
  ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
  msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'TR605'
  WHERE id = (SELECT id FROM public.sms_config ORDER BY id DESC LIMIT 1);

SELECT warehouse_security.bootstrap_first_admin('9866660601', 'TW Read Admin') AS admin_user \gset
SELECT id AS admin_profile FROM public.user_profiles WHERE auth_user_id = :'admin_user'::uuid \gset
SELECT pg_temp.tw_login('9866660601') AS admin_claims \gset

-- Fixture: one customer, a weight-tracked item (TW Potato) and a per-unit item (TW Egg); one receipt of both (10 each, the egg with weight 0);
-- a cart holding 10 of each; one dispatch from that cart of all 10 of each; one invoice of that dispatch; a second receipt TWR2 of 5 of each, left in stock.
SELECT pg_temp.tw_as(:'admin_claims'::jsonb, $q$SELECT public.create_customer('TW Orchard', '9866660611')$q$) AS cust_res \gset
SELECT pg_temp.tw_assert(:'cust_res'::jsonb->>'success' = 'true', 'fixture customer: ' || :'cust_res');
SELECT id AS cust_id FROM public.customers WHERE name = 'TW Orchard' \gset
SELECT pg_temp.tw_as(:'admin_claims'::jsonb, $q$SELECT public.create_item('TW Potato', 'Bag')$q$) AS potato_res \gset
SELECT pg_temp.tw_as(:'admin_claims'::jsonb, $q$SELECT public.create_item('TW Egg', 'Tray', NULL, true, NULL, false)$q$) AS egg_res \gset
SELECT pg_temp.tw_assert(:'potato_res'::jsonb->>'success' = 'true' AND :'egg_res'::jsonb->>'success' = 'true', 'fixture items: ' || :'potato_res' || :'egg_res');
SELECT (:'potato_res'::jsonb#>>'{data,id}')::uuid AS potato_id, (:'egg_res'::jsonb#>>'{data,id}')::uuid AS egg_id \gset
SELECT pg_temp.tw_assert((SELECT track_weight FROM public.items WHERE id = :'potato_id'::uuid)
  AND NOT (SELECT track_weight FROM public.items WHERE id = :'egg_id'::uuid), 'fixture: potato tracks weight, egg does not');

SELECT pg_temp.tw_as(:'admin_claims'::jsonb, format($q$
  SELECT public.save_grn(
    p_sender_name => 'Fixture Sender',
    p_supervisor_id => %L::uuid,
    p_supervisor_name => 'TW Read Admin',
    p_gr_no => 'TWR1',
    p_date => '2026-04-01T12:00:00Z',
    p_customer_id => %L::uuid,
    p_customer_name => 'TW Orchard',
    p_pricing_mode => 'ONE_TIME',
    p_idempotency_key => 'wh605-read-grn',
    p_items => jsonb_build_array(
      jsonb_build_object('item_id', %L, 'item_name', 'TW Egg', 'packaging', 'Tray', 'qty', 10, 'weight', 0, 'rack', 'TR1', 'package_mark', 'TWM1'),
      jsonb_build_object('item_id', %L, 'item_name', 'TW Potato', 'packaging', 'Bag', 'qty', 10, 'weight', 50, 'rack', 'TR2', 'package_mark', 'TWM2')
    )
  )$q$, :'admin_profile', :'cust_id', :'egg_id', :'potato_id')) AS grn_res \gset
SELECT pg_temp.tw_assert(:'grn_res'::jsonb->>'success' = 'true', 'fixture receipt: ' || :'grn_res');
SELECT id AS grn_id FROM public.goodsreceived WHERE gr_no = 'TWR1' \gset
SELECT id AS egg_lot FROM public.goodsreceived_trl WHERE gr_id = :'grn_id'::uuid AND package_mark = 'TWM1' \gset
SELECT id AS potato_lot FROM public.goodsreceived_trl WHERE gr_id = :'grn_id'::uuid AND package_mark = 'TWM2' \gset

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_or_create_cart(:'cust_id'::uuid) AS cart_id \gset
SELECT pg_temp.tw_assert(public.add_item_to_order(:'cart_id'::uuid, :'egg_lot'::uuid, 10)->>'success' = 'true'
  AND public.add_item_to_order(:'cart_id'::uuid, :'potato_lot'::uuid, 10)->>'success' = 'true', 'fixture: cart holds 10 of each lot');
SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object('customer_id', :'cust_id', 'customer_name', 'TW Orchard', 'supervisor_id', :'admin_profile',
    'supervisor_name', 'TW Read Admin', 'disp_date', '2026-05-02', 'disp_no', 'TWD1', 'source_order_id', :'cart_id'),
  ARRAY[jsonb_build_object('gr_trl_id', :'egg_lot', 'disp_qty', 10), jsonb_build_object('gr_trl_id', :'potato_lot', 'disp_qty', 10)],
  0, 'wh605-read-dispatch') AS disp_res \gset
SELECT pg_temp.tw_assert(:'disp_res'::jsonb->>'success' = 'true', 'fixture dispatch: ' || :'disp_res');
SELECT public.save_invoice(NULL::uuid,
  jsonb_build_object('inv_fin_year', 2026, 'inv_no', 31, 'customer_id', :'cust_id', 'customer_name', 'TW Orchard',
    'inv_date', '2026-05-02T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', :'grn_id', 'gr_no', 'TWR1'),
  ARRAY(SELECT jsonb_build_object('disp_trl_id', t.id, 'grn_item_id', t.gr_trl_id, 'duration', 1, 'charge', 5, 'tax', 5, 'labour_rate', 2)
        FROM public.dispatch_trl t WHERE t.gr_id = :'grn_id'::uuid)) AS inv_res \gset
RESET ROLE;
SELECT pg_temp.tw_assert(:'inv_res'::jsonb->>'success' = 'true', 'fixture invoice: ' || :'inv_res');
SELECT pg_temp.tw_as(:'admin_claims'::jsonb, format($q$
  SELECT public.save_grn(
    p_sender_name => 'Fixture Sender',
    p_supervisor_id => %L::uuid,
    p_supervisor_name => 'TW Read Admin',
    p_gr_no => 'TWR2',
    p_date => '2026-04-02T12:00:00Z',
    p_customer_id => %L::uuid,
    p_customer_name => 'TW Orchard',
    p_pricing_mode => 'ONE_TIME',
    p_idempotency_key => 'wh605-read-grn-2',
    p_items => jsonb_build_array(
      jsonb_build_object('item_id', %L, 'item_name', 'TW Egg', 'packaging', 'Tray', 'qty', 5, 'weight', 0, 'rack', 'TR3', 'package_mark', 'TWM3'),
      jsonb_build_object('item_id', %L, 'item_name', 'TW Potato', 'packaging', 'Bag', 'qty', 5, 'weight', 50, 'rack', 'TR4', 'package_mark', 'TWM4')
    )
  )$q$, :'admin_profile', :'cust_id', :'egg_id', :'potato_id')) AS grn2_res \gset
SELECT pg_temp.tw_assert(:'grn2_res'::jsonb->>'success' = 'true', 'fixture second receipt (stays in stock): ' || :'grn2_res');
-- The dispatch took the cart's lines of the first receipt; the cart (still OPEN) now holds 2 of each lot of the second, so the order reads have lines.
SELECT id AS egg_lot2 FROM public.goodsreceived_trl WHERE package_mark = 'TWM3' \gset
SELECT id AS potato_lot2 FROM public.goodsreceived_trl WHERE package_mark = 'TWM4' \gset
SELECT pg_temp.tw_as(:'admin_claims'::jsonb, format($q$SELECT jsonb_build_object('egg', public.add_item_to_order(%L::uuid, %L::uuid, 2),
  'potato', public.add_item_to_order(%L::uuid, %L::uuid, 2))$q$, :'cart_id', :'egg_lot2', :'cart_id', :'potato_lot2')) AS cart2_res \gset
SELECT pg_temp.tw_assert(:'cart2_res'::jsonb#>>'{egg,success}' = 'true' AND :'cart2_res'::jsonb#>>'{potato,success}' = 'true',
  'fixture: cart holds 2 of each lot of the second receipt: ' || :'cart2_res');
SELECT id AS disp_id FROM public.dispatch WHERE disp_no = 'TWD1' \gset
SELECT id AS inv_id FROM public.invoice WHERE inv_no = 31 AND inv_fin_year = 2026 \gset

-- The 17 read RPCs.
SELECT pg_temp.tw_read(:'admin_claims'::jsonb, 'get_all_grn_items', $q$SELECT public.get_all_grn_items()$q$);
SELECT pg_temp.tw_read(:'admin_claims'::jsonb, 'get_customer_grn_items', format($q$SELECT public.get_customer_grn_items(%L::uuid)$q$, :'cust_id'));
SELECT pg_temp.tw_read(:'admin_claims'::jsonb, 'get_dispatch_details', format($q$SELECT public.get_dispatch_details(%L::uuid)$q$, :'disp_id'));
SELECT pg_temp.tw_read(:'admin_claims'::jsonb, 'get_dispatch_list_with_items',
  format($q$SELECT public.get_dispatch_list_with_items(%L::uuid, '{}'::jsonb, 'dispatch_date', 'desc', 1, 10, true)$q$, :'cust_id'));
SELECT pg_temp.tw_read(:'admin_claims'::jsonb, 'get_all_dispatch_items', $q$SELECT public.get_all_dispatch_items()$q$);
SELECT pg_temp.tw_read(:'admin_claims'::jsonb, 'get_customer_dispatch_list', format($q$SELECT public.get_customer_dispatch_list(%L::uuid, 10, 0, true)$q$, :'cust_id'));
SELECT pg_temp.tw_read(:'admin_claims'::jsonb, 'get_customer_dispatch_items', format($q$SELECT public.get_customer_dispatch_items(%L::uuid)$q$, :'cust_id'));
SELECT pg_temp.tw_read(:'admin_claims'::jsonb, 'get_recent_dispatched_orders', $q$SELECT public.get_recent_dispatched_orders()$q$);
SELECT pg_temp.tw_read(:'admin_claims'::jsonb, 'get_invoice_items_detailed', format($q$SELECT public.get_invoice_items_detailed(%L::uuid)$q$, :'inv_id'));
SELECT pg_temp.tw_read(:'admin_claims'::jsonb, 'build_invoice_form_lines', format($q$SELECT public.build_invoice_form_lines(%L::uuid, 'legacy')$q$, :'grn_id'), true);
SELECT pg_temp.tw_read(:'admin_claims'::jsonb, 'get_customer_stock_summary', format($q$SELECT public.get_customer_stock_summary(%L::uuid)$q$, :'cust_id'));
SELECT pg_temp.tw_read(:'admin_claims'::jsonb, 'get_order_with_items', format($q$SELECT public.get_order_with_items(%L::uuid)$q$, :'cart_id'));
SELECT pg_temp.tw_read(:'admin_claims'::jsonb, 'get_orders_list', format($q$SELECT public.get_orders_list(%L::uuid)$q$, :'cust_id'));
SELECT pg_temp.tw_read(:'admin_claims'::jsonb, 'search_customer_items_for_order', format($q$SELECT public.search_customer_items_for_order('TW', %L::uuid)$q$, :'cust_id'));
SELECT pg_temp.tw_read(:'admin_claims'::jsonb, 'get_customer_items_for_order_selection', format($q$SELECT public.get_customer_items_for_order_selection(%L::uuid)$q$, :'cust_id'));
SELECT pg_temp.tw_read(:'admin_claims'::jsonb, 'get_invoice_data', format($q$SELECT public.get_invoice_data(%L::uuid)$q$, :'inv_id'));
SELECT pg_temp.tw_read(:'admin_claims'::jsonb, 'get_invoice_detail', format($q$SELECT public.get_invoice_detail(%L::uuid)$q$, :'inv_id'));

ROLLBACK;
