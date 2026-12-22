-- WH-749 (migrations 306 & 307):
--   mig 306 (S19, L41):
--     1. New invoice ignores spoofed client customer_name/gr_no and stores real customers.name / goodsreceived.gr_no.
--     2. Edit keeping same customer/GRN preserves the invoice's saved customer_name/gr_no (even after customer rename), ignoring spoofed values.
--     3. Edit changing customer/GRN updates customer_name/gr_no from store records, ignoring spoofed values.
--     4. warehouse_security.invoice_prefix_for_year(yr) picks the prefix on the highest inv_no (not most frequent), ignoring imported invoices.
--   mig 307 (M17):
--     5. Creating a 3-line invoice writes exactly 1 audit_log row for invoice (with final total > 0) and 3 for invoice_trl (1 per line).
--     6. A no-op edit writes 0 audit_log rows for invoice / invoice_trl.
--     7. A real edit changing 1 line writes 1 UPDATE for invoice and 1 UPDATE for invoice_trl (only the changed line).
-- Fictional data; runs only in migrations.sh's disposable database. All rows roll back.
\set ON_ERROR_STOP on
BEGIN;
UPDATE warehouse_security.charging_rule SET invoice_as_goods_leave = true WHERE id;
UPDATE warehouse_security.document_numbering SET "check" = false WHERE document_type <> 'invoice';

CREATE FUNCTION pg_temp.ina_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'wh749_invoice_names_and_audit: %', label; END IF; END $$;

CREATE FUNCTION pg_temp.ina_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.ina_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.ina_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
    WHERE p.mobile = warehouse_security.normalize_phone(phone) ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
END $$;

INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'), ('demo_auth_enabled', 'false')
  ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
  msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST';

SELECT warehouse_security.bootstrap_first_admin('9874900001', 'INA Admin') AS admin_user \gset
SELECT id AS admin_profile FROM public.user_profiles WHERE auth_user_id = :'admin_user'::uuid \gset
SELECT pg_temp.ina_login('9874900001') AS admin_claims \gset

INSERT INTO public.customers(name, mobile) VALUES ('INA Real Customer One', '9874900011') RETURNING id AS cust1 \gset
INSERT INTO public.customers(name, mobile) VALUES ('INA Real Customer Two', '9874900012') RETURNING id AS cust2 \gset
INSERT INTO public.items(name, packaging) VALUES ('INA Item A', 'Box') RETURNING id AS item_a \gset
INSERT INTO public.items(name, packaging) VALUES ('INA Item B', 'Box') RETURNING id AS item_b \gset
INSERT INTO public.items(name, packaging) VALUES ('INA Item C', 'Box') RETURNING id AS item_c \gset

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
-- 3-line GRN for cust1
SELECT public.save_grn(
  p_sender_name => 'INA Sender', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'INA Admin',
  p_gr_no => 'INA-G1', p_date => '2026-05-01T10:00:00Z'::timestamptz,
  p_customer_id => :'cust1'::uuid, p_customer_name => 'INA Real Customer One', p_pricing_mode => 'ONE_TIME',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_a', 'item_name', 'INA Item A', 'packaging', 'Box', 'qty', 10, 'weight', 20, 'rack', 'INA1', 'package_mark', 'M1'),
    jsonb_build_object('item_id', :'item_b', 'item_name', 'INA Item B', 'packaging', 'Box', 'qty', 15, 'weight', 20, 'rack', 'INA2', 'package_mark', 'M2'),
    jsonb_build_object('item_id', :'item_c', 'item_name', 'INA Item C', 'packaging', 'Box', 'qty', 20, 'weight', 20, 'rack', 'INA3', 'package_mark', 'M3')),
  p_idempotency_key => 'ina-g1') AS grn1_res \gset
SELECT pg_temp.ina_assert(:'grn1_res'::jsonb->>'success' = 'true', 'save GRN INA-G1: ' || :'grn1_res');

-- 1-line GRN for cust2
SELECT public.save_grn(
  p_sender_name => 'INA Sender', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'INA Admin',
  p_gr_no => 'INA-G2', p_date => '2026-05-01T10:00:00Z'::timestamptz,
  p_customer_id => :'cust2'::uuid, p_customer_name => 'INA Real Customer Two', p_pricing_mode => 'ONE_TIME',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_a', 'item_name', 'INA Item A', 'packaging', 'Box', 'qty', 10, 'weight', 20, 'rack', 'INA4', 'package_mark', 'M4')),
  p_idempotency_key => 'ina-g2') AS grn2_res \gset
SELECT pg_temp.ina_assert(:'grn2_res'::jsonb->>'success' = 'true', 'save GRN INA-G2: ' || :'grn2_res');
RESET ROLE;

SELECT id AS grn1 FROM public.goodsreceived WHERE gr_no = 'INA-G1' \gset
SELECT id AS grn2 FROM public.goodsreceived WHERE gr_no = 'INA-G2' \gset

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object('disp_no', 'INA-D1', 'disp_date', '2026-05-02', 'customer_id', :'cust1', 'customer_name', 'INA Real Customer One',
    'supervisor_id', :'admin_profile', 'supervisor_name', 'INA Admin'),
  ARRAY(SELECT jsonb_build_object('gr_trl_id', t.id, 'disp_qty', 5) FROM public.goodsreceived_trl t WHERE t.gr_id = :'grn1'::uuid ORDER BY t.item_name),
  0, 'ina-d1') AS d1_res \gset
SELECT pg_temp.ina_assert(:'d1_res'::jsonb->>'success' = 'true', 'dispatch INA-D1 (3 lines): ' || :'d1_res');
SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object('disp_no', 'INA-D2', 'disp_date', '2026-05-02', 'customer_id', :'cust2', 'customer_name', 'INA Real Customer Two',
    'supervisor_id', :'admin_profile', 'supervisor_name', 'INA Admin'),
  ARRAY(SELECT jsonb_build_object('gr_trl_id', t.id, 'disp_qty', 5) FROM public.goodsreceived_trl t WHERE t.gr_id = :'grn2'::uuid),
  0, 'ina-d2') AS d2_res \gset
SELECT pg_temp.ina_assert(:'d2_res'::jsonb->>'success' = 'true', 'dispatch INA-D2 (1 line): ' || :'d2_res');
RESET ROLE;

SELECT id AS dt1_a FROM public.dispatch_trl WHERE gr_id = :'grn1'::uuid AND gr_trl_id = (SELECT id FROM public.goodsreceived_trl WHERE gr_id = :'grn1'::uuid AND item_name = 'INA Item A') \gset
SELECT id AS dt1_b FROM public.dispatch_trl WHERE gr_id = :'grn1'::uuid AND gr_trl_id = (SELECT id FROM public.goodsreceived_trl WHERE gr_id = :'grn1'::uuid AND item_name = 'INA Item B') \gset
SELECT id AS dt1_c FROM public.dispatch_trl WHERE gr_id = :'grn1'::uuid AND gr_trl_id = (SELECT id FROM public.goodsreceived_trl WHERE gr_id = :'grn1'::uuid AND item_name = 'INA Item C') \gset
SELECT id AS dt2_a FROM public.dispatch_trl WHERE gr_id = :'grn2'::uuid \gset

-- Snapshot existing audit_log ids (id is uuid) before creating invoice
CREATE TEMP TABLE seen_audit(id uuid PRIMARY KEY);
INSERT INTO pg_temp.seen_audit SELECT id FROM public.audit_log WHERE table_name IN ('invoice', 'invoice_trl');

-- 1 & 5: Create 3-line invoice with SPOOFED customer_name and gr_no
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.save_invoice(NULL::uuid,
  jsonb_build_object('inv_fin_year', 2026, 'inv_no', 74901,
    'customer_id', :'cust1', 'customer_name', 'SPOOFED FAKE NAME',
    'inv_date', '2026-05-03T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', :'grn1', 'gr_no', 'SPOOFED-GRN'),
  ARRAY(SELECT jsonb_build_object('disp_trl_id', dt.id, 'grn_item_id', dt.gr_trl_id, 'duration', 1, 'charge', 10, 'tax', 0, 'labour_rate', 2)
        FROM public.dispatch_trl dt WHERE dt.gr_id = :'grn1'::uuid ORDER BY dt.id)) AS inv_save \gset
RESET ROLE;

SELECT pg_temp.ina_assert(:'inv_save'::jsonb->>'success' = 'true', 'save invoice 74901: ' || :'inv_save');
SELECT id AS inv1, customer_name AS inv1_cname, gr_no AS inv1_grno, total AS inv1_total
  FROM public.invoice WHERE inv_no = 74901 AND inv_fin_year = 2026 \gset

SELECT pg_temp.ina_assert(
  :'inv1_cname' = 'INA Real Customer One' AND :'inv1_grno' = 'INA-G1' AND :'inv1_total'::numeric > 0,
  'WH-749 S19: new invoice ignores spoofed customer_name/gr_no and stores real store values (got ' || :'inv1_cname' || ', ' || :'inv1_grno' || ')');

-- Single-entry audit check on INSERT
SELECT pg_temp.ina_assert(
  (SELECT count(*) = 1 FROM public.audit_log a WHERE NOT EXISTS (SELECT 1 FROM pg_temp.seen_audit s WHERE s.id = a.id) AND a.table_name = 'invoice' AND a.action = 'INSERT'
    AND a.new_data->>'id' = :'inv1' AND (a.new_data->>'total')::numeric = :'inv1_total'::numeric)
  AND (SELECT count(*) = 0 FROM public.audit_log a WHERE NOT EXISTS (SELECT 1 FROM pg_temp.seen_audit s WHERE s.id = a.id) AND a.table_name = 'invoice' AND a.action = 'UPDATE')
  AND (SELECT count(*) = 3 FROM public.audit_log a WHERE NOT EXISTS (SELECT 1 FROM pg_temp.seen_audit s WHERE s.id = a.id) AND a.table_name = 'invoice_trl' AND a.action = 'INSERT'
    AND a.new_data->>'invoice_id' = :'inv1'),
  'WH-749 M17: creating 3-line invoice writes exactly 1 invoice INSERT (final total) and 3 invoice_trl INSERTs, 0 UPDATEs');

-- 6: No-op edit (even with spoofed customer_name/gr_no and after renaming customer1!) -> preserves saved name & writes 0 audit rows
UPDATE public.customers SET name = 'INA Renamed Customer One' WHERE id = :'cust1'::uuid;
TRUNCATE pg_temp.seen_audit;
INSERT INTO pg_temp.seen_audit SELECT id FROM public.audit_log WHERE table_name IN ('invoice', 'invoice_trl');

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.update_invoice(:'inv1'::uuid,
  jsonb_build_object('inv_fin_year', 2026, 'inv_no', 74901,
    'customer_id', :'cust1', 'customer_name', 'SPOOFED EDIT NAME',
    'inv_date', '2026-05-03T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', :'grn1', 'gr_no', 'SPOOFED-EDIT-GRN'),
  ARRAY(SELECT jsonb_build_object('disp_trl_id', dt.id, 'grn_item_id', dt.gr_trl_id, 'duration', 1, 'charge', 10, 'tax', 0, 'labour_rate', 2)
        FROM public.dispatch_trl dt WHERE dt.gr_id = :'grn1'::uuid ORDER BY dt.id)) AS inv_noop \gset
RESET ROLE;

SELECT pg_temp.ina_assert(:'inv_noop'::jsonb->>'success' = 'true', 'no-op edit succeeded: ' || :'inv_noop');
SELECT pg_temp.ina_assert(
  (SELECT customer_name = 'INA Real Customer One' AND gr_no = 'INA-G1' FROM public.invoice WHERE id = :'inv1'::uuid),
  'WH-749 S19: edit keeping same customer/GRN preserves saved customer_name (even after rename) and gr_no');
SELECT pg_temp.ina_assert(
  (SELECT count(*) = 0 FROM public.audit_log a WHERE NOT EXISTS (SELECT 1 FROM pg_temp.seen_audit s WHERE s.id = a.id) AND a.table_name IN ('invoice', 'invoice_trl')),
  'WH-749 M17: no-op edit writes 0 audit_log rows for invoice and invoice_trl');

-- 7: Real edit changing 1 line's charge -> 1 invoice UPDATE and 1 invoice_trl UPDATE
TRUNCATE pg_temp.seen_audit;
INSERT INTO pg_temp.seen_audit SELECT id FROM public.audit_log WHERE table_name IN ('invoice', 'invoice_trl');
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.update_invoice(:'inv1'::uuid,
  jsonb_build_object('inv_fin_year', 2026, 'inv_no', 74901,
    'customer_id', :'cust1', 'customer_name', 'SPOOFED REAL EDIT',
    'inv_date', '2026-05-03T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', :'grn1', 'gr_no', 'SPOOFED-REAL-GRN'),
  ARRAY(SELECT jsonb_build_object('disp_trl_id', dt.id, 'grn_item_id', dt.gr_trl_id, 'duration', 1,
          'charge', CASE WHEN dt.id = :'dt1_a'::uuid THEN 15 ELSE 10 END, 'tax', 0, 'labour_rate', 2)
        FROM public.dispatch_trl dt WHERE dt.gr_id = :'grn1'::uuid ORDER BY dt.id)) AS inv_edit \gset
RESET ROLE;

SELECT pg_temp.ina_assert(:'inv_edit'::jsonb->>'success' = 'true', 'real edit succeeded: ' || :'inv_edit');
SELECT pg_temp.ina_assert(
  (SELECT count(*) = 1 FROM public.audit_log a WHERE NOT EXISTS (SELECT 1 FROM pg_temp.seen_audit s WHERE s.id = a.id) AND a.table_name = 'invoice' AND a.action = 'UPDATE')
  AND (SELECT count(*) = 1 FROM public.audit_log a WHERE NOT EXISTS (SELECT 1 FROM pg_temp.seen_audit s WHERE s.id = a.id) AND a.table_name = 'invoice_trl' AND a.action = 'UPDATE')
  AND (SELECT count(*) = 0 FROM public.audit_log a WHERE NOT EXISTS (SELECT 1 FROM pg_temp.seen_audit s WHERE s.id = a.id) AND a.table_name = 'invoice_trl' AND a.action IN ('INSERT', 'DELETE')),
  'WH-749 M17: real edit changing 1 line writes 1 invoice UPDATE and 1 invoice_trl UPDATE only');

-- 3: Edit changing customer & GRN updates customer_name and gr_no from store records (ignoring spoofed)
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.update_invoice(:'inv1'::uuid,
  jsonb_build_object('inv_fin_year', 2026, 'inv_no', 74901,
    'customer_id', :'cust2', 'customer_name', 'SPOOFED CUST2',
    'inv_date', '2026-05-03T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', :'grn2', 'gr_no', 'SPOOFED-G2'),
  ARRAY(SELECT jsonb_build_object('disp_trl_id', dt.id, 'grn_item_id', dt.gr_trl_id, 'duration', 1, 'charge', 10, 'tax', 0, 'labour_rate', 2)
        FROM public.dispatch_trl dt WHERE dt.gr_id = :'grn2'::uuid)) AS inv_move \gset
RESET ROLE;

SELECT pg_temp.ina_assert(:'inv_move'::jsonb->>'success' = 'true', 'move invoice to cust2: ' || :'inv_move');
SELECT pg_temp.ina_assert(
  (SELECT customer_name = 'INA Real Customer Two' AND gr_no = 'INA-G2' FROM public.invoice WHERE id = :'inv1'::uuid),
  'WH-749 S19: edit changing customer/GRN reads real customer_name and gr_no from store records');

-- 4: Two prefixes in one financial year -> invoice_prefix_for_year picks highest inv_no (not most frequent)
INSERT INTO public.invoice(inv_fin_year, inv_no, inv_prefix, customer_id, customer_name, gr_id, gr_no, inv_date, total, doc_type)
VALUES
  (2029, 1, 'AAA/', :'cust1'::uuid, 'INA Real Customer One', :'grn1'::uuid, 'INA-G1', '2029-05-01T00:00:00Z', 100, 'tax_invoice'),
  (2029, 2, 'AAA/', :'cust1'::uuid, 'INA Real Customer One', :'grn1'::uuid, 'INA-G1', '2029-05-02T00:00:00Z', 100, 'tax_invoice'),
  (2029, 3, 'AAA/', :'cust1'::uuid, 'INA Real Customer One', :'grn1'::uuid, 'INA-G1', '2029-05-03T00:00:00Z', 100, 'tax_invoice'),
  (2029, 4, 'ZZZ/', :'cust1'::uuid, 'INA Real Customer One', :'grn1'::uuid, 'INA-G1', '2029-05-04T00:00:00Z', 100, 'tax_invoice');
-- Make sure the trigger didn't overwrite inv_prefix (simulate two prefixes manually stored in one FY):
SELECT set_config('session_replication_role', 'replica', true);
UPDATE public.invoice SET inv_prefix = 'AAA/' WHERE inv_fin_year = 2029 AND inv_no IN (1, 2, 3);
UPDATE public.invoice SET inv_prefix = 'ZZZ/' WHERE inv_fin_year = 2029 AND inv_no = 4;
SELECT set_config('session_replication_role', 'origin', true);

SELECT pg_temp.ina_assert(
  warehouse_security.invoice_prefix_for_year(2029) = 'ZZZ/',
  'WH-749 L41: invoice_prefix_for_year picks prefix on highest inv_no (ZZZ/), not most frequent (AAA/)');

ROLLBACK;
