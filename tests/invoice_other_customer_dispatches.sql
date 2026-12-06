-- WH-511, topic migration "invoice other customer dispatches": an invoice made from a GRN takes only the dispatch lines whose dispatch is
-- for the GRN's customer.
--   1. The invoice form (generate_invoice_data_for_grn_with_pricing) leaves such a line out and answers other_customer_dispatches (distinct
--      dispatches left out); a line already on the invoice being edited (p_invoice_id) stays.
--   2. "Select GRN" (get_invoiceable_grns) and can_create_invoice (get_grn_details) need a free line of the GRN's own customer.
--   3. Saving with such a line is refused as DISPATCH_LINE_CHANGED naming the dispatch; an invoice that already holds the line keeps it and
--      its edits save; removing it saves; adding it anew in an edit is refused.
--   4. The money of an ordinary invoice is unchanged.
-- Today's backend cannot make a dispatch for another customer (migration 39), so the setup inserts one directly as the setup role, as the data
-- entered before that migration looks. Fictional data; runs only in migrations.sh's disposable, network-disabled database (session time zone
-- UTC), which has invoicing as goods leave switched off; the suite switches it on for the last checks. All rows roll back.
--   ODA  customer one, 100 bags: ODA1 (60, customer one) and ODA2 (40, customer two)       a mixed receipt
--   ODB  customer one, 50 bags: ODB1 (20) and ODB2 (30), both customer two                 only another customer's lines
--   ODC  customer one, lots of 60 and 30: ODC1 (30 of the 60, customer one); ODC2 (20 of the 60 and 30 of the 30, customer two: ONE dispatch,
--        two lines); ODC3 (10 of the 60, customer two)                                      count of dispatches, not lines
--   ODD  customer one, 100 bags: ODD1 (20) and ODD2 (80), customer one                      an ordinary invoice, 998
--   ODE  customer one, 40 bags: ODE1 (10, customer one) and ODE2 (30, customer two)         a legacy invoice holding both lines
\set ON_ERROR_STOP on
BEGIN;
CREATE FUNCTION pg_temp.od_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'invoice other customer dispatches: %', label; END IF; END $$;
CREATE FUNCTION pg_temp.od_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.od_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.od_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
    WHERE p.mobile = warehouse_security.normalize_phone(phone) ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
END $$;
-- A receipt with one lot per quantity (the quantities of one receipt differ), for customer cust.
CREATE FUNCTION pg_temp.od_grn(p_gr_no text, p_cust uuid, p_cust_name text, p_item uuid, p_qtys integer[]) RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.save_grn(p_sender_name => 'Fixture Sender', p_supervisor_id => (SELECT id FROM public.user_profiles WHERE NOT is_service_account ORDER BY created_at LIMIT 1),
    p_supervisor_name => 'Fixture Supervisor', p_gr_no => p_gr_no, p_date => '2026-04-01T12:00:00Z', p_customer_id => p_cust,
    p_customer_name => p_cust_name, p_pricing_mode => 'MONTHLY', p_idempotency_key => 'od-' || p_gr_no,
    p_items => (SELECT jsonb_agg(jsonb_build_object('item_id', p_item, 'item_name', 'Other Dispatch Potatoes', 'packaging', 'Bag',
                                                    'qty', q, 'weight', 10, 'rack', 'R' || q) ORDER BY q DESC) FROM unnest(p_qtys) q)) $$;
CREATE FUNCTION pg_temp.od_lot(p_gr_no text, p_qty integer) RETURNS uuid LANGUAGE sql AS $$
  SELECT t.id FROM public.goodsreceived_trl t JOIN public.goodsreceived g ON g.id = t.gr_id WHERE g.gr_no = p_gr_no AND t.qty = p_qty $$;
-- A dispatch of the receipt's own customer, made the way the app makes it.
CREATE FUNCTION pg_temp.od_own(p_disp_no text, p_cust uuid, p_cust_name text, p_admin uuid, p_lot uuid, p_qty integer) RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.create_dispatch_with_stock_check(jsonb_build_object('customer_id', p_cust, 'customer_name', p_cust_name,
    'supervisor_id', p_admin, 'supervisor_name', 'Other Dispatch Administrator', 'disp_no', p_disp_no, 'disp_date', '2026-05-02'),
    ARRAY[jsonb_build_object('gr_trl_id', p_lot, 'disp_qty', p_qty)], 0, 'od-' || p_disp_no) $$;
-- A dispatch for another customer than the lot's receipt, with one line per (lot, qty) pair: the setup role writes the rows, as the old system did.
CREATE FUNCTION pg_temp.od_foreign(p_disp_no text, p_cust uuid, p_cust_name text, p_lots uuid[], p_qtys integer[]) RETURNS void LANGUAGE plpgsql AS $$
DECLARE d uuid; i integer;
BEGIN
  INSERT INTO public.dispatch(disp_no, disp_date, customer_id, customer_name) VALUES (p_disp_no, '2026-05-02T12:00:00Z', p_cust, p_cust_name) RETURNING id INTO d;
  FOR i IN 1 .. array_length(p_lots, 1) LOOP
    INSERT INTO public.dispatch_trl(gr_id, gr_trl_id, disp_id, disp_qty) SELECT t.gr_id, t.id, d, p_qtys[i] FROM public.goodsreceived_trl t WHERE t.id = p_lots[i];
  END LOOP;
END $$;
-- The lines of the named dispatches, in the order named, in the shape the save takes.
CREATE FUNCTION pg_temp.od_items(p_disp_nos text[]) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_agg(jsonb_build_object('disp_trl_id', t.id, 'grn_item_id', t.gr_trl_id, 'duration', 1, 'charge', 5, 'tax', 5, 'labour_rate', 2) ORDER BY n.ord, t.disp_qty)
  FROM unnest(p_disp_nos) WITH ORDINALITY n(disp_no, ord) JOIN public.dispatch d ON d.disp_no = n.disp_no JOIN public.dispatch_trl t ON t.disp_id = d.id $$;
CREATE FUNCTION pg_temp.od_header(p_gr_no text, p_cust uuid, p_cust_name text, p_inv_no integer) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('inv_fin_year', 2026, 'inv_no', p_inv_no, 'gr_id', (SELECT id FROM public.goodsreceived WHERE gr_no = p_gr_no), 'gr_no', p_gr_no,
    'customer_id', p_cust, 'customer_name', p_cust_name, 'inv_date', '2026-05-02T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0,
    'duration_mode', 'legacy') $$;
CREATE FUNCTION pg_temp.od_save(header jsonb, items jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.save_invoice(NULL::uuid, header, ARRAY(SELECT jsonb_array_elements(items))) $$;
CREATE FUNCTION pg_temp.od_update(invoice uuid, header jsonb, items jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.update_invoice(invoice, header, ARRAY(SELECT jsonb_array_elements(items))) $$;
-- Does the answer of get_invoiceable_grns list the receipt?
CREATE FUNCTION pg_temp.od_listed(answer jsonb, p_gr_no text) RETURNS boolean LANGUAGE sql AS $$
  SELECT jsonb_path_exists(answer, '$.** ? (@.gr_no == $g)', jsonb_build_object('g', p_gr_no)) $$;

INSERT INTO warehouse_security.auth_config(key, value) VALUES
 ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'), ('auth_mode', 'operator'), ('demo_auth_enabled', 'false')
 ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
 msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST'
 WHERE id = (SELECT id FROM public.sms_config ORDER BY id DESC LIMIT 1);
SELECT warehouse_security.bootstrap_first_admin('9888888871', 'Other Dispatch Administrator') AS admin_user \gset
SELECT id AS admin_profile FROM public.user_profiles WHERE auth_user_id = :'admin_user'::uuid \gset
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
 (gen_random_uuid(), '919888888872', 'Other Dispatch Staff', 'staff', true, 'approved');
SELECT pg_temp.od_login('9888888871') AS admin_claims \gset
SELECT pg_temp.od_login('9888888872') AS staff_claims \gset

-- Fixture, as the administrator: two customers, one item priced 5 a month for customer one (labour 2, tax 5 %), the five receipts and the
-- dispatches of the receipt's own customer.
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.od_assert(public.create_customer('Other Dispatch Customer One', '9888888873')->>'success' = 'true', 'customer one');
SELECT pg_temp.od_assert(public.create_customer('Other Dispatch Customer Two', '9888888874')->>'success' = 'true', 'customer two');
SELECT pg_temp.od_assert(public.create_item('Other Dispatch Potatoes', 'Bag')->>'success' = 'true', 'catalog item');
SELECT id AS cust1 FROM public.customers WHERE name = 'Other Dispatch Customer One' \gset
SELECT id AS cust2 FROM public.customers WHERE name = 'Other Dispatch Customer Two' \gset
SELECT id AS item_id FROM public.items WHERE name = 'Other Dispatch Potatoes' \gset
SELECT pg_temp.od_assert(public.replace_item_rates(:'item_id'::uuid, :'cust1'::uuid, 'monthly', '2026-01-01'::date,
 jsonb_build_array(jsonb_build_object('weight_min', 0, 'weight_max', 100, 'unit_price', 5, 'labour_rate', 2, 'tax_percent', 5)))->>'success' = 'true', 'monthly price');
SELECT pg_temp.od_assert(pg_temp.od_grn('ODA', :'cust1'::uuid, 'Other Dispatch Customer One', :'item_id'::uuid, ARRAY[100])->>'success' = 'true', 'receipt ODA');
SELECT pg_temp.od_assert(pg_temp.od_grn('ODB', :'cust1'::uuid, 'Other Dispatch Customer One', :'item_id'::uuid, ARRAY[50])->>'success' = 'true', 'receipt ODB');
SELECT pg_temp.od_assert(pg_temp.od_grn('ODC', :'cust1'::uuid, 'Other Dispatch Customer One', :'item_id'::uuid, ARRAY[60, 30])->>'success' = 'true', 'receipt ODC');
SELECT pg_temp.od_assert(pg_temp.od_grn('ODD', :'cust1'::uuid, 'Other Dispatch Customer One', :'item_id'::uuid, ARRAY[100])->>'success' = 'true', 'receipt ODD');
SELECT pg_temp.od_assert(pg_temp.od_grn('ODE', :'cust1'::uuid, 'Other Dispatch Customer One', :'item_id'::uuid, ARRAY[40])->>'success' = 'true', 'receipt ODE');
SELECT pg_temp.od_assert(pg_temp.od_own('ODA1', :'cust1'::uuid, 'Other Dispatch Customer One', :'admin_profile'::uuid, pg_temp.od_lot('ODA', 100), 60)->>'success' = 'true', 'dispatch ODA1');
SELECT pg_temp.od_assert(pg_temp.od_own('ODC1', :'cust1'::uuid, 'Other Dispatch Customer One', :'admin_profile'::uuid, pg_temp.od_lot('ODC', 60), 30)->>'success' = 'true', 'dispatch ODC1');
SELECT pg_temp.od_assert(pg_temp.od_own('ODD1', :'cust1'::uuid, 'Other Dispatch Customer One', :'admin_profile'::uuid, pg_temp.od_lot('ODD', 100), 20)->>'success' = 'true', 'dispatch ODD1');
SELECT pg_temp.od_assert(pg_temp.od_own('ODD2', :'cust1'::uuid, 'Other Dispatch Customer One', :'admin_profile'::uuid, pg_temp.od_lot('ODD', 100), 80)->>'success' = 'true', 'dispatch ODD2');
SELECT pg_temp.od_assert(pg_temp.od_own('ODE1', :'cust1'::uuid, 'Other Dispatch Customer One', :'admin_profile'::uuid, pg_temp.od_lot('ODE', 40), 10)->>'success' = 'true', 'dispatch ODE1');
RESET ROLE;
-- The dispatches for customer two, made by the setup role. The goods are then all out: stock 0 and out of stock, as after a full dispatch.
SELECT pg_temp.od_foreign('ODA2', :'cust2'::uuid, 'Other Dispatch Customer Two', ARRAY[pg_temp.od_lot('ODA', 100)], ARRAY[40]);
SELECT pg_temp.od_foreign('ODB1', :'cust2'::uuid, 'Other Dispatch Customer Two', ARRAY[pg_temp.od_lot('ODB', 50)], ARRAY[20]);
SELECT pg_temp.od_foreign('ODB2', :'cust2'::uuid, 'Other Dispatch Customer Two', ARRAY[pg_temp.od_lot('ODB', 50)], ARRAY[30]);
SELECT pg_temp.od_foreign('ODC2', :'cust2'::uuid, 'Other Dispatch Customer Two', ARRAY[pg_temp.od_lot('ODC', 60), pg_temp.od_lot('ODC', 30)], ARRAY[20, 30]);
SELECT pg_temp.od_foreign('ODC3', :'cust2'::uuid, 'Other Dispatch Customer Two', ARRAY[pg_temp.od_lot('ODC', 60)], ARRAY[10]);
SELECT pg_temp.od_foreign('ODE2', :'cust2'::uuid, 'Other Dispatch Customer Two', ARRAY[pg_temp.od_lot('ODE', 40)], ARRAY[30]);
UPDATE public.goodsreceived_trl SET stock = 0 WHERE gr_id IN (SELECT id FROM public.goodsreceived WHERE gr_no IN ('ODA', 'ODB', 'ODC', 'ODD', 'ODE'));
UPDATE public.goodsreceived SET out_of_stock = true WHERE gr_no IN ('ODA', 'ODB', 'ODC', 'ODD', 'ODE');
SELECT id AS grn_a FROM public.goodsreceived WHERE gr_no = 'ODA' \gset
SELECT id AS grn_b FROM public.goodsreceived WHERE gr_no = 'ODB' \gset
SELECT id AS grn_c FROM public.goodsreceived WHERE gr_no = 'ODC' \gset
SELECT id AS grn_d FROM public.goodsreceived WHERE gr_no = 'ODD' \gset
SELECT id AS grn_e FROM public.goodsreceived WHERE gr_no = 'ODE' \gset
SELECT pg_temp.od_assert((SELECT count(*) FROM public.dispatch_trl WHERE gr_id = :'grn_c'::uuid) = 4
  AND (SELECT count(DISTINCT disp_id) FILTER (WHERE d.customer_id = :'cust2'::uuid) FROM public.dispatch_trl t JOIN public.dispatch d ON d.id = t.disp_id WHERE t.gr_id = :'grn_c'::uuid) = 2,
  'fixture: ODC has four lines, two of them one dispatch for customer two and one more dispatch for customer two');
SELECT pg_temp.od_assert((SELECT bool_and(out_of_stock AND NOT invoiced) FROM public.goodsreceived WHERE gr_no IN ('ODA', 'ODB', 'ODC', 'ODD', 'ODE')),
  'fixture: every receipt is out of stock and not invoiced');
SELECT (SELECT t.id FROM public.dispatch_trl t JOIN public.dispatch d ON d.id = t.disp_id WHERE d.disp_no = 'ODA2') AS line_a2,
       (SELECT t.id FROM public.dispatch_trl t JOIN public.dispatch d ON d.id = t.disp_id WHERE d.disp_no = 'ODE2') AS line_e2 \gset

-- 1. The form leaves the other customer's lines out and counts the dispatches.
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.generate_invoice_data_for_grn_with_pricing(:'grn_a'::uuid) AS form_a,
       public.generate_invoice_data_for_grn_with_pricing(:'grn_b'::uuid) AS form_b,
       public.generate_invoice_data_for_grn_with_pricing(:'grn_c'::uuid) AS form_c,
       public.generate_invoice_data_for_grn_with_pricing(:'grn_d'::uuid) AS form_d \gset
RESET ROLE;
SELECT pg_temp.od_assert(:'form_a'::jsonb->>'success' = 'true' AND jsonb_array_length(:'form_a'::jsonb->'items') = 1
  AND (:'form_a'::jsonb#>>'{items,0,dispatches_items_disp_qty}')::numeric = 60 AND (:'form_a'::jsonb->>'other_customer_dispatches')::integer = 1
  AND (:'form_a'::jsonb->'items')::text NOT LIKE '%' || :'line_a2' || '%',
  'ODA: the form offers the 60-bag line of its own customer, not the 40 bags that went to customer two, and counts 1 dispatch: ' || :'form_a');
SELECT pg_temp.od_assert(COALESCE(jsonb_array_length(:'form_b'::jsonb->'items'), 0) = 0,
  'ODB: both lines went to customer two, the form offers no line: ' || :'form_b');
SELECT pg_temp.od_assert(:'form_c'::jsonb->>'success' = 'true' AND jsonb_array_length(:'form_c'::jsonb->'items') = 1
  AND (:'form_c'::jsonb#>>'{items,0,dispatches_items_disp_qty}')::numeric = 30 AND (:'form_c'::jsonb->>'other_customer_dispatches')::integer = 2,
  'ODC: the form offers the one line of customer one and counts 2 dispatches (three lines of customer two, one dispatch has two): ' || :'form_c');
SELECT pg_temp.od_assert(:'form_d'::jsonb->>'success' = 'true' AND jsonb_array_length(:'form_d'::jsonb->'items') = 2
  AND :'form_d'::jsonb ? 'other_customer_dispatches' AND (:'form_d'::jsonb->>'other_customer_dispatches')::integer = 0,
  'ODD: an ordinary receipt offers both lines and counts 0: ' || :'form_d');

-- 2. "Select GRN" and can_create_invoice (invoicing as goods leave is off here: out of stock and not invoiced, and now a free line of the
-- receipt's own customer).
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_invoiceable_grns(100, 0, NULL) AS picker_off,
       public.get_grn_details(:'grn_a'::uuid) AS det_a, public.get_grn_details(:'grn_b'::uuid) AS det_b,
       public.get_grn_details(:'grn_c'::uuid) AS det_c, public.get_grn_details(:'grn_d'::uuid) AS det_d \gset
RESET ROLE;
SELECT pg_temp.od_assert(pg_temp.od_listed(:'picker_off'::jsonb, 'ODA') AND pg_temp.od_listed(:'picker_off'::jsonb, 'ODC') AND pg_temp.od_listed(:'picker_off'::jsonb, 'ODD')
  AND NOT pg_temp.od_listed(:'picker_off'::jsonb, 'ODB'),
  'Select GRN lists the mixed receipts and the ordinary one, not ODB whose only free lines went to customer two: ' || :'picker_off');
SELECT pg_temp.od_assert(jsonb_path_query_first(:'det_a'::jsonb, '$.**.can_create_invoice') = 'true'::jsonb
  AND jsonb_path_query_first(:'det_c'::jsonb, '$.**.can_create_invoice') = 'true'::jsonb
  AND jsonb_path_query_first(:'det_d'::jsonb, '$.**.can_create_invoice') = 'true'::jsonb
  AND jsonb_path_query_first(:'det_b'::jsonb, '$.**.can_create_invoice') = 'false'::jsonb,
  'can_create_invoice is true for ODA, ODC, ODD and false for ODB: ' || (jsonb_path_query_first(:'det_b'::jsonb, '$.**.can_create_invoice'))::text);

-- 3. The save: a line of another customer's dispatch is refused by name, and nothing is written.
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.od_save(pg_temp.od_header('ODA', :'cust1'::uuid, 'Other Dispatch Customer One', 20261201), pg_temp.od_items(ARRAY['ODA1', 'ODA2'])) AS save_a \gset
RESET ROLE;
SELECT pg_temp.od_assert(:'save_a'::jsonb->>'success' = 'false' AND :'save_a'::jsonb->>'reason' = 'DISPATCH_LINE_CHANGED' AND :'save_a'::jsonb->>'error_code' = 'WH409'
  AND :'save_a'::jsonb->>'dispatch_no' = 'ODA2' AND :'save_a'::jsonb->>'disp_trl_id' = :'line_a2',
  'saving ODA with the line of ODA2 is refused as DISPATCH_LINE_CHANGED naming ODA2 and its line: ' || :'save_a');
SELECT pg_temp.od_assert(NOT EXISTS (SELECT 1 FROM public.invoice WHERE gr_id = :'grn_a'::uuid) AND NOT EXISTS (
    SELECT 1 FROM public.invoice_trl it JOIN public.dispatch_trl t ON t.id = it.disp_trl_id WHERE t.gr_id = :'grn_a'::uuid),
  'the refused save wrote no invoice and no line');

-- 4. An ordinary invoice: the same money as before (ODD, 20 + 80 bags, 5 a month, labour 2, tax 5 %: 998, as tests/invoice_line_rules.sql).
SET LOCAL ROLE authenticated;
SELECT pg_temp.od_save(pg_temp.od_header('ODD', :'cust1'::uuid, 'Other Dispatch Customer One', 20261202), pg_temp.od_items(ARRAY['ODD1', 'ODD2'])) AS save_d \gset
RESET ROLE;
SELECT pg_temp.od_assert(:'save_d'::jsonb->>'success' = 'true'
  AND (SELECT total = 998 AND tax_amount = 48 AND labour = 200 AND discount = 0 FROM public.invoice WHERE id = (:'save_d'::jsonb->>'invoice_id')::uuid)
  AND (SELECT count(*) FROM public.invoice_trl WHERE invoice_id = (:'save_d'::jsonb->>'invoice_id')::uuid) = 2,
  'ODD: an ordinary invoice saves with two lines and total 998: ' || :'save_d');

-- 5. A legacy invoice (inserted already holding the line of another customer's dispatch) shows the line on its edit form, and its edits save.
INSERT INTO public.invoice(id, inv_fin_year, inv_no, gr_id, gr_no, customer_id, customer_name, inv_date, labour, tax_amount, total, discount)
 VALUES ('00000000-0000-4000-8000-000000000511', 2026, 20261203, :'grn_e'::uuid, 'ODE', :'cust1'::uuid, 'Other Dispatch Customer One', '2026-05-02T12:00:00Z', 0, 0, 0, 0);
INSERT INTO public.invoice_trl(invoice_id, disp_trl_id, duration, no_of_days, charge, tax, labour_rate)
 SELECT '00000000-0000-4000-8000-000000000511', t.id, 1, 30, 5, 5, 2 FROM public.dispatch_trl t WHERE t.gr_id = :'grn_e'::uuid;
SELECT pg_temp.od_assert((SELECT count(*) FROM public.invoice_trl WHERE invoice_id = '00000000-0000-4000-8000-000000000511') = 2, 'fixture: the legacy invoice holds both ODE lines');
SET LOCAL ROLE authenticated;
SELECT public.generate_invoice_data_for_grn_with_pricing(:'grn_e'::uuid, NULL, '00000000-0000-4000-8000-000000000511'::uuid) AS form_e \gset
RESET ROLE;
SELECT pg_temp.od_assert(:'form_e'::jsonb->>'success' = 'true' AND jsonb_array_length(:'form_e'::jsonb->'items') = 2
  AND (:'form_e'::jsonb->'items')::text LIKE '%' || :'line_e2' || '%' AND (:'form_e'::jsonb->>'other_customer_dispatches')::integer = 0,
  'the edit form of the legacy invoice still shows the line of ODE2 and counts 0 left out: ' || :'form_e');
-- An edit that keeps both lines saves.
SET LOCAL ROLE authenticated;
SELECT pg_temp.od_update('00000000-0000-4000-8000-000000000511'::uuid,
  pg_temp.od_header('ODE', :'cust1'::uuid, 'Other Dispatch Customer One', 20261203) || '{"notes":"kept the line"}'::jsonb, pg_temp.od_items(ARRAY['ODE1', 'ODE2'])) AS keep_e \gset
RESET ROLE;
SELECT pg_temp.od_assert(:'keep_e'::jsonb->>'success' = 'true', 'an edit of the legacy invoice that keeps the other customer''s line saves: ' || :'keep_e');
SELECT pg_temp.od_assert((SELECT notes = 'kept the line' FROM public.invoice WHERE id = '00000000-0000-4000-8000-000000000511')
  AND (SELECT count(*) FROM public.invoice_trl WHERE invoice_id = '00000000-0000-4000-8000-000000000511') = 2
  AND EXISTS (SELECT 1 FROM public.invoice_trl WHERE invoice_id = '00000000-0000-4000-8000-000000000511' AND disp_trl_id = :'line_e2'::uuid),
  'the saved edit keeps both lines, the other customer''s included');
-- The edit may drop the line.
SET LOCAL ROLE authenticated;
SELECT pg_temp.od_update('00000000-0000-4000-8000-000000000511'::uuid,
  pg_temp.od_header('ODE', :'cust1'::uuid, 'Other Dispatch Customer One', 20261203) || '{"notes":"dropped the line"}'::jsonb, pg_temp.od_items(ARRAY['ODE1'])) AS drop_e \gset
RESET ROLE;
SELECT pg_temp.od_assert(:'drop_e'::jsonb->>'success' = 'true', 'an edit that removes the other customer''s line saves: ' || :'drop_e');
SELECT pg_temp.od_assert((SELECT count(*) FROM public.invoice_trl WHERE invoice_id = '00000000-0000-4000-8000-000000000511') = 1
  AND NOT EXISTS (SELECT 1 FROM public.invoice_trl WHERE invoice_id = '00000000-0000-4000-8000-000000000511' AND disp_trl_id = :'line_e2'::uuid),
  'the line of ODE2 is gone from the invoice');
-- Once removed it is no longer held: adding it anew in an edit is refused by name, and the invoice stays as it was.
SET LOCAL ROLE authenticated;
SELECT pg_temp.od_update('00000000-0000-4000-8000-000000000511'::uuid,
  pg_temp.od_header('ODE', :'cust1'::uuid, 'Other Dispatch Customer One', 20261203) || '{"notes":"added it again"}'::jsonb, pg_temp.od_items(ARRAY['ODE1', 'ODE2'])) AS readd_e \gset
RESET ROLE;
SELECT pg_temp.od_assert(:'readd_e'::jsonb->>'success' = 'false' AND :'readd_e'::jsonb->>'reason' = 'DISPATCH_LINE_CHANGED'
  AND :'readd_e'::jsonb->>'dispatch_no' = 'ODE2' AND :'readd_e'::jsonb->>'disp_trl_id' = :'line_e2',
  'adding the line of ODE2 anew in an edit is refused as DISPATCH_LINE_CHANGED naming ODE2: ' || :'readd_e');
SELECT pg_temp.od_assert((SELECT notes = 'dropped the line' FROM public.invoice WHERE id = '00000000-0000-4000-8000-000000000511')
  AND (SELECT count(*) FROM public.invoice_trl WHERE invoice_id = '00000000-0000-4000-8000-000000000511') = 1,
  'the refused edit changed nothing');

-- 6. Invoicing as goods leave, on: the old rule needed only a free line of any customer; the receipt whose free lines all went to
-- customer two is still not listed, and the GRN's invoice state is as before.
UPDATE warehouse_security.charging_rule SET invoice_as_goods_leave = true WHERE id;
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_invoiceable_grns(100, 0, NULL) AS picker_on, public.get_grn_details(:'grn_b'::uuid) AS det_b_on, public.get_grn_details(:'grn_a'::uuid) AS det_a_on \gset
RESET ROLE;
SELECT pg_temp.od_assert(pg_temp.od_listed(:'picker_on'::jsonb, 'ODA') AND pg_temp.od_listed(:'picker_on'::jsonb, 'ODC') AND NOT pg_temp.od_listed(:'picker_on'::jsonb, 'ODB'),
  'on: the mixed receipts are listed, ODB is not: ' || :'picker_on');
SELECT pg_temp.od_assert(jsonb_path_query_first(:'det_b_on'::jsonb, '$.**.can_create_invoice') = 'false'::jsonb
  AND jsonb_path_query_first(:'det_a_on'::jsonb, '$.**.can_create_invoice') = 'true'::jsonb,
  'on: can_create_invoice is false for ODB and true for ODA');
SELECT pg_temp.od_assert(warehouse_security.grn_invoice_state(:'grn_b'::uuid) = 'not_invoiced',
  'ODB still reads not_invoiced: its state is not changed by this rule');
ROLLBACK;
\echo 'Invoice other customer dispatches checks passed.'
