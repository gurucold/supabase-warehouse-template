-- WH-536 (replaces the rule of WH-511), topic migration "invoice bills other customer dispatches": an invoice made from a GRN takes every
-- dispatch line of the GRN, also a line whose dispatch went to another customer, and bills it to the GRN's customer.
--   1. The invoice form (generate_invoice_data_for_grn_with_pricing) offers every unbilled line; other_customer_dispatches stays in the
--      answer as the constant 0; a line already on the invoice being edited (p_invoice_id) stays.
--   2. "Select GRN" (get_invoiceable_grns) and can_create_invoice (get_grn_details) need a free line of the GRN, whoever it went to.
--   3. Saving such a line is accepted. DISPATCH_LINE_CHANGED is still raised, naming the dispatch, for a line of another GRN and for a line
--      of a deleted dispatch. An invoice that already holds such a line keeps it, its edits save, removing it and adding it again save.
--   4. The money of an ordinary invoice is unchanged.
--   5. Money: the amount of a line whose dispatch went to another customer equals the same line of a GRN of the same customer (same dates,
--      same quantity) dispatched to its own customer, although the receiving customer has another rate; the receiving customer's dues
--      and statement do not change; the GRN customer's "not invoiced, goods left" falls by the billed amount.
-- The setup inserts such a dispatch directly as the setup role (independent of WH-537's dispatch change). Fictional data; runs only in
-- migrations.sh's disposable, network-disabled database (session time zone UTC), which has invoicing as goods leave switched off; the
-- suite switches it on for the last checks. All rows roll back.
--   ODA  customer one, 100 bags: ODA1 (60, customer one) and ODA2 (40, customer two)       a mixed receipt
--   ODB  customer one, 50 bags: ODB1 (20) and ODB2 (30), both customer two                 only another customer's lines
--   ODC  customer one, lots of 60 and 30: ODC1 (30 of the 60, customer one); ODC2 (20 of the 60 and 30 of the 30, customer two: ONE dispatch,
--        two lines); ODC3 (10 of the 60, customer two)
--   ODD  customer one, 100 bags: ODD1 (20) and ODD2 (80), customer one                      an ordinary invoice, 998
--   ODE  customer one, 40 bags: ODE1 (10, customer one) and ODE2 (30, customer two)         a legacy invoice holding both lines
--   ODF  customer one, 40 bags: ODF1 (40, customer one)                                     the reference line for the money
--   ODG  customer one, 40 bags, same date as ODF: ODG1 (40, customer two, who has another rate)
--   ODH  customer one, 30 bags: ODH1 (10, customer one), ODH2 (20, customer two, deleted)    a deleted dispatch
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
-- Customer two has another rate for the item: a bill priced by the dispatch's customer would differ from one priced by the GRN's.
SELECT pg_temp.od_assert(public.replace_item_rates(:'item_id'::uuid, :'cust2'::uuid, 'monthly', '2026-01-01'::date,
 jsonb_build_array(jsonb_build_object('weight_min', 0, 'weight_max', 100, 'unit_price', 9, 'labour_rate', 3, 'tax_percent', 12)))->>'success' = 'true', 'monthly price of customer two');
SELECT pg_temp.od_assert(pg_temp.od_grn('ODF', :'cust1'::uuid, 'Other Dispatch Customer One', :'item_id'::uuid, ARRAY[40])->>'success' = 'true', 'receipt ODF');
SELECT pg_temp.od_assert(pg_temp.od_grn('ODG', :'cust1'::uuid, 'Other Dispatch Customer One', :'item_id'::uuid, ARRAY[40])->>'success' = 'true', 'receipt ODG');
SELECT pg_temp.od_assert(pg_temp.od_grn('ODH', :'cust1'::uuid, 'Other Dispatch Customer One', :'item_id'::uuid, ARRAY[30])->>'success' = 'true', 'receipt ODH');
SELECT pg_temp.od_assert(pg_temp.od_own('ODF1', :'cust1'::uuid, 'Other Dispatch Customer One', :'admin_profile'::uuid, pg_temp.od_lot('ODF', 40), 40)->>'success' = 'true', 'dispatch ODF1');
SELECT pg_temp.od_assert(pg_temp.od_own('ODH1', :'cust1'::uuid, 'Other Dispatch Customer One', :'admin_profile'::uuid, pg_temp.od_lot('ODH', 30), 10)->>'success' = 'true', 'dispatch ODH1');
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
SELECT pg_temp.od_foreign('ODG1', :'cust2'::uuid, 'Other Dispatch Customer Two', ARRAY[pg_temp.od_lot('ODG', 40)], ARRAY[40]);
SELECT pg_temp.od_foreign('ODH2', :'cust2'::uuid, 'Other Dispatch Customer Two', ARRAY[pg_temp.od_lot('ODH', 30)], ARRAY[20]);
UPDATE public.dispatch SET deleted_at = now() WHERE disp_no = 'ODH2';
UPDATE public.goodsreceived_trl SET stock = 0 WHERE gr_id IN (SELECT id FROM public.goodsreceived WHERE gr_no IN ('ODA', 'ODB', 'ODC', 'ODD', 'ODE', 'ODF', 'ODG', 'ODH'));
UPDATE public.goodsreceived SET out_of_stock = true WHERE gr_no IN ('ODA', 'ODB', 'ODC', 'ODD', 'ODE', 'ODF', 'ODG', 'ODH');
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
SELECT id AS grn_f FROM public.goodsreceived WHERE gr_no = 'ODF' \gset
SELECT id AS grn_g FROM public.goodsreceived WHERE gr_no = 'ODG' \gset
SELECT id AS grn_h FROM public.goodsreceived WHERE gr_no = 'ODH' \gset
SELECT (SELECT t.id FROM public.dispatch_trl t JOIN public.dispatch d ON d.id = t.disp_id WHERE d.disp_no = 'ODD1') AS line_d1,
       (SELECT t.id FROM public.dispatch_trl t JOIN public.dispatch d ON d.id = t.disp_id WHERE d.disp_no = 'ODH2') AS line_h2 \gset

-- 1. The form offers every line, whoever the dispatch went to; the count of left-out dispatches is the constant 0.
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.generate_invoice_data_for_grn_with_pricing(:'grn_a'::uuid) AS form_a,
       public.generate_invoice_data_for_grn_with_pricing(:'grn_b'::uuid) AS form_b,
       public.generate_invoice_data_for_grn_with_pricing(:'grn_c'::uuid) AS form_c,
       public.generate_invoice_data_for_grn_with_pricing(:'grn_d'::uuid) AS form_d \gset
RESET ROLE;
SELECT pg_temp.od_assert(:'form_a'::jsonb->>'success' = 'true' AND jsonb_array_length(:'form_a'::jsonb->'items') = 2
  AND (SELECT array_agg((i->>'dispatches_items_disp_qty')::numeric ORDER BY (i->>'dispatches_items_disp_qty')::numeric) FROM jsonb_array_elements(:'form_a'::jsonb->'items') i) = ARRAY[40, 60]::numeric[]
  AND (:'form_a'::jsonb->'items')::text LIKE '%' || :'line_a2' || '%' AND (:'form_a'::jsonb->>'other_customer_dispatches')::integer = 0,
  'ODA: the form offers the 60-bag line and the 40 bags that went to customer two, and counts 0: ' || :'form_a');
SELECT pg_temp.od_assert(:'form_b'::jsonb->>'success' = 'true' AND jsonb_array_length(:'form_b'::jsonb->'items') = 2
  AND (SELECT sum((i->>'dispatches_items_disp_qty')::numeric) FROM jsonb_array_elements(:'form_b'::jsonb->'items') i) = 50
  AND (:'form_b'::jsonb->>'other_customer_dispatches')::integer = 0,
  'ODB: both lines went to customer two, the form offers both (20 + 30): ' || :'form_b');
SELECT pg_temp.od_assert(:'form_c'::jsonb->>'success' = 'true' AND jsonb_array_length(:'form_c'::jsonb->'items') = 4
  AND (:'form_c'::jsonb->>'other_customer_dispatches')::integer = 0,
  'ODC: the form offers all four lines and counts 0: ' || :'form_c');
SELECT pg_temp.od_assert(:'form_d'::jsonb->>'success' = 'true' AND jsonb_array_length(:'form_d'::jsonb->'items') = 2
  AND :'form_d'::jsonb ? 'other_customer_dispatches' AND (:'form_d'::jsonb->>'other_customer_dispatches')::integer = 0,
  'ODD: an ordinary receipt offers both lines and counts 0: ' || :'form_d');

-- 2. "Select GRN" and can_create_invoice (invoicing as goods leave is off here: out of stock and not invoiced, and a free line).
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_invoiceable_grns(100, 0, NULL) AS picker_off,
       public.get_grn_details(:'grn_a'::uuid) AS det_a, public.get_grn_details(:'grn_b'::uuid) AS det_b,
       public.get_grn_details(:'grn_c'::uuid) AS det_c, public.get_grn_details(:'grn_d'::uuid) AS det_d \gset
RESET ROLE;
SELECT pg_temp.od_assert(pg_temp.od_listed(:'picker_off'::jsonb, 'ODA') AND pg_temp.od_listed(:'picker_off'::jsonb, 'ODB')
  AND pg_temp.od_listed(:'picker_off'::jsonb, 'ODC') AND pg_temp.od_listed(:'picker_off'::jsonb, 'ODD'),
  'Select GRN lists the mixed receipts, the ordinary one and ODB whose only free lines went to customer two: ' || :'picker_off');
SELECT pg_temp.od_assert(jsonb_path_query_first(:'det_a'::jsonb, '$.**.can_create_invoice') = 'true'::jsonb
  AND jsonb_path_query_first(:'det_b'::jsonb, '$.**.can_create_invoice') = 'true'::jsonb
  AND jsonb_path_query_first(:'det_c'::jsonb, '$.**.can_create_invoice') = 'true'::jsonb
  AND jsonb_path_query_first(:'det_d'::jsonb, '$.**.can_create_invoice') = 'true'::jsonb,
  'can_create_invoice is true for ODA, ODB, ODC and ODD: ' || (jsonb_path_query_first(:'det_b'::jsonb, '$.**.can_create_invoice'))::text);

-- 3. The save. A line of another GRN, and a line of a deleted dispatch, are refused by name and nothing is written.
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.od_save(pg_temp.od_header('ODA', :'cust1'::uuid, 'Other Dispatch Customer One', 20261201), pg_temp.od_items(ARRAY['ODA1', 'ODD1'])) AS save_other_grn \gset
SELECT pg_temp.od_save(pg_temp.od_header('ODH', :'cust1'::uuid, 'Other Dispatch Customer One', 20261204), pg_temp.od_items(ARRAY['ODH1', 'ODH2'])) AS save_deleted \gset
RESET ROLE;
SELECT pg_temp.od_assert(:'save_other_grn'::jsonb->>'success' = 'false' AND :'save_other_grn'::jsonb->>'reason' = 'DISPATCH_LINE_CHANGED'
  AND :'save_other_grn'::jsonb->>'error_code' = 'WH409' AND :'save_other_grn'::jsonb->>'dispatch_no' = 'ODD1' AND :'save_other_grn'::jsonb->>'disp_trl_id' = :'line_d1',
  'saving ODA with the line of ODD1 (another GRN) is refused as DISPATCH_LINE_CHANGED naming ODD1: ' || :'save_other_grn');
SELECT pg_temp.od_assert(:'save_deleted'::jsonb->>'success' = 'false' AND :'save_deleted'::jsonb->>'reason' = 'DISPATCH_LINE_CHANGED'
  AND :'save_deleted'::jsonb->>'error_code' = 'WH409' AND :'save_deleted'::jsonb->>'dispatch_no' = 'ODH2' AND :'save_deleted'::jsonb->>'disp_trl_id' = :'line_h2',
  'saving ODH with the line of the deleted dispatch ODH2 is refused as DISPATCH_LINE_CHANGED naming ODH2: ' || :'save_deleted');
SELECT pg_temp.od_assert(NOT EXISTS (SELECT 1 FROM public.invoice WHERE gr_id IN (:'grn_a'::uuid, :'grn_h'::uuid)) AND NOT EXISTS (
    SELECT 1 FROM public.invoice_trl it JOIN public.dispatch_trl t ON t.id = it.disp_trl_id WHERE t.gr_id IN (:'grn_a'::uuid, :'grn_h'::uuid)),
  'the refused saves wrote no invoice and no line');
-- A line whose dispatch went to another customer is accepted, and billed to the GRN's customer.
SET LOCAL ROLE authenticated;
SELECT pg_temp.od_save(pg_temp.od_header('ODA', :'cust1'::uuid, 'Other Dispatch Customer One', 20261201), pg_temp.od_items(ARRAY['ODA1', 'ODA2'])) AS save_a \gset
RESET ROLE;
SELECT pg_temp.od_assert(:'save_a'::jsonb->>'success' = 'true'
  AND (SELECT customer_id = :'cust1'::uuid AND gr_id = :'grn_a'::uuid FROM public.invoice WHERE id = (:'save_a'::jsonb->>'invoice_id')::uuid)
  AND (SELECT count(*) FROM public.invoice_trl WHERE invoice_id = (:'save_a'::jsonb->>'invoice_id')::uuid) = 2
  AND EXISTS (SELECT 1 FROM public.invoice_trl WHERE invoice_id = (:'save_a'::jsonb->>'invoice_id')::uuid AND disp_trl_id = :'line_a2'::uuid),
  'saving ODA with the lines of ODA1 and ODA2 (customer two) is accepted and the invoice holds both lines: ' || :'save_a');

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
-- Once removed, adding it anew in an edit saves too: the line is a free line of the GRN.
SET LOCAL ROLE authenticated;
SELECT pg_temp.od_update('00000000-0000-4000-8000-000000000511'::uuid,
  pg_temp.od_header('ODE', :'cust1'::uuid, 'Other Dispatch Customer One', 20261203) || '{"notes":"added it again"}'::jsonb, pg_temp.od_items(ARRAY['ODE1', 'ODE2'])) AS readd_e \gset
RESET ROLE;
SELECT pg_temp.od_assert(:'readd_e'::jsonb->>'success' = 'true', 'adding the line of ODE2 anew in an edit saves: ' || :'readd_e');
SELECT pg_temp.od_assert((SELECT notes = 'added it again' FROM public.invoice WHERE id = '00000000-0000-4000-8000-000000000511')
  AND (SELECT count(*) FROM public.invoice_trl WHERE invoice_id = '00000000-0000-4000-8000-000000000511') = 2
  AND EXISTS (SELECT 1 FROM public.invoice_trl WHERE invoice_id = '00000000-0000-4000-8000-000000000511' AND disp_trl_id = :'line_e2'::uuid),
  'the edit holds both lines again');
-- An edit still refuses a line of another GRN and of a deleted dispatch, by name, and changes nothing.
SET LOCAL ROLE authenticated;
SELECT pg_temp.od_update('00000000-0000-4000-8000-000000000511'::uuid,
  pg_temp.od_header('ODE', :'cust1'::uuid, 'Other Dispatch Customer One', 20261203) || '{"notes":"must not save"}'::jsonb, pg_temp.od_items(ARRAY['ODE1', 'ODB1'])) AS edit_other_grn \gset
SELECT pg_temp.od_update('00000000-0000-4000-8000-000000000511'::uuid,
  pg_temp.od_header('ODE', :'cust1'::uuid, 'Other Dispatch Customer One', 20261203) || '{"notes":"must not save"}'::jsonb, pg_temp.od_items(ARRAY['ODE1', 'ODH2'])) AS edit_deleted \gset
RESET ROLE;
SELECT pg_temp.od_assert(:'edit_other_grn'::jsonb->>'success' = 'false' AND :'edit_other_grn'::jsonb->>'reason' = 'DISPATCH_LINE_CHANGED' AND :'edit_other_grn'::jsonb->>'dispatch_no' = 'ODB1',
  'an edit adding the line of ODB1 (another GRN) is refused as DISPATCH_LINE_CHANGED naming ODB1: ' || :'edit_other_grn');
SELECT pg_temp.od_assert(:'edit_deleted'::jsonb->>'success' = 'false' AND :'edit_deleted'::jsonb->>'reason' = 'DISPATCH_LINE_CHANGED' AND :'edit_deleted'::jsonb->>'dispatch_no' = 'ODH2'
  AND :'edit_deleted'::jsonb->>'disp_trl_id' = :'line_h2',
  'an edit adding the line of the deleted dispatch ODH2 is refused as DISPATCH_LINE_CHANGED naming ODH2: ' || :'edit_deleted');
SELECT pg_temp.od_assert((SELECT notes = 'added it again' FROM public.invoice WHERE id = '00000000-0000-4000-8000-000000000511')
  AND (SELECT count(*) FROM public.invoice_trl WHERE invoice_id = '00000000-0000-4000-8000-000000000511') = 2,
  'the refused edits changed nothing');

-- 5b. Money. ODF (own dispatch, customer one) and ODG (the same, but the 40 bags went to customer two, who has another rate: 9, not 5).
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.generate_invoice_data_for_grn_with_pricing(:'grn_f'::uuid) AS form_f, public.generate_invoice_data_for_grn_with_pricing(:'grn_g'::uuid) AS form_g \gset
RESET ROLE;
SELECT pg_temp.od_assert(:'form_f'::jsonb->>'success' = 'true' AND :'form_g'::jsonb->>'success' = 'true'
  AND jsonb_array_length(:'form_f'::jsonb->'items') = 1 AND jsonb_array_length(:'form_g'::jsonb->'items') = 1
  AND (:'form_g'::jsonb#>>'{items,0,unit_price}')::numeric = 5 AND (:'form_g'::jsonb#>>'{items,0,labour_rate}')::numeric = 2 AND (:'form_g'::jsonb#>>'{items,0,tax_percent}')::numeric = 5,
  'the form prices the line that went to customer two with the GRN customer''s rate (5, 2, 5 %), not customer two''s: ' || :'form_g');
SELECT pg_temp.od_assert((SELECT jsonb_agg(to_jsonb(x)) FROM (SELECT i->'unit_price' AS unit_price, i->'labour_rate' AS labour_rate, i->'tax_percent' AS tax_percent,
        i->'no_of_days' AS no_of_days, i->'billable_days' AS billable_days, i->'duration' AS duration, i->'dispatches_items_disp_qty' AS qty
      FROM jsonb_array_elements(:'form_f'::jsonb->'items') i) x)
  = (SELECT jsonb_agg(to_jsonb(x)) FROM (SELECT i->'unit_price' AS unit_price, i->'labour_rate' AS labour_rate, i->'tax_percent' AS tax_percent,
        i->'no_of_days' AS no_of_days, i->'billable_days' AS billable_days, i->'duration' AS duration, i->'dispatches_items_disp_qty' AS qty
      FROM jsonb_array_elements(:'form_g'::jsonb->'items') i) x)
  AND :'form_f'::jsonb->'totals' = :'form_g'::jsonb->'totals' AND (:'form_f'::jsonb#>>'{totals,total}')::numeric > 0,
  'the form''s price, days and totals for ODG equal those of ODF: ' || :'form_g' || ' vs ' || :'form_f');
-- Before the bills: the figures of customer one and customer two. Customer two has received goods and owes nothing.
SET LOCAL ROLE authenticated;
SELECT public.get_customer_statement(:'cust1'::uuid) AS st1_before, public.get_customer_statement(:'cust2'::uuid) AS st2_before, public.get_customer_dues() AS dues_before \gset
RESET ROLE;
SELECT pg_temp.od_assert((:'st2_before'::jsonb#>>'{figures,not_invoiced_left}')::numeric = 0 AND (:'st2_before'::jsonb#>>'{figures,not_invoiced_in_store}')::numeric = 0
  AND (:'st2_before'::jsonb#>>'{figures,invoices_amount}')::numeric = 0, 'customer two: nothing not invoiced and no invoice before the bills: ' || :'st2_before');
SELECT pg_temp.od_assert((:'st1_before'::jsonb#>>'{figures,not_invoiced_left}')::numeric > 0, 'customer one has goods left, not invoiced, before the bills: ' || :'st1_before');
-- Bill ODF (own customer), then ODG (the same, the dispatch went to customer two), each with the line as the form gives it.
SET LOCAL ROLE authenticated;
SELECT pg_temp.od_save(pg_temp.od_header('ODF', :'cust1'::uuid, 'Other Dispatch Customer One', 20261210), pg_temp.od_items(ARRAY['ODF1'])) AS save_f \gset
RESET ROLE;
SET LOCAL ROLE authenticated;
SELECT public.get_customer_statement(:'cust1'::uuid) AS st1_mid \gset
SELECT pg_temp.od_save(pg_temp.od_header('ODG', :'cust1'::uuid, 'Other Dispatch Customer One', 20261211), pg_temp.od_items(ARRAY['ODG1'])) AS save_g \gset
SELECT public.get_customer_statement(:'cust1'::uuid) AS st1_after, public.get_customer_statement(:'cust2'::uuid) AS st2_after, public.get_customer_dues() AS dues_after \gset
RESET ROLE;
SELECT pg_temp.od_assert(:'save_f'::jsonb->>'success' = 'true' AND :'save_g'::jsonb->>'success' = 'true', 'both bills save: ' || :'save_f' || ' ' || :'save_g');
SELECT pg_temp.od_assert((SELECT f.total > 0 AND f.total = g.total AND f.tax_amount = g.tax_amount AND f.labour = g.labour AND f.discount = g.discount
    FROM public.invoice f, public.invoice g WHERE f.id = (:'save_f'::jsonb->>'invoice_id')::uuid AND g.id = (:'save_g'::jsonb->>'invoice_id')::uuid),
  'the invoice of ODG (dispatch to customer two) has the same total, tax and labour as the invoice of ODF');
SELECT pg_temp.od_assert((SELECT jsonb_agg(to_jsonb(x)) FROM (SELECT charge, tax, no_of_days, labour_rate, duration FROM public.invoice_trl WHERE invoice_id = (:'save_f'::jsonb->>'invoice_id')::uuid) x)
  = (SELECT jsonb_agg(to_jsonb(x)) FROM (SELECT charge, tax, no_of_days, labour_rate, duration FROM public.invoice_trl WHERE invoice_id = (:'save_g'::jsonb->>'invoice_id')::uuid) x),
  'the invoice line of ODG has the same charge, tax, days, labour rate and duration as the line of ODF');
-- The receiving customer: dues and statement are exactly as before.
SELECT pg_temp.od_assert(:'st2_before'::jsonb->'figures' = :'st2_after'::jsonb->'figures' AND :'st2_before'::jsonb->'left' = :'st2_after'::jsonb->'left'
  AND :'st2_before'::jsonb->'in_store' = :'st2_after'::jsonb->'in_store' AND :'st2_before'::jsonb->'invoices' = :'st2_after'::jsonb->'invoices',
  'customer two''s statement is unchanged by the bill: ' || :'st2_after');
SELECT pg_temp.od_assert((SELECT c FROM jsonb_array_elements(:'dues_before'::jsonb->'customers') c WHERE c->>'customer_id' = :'cust2')
  IS NOT DISTINCT FROM (SELECT c FROM jsonb_array_elements(:'dues_after'::jsonb->'customers') c WHERE c->>'customer_id' = :'cust2'),
  'customer two''s row of the dues list is unchanged by the bill');
-- The GRN's customer: "not invoiced, goods left" falls by the billed amount, and the invoices figure rises by it.
SELECT pg_temp.od_assert((:'st1_mid'::jsonb#>>'{figures,not_invoiced_left}')::numeric - (:'st1_after'::jsonb#>>'{figures,not_invoiced_left}')::numeric
    = (SELECT total FROM public.invoice WHERE id = (:'save_g'::jsonb->>'invoice_id')::uuid)
  AND (:'st1_after'::jsonb#>>'{figures,invoices_amount}')::numeric - (:'st1_mid'::jsonb#>>'{figures,invoices_amount}')::numeric
    = (SELECT total FROM public.invoice WHERE id = (:'save_g'::jsonb->>'invoice_id')::uuid),
  'customer one''s not-invoiced-left falls, and its invoices figure rises, by the amount billed for ODG: ' || :'st1_mid' || ' then ' || :'st1_after');
SELECT pg_temp.od_assert((SELECT (c->>'not_invoiced_left')::numeric FROM jsonb_array_elements(:'dues_before'::jsonb->'customers') c WHERE c->>'customer_id' = :'cust1')
    - (SELECT (c->>'not_invoiced_left')::numeric FROM jsonb_array_elements(:'dues_after'::jsonb->'customers') c WHERE c->>'customer_id' = :'cust1')
    = (SELECT sum(total) FROM public.invoice WHERE id IN ((:'save_f'::jsonb->>'invoice_id')::uuid, (:'save_g'::jsonb->>'invoice_id')::uuid)),
  'the dues list of customer one falls by the two amounts billed (ODF and ODG)');

-- 6. Invoicing as goods leave, on: a receipt with a free line is listed whoever the line went to; a receipt billed in full is not.
UPDATE warehouse_security.charging_rule SET invoice_as_goods_leave = true WHERE id;
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_invoiceable_grns(100, 0, NULL) AS picker_on, public.get_grn_details(:'grn_b'::uuid) AS det_b_on, public.get_grn_details(:'grn_a'::uuid) AS det_a_on \gset
RESET ROLE;
SELECT pg_temp.od_assert(pg_temp.od_listed(:'picker_on'::jsonb, 'ODB') AND pg_temp.od_listed(:'picker_on'::jsonb, 'ODC') AND NOT pg_temp.od_listed(:'picker_on'::jsonb, 'ODA'),
  'on: ODB (only lines that went to customer two) and ODC are listed, ODA (billed in full) is not: ' || :'picker_on');
SELECT pg_temp.od_assert(jsonb_path_query_first(:'det_b_on'::jsonb, '$.**.can_create_invoice') = 'true'::jsonb
  AND jsonb_path_query_first(:'det_a_on'::jsonb, '$.**.can_create_invoice') = 'false'::jsonb,
  'on: can_create_invoice is true for ODB and false for the fully billed ODA');
SELECT pg_temp.od_assert(warehouse_security.grn_invoice_state(:'grn_b'::uuid) = 'not_invoiced',
  'ODB reads not_invoiced');
ROLLBACK;
\echo 'Invoice bills other customer dispatches checks passed.'
