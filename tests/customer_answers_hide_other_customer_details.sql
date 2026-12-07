-- WH-539, topic migration "customer answers hide the other customer's details": a customer account is never sent another customer's money
-- or stock. X = the customer of a GRN, Y = the customer a dispatch was made for. The dispatch WHD1 is for Y and holds 20 bags of X's GRN
-- WXG1 (billed on X's invoice 70001, 1000) and 5 bags of Y's own GRN WYG1 (billed on Y's invoice 70002, 500).
--   Account Y (holds Y only): X's line of WHD1 lacks (key absent, not null) the GRN's vehicle, sender, invoiced and out-of-stock flags, what X
--     received, what X has left, the pricing mode and X's invoice; statistics and the invoice summary count only Y's own invoice; X's name,
--     GRN number, date, supervisor, item, packing, mark, rack and weight stay; Y's own line is whole. The same for the dispatch list and the
--     dispatch activity (what X received is absent).
--   Account X (holds X only): the dispatches of its lot carry Y's name, number, date, quantity, vehicle and note (WH-544 reversed WH-539 point 6).
--   Staff, supervisor, administrator, and an account that holds both X and Y: everything, as before.
--   WH-541 (get_grn_item_dispatches, lot of WXG2): see the last cases.
-- get_order_change_log has no fixture here (an order dispatch with another customer's lot); it is not covered.
-- The rows are inserted as the setup role, independent of WH-536 and WH-537. Fictional data; runs only in migrations.sh's disposable,
-- network-disabled database. All rows roll back.
\set ON_ERROR_STOP on
BEGIN;
CREATE FUNCTION pg_temp.hd_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'customer answers hide the other customer''s details: %', label; END IF; END $$;
CREATE FUNCTION pg_temp.hd_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.hd_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.hd_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
    WHERE p.mobile = warehouse_security.normalize_phone(phone) ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
END $$;
-- The line of the dispatch details whose GRN has this number.
CREATE FUNCTION pg_temp.hd_line(answer jsonb, p_gr_no text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_path_query_first(answer, '$.data.dispatch.items[*] ? (@.grn_details.gr_no == $g)', jsonb_build_object('g', p_gr_no)) $$;
-- An item of the dispatch list / the activity answers, by GRN number (key gr_no or source_grn).
CREATE FUNCTION pg_temp.hd_item(answer jsonb, p_key text, p_gr_no text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_path_query_first(answer, ('$.data.dispatches[*].items[*] ? (@.' || p_key || ' == $g)')::jsonpath, jsonb_build_object('g', p_gr_no)) $$;
CREATE FUNCTION pg_temp.hd_activity_item(answer jsonb, p_gr_no text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_path_query_first(answer, '$.dispatches[*].items[*] ? (@.source_grn == $g)', jsonb_build_object('g', p_gr_no)) $$;
-- Every key present / none of the keys present (a key sent as null counts as present).
CREATE FUNCTION pg_temp.hd_has(obj jsonb, keys text[]) RETURNS boolean LANGUAGE sql AS $$ SELECT obj ?& keys $$;
CREATE FUNCTION pg_temp.hd_none(obj jsonb, keys text[]) RETURNS boolean LANGUAGE sql AS $$ SELECT obj IS NOT NULL AND NOT (obj ?| keys) $$;

CREATE FUNCTION pg_temp.hd_try(statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  BEGIN EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN RETURN jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE); END;
  RETURN answer;
END $$;
INSERT INTO warehouse_security.auth_config(key, value) VALUES
 ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'), ('auth_mode', 'operator'), ('demo_auth_enabled', 'false')
 ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
 msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST';
SELECT warehouse_security.bootstrap_first_admin('9888889101', 'Hide Details Administrator');
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
 (gen_random_uuid(), '919888889102', 'Hide Details Staff', 'staff', true, 'approved'),
 (gen_random_uuid(), '919888889103', 'Hide Details Supervisor', 'supervisor', true, 'approved'),
 (gen_random_uuid(), '919888889104', 'Hide Details Account Y', 'customer', true, 'approved'),
 (gen_random_uuid(), '919888889105', 'Hide Details Account X', 'customer', true, 'approved'),
 (gen_random_uuid(), '919888889106', 'Hide Details Account Both', 'customer', true, 'approved');
SELECT pg_temp.hd_login('9888889101') AS admin_claims \gset
SELECT pg_temp.hd_login('9888889102') AS staff_claims \gset
SELECT pg_temp.hd_login('9888889103') AS supervisor_claims \gset
SELECT pg_temp.hd_login('9888889104') AS y_claims \gset
SELECT pg_temp.hd_login('9888889105') AS x_claims \gset
SELECT pg_temp.hd_login('9888889106') AS both_claims \gset
INSERT INTO public.customers(name, mobile) VALUES ('Hide Owner Traders', '9888889111') RETURNING id AS cust_x \gset
INSERT INTO public.customers(name, mobile) VALUES ('Hide Receiver Traders', '9888889112') RETURNING id AS cust_y \gset
INSERT INTO public.items(name, packaging) VALUES ('Hide Details Garlic', 'Bag') RETURNING id AS garlic \gset
INSERT INTO public.users_customers_new(user_profile_id, customer_id, active)
 SELECT p.id, c.id, true FROM public.user_profiles p JOIN (VALUES ('919888889104', :'cust_y'::uuid), ('919888889105', :'cust_x'::uuid),
   ('919888889106', :'cust_x'::uuid), ('919888889106', :'cust_y'::uuid)) c(mobile, id) ON c.mobile = p.mobile;
INSERT INTO public.goodsreceived(gr_no, customer_id, customer_name, date, registration, sender_name, supervisor_name, pricing_mode) VALUES
 ('WXG1', :'cust_x', 'Hide Owner Traders', now() - interval '5 days', 'GJ01XX1111', 'Owner Sender', 'Owner Supervisor', 'MONTHLY'),
 ('WYG1', :'cust_y', 'Hide Receiver Traders', now() - interval '5 days', 'GJ01YY2222', 'Receiver Sender', 'Receiver Supervisor', 'MONTHLY');
INSERT INTO public.goodsreceived_trl(gr_id, item_id, item_name, packaging, qty, stock, weight, rack, package_mark)
 SELECT g.id, :'garlic', 'Hide Details Garlic', 'Bag', v.qty, v.stock, 10, v.rack, v.mark FROM public.goodsreceived g
 JOIN (VALUES ('WXG1', 50, 30, 'RX1', 'MX1'), ('WYG1', 20, 15, 'RY1', 'MY1')) v(gr_no, qty, stock, rack, mark) ON v.gr_no = g.gr_no;
INSERT INTO public.dispatch(disp_no, disp_date, customer_id, customer_name, registration, note, supervisor_name)
 VALUES ('WHD1', now() - interval '1 day', :'cust_y', 'Hide Receiver Traders', 'GJ01DD3333', 'Receiver note', 'Hide Dispatch Supervisor');
INSERT INTO public.dispatch_trl(gr_id, gr_trl_id, disp_id, disp_qty)
 SELECT t.gr_id, t.id, d.id, v.q FROM (VALUES ('MX1', 20), ('MY1', 5)) v(mark, q)
 JOIN public.goodsreceived_trl t ON t.package_mark = v.mark JOIN public.dispatch d ON d.disp_no = 'WHD1';
SELECT id AS disp FROM public.dispatch WHERE disp_no = 'WHD1' \gset
SELECT id AS lot_x FROM public.goodsreceived_trl WHERE package_mark = 'MX1' \gset
-- WH-541 fixture: a second GRN of X (WXG2, one lot of 20 bags) with four dispatches: WHD5 for Y, WHD2 for X itself, and two for Y whose
-- stored customer name is blank ('   ' and '').
INSERT INTO public.goodsreceived(gr_no, customer_id, customer_name, date, registration, sender_name, supervisor_name, pricing_mode)
 VALUES ('WXG2', :'cust_x', 'Hide Owner Traders', now() - interval '4 days', 'GJ01XX7777', 'Owner Sender', 'Owner Supervisor', 'MONTHLY');
INSERT INTO public.goodsreceived_trl(gr_id, item_id, item_name, packaging, qty, stock, weight, rack, package_mark)
 SELECT g.id, :'garlic', 'Hide Details Garlic', 'Bag', 20, 10, 10, 'RX2', 'MX2' FROM public.goodsreceived g WHERE g.gr_no = 'WXG2';
INSERT INTO public.dispatch(disp_no, disp_date, customer_id, customer_name, registration, note, supervisor_name) VALUES
 ('WHD5', now() - interval '3 days', :'cust_y', 'Hide Receiver Traders', 'GJ01DD5555', 'Second note', 'Hide Dispatch Supervisor'),
 ('WHD2', now() - interval '2 days', :'cust_x', 'Hide Owner Traders', 'GJ01XX6666', 'Own note', 'Hide Dispatch Supervisor'),
 ('WHD3', now() - interval '1 day', :'cust_y', '   ', 'GJ01DD3030', 'Spaces note', 'Hide Dispatch Supervisor'),
 ('WHD4', now() - interval '12 hours', :'cust_y', '', 'GJ01DD4040', 'Blank note', 'Hide Dispatch Supervisor');
INSERT INTO public.dispatch_trl(gr_id, gr_trl_id, disp_id, disp_qty)
 SELECT t.gr_id, t.id, d.id, v.q FROM (VALUES ('WHD5', 4), ('WHD2', 3), ('WHD3', 2), ('WHD4', 1)) v(disp_no, q)
 JOIN public.dispatch d ON d.disp_no = v.disp_no JOIN public.goodsreceived_trl t ON t.package_mark = 'MX2';
SELECT id AS lot_x2 FROM public.goodsreceived_trl WHERE package_mark = 'MX2' \gset
-- WH-545 fixture: a third GRN of X (WXG3) whose one dispatch WHD6, made for Y, is deleted, and X's invoice 70003 that still holds its line.
INSERT INTO public.goodsreceived(gr_no, customer_id, customer_name, date, registration, sender_name, supervisor_name, pricing_mode)
 VALUES ('WXG3', :'cust_x', 'Hide Owner Traders', now() - interval '4 days', 'GJ01XX8888', 'Owner Sender', 'Owner Supervisor', 'MONTHLY');
INSERT INTO public.goodsreceived_trl(gr_id, item_id, item_name, packaging, qty, stock, weight, rack, package_mark)
 SELECT g.id, :'garlic', 'Hide Details Garlic', 'Bag', 10, 9, 10, 'RX3', 'MX3' FROM public.goodsreceived g WHERE g.gr_no = 'WXG3';
INSERT INTO public.dispatch(disp_no, disp_date, customer_id, customer_name, registration, note, supervisor_name, deleted_at)
 VALUES ('WHD6', now() - interval '2 days', :'cust_y', 'Hide Receiver Traders', 'GJ01DD6060', 'Deleted note', 'Hide Dispatch Supervisor', now());
INSERT INTO public.dispatch_trl(gr_id, gr_trl_id, disp_id, disp_qty)
 SELECT t.gr_id, t.id, d.id, 1 FROM public.dispatch d JOIN public.goodsreceived_trl t ON t.package_mark = 'MX3' WHERE d.disp_no = 'WHD6';
INSERT INTO public.invoice(id, inv_fin_year, inv_no, gr_id, gr_no, customer_id, customer_name, inv_date, labour, tax_amount, total, discount)
 SELECT '00000000-0000-4000-8000-000000000541', 2026, 70003, g.id, 'WXG3', :'cust_x'::uuid, 'Hide Owner Traders', now(), 0, 0, 10, 0 FROM public.goodsreceived g WHERE g.gr_no = 'WXG3';
INSERT INTO public.invoice_trl(invoice_id, disp_trl_id, duration, no_of_days, charge, tax, labour_rate)
 SELECT '00000000-0000-4000-8000-000000000541', t.id, 1, 30, 10, 0, 0 FROM public.dispatch_trl t JOIN public.dispatch d ON d.id = t.disp_id WHERE d.disp_no = 'WHD6';
SELECT id AS lot_x3 FROM public.goodsreceived_trl WHERE package_mark = 'MX3' \gset
SELECT jsonb_object_agg(disp_no, id) AS disp_ids FROM public.dispatch WHERE disp_no LIKE 'WHD%' \gset
-- X's invoice 70001 (1000) bills the line of X's goods dispatched to Y; Y's invoice 70002 (500) bills Y's own line.
INSERT INTO public.invoice(id, inv_fin_year, inv_no, gr_id, gr_no, customer_id, customer_name, inv_date, labour, tax_amount, total, discount)
 SELECT '00000000-0000-4000-8000-000000000539', 2026, 70001, g.id, 'WXG1', :'cust_x'::uuid, 'Hide Owner Traders', now(), 0, 0, 1000, 0 FROM public.goodsreceived g WHERE g.gr_no = 'WXG1';
INSERT INTO public.invoice(id, inv_fin_year, inv_no, gr_id, gr_no, customer_id, customer_name, inv_date, labour, tax_amount, total, discount)
 SELECT '00000000-0000-4000-8000-000000000540', 2026, 70002, g.id, 'WYG1', :'cust_y'::uuid, 'Hide Receiver Traders', now(), 0, 0, 500, 0 FROM public.goodsreceived g WHERE g.gr_no = 'WYG1';
INSERT INTO public.invoice_trl(invoice_id, disp_trl_id, duration, no_of_days, charge, tax, labour_rate)
 SELECT CASE t.gr_trl_id WHEN :'lot_x'::uuid THEN '00000000-0000-4000-8000-000000000539'::uuid ELSE '00000000-0000-4000-8000-000000000540'::uuid END,
        t.id, 1, 30, CASE t.gr_trl_id WHEN :'lot_x'::uuid THEN 50 ELSE 100 END, 0, 0 FROM public.dispatch_trl t WHERE t.disp_id = :'disp'::uuid;

-- The answers, per caller.
SELECT set_config('request.jwt.claims', :'y_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_dispatch_details(:'disp'::uuid) AS y_det,
       public.get_customer_dispatch_list(:'cust_y'::uuid, 10, 0, true) AS y_list,
       public.get_customer_dispatch_activity(:'cust_y'::uuid, current_date - 10, current_date) AS y_act \gset
RESET ROLE;
SELECT set_config('request.jwt.claims', :'x_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_grn_item_dispatches(:'lot_x'::uuid) AS x_disp \gset
RESET ROLE;
SELECT set_config('request.jwt.claims', :'both_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_dispatch_details(:'disp'::uuid) AS both_det, public.get_grn_item_dispatches(:'lot_x'::uuid) AS both_disp,
       public.get_customer_dispatch_list(:'cust_y'::uuid, 10, 0, true) AS both_list,
       public.get_customer_dispatch_activity(:'cust_y'::uuid, current_date - 10, current_date) AS both_act \gset
RESET ROLE;
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_dispatch_details(:'disp'::uuid) AS staff_det, public.get_grn_item_dispatches(:'lot_x'::uuid) AS staff_disp,
       public.get_customer_dispatch_list(:'cust_y'::uuid, 10, 0, true) AS staff_list,
       public.get_customer_dispatch_activity(:'cust_y'::uuid, current_date - 10, current_date) AS staff_act \gset
RESET ROLE;
SELECT set_config('request.jwt.claims', :'supervisor_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_dispatch_details(:'disp'::uuid) AS sup_det, public.get_grn_item_dispatches(:'lot_x'::uuid) AS sup_disp \gset
RESET ROLE;
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_dispatch_details(:'disp'::uuid) AS admin_det, public.get_grn_item_dispatches(:'lot_x'::uuid) AS admin_disp,
       public.get_customer_dispatch_list(:'cust_y'::uuid, 10, 0, true) AS admin_list,
       public.get_customer_dispatch_activity(:'cust_y'::uuid, current_date - 10, current_date) AS admin_act \gset
RESET ROLE;

-- 1. get_dispatch_details as account Y: X's line.
SELECT pg_temp.hd_assert(:'y_det'::jsonb->>'success' = 'true' AND pg_temp.hd_line(:'y_det'::jsonb, 'WXG1') IS NOT NULL AND pg_temp.hd_line(:'y_det'::jsonb, 'WYG1') IS NOT NULL,
  'Y reads its dispatch with both lines: ' || :'y_det');
SELECT pg_temp.hd_assert(pg_temp.hd_none(pg_temp.hd_line(:'y_det'::jsonb, 'WXG1')->'grn_details', ARRAY['registration', 'sender_name', 'invoiced', 'out_of_stock'])
  AND pg_temp.hd_has(pg_temp.hd_line(:'y_det'::jsonb, 'WXG1')->'grn_details', ARRAY['id', 'gr_no', 'date', 'customer_name', 'supervisor_name'])
  AND pg_temp.hd_line(:'y_det'::jsonb, 'WXG1')#>>'{grn_details,customer_name}' = 'Hide Owner Traders'
  AND pg_temp.hd_line(:'y_det'::jsonb, 'WXG1')#>>'{grn_details,supervisor_name}' = 'Owner Supervisor',
  'X''s line, grn_details: vehicle, sender and flags absent; id, number, date and X''s name and supervisor present: ' || pg_temp.hd_line(:'y_det'::jsonb, 'WXG1')::text);
SELECT pg_temp.hd_assert(pg_temp.hd_none(pg_temp.hd_line(:'y_det'::jsonb, 'WXG1')->'grn_item_details', ARRAY['qty', 'stock', 'pricing_mode'])
  AND pg_temp.hd_has(pg_temp.hd_line(:'y_det'::jsonb, 'WXG1')->'grn_item_details', ARRAY['id', 'item_name', 'packaging', 'package_mark', 'rack', 'weight', 'trl_img_url'])
  AND pg_temp.hd_line(:'y_det'::jsonb, 'WXG1')#>>'{grn_item_details,rack}' = 'RX1',
  'X''s line, grn_item_details: what X received and has left, and the pricing mode, absent; item, packing, mark, rack, weight present');
SELECT pg_temp.hd_assert(COALESCE(jsonb_typeof(pg_temp.hd_line(:'y_det'::jsonb, 'WXG1')->'invoice_details'), 'null') = 'null'
  AND (pg_temp.hd_line(:'y_det'::jsonb, 'WXG1')->>'disp_qty')::numeric = 20,
  'X''s line carries no invoice and keeps the quantity dispatched (20)');
SELECT pg_temp.hd_assert(pg_temp.hd_has(pg_temp.hd_line(:'y_det'::jsonb, 'WYG1')->'grn_details', ARRAY['id', 'gr_no', 'date', 'customer_name', 'supervisor_name', 'registration', 'sender_name', 'invoiced', 'out_of_stock'])
  AND pg_temp.hd_has(pg_temp.hd_line(:'y_det'::jsonb, 'WYG1')->'grn_item_details', ARRAY['id', 'qty', 'stock', 'weight', 'rack', 'package_mark', 'item_name', 'packaging', 'pricing_mode', 'trl_img_url'])
  AND jsonb_typeof(pg_temp.hd_line(:'y_det'::jsonb, 'WYG1')->'invoice_details') = 'object'
  AND pg_temp.hd_line(:'y_det'::jsonb, 'WYG1')#>>'{grn_details,sender_name}' = 'Receiver Sender'
  AND (pg_temp.hd_line(:'y_det'::jsonb, 'WYG1')#>>'{grn_item_details,qty}')::numeric = 20 AND (pg_temp.hd_line(:'y_det'::jsonb, 'WYG1')#>>'{grn_item_details,stock}')::numeric = 15,
  'Y''s own line is whole: ' || pg_temp.hd_line(:'y_det'::jsonb, 'WYG1')::text);
SELECT pg_temp.hd_assert((:'y_det'::jsonb#>>'{data,dispatch,statistics,total_invoiced_items}')::int = 1
  AND (:'y_det'::jsonb#>>'{data,dispatch,statistics,total_invoice_amount}')::numeric = 500
  AND (:'y_det'::jsonb#>>'{data,dispatch,invoices_summary,total_invoices}')::int = 1
  AND (:'y_det'::jsonb#>>'{data,dispatch,invoices_summary,total_amount}')::numeric = 500
  AND :'y_det'::jsonb#>'{data,dispatch,invoices_summary,invoice_numbers}' @> '[70002]'::jsonb
  AND NOT (:'y_det'::jsonb#>'{data,dispatch,invoices_summary,invoice_numbers}' @> '[70001]'::jsonb),
  'statistics and the invoice summary leave X''s invoice 70001 out: ' || (:'y_det'::jsonb#>'{data,dispatch}')::text);
SELECT pg_temp.hd_assert(jsonb_path_query_first(:'y_det'::jsonb, '$.**.grns_summary')::text LIKE '%WXG1%',
  'the summary of GRNs keeps X''s GRN number: ' || COALESCE(jsonb_path_query_first(:'y_det'::jsonb, '$.**.grns_summary')::text, 'none'));
SELECT pg_temp.hd_assert(:'y_det'::jsonb#>>'{data,dispatch,registration}' = 'GJ01DD3333' AND :'y_det'::jsonb#>>'{data,dispatch,note}' = 'Receiver note',
  'Y keeps its own vehicle and note of the dispatch');
SELECT pg_temp.hd_assert(NOT (:'y_det'::jsonb::text LIKE '%GJ01XX1111%' OR :'y_det'::jsonb::text LIKE '%Owner Sender%'),
  'nothing of X''s vehicle or sender is anywhere in Y''s answer');

-- 2. get_grn_item_dispatches as account X: Y's dispatch of X's lot.
SELECT pg_temp.hd_assert(:'x_disp'::jsonb->>'success' = 'true' AND jsonb_array_length(:'x_disp'::jsonb#>'{data,dispatches}') = 1
  AND pg_temp.hd_has(:'x_disp'::jsonb#>'{data,dispatches,0}', ARRAY['id', 'dispatch_id', 'disp_no', 'disp_quantity', 'disp_date', 'customer_name', 'supervisor_name', 'registration', 'note'])
  AND :'x_disp'::jsonb#>>'{data,dispatches,0,registration}' = 'GJ01DD3333' AND :'x_disp'::jsonb#>>'{data,dispatches,0,note}' = 'Receiver note'
  AND :'x_disp'::jsonb#>>'{data,dispatches,0,disp_no}' = 'WHD1' AND (:'x_disp'::jsonb#>>'{data,dispatches,0,disp_quantity}')::numeric = 20
  AND :'x_disp'::jsonb#>>'{data,dispatches,0,customer_name}' = 'Hide Receiver Traders',
  'X sees the dispatch number, date, quantity, Y''s name, and Y''s vehicle and note (WH-544): ' || :'x_disp');

-- 3. The other customer answers, as account Y: what X received is absent.
SELECT pg_temp.hd_assert(pg_temp.hd_none(pg_temp.hd_item(:'y_list'::jsonb, 'gr_no', 'WXG1'), ARRAY['grn_qty'])
  AND pg_temp.hd_has(pg_temp.hd_item(:'y_list'::jsonb, 'gr_no', 'WXG1'), ARRAY['item_id', 'item_name', 'disp_qty', 'weight', 'gr_no', 'grn_item_id', 'package_mark', 'rack'])
  AND (pg_temp.hd_item(:'y_list'::jsonb, 'gr_no', 'WYG1')->>'grn_qty')::numeric = 20,
  'the dispatch list: X''s item has no grn_qty, Y''s own item has it (20): ' || :'y_list');
SELECT pg_temp.hd_assert(pg_temp.hd_none(pg_temp.hd_activity_item(:'y_act'::jsonb, 'WXG1'), ARRAY['orig_qty'])
  AND pg_temp.hd_has(pg_temp.hd_activity_item(:'y_act'::jsonb, 'WXG1'), ARRAY['item_name', 'qty', 'source_grn', 'source_grn_id', 'package_mark', 'rack', 'weight'])
  AND (pg_temp.hd_activity_item(:'y_act'::jsonb, 'WYG1')->>'orig_qty')::numeric = 20,
  'the dispatch activity: X''s item has no orig_qty, Y''s own item has it (20): ' || :'y_act');

-- 4. Staff, supervisor, administrator: everything, as before.
SELECT pg_temp.hd_assert(bool_and(pg_temp.hd_has(pg_temp.hd_line(d, 'WXG1')->'grn_details', ARRAY['registration', 'sender_name', 'invoiced', 'out_of_stock', 'customer_name', 'gr_no'])
    AND pg_temp.hd_has(pg_temp.hd_line(d, 'WXG1')->'grn_item_details', ARRAY['qty', 'stock', 'pricing_mode'])
    AND jsonb_typeof(pg_temp.hd_line(d, 'WXG1')->'invoice_details') = 'object'
    AND pg_temp.hd_line(d, 'WXG1')#>>'{grn_details,sender_name}' = 'Owner Sender' AND pg_temp.hd_line(d, 'WXG1')#>>'{grn_details,registration}' = 'GJ01XX1111'
    AND (pg_temp.hd_line(d, 'WXG1')#>>'{grn_item_details,qty}')::numeric = 50 AND (pg_temp.hd_line(d, 'WXG1')#>>'{grn_item_details,stock}')::numeric = 30
    AND (d#>>'{data,dispatch,statistics,total_invoiced_items}')::int = 2 AND (d#>>'{data,dispatch,statistics,total_invoice_amount}')::numeric = 1500
    AND (d#>>'{data,dispatch,invoices_summary,total_invoices}')::int = 2 AND (d#>>'{data,dispatch,invoices_summary,total_amount}')::numeric = 1500
    AND d#>'{data,dispatch,invoices_summary,invoice_numbers}' @> '[70001, 70002]'::jsonb),
  'staff, supervisor, administrator and the account holding X and Y read X''s line whole, with both invoices')
FROM (VALUES (:'staff_det'::jsonb), (:'sup_det'::jsonb), (:'admin_det'::jsonb), (:'both_det'::jsonb)) v(d);
SELECT pg_temp.hd_assert(bool_and(pg_temp.hd_has(d#>'{data,dispatches,0}', ARRAY['id', 'dispatch_id', 'disp_no', 'disp_quantity', 'disp_date', 'customer_name', 'supervisor_name', 'registration', 'note'])
    AND d#>>'{data,dispatches,0,registration}' = 'GJ01DD3333' AND d#>>'{data,dispatches,0,note}' = 'Receiver note'),
  'staff, supervisor, administrator and the account holding X and Y read the vehicle and note of the dispatch of X''s lot')
FROM (VALUES (:'staff_disp'::jsonb), (:'sup_disp'::jsonb), (:'admin_disp'::jsonb), (:'both_disp'::jsonb)) v(d);
SELECT pg_temp.hd_assert(bool_and((pg_temp.hd_item(l, 'gr_no', 'WXG1')->>'grn_qty')::numeric = 50), 'staff, administrator and the account holding both read grn_qty of X''s item (50)')
FROM (VALUES (:'staff_list'::jsonb), (:'admin_list'::jsonb), (:'both_list'::jsonb)) v(l);
SELECT pg_temp.hd_assert(bool_and((pg_temp.hd_activity_item(a, 'WXG1')->>'orig_qty')::numeric = 50), 'staff, administrator and the account holding both read orig_qty of X''s item (50)')
FROM (VALUES (:'staff_act'::jsonb), (:'admin_act'::jsonb), (:'both_act'::jsonb)) v(a);
-- WH-541 answers: get_grn_item_dispatches of X's second lot, per caller. Account Y holds neither X nor the lot.
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_grn_item_dispatches(:'lot_x2'::uuid) AS staff_g2 \gset
RESET ROLE;
SELECT set_config('request.jwt.claims', :'supervisor_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_grn_item_dispatches(:'lot_x2'::uuid) AS sup_g2 \gset
RESET ROLE;
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_grn_item_dispatches(:'lot_x2'::uuid) AS admin_g2 \gset
RESET ROLE;
SELECT set_config('request.jwt.claims', :'x_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_grn_item_dispatches(:'lot_x2'::uuid) AS x_g2 \gset
RESET ROLE;
SELECT set_config('request.jwt.claims', :'both_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_grn_item_dispatches(:'lot_x2'::uuid) AS both_g2 \gset
RESET ROLE;
SELECT set_config('request.jwt.claims', :'y_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.hd_try(format('SELECT public.get_grn_item_dispatches(%L::uuid)', :'lot_x2')) AS y_g2 \gset
RESET ROLE;
CREATE FUNCTION pg_temp.hd_entry(answer jsonb, p_disp text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_path_query_first(answer, '$.data.dispatches[*] ? (@.disp_no == $d)', jsonb_build_object('d', p_disp)) $$;

-- WH-541, topic migration "GRN details names who received another customer's dispatch": every caller who may read the lot gets
-- dispatch_customer_name on a dispatch made for another customer than the GRN's, with that dispatch's name; the key is absent (not null)
-- on a dispatch of the GRN's own customer and when the stored name is blank or spaces; customer_name is kept.
SELECT pg_temp.hd_assert(bool_and(jsonb_array_length(a#>'{data,dispatches}') = 4
    AND pg_temp.hd_entry(a, 'WHD5')->>'dispatch_customer_name' = 'Hide Receiver Traders'
    AND pg_temp.hd_entry(a, 'WHD5')->>'customer_name' = 'Hide Receiver Traders'
    AND pg_temp.hd_none(pg_temp.hd_entry(a, 'WHD2'), ARRAY['dispatch_customer_name'])
    AND pg_temp.hd_none(pg_temp.hd_entry(a, 'WHD3'), ARRAY['dispatch_customer_name'])
    AND pg_temp.hd_none(pg_temp.hd_entry(a, 'WHD4'), ARRAY['dispatch_customer_name'])
    AND pg_temp.hd_entry(a, 'WHD2')->>'customer_name' = 'Hide Owner Traders'
    AND pg_temp.hd_entry(a, 'WHD3')->>'customer_name' = '   ' AND pg_temp.hd_entry(a, 'WHD4')->>'customer_name' = ''),
  'staff, supervisor, administrator, account X and the account holding both: dispatch_customer_name only on WHD5, with Y''s name; customer_name kept')
FROM (VALUES (:'staff_g2'::jsonb), (:'sup_g2'::jsonb), (:'admin_g2'::jsonb), (:'x_g2'::jsonb), (:'both_g2'::jsonb)) v(a);
-- WH-544 (reverses WH-539 point 6): X's account gets the vehicle and note of each dispatch that took its goods to Y, with a name or a blank
-- stored name, as it has them on its own dispatch.
SELECT pg_temp.hd_assert(pg_temp.hd_entry(:'x_g2'::jsonb, 'WHD5')->>'registration' = 'GJ01DD5555' AND pg_temp.hd_entry(:'x_g2'::jsonb, 'WHD5')->>'note' = 'Second note'
  AND pg_temp.hd_entry(:'x_g2'::jsonb, 'WHD3')->>'registration' = 'GJ01DD3030' AND pg_temp.hd_entry(:'x_g2'::jsonb, 'WHD3')->>'note' = 'Spaces note'
  AND pg_temp.hd_entry(:'x_g2'::jsonb, 'WHD4')->>'registration' = 'GJ01DD4040' AND pg_temp.hd_entry(:'x_g2'::jsonb, 'WHD4')->>'note' = 'Blank note'
  AND pg_temp.hd_entry(:'x_g2'::jsonb, 'WHD2')->>'registration' = 'GJ01XX6666' AND pg_temp.hd_entry(:'x_g2'::jsonb, 'WHD2')->>'note' = 'Own note',
  'X''s account: the vehicle and note of Y''s dispatches (also with a blank stored name) and of its own dispatch: ' || :'x_g2');
SELECT pg_temp.hd_assert(bool_and(pg_temp.hd_entry(a, 'WHD5')->>'registration' = 'GJ01DD5555' AND pg_temp.hd_entry(a, 'WHD5')->>'note' = 'Second note'),
  'staff, supervisor and administrator still see the vehicle and note of Y''s dispatch')
FROM (VALUES (:'staff_g2'::jsonb), (:'sup_g2'::jsonb), (:'admin_g2'::jsonb)) v(a);
-- Account Y is refused: it holds neither X nor the lot, and nothing of the dispatches is in its answer.
SELECT pg_temp.hd_assert((:'y_g2'::jsonb ? 'raised' OR :'y_g2'::jsonb->>'success' = 'false') AND position('WHD' IN :'y_g2') = 0
  AND position('Hide Owner Traders' IN :'y_g2') = 0, 'account Y is refused get_grn_item_dispatches of X''s lot: ' || :'y_g2');

-- ===== WH-545, topic migration "dispatch answers say can open": can_open on get_grn_item_dispatches data.dispatches[] and on the dispatch
-- object of get_invoice_data and get_invoice_items_detailed, per caller; it equals what get_dispatch_details really answers that caller.
-- A snapshot, taken as the caller: the real answer for every dispatch, and can_open of every dispatch the three answers name (by dispatch id).
CREATE FUNCTION pg_temp.hd_snap(p_ids jsonb, p_lots uuid[], p_invoices uuid[]) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE out jsonb := '{"real":{},"grn":{},"data":{},"det":{},"grn_refused":0,"inv_refused":0}'; r jsonb; e record; x jsonb; lot uuid; inv uuid;
BEGIN
  FOR e IN SELECT key, value FROM jsonb_each_text(p_ids) LOOP
    BEGIN r := public.get_dispatch_details(e.value::uuid); EXCEPTION WHEN OTHERS THEN r := NULL; END;
    out := jsonb_set(out, ARRAY['real', e.value], to_jsonb(COALESCE((r->>'success')::boolean, false)));
  END LOOP;
  FOREACH lot IN ARRAY p_lots LOOP
    BEGIN r := public.get_grn_item_dispatches(lot); EXCEPTION WHEN OTHERS THEN r := NULL; END;
    IF r IS NULL OR r->>'success' IS DISTINCT FROM 'true' THEN
      out := jsonb_set(out, '{grn_refused}', to_jsonb((out->>'grn_refused')::int + 1));
    ELSE
      FOR x IN SELECT jsonb_array_elements(r#>'{data,dispatches}') LOOP
        out := jsonb_set(out, ARRAY['grn', x->>'dispatch_id'], COALESCE(x->'can_open', '"absent"'::jsonb));
      END LOOP;
    END IF;
  END LOOP;
  FOREACH inv IN ARRAY p_invoices LOOP
    BEGIN r := public.get_invoice_data(inv); EXCEPTION WHEN OTHERS THEN r := NULL; END;
    IF r IS NULL OR r->>'success' IS DISTINCT FROM 'true' THEN
      out := jsonb_set(out, '{inv_refused}', to_jsonb((out->>'inv_refused')::int + 1));
    ELSE
      FOR x IN SELECT jsonb_path_query(r, '$.**.dispatch ? (exists(@.disp_id))') LOOP
        out := jsonb_set(out, ARRAY['data', x->>'disp_id'], COALESCE(x->'can_open', '"absent"'::jsonb));
      END LOOP;
    END IF;
    BEGIN r := public.get_invoice_items_detailed(inv); EXCEPTION WHEN OTHERS THEN r := NULL; END;
    IF r IS NULL OR r->>'success' IS DISTINCT FROM 'true' THEN
      out := jsonb_set(out, '{inv_refused}', to_jsonb((out->>'inv_refused')::int + 1));
    ELSE
      FOR x IN SELECT jsonb_path_query(r, '$.**.dispatch ? (exists(@.disp_id))') LOOP
        out := jsonb_set(out, ARRAY['det', x->>'disp_id'], COALESCE(x->'can_open', '"absent"'::jsonb));
      END LOOP;
    END IF;
  END LOOP;
  RETURN out;
END $$;
-- Every can_open in the snapshot equals the real answer for that dispatch (true or false, never absent).
CREATE FUNCTION pg_temp.hd_agree(s jsonb) RETURNS boolean LANGUAGE sql AS $$
  SELECT NOT EXISTS (SELECT 1 FROM unnest(ARRAY['grn', 'data', 'det']) k, jsonb_each(s->k) e WHERE e.value IS DISTINCT FROM s->'real'->e.key) $$;
SELECT id AS inv_x1 FROM public.invoice WHERE inv_no = 70001 \gset
SELECT id AS inv_x3 FROM public.invoice WHERE inv_no = 70003 \gset
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.hd_snap(:'disp_ids'::jsonb, ARRAY[:'lot_x'::uuid, :'lot_x2'::uuid, :'lot_x3'::uuid], ARRAY[:'inv_x1'::uuid, :'inv_x3'::uuid]) AS snap_staff \gset
RESET ROLE;
SELECT set_config('request.jwt.claims', :'supervisor_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.hd_snap(:'disp_ids'::jsonb, ARRAY[:'lot_x'::uuid, :'lot_x2'::uuid, :'lot_x3'::uuid], ARRAY[:'inv_x1'::uuid, :'inv_x3'::uuid]) AS snap_sup \gset
RESET ROLE;
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.hd_snap(:'disp_ids'::jsonb, ARRAY[:'lot_x'::uuid, :'lot_x2'::uuid, :'lot_x3'::uuid], ARRAY[:'inv_x1'::uuid, :'inv_x3'::uuid]) AS snap_admin \gset
RESET ROLE;
SELECT set_config('request.jwt.claims', :'x_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.hd_snap(:'disp_ids'::jsonb, ARRAY[:'lot_x'::uuid, :'lot_x2'::uuid, :'lot_x3'::uuid], ARRAY[:'inv_x1'::uuid, :'inv_x3'::uuid]) AS snap_x \gset
RESET ROLE;
SELECT set_config('request.jwt.claims', :'y_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.hd_snap(:'disp_ids'::jsonb, ARRAY[:'lot_x'::uuid, :'lot_x2'::uuid, :'lot_x3'::uuid], ARRAY[:'inv_x1'::uuid, :'inv_x3'::uuid]) AS snap_y \gset
RESET ROLE;
SELECT set_config('request.jwt.claims', :'both_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.hd_snap(:'disp_ids'::jsonb, ARRAY[:'lot_x'::uuid, :'lot_x2'::uuid, :'lot_x3'::uuid], ARRAY[:'inv_x1'::uuid, :'inv_x3'::uuid]) AS snap_both \gset
RESET ROLE;

-- Staff, supervisor, administrator: every dispatch may be opened, the deleted WHD6 included (their get_dispatch_details answers it); all three
-- answers say so, and every can_open agrees with the real call.
SELECT pg_temp.hd_assert(bool_and(pg_temp.hd_agree(s)
    AND s->'real'->>(:'disp_ids'::jsonb->>'WHD1') = 'true' AND s->'real'->>(:'disp_ids'::jsonb->>'WHD6') = 'true'
    AND (SELECT bool_and(s->'grn'->>(:'disp_ids'::jsonb->>n) = 'true') FROM unnest(ARRAY['WHD1', 'WHD2', 'WHD3', 'WHD4', 'WHD5', 'WHD6']) n)
    AND s->'data'->>(:'disp_ids'::jsonb->>'WHD1') = 'true' AND s->'det'->>(:'disp_ids'::jsonb->>'WHD1') = 'true'
    AND (s->>'grn_refused')::int = 0 AND (s->>'inv_refused')::int = 0),
  'staff, supervisor, administrator: can_open true on every dispatch in the three answers (also the deleted WHD6), as the real call answers')
FROM (VALUES (:'snap_staff'::jsonb), (:'snap_sup'::jsonb), (:'snap_admin'::jsonb)) v(s);
-- Account X: Y's dispatches (WHD1, WHD5, and the two with a blank stored name) are false, its own WHD2 is true; the real call agrees.
SELECT pg_temp.hd_assert(pg_temp.hd_agree(:'snap_x'::jsonb) AND (:'snap_x'::jsonb->>'grn_refused')::int = 0 AND (:'snap_x'::jsonb->>'inv_refused')::int = 0
  AND :'snap_x'::jsonb->'grn'->>(:'disp_ids'::jsonb->>'WHD1') = 'false' AND :'snap_x'::jsonb->'grn'->>(:'disp_ids'::jsonb->>'WHD5') = 'false'
  AND :'snap_x'::jsonb->'grn'->>(:'disp_ids'::jsonb->>'WHD3') = 'false' AND :'snap_x'::jsonb->'grn'->>(:'disp_ids'::jsonb->>'WHD4') = 'false'
  AND :'snap_x'::jsonb->'grn'->>(:'disp_ids'::jsonb->>'WHD2') = 'true'
  AND :'snap_x'::jsonb->'data'->>(:'disp_ids'::jsonb->>'WHD1') = 'false' AND :'snap_x'::jsonb->'det'->>(:'disp_ids'::jsonb->>'WHD1') = 'false'
  AND :'snap_x'::jsonb->'real'->>(:'disp_ids'::jsonb->>'WHD1') = 'false' AND :'snap_x'::jsonb->'real'->>(:'disp_ids'::jsonb->>'WHD2') = 'true'
  AND COALESCE(:'snap_x'::jsonb->'grn'->>(:'disp_ids'::jsonb->>'WHD6'), 'false') = 'false' AND :'snap_x'::jsonb->'real'->>(:'disp_ids'::jsonb->>'WHD6') = 'false',
  'account X: can_open false on Y''s dispatches and on the deleted one, true on its own, equal to the real call: ' || :'snap_x');
-- Account holding X and Y: it may open Y's dispatch, so can_open is true in all three answers; the deleted dispatch stays false.
SELECT pg_temp.hd_assert(pg_temp.hd_agree(:'snap_both'::jsonb) AND (:'snap_both'::jsonb->>'grn_refused')::int = 0 AND (:'snap_both'::jsonb->>'inv_refused')::int = 0
  AND (SELECT bool_and(:'snap_both'::jsonb->'grn'->>(:'disp_ids'::jsonb->>n) = 'true') FROM unnest(ARRAY['WHD1', 'WHD2', 'WHD3', 'WHD4', 'WHD5']) n)
  AND :'snap_both'::jsonb->'data'->>(:'disp_ids'::jsonb->>'WHD1') = 'true' AND :'snap_both'::jsonb->'det'->>(:'disp_ids'::jsonb->>'WHD1') = 'true'
  AND :'snap_both'::jsonb->'real'->>(:'disp_ids'::jsonb->>'WHD1') = 'true' AND :'snap_both'::jsonb->'real'->>(:'disp_ids'::jsonb->>'WHD6') = 'false',
  'the account holding X and Y: can_open true on Y''s dispatches, equal to the real call: ' || :'snap_both');
-- Account Y holds Y only: it may open its own dispatch, and it is refused X's lots and X's invoices, so none of the three answers reaches it.
SELECT pg_temp.hd_assert((:'snap_y'::jsonb->>'grn_refused')::int = 3 AND (:'snap_y'::jsonb->>'inv_refused')::int = 4
  AND :'snap_y'::jsonb->'real'->>(:'disp_ids'::jsonb->>'WHD1') = 'true' AND :'snap_y'::jsonb->'grn' = '{}'::jsonb
  AND :'snap_y'::jsonb->'data' = '{}'::jsonb AND :'snap_y'::jsonb->'det' = '{}'::jsonb,
  'account Y: refused the three lots and the four invoice calls, and may open WHD1: ' || :'snap_y');
-- A blank stored name: vehicle and note are sent, there is no dispatch_customer_name, and can_open is false for X, true for staff.
SELECT pg_temp.hd_assert(pg_temp.hd_none(pg_temp.hd_entry(:'x_g2'::jsonb, 'WHD3'), ARRAY['dispatch_customer_name'])
  AND pg_temp.hd_none(pg_temp.hd_entry(:'x_g2'::jsonb, 'WHD4'), ARRAY['dispatch_customer_name'])
  AND pg_temp.hd_entry(:'x_g2'::jsonb, 'WHD3')->>'registration' = 'GJ01DD3030' AND pg_temp.hd_entry(:'x_g2'::jsonb, 'WHD3')->>'note' = 'Spaces note'
  AND pg_temp.hd_entry(:'x_g2'::jsonb, 'WHD4')->>'registration' = 'GJ01DD4040' AND pg_temp.hd_entry(:'x_g2'::jsonb, 'WHD4')->>'note' = 'Blank note'
  AND (pg_temp.hd_entry(:'x_g2'::jsonb, 'WHD3')->>'can_open')::boolean = false AND (pg_temp.hd_entry(:'x_g2'::jsonb, 'WHD4')->>'can_open')::boolean = false
  AND (pg_temp.hd_entry(:'staff_g2'::jsonb, 'WHD3')->>'can_open')::boolean = true,
  'blank stored name: vehicle and note, no dispatch_customer_name, can_open false for X and true for staff');
-- The helper is not callable by the app roles.
SELECT pg_temp.hd_assert(NOT has_function_privilege('anon', 'warehouse_security.can_open_dispatch(uuid)', 'EXECUTE')
  AND NOT has_function_privilege('authenticated', 'warehouse_security.can_open_dispatch(uuid)', 'EXECUTE')
  AND NOT has_function_privilege('service_role', 'warehouse_security.can_open_dispatch(uuid)', 'EXECUTE'),
  'warehouse_security.can_open_dispatch is not granted to anon, authenticated or service_role');
ROLLBACK;
\echo 'Customer answers hide the other customer''s details checks passed.'
