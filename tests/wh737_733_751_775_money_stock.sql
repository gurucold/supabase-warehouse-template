-- WH-737 (migs 300-301), WH-733 (mig 292), WH-751 (mig 308), WH-775 (mig 297):
--   WH-737: warehouse_sync part-position round-trip, grn_lot_rates(uuid[]) == grn_lot_rate(uuid,false),
--           imported_documents_doc_id_idx exists, and held_store_reason preserves reason_data.refused on trial.
--   WH-733: get_invoice_range_for_print preserves saved gst_customer_gstin & gst_customer_address (without PIN, city NULL)
--           on GST documents after customer record changes, while old doc_type='invoice' reads today's customer record,
--           and mobile always reads today's customer.mobile.
--   WH-751: staff-recorded held newGrn carrying p_rates drops all rates on admin Accept (0 grn_rates rows,
--           get_held_item omits args.p_rates, audit_log records held_items/RATES_DROPPED); supervisor-recorded
--           held newGrn keeps rates; hold_items refuses oversized refusal+request_key with HELD_BODY_TOO_LARGE.
--   WH-775: record_payment with matching p_expected_customer_id succeeds; mismatched p_expected_customer_id
--           refuses with INVOICE_OTHER_CUSTOMER without recording payment or leaking customer B's name;
--           omitting p_expected_customer_id still succeeds; idempotent retry after move returns first answer.
-- Fictional data; runs only in migrations.sh's disposable database. All rows roll back.
\set ON_ERROR_STOP on
BEGIN;
UPDATE warehouse_security.charging_rule SET invoice_as_goods_leave = true WHERE id;
UPDATE warehouse_security.document_numbering SET "check" = false WHERE document_type <> 'invoice';

CREATE FUNCTION pg_temp.ms_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'wh737_733_751_775_money_stock: %', label; END IF; END $$;

CREATE FUNCTION pg_temp.ms_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.ms_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.ms_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
    WHERE p.mobile = warehouse_security.normalize_phone(phone) ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
END $$;

CREATE FUNCTION pg_temp.ms_as(claims jsonb, statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  PERFORM set_config('request.jwt.claims', claims::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN
    answer := jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE);
  END;
  EXECUTE 'RESET ROLE';
  RETURN answer;
END $$;

INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'), ('demo_auth_enabled', 'false')
  ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
  msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST';
UPDATE public.system_settings SET value = 'true' WHERE key = 'record_payments_enabled';

SELECT warehouse_security.bootstrap_first_admin('9873700001', 'MS Admin') AS admin_user \gset
SELECT id AS admin_profile FROM public.user_profiles WHERE auth_user_id = :'admin_user'::uuid \gset
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
  (gen_random_uuid(), '919873700002', 'MS Supervisor', 'supervisor', true, 'approved'),
  (gen_random_uuid(), '919873700003', 'MS Staff', 'staff', true, 'approved');
SELECT id AS sup_profile FROM public.user_profiles WHERE mobile = '919873700002' \gset
SELECT id AS staff_profile FROM public.user_profiles WHERE mobile = '919873700003' \gset
SELECT pg_temp.ms_login('9873700001') AS admin_claims \gset
SELECT pg_temp.ms_login('9873700002') AS sup_claims \gset
SELECT pg_temp.ms_login('9873700003') AS staff_claims \gset

INSERT INTO public.customers(name, mobile, address, city, state, gst)
VALUES ('MS Customer A', '9873700011', '12 Old Market Road', 'Ahmedabad', 'Gujarat', '24ABCDE1234F1Z5') RETURNING id AS cust_a \gset
INSERT INTO public.customers(name, mobile, address, city, state, gst)
VALUES ('MS Secret Customer B', '9873700012', '99 Beta Lane', 'Surat', 'Gujarat', '24BCDEF2345G1Z6') RETURNING id AS cust_b \gset
INSERT INTO public.items(name, packaging) VALUES ('MS Cumin', 'Bag') RETURNING id AS item_a \gset

-- ===========================================================================
-- WH-737 (migs 300-301): sync part positions, grn_lot_rates batch == single, index, held_store_reason
-- ===========================================================================
SELECT pg_temp.ms_assert(
  warehouse_sync.position_xid(warehouse_sync.part_position('12345'::xid8, 77)) = '12345'::xid8
  AND warehouse_sync.position_part(warehouse_sync.part_position('12345'::xid8, 77)) = 77
  AND warehouse_sync.position_xid('12345') = '12345'::xid8
  AND warehouse_sync.position_part('12345') IS NULL
  AND (SELECT count(*) = 1 FROM pg_indexes WHERE schemaname = 'warehouse_security' AND tablename = 'imported_documents' AND indexname = 'imported_documents_doc_id_idx'),
  'WH-737: part_position round-trip and imported_documents_doc_id_idx exist');

-- Base GRN with GRN-specific rate & item rate for agreement check + WH-733/WH-775 fixtures
INSERT INTO public.item_storage_prices(item_id, price_type, weight_min, weight_max, unit_price, unit_price_one_time, unit_price_monthly, labour_rate, tax_percent, effective_from)
VALUES (:'item_a'::uuid, 'one_time', 0, 100, 12.5, 12.5, 0, 2.5, 5, '2026-01-01');

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.save_grn(
  p_sender_name => 'MS Sender', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'MS Admin',
  p_gr_no => 'MS-G1', p_date => '2026-05-01T10:00:00Z'::timestamptz,
  p_customer_id => :'cust_a'::uuid, p_customer_name => 'MS Customer A', p_pricing_mode => 'ONE_TIME',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_a', 'item_name', 'MS Cumin', 'packaging', 'Bag', 'qty', 50, 'weight', 20, 'rack', 'MS1', 'package_mark', 'MM1')),
  p_rates => jsonb_build_array(
    jsonb_build_object('scope', 'grn', 'item_id', :'item_a', 'weight_min', 0, 'weight_max', 100, 'unit_price', 18, 'labour_rate', 3, 'tax_percent', 5)),
  p_idempotency_key => 'ms-g1') AS grn1_res \gset
SELECT pg_temp.ms_assert(:'grn1_res'::jsonb->>'success' = 'true', 'save GRN MS-G1: ' || :'grn1_res');
SELECT public.save_grn(
  p_sender_name => 'MS Sender', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'MS Admin',
  p_gr_no => 'MS-G2', p_date => '2026-05-01T10:00:00Z'::timestamptz,
  p_customer_id => :'cust_a'::uuid, p_customer_name => 'MS Customer A', p_pricing_mode => 'ONE_TIME',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_a', 'item_name', 'MS Cumin', 'packaging', 'Bag', 'qty', 50, 'weight', 20, 'rack', 'MS2', 'package_mark', 'MM2')),
  p_idempotency_key => 'ms-g2') AS grn2_res \gset
SELECT pg_temp.ms_assert(:'grn2_res'::jsonb->>'success' = 'true', 'save GRN MS-G2: ' || :'grn2_res');
RESET ROLE;

SELECT id AS grn1 FROM public.goodsreceived WHERE gr_no = 'MS-G1' \gset
SELECT id AS grn2 FROM public.goodsreceived WHERE gr_no = 'MS-G2' \gset
SELECT id AS lot1 FROM public.goodsreceived_trl WHERE gr_id = :'grn1'::uuid \gset
SELECT id AS lot2 FROM public.goodsreceived_trl WHERE gr_id = :'grn2'::uuid \gset

SELECT pg_temp.ms_assert(
  (SELECT count(*) = 2 AND bool_and(r.item_rate = warehouse_security.grn_lot_rate(r.lot_id, false))
   FROM warehouse_security.grn_lot_rates(ARRAY[:'lot1'::uuid, :'lot2'::uuid]) r),
  'WH-737: grn_lot_rates(uuid[]) matches grn_lot_rate(uuid, false) for both GRN-rated and item-rated lots');

-- WH-737 mig 301: held_store_reason preserves reason_data.refused when only refused differs
INSERT INTO public.held_items(request_key, kind, source, phone_seq, state, recorded_by, recorded_at, handed_by, body, what, reason, reason_code, reason_data)
VALUES ('ms-held-reason', 'grnEdit', 'refused', 1, 'held', :'staff_profile'::uuid, now() - interval '1 hour', :'staff_profile'::uuid,
  '{"grnId":"00000000-0000-0000-0000-000000000000","changes":[]}'::jsonb, '{"grNo":"MS-G1"}'::jsonb,
  'other', NULL, '{}'::jsonb)
  RETURNING id AS hr_id \gset
SELECT warehouse_security.held_store_reason(:'hr_id'::uuid,
  '{"success":false,"error":"GRN change refused","reason":"GRN_CHANGE_REFUSED","refused":[{"n":1,"path":"note","code":"BAD_FIELD"}]}'::jsonb);
SELECT warehouse_security.held_store_reason(:'hr_id'::uuid,
  '{"success":false,"error":"GRN change refused","reason":"GRN_CHANGE_REFUSED","refused":[{"n":1,"path":"note","code":"GENERIC"}]}'::jsonb);
SELECT pg_temp.ms_assert(
  (SELECT reason_data#>'{refused,0,code}' = '"BAD_FIELD"'::jsonb FROM public.held_items WHERE id = :'hr_id'::uuid),
  'WH-737 mig 301: held_store_reason keeps original refused field list when only refused list differs');

-- ===========================================================================
-- WH-733 (mig 292): pre-printed invoice keeps saved customer GSTIN & address
-- ===========================================================================
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object('disp_no', 'MS-D1', 'disp_date', '2026-05-02', 'customer_id', :'cust_a', 'customer_name', 'MS Customer A',
    'supervisor_id', :'admin_profile', 'supervisor_name', 'MS Admin'),
  ARRAY[jsonb_build_object('gr_trl_id', :'lot1', 'disp_qty', 10)], 0, 'ms-d1') AS d1_res \gset
SELECT pg_temp.ms_assert(:'d1_res'::jsonb->>'success' = 'true', 'dispatch MS-D1: ' || :'d1_res');
SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object('disp_no', 'MS-D2', 'disp_date', '2026-05-02', 'customer_id', :'cust_a', 'customer_name', 'MS Customer A',
    'supervisor_id', :'admin_profile', 'supervisor_name', 'MS Admin'),
  ARRAY[jsonb_build_object('gr_trl_id', :'lot2', 'disp_qty', 10)], 0, 'ms-d2') AS d2_res \gset
SELECT pg_temp.ms_assert(:'d2_res'::jsonb->>'success' = 'true', 'dispatch MS-D2: ' || :'d2_res');

SELECT public.save_invoice(NULL::uuid,
  jsonb_build_object('inv_fin_year', 2026, 'inv_no', 73301, 'customer_id', :'cust_a', 'customer_name', 'MS Customer A',
    'inv_date', '2026-05-03T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', :'grn1', 'gr_no', 'MS-G1'),
  ARRAY(SELECT jsonb_build_object('disp_trl_id', dt.id, 'grn_item_id', dt.gr_trl_id, 'duration', 1, 'charge', 18, 'tax', 5, 'labour_rate', 3)
        FROM public.dispatch_trl dt WHERE dt.gr_id = :'grn1'::uuid)) AS inv733_res \gset
RESET ROLE;
SELECT pg_temp.ms_assert(:'inv733_res'::jsonb->>'success' = 'true', 'save invoice 73301: ' || :'inv733_res');
SELECT id AS inv733_id FROM public.invoice WHERE inv_no = 73301 AND inv_fin_year = 2026 \gset

-- Set explicit saved customer GSTIN + address with PIN code on the GST doc
UPDATE public.invoice SET gst_customer_gstin = '24ABCDE1234F1Z5', gst_customer_address = '12 Old Market Road, Ahmedabad, 380001'
  WHERE id = :'inv733_id'::uuid;
-- Now change the customer record to a completely new GSTIN, address, city, and mobile!
UPDATE public.customers SET gst = '24ZZZZZ9999Z1Z9', address = '88 New Highway Plaza', city = 'Rajkot', mobile = '9873700099'
  WHERE id = :'cust_a'::uuid;

SET LOCAL ROLE service_role;
SELECT public.get_invoice_range_for_print('73301', '73301', 2026, 10) AS print733 \gset
RESET ROLE;
SELECT pg_temp.ms_assert(
  (:'print733'::jsonb->>'success') = 'true'
  AND (:'print733'::jsonb#>>'{data,0,gstin}') = '24ABCDE1234F1Z5'
  AND (:'print733'::jsonb#>>'{data,0,address}') = '12 Old Market Road, Ahmedabad'
  AND (:'print733'::jsonb#>>'{data,0,city}') IS NULL
  AND (:'print733'::jsonb#>>'{data,0,mobile}') = '9873700099',
  'WH-733: pre-printed GST invoice keeps saved customer GSTIN & address (no PIN, city NULL) and uses today mobile: ' || :'print733');

-- Older doc_type='invoice' still reads today's customer record
UPDATE public.invoice SET doc_type = 'invoice' WHERE id = :'inv733_id'::uuid;
SET LOCAL ROLE service_role;
SELECT public.get_invoice_range_for_print('73301', '73301', 2026, 10) AS print733_old \gset
RESET ROLE;
SELECT pg_temp.ms_assert(
  (:'print733_old'::jsonb#>>'{data,0,gstin}') = '24ZZZZZ9999Z1Z9'
  AND (:'print733_old'::jsonb#>>'{data,0,address}') = '88 New Highway Plaza'
  AND (:'print733_old'::jsonb#>>'{data,0,city}') = 'Rajkot',
  'WH-733: legacy doc_type=invoice reads today customer GSTIN/address/city: ' || :'print733_old');
UPDATE public.invoice SET doc_type = 'tax_invoice' WHERE id = :'inv733_id'::uuid;

-- ===========================================================================
-- WH-751 (mig 308): staff held GRN drops p_rates; supervisor keeps; S29 size limit
-- ===========================================================================
-- Staff holds a newGrn carrying p_rates
SELECT pg_temp.ms_as(:'staff_claims'::jsonb, format(
  'SELECT public.hold_items(%L::jsonb, %L::uuid, %L)',
  jsonb_build_array(jsonb_build_object(
    'request_key', 'ms-staff-grn-rates', 'kind', 'newGrn', 'seq', 1, 'recorded_at', now() - interval '1 hour', 'customer_id', :'cust_a',
    'what', jsonb_build_object('document', 'newGrn', 'number', 'MS-SH1'),
    'refusal', jsonb_build_object('code', 'RATES_MANAGER_ONLY', 'reason', 'RATES_MANAGER_ONLY'),
    'body', jsonb_build_object('args', jsonb_build_object(
      'p_sender_name', 'MS Staff Sender', 'p_supervisor_id', :'admin_profile', 'p_supervisor_name', 'MS Admin',
      'p_gr_no', 'MS-SH1', 'p_date', '2026-05-04T10:00:00Z', 'p_customer_id', :'cust_a', 'p_customer_name', 'MS Customer A',
      'p_pricing_mode', 'ONE_TIME', 'p_issue_number', false, 'p_recorded_at', now() - interval '1 hour',
      'p_items', jsonb_build_array(jsonb_build_object('item_id', :'item_a', 'item_name', 'MS Cumin', 'packaging', 'Bag', 'qty', 10, 'weight', 20, 'rack', 'SH1', 'package_mark', 'S1')),
      'p_rates', jsonb_build_array(jsonb_build_object('scope', 'grn', 'item_id', :'item_a', 'weight_min', 0, 'weight_max', 100, 'unit_price', 99, 'labour_rate', 9, 'tax_percent', 0)))))),
  NULL::uuid, 'Staff Phone')) AS hold_staff \gset
SELECT pg_temp.ms_assert(:'hold_staff'::jsonb->>'success' = 'true', 'staff hold newGrn: ' || :'hold_staff');
SELECT id AS held_staff_id FROM public.held_items WHERE request_key = 'ms-staff-grn-rates' \gset

-- Supervisor holds a newGrn carrying p_rates
SELECT pg_temp.ms_as(:'sup_claims'::jsonb, format(
  'SELECT public.hold_items(%L::jsonb, %L::uuid, %L)',
  jsonb_build_array(jsonb_build_object(
    'request_key', 'ms-sup-grn-rates', 'kind', 'newGrn', 'seq', 1, 'recorded_at', now() - interval '1 hour', 'customer_id', :'cust_a',
    'what', jsonb_build_object('document', 'newGrn', 'number', 'MS-MH1'),
    'refusal', jsonb_build_object('code', 'OFFLINE_HOLD', 'reason', 'OFFLINE_HOLD'),
    'body', jsonb_build_object('args', jsonb_build_object(
      'p_sender_name', 'MS Sup Sender', 'p_supervisor_id', :'sup_profile', 'p_supervisor_name', 'MS Supervisor',
      'p_gr_no', 'MS-MH1', 'p_date', '2026-05-04T10:00:00Z', 'p_customer_id', :'cust_a', 'p_customer_name', 'MS Customer A',
      'p_pricing_mode', 'ONE_TIME', 'p_issue_number', false, 'p_recorded_at', now() - interval '1 hour',
      'p_items', jsonb_build_array(jsonb_build_object('item_id', :'item_a', 'item_name', 'MS Cumin', 'packaging', 'Bag', 'qty', 10, 'weight', 20, 'rack', 'MH1', 'package_mark', 'M1')),
      'p_rates', jsonb_build_array(jsonb_build_object('scope', 'grn', 'item_id', :'item_a', 'weight_min', 0, 'weight_max', 100, 'unit_price', 22, 'labour_rate', 4, 'tax_percent', 0)))))),
  NULL::uuid, 'Sup Phone')) AS hold_sup \gset
SELECT pg_temp.ms_assert(:'hold_sup'::jsonb->>'success' = 'true', 'supervisor hold newGrn: ' || :'hold_sup');
SELECT id AS held_sup_id FROM public.held_items WHERE request_key = 'ms-sup-grn-rates' \gset

-- get_held_item omits p_rates for staff item, keeps p_rates for supervisor item
SELECT pg_temp.ms_as(:'admin_claims'::jsonb, format('SELECT public.get_held_item(%L::uuid)', :'held_staff_id')) AS view_staff \gset
SELECT pg_temp.ms_as(:'admin_claims'::jsonb, format('SELECT public.get_held_item(%L::uuid)', :'held_sup_id')) AS view_sup \gset
SELECT pg_temp.ms_assert(
  (:'view_staff'::jsonb#>>'{body,args,p_rates}') IS NULL
  AND jsonb_array_length(:'view_sup'::jsonb#>'{body,args,p_rates}') = 1,
  'WH-751 S4: get_held_item omits p_rates for staff-recorded held GRN and keeps it for supervisor: staff=' || left(:'view_staff', 300) || ' sup=' || left(:'view_sup', 300));

-- Accept both as admin
SELECT pg_temp.ms_as(:'admin_claims'::jsonb, format('SELECT public.decide_held_item(%L::uuid, ''accept'', ''ms-acc-staff'', NULL, NULL)', :'held_staff_id')) AS acc_staff \gset
SELECT pg_temp.ms_as(:'admin_claims'::jsonb, format('SELECT public.decide_held_item(%L::uuid, ''accept'', ''ms-acc-sup'', NULL, NULL)', :'held_sup_id')) AS acc_sup \gset
SELECT pg_temp.ms_assert(:'acc_staff'::jsonb->>'success' = 'true', 'accept staff held GRN: ' || :'acc_staff');
SELECT pg_temp.ms_assert(:'acc_sup'::jsonb->>'success' = 'true', 'accept supervisor held GRN: ' || :'acc_sup');

SELECT id AS sh_grn_id FROM public.goodsreceived WHERE gr_no = 'MS-SH1' \gset
SELECT id AS mh_grn_id FROM public.goodsreceived WHERE gr_no = 'MS-MH1' \gset
SELECT pg_temp.ms_assert(
  (SELECT count(*) = 0 FROM public.grn_rates WHERE gr_id = :'sh_grn_id'::uuid)
  AND (SELECT count(*) = 1 FROM public.grn_rates WHERE gr_id = :'mh_grn_id'::uuid AND unit_price = 22)
  AND (SELECT count(*) = 1 FROM public.audit_log WHERE table_name = 'held_items' AND action = 'RATES_DROPPED' AND old_data->>'id' = :'held_staff_id')
  AND (SELECT count(*) = 0 FROM public.audit_log WHERE table_name = 'held_items' AND action = 'RATES_DROPPED' AND old_data->>'id' = :'held_sup_id'),
  'WH-751 S4: staff rates dropped with RATES_DROPPED audit; supervisor rates saved');

-- S29: oversized refusal + request_key pushes total > 65536 even when body + what < 65536
SELECT pg_temp.ms_as(:'staff_claims'::jsonb, format(
  'SELECT public.hold_items(%L::jsonb, %L::uuid, %L)',
  jsonb_build_array(jsonb_build_object(
    'request_key', repeat('k', 200), 'kind', 'newGrn', 'seq', 2, 'recorded_at', now(),
    'what', jsonb_build_object('document', 'newGrn', 'number', 'MS-BIG'),
    'refusal', jsonb_build_object('code', 'BIG', 'reason', repeat('x', 65500)),
    'body', jsonb_build_object('args', jsonb_build_object('p_gr_no', 'MS-BIG')))),
  NULL::uuid, 'Staff Phone')) AS hold_big \gset
SELECT pg_temp.ms_assert(
  (:'hold_big'::jsonb->>'success') = 'false'
  AND COALESCE(:'hold_big'::jsonb->>'reason', :'hold_big'::jsonb->>'code') = 'HELD_BODY_TOO_LARGE',
  'WH-751 S29: hold_items counts refusal + request_key toward 65536-byte HELD_BODY_TOO_LARGE limit: ' || :'hold_big');

-- ===========================================================================
-- WH-775 (mig 297): record_payment p_expected_customer_id
-- ===========================================================================
SELECT pg_temp.ms_assert(pg_temp.ms_as(:'admin_claims'::jsonb, 'SELECT public.set_record_payments(true)')->>'success' = 'true', 'enable record_payments');
-- Create an unpaid invoice on cust_a (inv775)
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.save_invoice(NULL::uuid,
  jsonb_build_object('inv_fin_year', 2026, 'inv_no', 77501, 'customer_id', :'cust_a', 'customer_name', 'MS Customer A',
    'inv_date', '2026-05-03T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', :'grn2', 'gr_no', 'MS-G2'),
  ARRAY(SELECT jsonb_build_object('disp_trl_id', dt.id, 'grn_item_id', dt.gr_trl_id, 'duration', 1, 'charge', 10, 'tax', 0, 'labour_rate', 2)
        FROM public.dispatch_trl dt WHERE dt.gr_id = :'grn2'::uuid)) AS inv775_res \gset
RESET ROLE;
SELECT pg_temp.ms_assert(:'inv775_res'::jsonb->>'success' = 'true', 'save invoice 77501: ' || :'inv775_res');
SELECT id AS inv775_id FROM public.invoice WHERE inv_no = 77501 AND inv_fin_year = 2026 \gset

-- Move unpaid invoice directly to cust_b
UPDATE public.invoice SET customer_id = :'cust_b'::uuid, customer_name = 'MS Secret Customer B' WHERE id = :'inv775_id'::uuid;

-- 1. Form still showed cust_a -> INVOICE_OTHER_CUSTOMER, no payment written, no cust_b name leaked
SELECT pg_temp.ms_as(:'admin_claims'::jsonb, format(
  'SELECT public.record_payment(%L::uuid, %L::date, 10, ''cash'', ''stale form'', ''ms-pay-mismatch'', %L::uuid)',
  :'inv775_id', warehouse_security.business_date(now()), :'cust_a')) AS pay_mismatch \gset
SELECT pg_temp.ms_assert(
  (:'pay_mismatch'::jsonb->>'success') = 'false'
  AND (:'pay_mismatch'::jsonb->>'reason') = 'INVOICE_OTHER_CUSTOMER'
  AND :'pay_mismatch' NOT LIKE '%MS Secret Customer B%'
  AND (SELECT count(*) = 0 FROM public.payments WHERE invoice_id = :'inv775_id'::uuid),
  'WH-775: mismatched p_expected_customer_id refuses with INVOICE_OTHER_CUSTOMER and leaks no customer B name: ' || :'pay_mismatch');

-- 2. Matching p_expected_customer_id (cust_b) succeeds with p_request_id='ms-pay-ok'
SELECT pg_temp.ms_as(:'admin_claims'::jsonb, format(
  'SELECT public.record_payment(%L::uuid, %L::date, 10, ''cash'', ''matching form'', ''ms-pay-ok'', %L::uuid)',
  :'inv775_id', warehouse_security.business_date(now()), :'cust_b')) AS pay_match \gset
SELECT pg_temp.ms_assert(:'pay_match'::jsonb->>'success' = 'true', 'WH-775: matching p_expected_customer_id succeeds: ' || :'pay_match');

-- 3. Idempotent retry with OLD p_expected_customer_id (cust_a) returns FIRST answer (success:true), NOT INVOICE_OTHER_CUSTOMER
SELECT pg_temp.ms_as(:'admin_claims'::jsonb, format(
  'SELECT public.record_payment(%L::uuid, %L::date, 10, ''cash'', ''matching form'', ''ms-pay-ok'', %L::uuid)',
  :'inv775_id', warehouse_security.business_date(now()), :'cust_a')) AS pay_retry \gset
SELECT pg_temp.ms_assert(
  (:'pay_retry'::jsonb->>'success') = 'true'
  AND (:'pay_retry'::jsonb->>'payment_id') = (:'pay_match'::jsonb->>'payment_id'),
  'WH-775: idempotent retry after customer mismatch returns first answer: ' || :'pay_retry');

-- 4. Older app omitting p_expected_customer_id (6-arg call) still succeeds
SELECT pg_temp.ms_as(:'admin_claims'::jsonb, format(
  'SELECT public.record_payment(%L::uuid, %L::date, 10, ''cash'', ''old app'', ''ms-pay-old'')',
  :'inv775_id', warehouse_security.business_date(now()))) AS pay_old \gset
SELECT pg_temp.ms_assert(:'pay_old'::jsonb->>'success' = 'true', 'WH-775: older app omitting p_expected_customer_id succeeds: ' || :'pay_old');

ROLLBACK;
