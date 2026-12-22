-- WH-745 (migration 312) & WH-746 (migration 313): accountant pack speed & contents.
--   mig 312 (L9, M3, M4):
--     1. warehouse_security.business_date(timestamptz): IST midnight boundaries (18:29:59.999999Z vs 18:30:00Z -> consecutive IST dates) and NULL -> NULL.
--     2. proconfig on business_date, invoice_label, financial_year has no search_path setting (inlinable).
--     3. get_accountant_pack: exact GST tax splits (cgst, sgst, igst, exempt, cancelled excluded, imported included).
--     4. Stock figures: lots with stock > 0, received in period, dispatched in period included; old 0-stock untouched lot excluded.
--   mig 313 (S10, W3):
--     5. deleted_earlier: earlier-month invoice deleted in period appears with original date/number/total/deleted_on.
--     6. Same-period deleted invoice is NOT in deleted_earlier.
--     7. Invoice moved into period, cancelled, then deleted restores pre-move original date/number.
--     8. Deleted number reused by a live invoice sets number_used_again = true.
--     9. Period with ONLY a deleted_earlier entry succeeds (not NOTHING_IN_PERIOD).
--    10. missing_numbers: single gap -> text string, gap >= 2 -> {first, last, count}, huge jump (1 -> 50000001) returns {count: 49999999} fast.
-- Fictional data. Runs only in migrations.sh's disposable database with gst_details.sql applied and free GRN/dispatch numbering. Rolled back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.ap745_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF NOT COALESCE(ok, false) THEN
    RAISE EXCEPTION 'wh745_746_accountant_pack: %', label;
  END IF;
END $$;

CREATE FUNCTION pg_temp.ap745_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.ap745_assert(c->>'success' = 'true', 'challenge prepared for ' || phone || ': ' || COALESCE(c::text, 'NULL'));
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.ap745_assert(l#>>'{data,action}' = 'login', 'login for ' || phone || ': ' || COALESCE(l::text, 'NULL'));
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p
    JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
   WHERE p.mobile = warehouse_security.normalize_phone(phone)
   ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
END $$;

CREATE FUNCTION pg_temp.ap745_as(claims jsonb, statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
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

CREATE FUNCTION pg_temp.ap745_pack(claims jsonb, p_from text, p_to text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.ap745_as(claims, format('SELECT public.get_accountant_pack(%L::date, %L::date)', p_from, p_to))
$$;

CREATE FUNCTION pg_temp.ap745_doc(pack jsonb, num text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT d FROM jsonb_array_elements(pack#>'{data,documents}') d WHERE d->>'number' = num LIMIT 1
$$;

CREATE FUNCTION pg_temp.ap745_row(pack jsonb, num text, k text, ex boolean DEFAULT false) RETURNS jsonb LANGUAGE sql AS $$
  SELECT r FROM jsonb_array_elements(pg_temp.ap745_doc(pack, num)->'rows') r
   WHERE r->>'kind' = k AND (r->>'exempt')::boolean = ex LIMIT 1
$$;

-- ===== 1. WH-745 L9: business_date IST midnight boundaries & NULL + proconfig =====
SELECT pg_temp.ap745_assert(
  warehouse_security.business_date('2026-05-14T18:29:59.999999Z'::timestamptz) = '2026-05-14'::date,
  'business_date 18:29:59.999999Z -> 2026-05-14 IST, got ' || COALESCE(warehouse_security.business_date('2026-05-14T18:29:59.999999Z'::timestamptz)::text, 'NULL'));
SELECT pg_temp.ap745_assert(
  warehouse_security.business_date('2026-05-14T18:30:00Z'::timestamptz) = '2026-05-15'::date,
  'business_date 18:30:00Z -> 2026-05-15 IST, got ' || COALESCE(warehouse_security.business_date('2026-05-14T18:30:00Z'::timestamptz)::text, 'NULL'));
SELECT pg_temp.ap745_assert(
  warehouse_security.business_date(NULL::timestamptz) IS NULL,
  'business_date NULL -> NULL');
SELECT pg_temp.ap745_assert(
  (SELECT bool_and(p.proconfig IS NULL) AND count(*) = 3
     FROM pg_proc p
    WHERE p.oid IN (
      'warehouse_security.business_date(timestamptz)'::regprocedure,
      'warehouse_security.invoice_label(text,bigint)'::regprocedure,
      'warehouse_security.financial_year(date)'::regprocedure)),
  'business_date, invoice_label, financial_year must have no SET search_path (proconfig IS NULL)');

-- ===== Fixture setup =====
INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'), ('demo_auth_enabled', 'false')
  ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
  msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST';

SELECT warehouse_security.bootstrap_first_admin('9874500001', 'AP745 Admin') AS admin_user \gset
SELECT id AS admin_profile FROM public.user_profiles WHERE auth_user_id = :'admin_user'::uuid \gset
SELECT pg_temp.ap745_login('9874500001') AS admin_claims \gset
SELECT set_config('ap745.admin_claims', :'admin_claims', true) AS _ \gset

INSERT INTO public.customers(name, mobile, gst, state) VALUES ('AP745 Intra Co', '9874500011', '24BBBBB7451B1Z3', 'Gujarat') RETURNING id AS cust_intra \gset
INSERT INTO public.customers(name, mobile, gst, state) VALUES ('AP745 Inter Co', '9874500012', '27CCCCC7452C1Z1', 'Maharashtra') RETURNING id AS cust_inter \gset
INSERT INTO public.items(name, packaging) VALUES ('AP745 Grain', 'Bag') RETURNING id AS item_id \gset

CREATE FUNCTION pg_temp.ap745_grn(p_no text, p_date text, p_cust uuid, p_name text, p_qty int, p_weight int) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE r jsonb; v_id uuid;
BEGIN
  PERFORM set_config('request.jwt.claims', current_setting('ap745.admin_claims'), true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  r := public.save_grn(
    p_sender_name => 'AP745 Sender',
    p_supervisor_id => (SELECT id FROM public.user_profiles WHERE mobile = '919874500001'),
    p_supervisor_name => 'AP745 Admin',
    p_gr_no => p_no,
    p_date => (p_date || 'T12:00:00Z')::timestamptz,
    p_customer_id => p_cust,
    p_customer_name => p_name,
    p_pricing_mode => 'MONTHLY',
    p_idempotency_key => 'ap745-grn-' || p_no,
    p_items => jsonb_build_array(jsonb_build_object(
      'item_id', (SELECT id FROM public.items WHERE name = 'AP745 Grain'),
      'item_name', 'AP745 Grain', 'packaging', 'Bag', 'qty', p_qty, 'weight', p_weight, 'rack', 'AP' || p_no)));
  EXECUTE 'RESET ROLE';
  IF r->>'success' <> 'true' THEN RAISE EXCEPTION 'save_grn % failed: %', p_no, r; END IF;
  SELECT id INTO v_id FROM public.goodsreceived WHERE gr_no = p_no;
  RETURN v_id;
END $$;

CREATE FUNCTION pg_temp.ap745_disp(p_no text, p_date text, p_gr uuid, p_cust uuid, p_name text, p_qty int) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE r jsonb; v_id uuid;
BEGIN
  PERFORM set_config('request.jwt.claims', current_setting('ap745.admin_claims'), true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  r := public.create_dispatch_with_stock_check(
    jsonb_build_object('customer_id', p_cust, 'customer_name', p_name,
      'supervisor_id', (SELECT id FROM public.user_profiles WHERE mobile = '919874500001'),
      'supervisor_name', 'AP745 Admin', 'disp_date', p_date, 'disp_no', p_no),
    ARRAY[jsonb_build_object('gr_trl_id', (SELECT t.id FROM public.goodsreceived_trl t WHERE t.gr_id = p_gr), 'disp_qty', p_qty)],
    0, 'ap745-disp-' || p_no);
  EXECUTE 'RESET ROLE';
  IF r->>'success' <> 'true' THEN RAISE EXCEPTION 'dispatch % failed: %', p_no, r; END IF;
  SELECT t.id INTO v_id FROM public.dispatch_trl t JOIN public.dispatch d ON d.id = t.disp_id WHERE d.disp_no = p_no;
  RETURN v_id;
END $$;

CREATE FUNCTION pg_temp.ap745_inv(h jsonb, l jsonb) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE v_id uuid := (h->>'id')::uuid;
BEGIN
  PERFORM set_config('session_replication_role', 'replica', true);
  INSERT INTO public.invoice(id, inv_fin_year, inv_no, inv_prefix, gr_id, gr_no, customer_id, customer_name, inv_date, pricing_mode,
      labour, tax_amount, total, discount, doc_type, linked_invoice_id, gst_supplier_gstin, gst_sac_storage, gst_sac_labour,
      gst_customer_gstin, gst_customer_state, gst_place_of_supply, gst_tax_head, cgst_amount, sgst_amount, igst_amount,
      import_batch_id, cancelled_at, cancelled_by, cancel_reason)
  VALUES (v_id, COALESCE((h->>'fy')::int, 2026), (h->>'no')::bigint, COALESCE(h->>'prefix', 'AP/'),
      (h->>'gr_id')::uuid, h->>'gr_no', (h->>'cust')::uuid, h->>'cust_name', (h->>'date')::timestamptz,
      COALESCE(h->>'pricing', 'MONTHLY'), COALESCE((h->>'labour')::numeric, 0), COALESCE((h->>'tax')::numeric, 0),
      (h->>'total')::numeric, COALESCE((h->>'discount')::numeric, 0), COALESCE(h->>'doc_type', 'invoice'),
      (h->>'linked')::uuid, h->>'gstin',
      CASE WHEN h->>'doc_type' IS NULL THEN NULL ELSE '996721' END,
      CASE WHEN h->>'doc_type' IS NULL THEN NULL ELSE '996719' END,
      h->>'cgstin', h->>'state', h->>'pos', h->>'head',
      (h->>'cgst')::numeric, (h->>'sgst')::numeric, (h->>'igst')::numeric,
      (h->>'batch')::uuid, (h->>'cancelled_at')::timestamptz,
      CASE WHEN h->>'cancelled_at' IS NOT NULL THEN (SELECT id FROM public.user_profiles LIMIT 1) END,
      CASE WHEN h->>'cancelled_at' IS NOT NULL THEN 'test cancel' END);
  INSERT INTO public.invoice_trl(invoice_id, disp_trl_id, duration, no_of_days, labour_rate, charge, tax, gst_treatment,
      taxable_value, line_tax, cgst_amount, sgst_amount, igst_amount, issued_storage_amount)
  VALUES (v_id, (l->>'disp')::uuid, 1, 30, COALESCE((l->>'labour_rate')::numeric, 0), (l->>'charge')::numeric,
      COALESCE((l->>'tax_pct')::numeric, 0), l->>'treatment', (l->>'taxable')::numeric, (l->>'line_tax')::numeric,
      (l->>'cgst')::numeric, (l->>'sgst')::numeric, (l->>'igst')::numeric, (l->>'issued_storage')::numeric);
  PERFORM set_config('session_replication_role', 'origin', true);
  RETURN v_id;
END $$;

-- Stock lots (testing May 2026 period):
--   AP-OLD0: received 2026-04-05 (10 bags), dispatched completely 2026-04-10 (10 bags) -> stock=0, untouched in May -> MUST BE EXCLUDED.
--   AP-CARRY: received 2026-04-12 (100 bags), dispatched 2026-04-15 (20 bags) -> start=80, dispatched 10 in May -> end=70.
--   AP-RECV: received 2026-05-05 (40 bags), dispatched 2026-05-12 (40 bags) -> stock=0 now, received/sent in May -> MUST BE INCLUDED.
--   AP-STILL: received 2026-05-08 (25 bags), no dispatch -> stock=25, received in May -> MUST BE INCLUDED.
SELECT pg_temp.ap745_grn('AP-OLD0',  '2026-04-05', :'cust_intra'::uuid, 'AP745 Intra Co', 10, 50) AS g_old0 \gset
SELECT pg_temp.ap745_grn('AP-CARRY', '2026-04-12', :'cust_intra'::uuid, 'AP745 Intra Co', 100, 50) AS g_carry \gset
SELECT pg_temp.ap745_grn('AP-RECV',  '2026-05-05', :'cust_inter'::uuid, 'AP745 Inter Co', 40, 25) AS g_recv \gset
SELECT pg_temp.ap745_grn('AP-STILL', '2026-05-08', :'cust_intra'::uuid, 'AP745 Intra Co', 25, 20) AS g_still \gset

SELECT pg_temp.ap745_disp('AP-DOLD',  '2026-04-10', :'g_old0'::uuid,  :'cust_intra'::uuid, 'AP745 Intra Co', 10) AS dq_old0 \gset
SELECT pg_temp.ap745_disp('AP-DC1',   '2026-04-15', :'g_carry'::uuid, :'cust_intra'::uuid, 'AP745 Intra Co', 20) AS dq_c1 \gset
SELECT pg_temp.ap745_disp('AP-DC2',   '2026-05-10', :'g_carry'::uuid, :'cust_intra'::uuid, 'AP745 Intra Co', 10) AS dq_c2 \gset
SELECT pg_temp.ap745_disp('AP-DR1',   '2026-05-12', :'g_recv'::uuid,  :'cust_inter'::uuid, 'AP745 Inter Co', 40) AS dq_r1 \gset
-- Extra dispatches for individual invoices in May 2026
SELECT pg_temp.ap745_disp('AP-DI1',   '2026-05-14', :'g_carry'::uuid, :'cust_intra'::uuid, 'AP745 Intra Co', 5) AS dq_i1 \gset
SELECT pg_temp.ap745_disp('AP-DI2',   '2026-05-15', :'g_carry'::uuid, :'cust_intra'::uuid, 'AP745 Intra Co', 5) AS dq_i2 \gset
SELECT pg_temp.ap745_disp('AP-DI3',   '2026-05-16', :'g_carry'::uuid, :'cust_intra'::uuid, 'AP745 Intra Co', 5) AS dq_i3 \gset
SELECT pg_temp.ap745_disp('AP-DI4',   '2026-05-17', :'g_carry'::uuid, :'cust_intra'::uuid, 'AP745 Intra Co', 5) AS dq_i4 \gset
SELECT pg_temp.ap745_disp('AP-DI5',   '2026-05-18', :'g_carry'::uuid, :'cust_intra'::uuid, 'AP745 Intra Co', 5) AS dq_i5 \gset

INSERT INTO warehouse_security.import_batches(applied_at) VALUES (now()) RETURNING id AS batch_id \gset

-- May 2026 invoices:
--   AP/1: intra-state tax invoice (storage 187.50, labour 30.00 -> taxable 217.50, CGST 5.50, SGST 5.50, total 228.50)
--   AP/2: inter-state tax invoice (storage 460.00, labour 40.00 -> taxable 500.00, IGST 90.00, total 590.00)
--   AP/3: bill of supply (exempt_agri 200.00, tax 0, total 200.00)
--   AP/4: cancelled tax invoice in May (must be marked cancelled; tax excluded from live totals)
--   AP/5: imported tax invoice (batch_id set, storage 400.00, labour 50.00, CGST 11.25, SGST 11.25, total 472.50)
SELECT pg_temp.ap745_inv(jsonb_build_object('id', gen_random_uuid(), 'no', 1, 'date', '2026-05-15T12:00:00+05:30',
  'gr_id', :'g_carry', 'gr_no', 'AP-CARRY', 'cust', :'cust_intra', 'cust_name', 'AP745 Intra Co',
  'doc_type', 'tax_invoice', 'labour', 30.00, 'tax', 11.00, 'total', 228.50, 'gstin', '24AAAAA0000A1Z5',
  'cgstin', '24BBBBB7451B1Z3', 'state', '24', 'pos', '24', 'head', 'cgst_sgst', 'cgst', 5.50, 'sgst', 5.50),
  jsonb_build_object('disp', :'dq_c2', 'labour_rate', 3.00, 'charge', 187.50, 'tax_pct', 5,
  'treatment', 'taxable', 'taxable', 217.50, 'line_tax', 11.00, 'cgst', 5.50, 'sgst', 5.50)) AS inv_1 \gset

SELECT pg_temp.ap745_inv(jsonb_build_object('id', gen_random_uuid(), 'no', 2, 'date', '2026-05-16T12:00:00+05:30',
  'gr_id', :'g_recv', 'gr_no', 'AP-RECV', 'cust', :'cust_inter', 'cust_name', 'AP745 Inter Co',
  'doc_type', 'tax_invoice', 'labour', 40.00, 'tax', 90.00, 'total', 590.00, 'gstin', '24AAAAA0000A1Z5',
  'cgstin', '27CCCCC7452C1Z1', 'state', '27', 'pos', '27', 'head', 'igst', 'igst', 90.00),
  jsonb_build_object('disp', :'dq_r1', 'labour_rate', 1.00, 'charge', 460.00, 'tax_pct', 18,
  'treatment', 'taxable', 'taxable', 500.00, 'line_tax', 90.00, 'igst', 90.00)) AS inv_2 \gset

SELECT pg_temp.ap745_inv(jsonb_build_object('id', gen_random_uuid(), 'no', 3, 'date', '2026-05-17T12:00:00+05:30',
  'gr_id', :'g_carry', 'gr_no', 'AP-CARRY', 'cust', :'cust_intra', 'cust_name', 'AP745 Intra Co',
  'doc_type', 'bill_of_supply', 'pricing', 'ONE_TIME', 'labour', 0.00, 'tax', 0.00, 'total', 200.00,
  'gstin', '24AAAAA0000A1Z5', 'cgstin', '24BBBBB7451B1Z3', 'state', '24', 'pos', '24'),
  jsonb_build_object('disp', :'dq_i1', 'labour_rate', 0.00, 'charge', 200.00, 'tax_pct', 0,
  'treatment', 'exempt_agri', 'taxable', 200.00, 'line_tax', 0.00)) AS inv_3 \gset

SELECT pg_temp.ap745_inv(jsonb_build_object('id', gen_random_uuid(), 'no', 4, 'date', '2026-05-18T12:00:00+05:30',
  'gr_id', :'g_carry', 'gr_no', 'AP-CARRY', 'cust', :'cust_intra', 'cust_name', 'AP745 Intra Co',
  'doc_type', 'tax_invoice', 'labour', 0.00, 'tax', 50.00, 'total', 1050.00, 'gstin', '24AAAAA0000A1Z5',
  'cgstin', '24BBBBB7451B1Z3', 'state', '24', 'pos', '24', 'head', 'cgst_sgst', 'cgst', 25.00, 'sgst', 25.00,
  'cancelled_at', '2026-05-19T10:00:00+05:30'),
  jsonb_build_object('disp', :'dq_i2', 'labour_rate', 0.00, 'charge', 1000.00, 'tax_pct', 5,
  'treatment', 'taxable', 'taxable', 1000.00, 'line_tax', 50.00, 'cgst', 25.00, 'sgst', 25.00)) AS inv_4 \gset

SELECT pg_temp.ap745_inv(jsonb_build_object('id', gen_random_uuid(), 'no', 5, 'date', '2026-05-20T12:00:00+05:30',
  'gr_id', :'g_carry', 'gr_no', 'AP-CARRY', 'cust', :'cust_intra', 'cust_name', 'AP745 Intra Co',
  'doc_type', 'tax_invoice', 'labour', 50.00, 'tax', 22.50, 'total', 472.50, 'gstin', '24AAAAA0000A1Z5',
  'cgstin', '24BBBBB7451B1Z3', 'state', '24', 'pos', '24', 'head', 'cgst_sgst', 'cgst', 11.25, 'sgst', 11.25,
  'batch', :'batch_id'),
  jsonb_build_object('disp', :'dq_i3', 'labour_rate', 10.00, 'charge', 400.00, 'tax_pct', 5,
  'treatment', 'taxable', 'taxable', 450.00, 'line_tax', 22.50, 'cgst', 11.25, 'sgst', 11.25, 'issued_storage', 400.00)) AS inv_5 \gset

-- ===== 2. WH-745 M3 & M4: GST splits, cancelled excluded, imported included, stock figures =====
SELECT pg_temp.ap745_pack(:'admin_claims'::jsonb, '2026-05-01', '2026-05-31') AS pack_may \gset
SELECT pg_temp.ap745_assert(:'pack_may'::jsonb->>'success' = 'true', 'pack May 2026: ' || left(:'pack_may', 500));

-- Verify intra-state split (storage 187.50 + labour 30.00 -> 4.74/4.74 + 0.76/0.76 = 5.50/5.50)
SELECT pg_temp.ap745_assert(
  (pg_temp.ap745_row(:'pack_may'::jsonb, 'AP/1', 'storage')->>'cgst')::numeric = 4.74
  AND (pg_temp.ap745_row(:'pack_may'::jsonb, 'AP/1', 'storage')->>'sgst')::numeric = 4.74
  AND (pg_temp.ap745_row(:'pack_may'::jsonb, 'AP/1', 'labour')->>'cgst')::numeric = 0.76
  AND (pg_temp.ap745_row(:'pack_may'::jsonb, 'AP/1', 'labour')->>'sgst')::numeric = 0.76
  AND (pg_temp.ap745_row(:'pack_may'::jsonb, 'AP/1', 'storage')->>'igst') IS NULL,
  'AP/1 CGST/SGST split mismatch: ' || COALESCE(pg_temp.ap745_doc(:'pack_may'::jsonb, 'AP/1')::text, 'NULL'));

-- Verify inter-state IGST split (90.00 total IGST across storage & labour, cgst/sgst = 0)
SELECT pg_temp.ap745_assert(
  (SELECT COALESCE(sum((r->>'igst')::numeric), 0) = 90.00
      AND COALESCE(sum((r->>'cgst')::numeric), 0) = 0
      AND COALESCE(sum((r->>'sgst')::numeric), 0) = 0
     FROM jsonb_array_elements(pg_temp.ap745_doc(:'pack_may'::jsonb, 'AP/2')->'rows') r),
  'AP/2 IGST split mismatch: ' || COALESCE(pg_temp.ap745_doc(:'pack_may'::jsonb, 'AP/2')::text, 'NULL'));

-- Verify exempt bill of supply
SELECT pg_temp.ap745_assert(
  (pg_temp.ap745_row(:'pack_may'::jsonb, 'AP/3', 'storage', true)->>'exempt_value')::numeric = 200.00
  AND (pg_temp.ap745_row(:'pack_may'::jsonb, 'AP/3', 'storage', true)->>'taxable_value')::numeric = 0
  AND (pg_temp.ap745_row(:'pack_may'::jsonb, 'AP/3', 'storage', true)->>'tax')::numeric = 0,
  'AP/3 exempt row mismatch: ' || COALESCE(pg_temp.ap745_doc(:'pack_may'::jsonb, 'AP/3')::text, 'NULL'));

-- Verify imported invoice included and flagged
SELECT pg_temp.ap745_assert(
  (pg_temp.ap745_doc(:'pack_may'::jsonb, 'AP/5')->>'imported')::boolean = true
  AND (SELECT COALESCE(sum((r->>'cgst')::numeric), 0) = 11.25
          AND COALESCE(sum((r->>'sgst')::numeric), 0) = 11.25
         FROM jsonb_array_elements(pg_temp.ap745_doc(:'pack_may'::jsonb, 'AP/5')->'rows') r),
  'AP/5 imported invoice mismatch: ' || COALESCE(pg_temp.ap745_doc(:'pack_may'::jsonb, 'AP/5')::text, 'NULL'));

-- Verify live tax totals exclude cancelled AP/4 (cgst = 5.50 + 11.25 = 16.75, sgst = 16.75, igst = 90.00)
SELECT pg_temp.ap745_assert(
  (pg_temp.ap745_doc(:'pack_may'::jsonb, 'AP/4')->>'status') = 'cancelled'
  AND (SELECT COALESCE(sum((r->>'cgst')::numeric), 0) = 16.75
          AND COALESCE(sum((r->>'sgst')::numeric), 0) = 16.75
          AND COALESCE(sum((r->>'igst')::numeric), 0) = 90.00
         FROM jsonb_array_elements(:'pack_may'::jsonb#>'{data,documents}') d
         CROSS JOIN LATERAL jsonb_array_elements(d->'rows') r
        WHERE d->>'status' = 'live'),
  'live GST totals must exclude cancelled AP/4: ' || (:'pack_may'::jsonb#>'{data,documents}')::text);

-- Stock checks: AP-OLD0 excluded; AP-CARRY, AP-RECV, AP-STILL exact
SELECT pg_temp.ap745_assert(
  NOT EXISTS (SELECT 1 FROM jsonb_array_elements(:'pack_may'::jsonb#>'{data,stock}') s WHERE s->>'gr_no' = 'AP-OLD0'),
  'AP-OLD0 (0 stock, untouched in May) must be excluded from stock: ' || (:'pack_may'::jsonb#>'{data,stock}')::text);
SELECT pg_temp.ap745_assert(
  EXISTS (SELECT 1 FROM jsonb_array_elements(:'pack_may'::jsonb#>'{data,stock}') s
           WHERE s->>'gr_no' = 'AP-CARRY' AND (s->>'start_bags')::int = 80 AND (s->>'received_bags')::int = 0
             AND (s->>'sent_bags')::int = 35 AND (s->>'end_bags')::int = 45),
  'AP-CARRY stock mismatch: ' || (:'pack_may'::jsonb#>'{data,stock}')::text);
SELECT pg_temp.ap745_assert(
  EXISTS (SELECT 1 FROM jsonb_array_elements(:'pack_may'::jsonb#>'{data,stock}') s
           WHERE s->>'gr_no' = 'AP-RECV' AND (s->>'start_bags')::int = 0 AND (s->>'received_bags')::int = 40
             AND (s->>'sent_bags')::int = 40 AND (s->>'end_bags')::int = 0),
  'AP-RECV (0 stock now, active in May) mismatch: ' || (:'pack_may'::jsonb#>'{data,stock}')::text);
SELECT pg_temp.ap745_assert(
  EXISTS (SELECT 1 FROM jsonb_array_elements(:'pack_may'::jsonb#>'{data,stock}') s
           WHERE s->>'gr_no' = 'AP-STILL' AND (s->>'start_bags')::int = 0 AND (s->>'received_bags')::int = 25
             AND (s->>'sent_bags')::int = 0 AND (s->>'end_bags')::int = 25),
  'AP-STILL stock mismatch: ' || (:'pack_may'::jsonb#>'{data,stock}')::text);

-- ===== 3. WH-746 S10: deleted_earlier =====
-- Test period: June 2026 (2026-06-01 to 2026-06-30).
-- Scenario A: Invoice dated May 2026 deleted in June 2026 -> appears in deleted_earlier (number_used_again = false).
-- Scenario B: Invoice dated June 2026 deleted in June 2026 -> NOT in deleted_earlier.
-- Scenario C: Invoice dated April 2026 (AP/88), moved to June 2026, cancelled, then deleted in June 2026 -> restores April date/number!
-- Scenario D: Invoice dated May 2026 (AP/5, reused by live AP/5 above) deleted in June 2026 -> number_used_again = true!
SELECT gen_random_uuid() AS del_a_id \gset
SELECT gen_random_uuid() AS del_b_id \gset
SELECT gen_random_uuid() AS del_c_id \gset
SELECT gen_random_uuid() AS del_d_id \gset

INSERT INTO public.audit_log(table_name, action, created_at, old_data) VALUES
  -- Scenario A: earlier-month (May 2026) invoice deleted in June 2026
  ('invoice', 'DELETE', '2026-06-10T10:00:00+05:30', jsonb_build_object(
    'id', :'del_a_id', 'inv_date', '2026-05-10T12:00:00+05:30', 'inv_prefix', 'AP/', 'inv_no', 77,
    'inv_fin_year', 2026, 'customer_id', :'cust_intra', 'customer_name', 'AP745 Intra Co',
    'total', 350.00, 'deleted_at', NULL)),
  -- Scenario B: same-period (June 2026) invoice deleted in June 2026 -> must NOT appear
  ('invoice', 'DELETE', '2026-06-12T10:00:00+05:30', jsonb_build_object(
    'id', :'del_b_id', 'inv_date', '2026-06-05T12:00:00+05:30', 'inv_prefix', 'AP/', 'inv_no', 78,
    'inv_fin_year', 2026, 'customer_id', :'cust_intra', 'customer_name', 'AP745 Intra Co',
    'total', 125.00, 'deleted_at', NULL)),
  -- Scenario C: moved from April 2026 (AP/88) into June 2026 (AP/880), cancelled, then deleted in June 2026
  ('invoice', 'UPDATE', '2026-06-08T10:00:00+05:30', jsonb_build_object(
    'id', :'del_c_id', 'inv_date', '2026-04-20T12:00:00+05:30', 'inv_prefix', 'OLD/', 'inv_no', 88,
    'inv_fin_year', 2026, 'customer_id', :'cust_inter', 'customer_name', 'AP745 Inter Co',
    'total', 999.00, 'deleted_at', NULL)),
  ('invoice', 'DELETE', '2026-06-14T10:00:00+05:30', jsonb_build_object(
    'id', :'del_c_id', 'inv_date', '2026-06-08T12:00:00+05:30', 'inv_prefix', 'AP/', 'inv_no', 880,
    'inv_fin_year', 2026, 'customer_id', :'cust_inter', 'customer_name', 'AP745 Inter Co',
    'total', 999.00, 'cancelled_at', '2026-06-09T10:00:00+05:30', 'deleted_at', NULL)),
  -- Scenario D: earlier-month (May 2026) invoice whose number AP/5 is reused by live invoice AP/5
  ('invoice', 'DELETE', '2026-06-15T10:00:00+05:30', jsonb_build_object(
    'id', :'del_d_id', 'inv_date', '2026-05-02T12:00:00+05:30', 'inv_prefix', 'AP/', 'inv_no', 5,
    'inv_fin_year', 2026, 'customer_id', :'cust_intra', 'customer_name', 'AP745 Intra Co',
    'total', 500.00, 'deleted_at', NULL));

-- June 2026 has NO live invoices and NO cancellations, ONLY deleted_earlier entries -> must SUCCEED (not NOTHING_IN_PERIOD)!
SELECT pg_temp.ap745_pack(:'admin_claims'::jsonb, '2026-06-01', '2026-06-30') AS pack_jun \gset
SELECT pg_temp.ap745_assert(:'pack_jun'::jsonb->>'success' = 'true',
  'June 2026 with only deleted_earlier must succeed (not NOTHING_IN_PERIOD): ' || left(:'pack_jun', 400));

SELECT pg_temp.ap745_assert(
  jsonb_array_length(:'pack_jun'::jsonb#>'{data,deleted_earlier}') = 3,
  'June 2026 must have exactly 3 deleted_earlier entries (A, C, D; not B): ' || (:'pack_jun'::jsonb#>'{data,deleted_earlier}')::text);

SELECT pg_temp.ap745_assert(
  EXISTS (SELECT 1 FROM jsonb_array_elements(:'pack_jun'::jsonb#>'{data,deleted_earlier}') e
           WHERE e->>'number' = 'AP/77' AND e->>'date' = '2026-05-10' AND (e->>'total')::numeric = 350.00
             AND e->>'deleted_on' = '2026-06-10' AND (e->>'number_used_again')::boolean = false),
  'Scenario A (AP/77) mismatch: ' || (:'pack_jun'::jsonb#>'{data,deleted_earlier}')::text);

SELECT pg_temp.ap745_assert(
  NOT EXISTS (SELECT 1 FROM jsonb_array_elements(:'pack_jun'::jsonb#>'{data,deleted_earlier}') e
               WHERE e->>'number' = 'AP/78'),
  'Scenario B (same-period AP/78) must NOT be in deleted_earlier: ' || (:'pack_jun'::jsonb#>'{data,deleted_earlier}')::text);

SELECT pg_temp.ap745_assert(
  EXISTS (SELECT 1 FROM jsonb_array_elements(:'pack_jun'::jsonb#>'{data,deleted_earlier}') e
           WHERE e->>'number' = 'OLD/88' AND e->>'date' = '2026-04-20' AND (e->>'total')::numeric = 999.00
             AND e->>'deleted_on' = '2026-06-14' AND (e->>'number_used_again')::boolean = false),
  'Scenario C (moved->cancelled->deleted restores OLD/88, 2026-04-20) mismatch: ' || (:'pack_jun'::jsonb#>'{data,deleted_earlier}')::text);

SELECT pg_temp.ap745_assert(
  EXISTS (SELECT 1 FROM jsonb_array_elements(:'pack_jun'::jsonb#>'{data,deleted_earlier}') e
           WHERE e->>'number' = 'AP/5' AND e->>'date' = '2026-05-02' AND (e->>'total')::numeric = 500.00
             AND e->>'deleted_on' = '2026-06-15' AND (e->>'number_used_again')::boolean = true),
  'Scenario D (reused number AP/5 -> number_used_again=true) mismatch: ' || (:'pack_jun'::jsonb#>'{data,deleted_earlier}')::text);

-- ===== 4. WH-746 W3: missing_numbers (single gap string + range object + huge jump fast) =====
-- July 2026 (FY 2026, non-colliding numbers) invoices with prefix GAP/: 101, 103 (single gap "GAP/102"), 107 (range 104..106 count 3), 50000101 (huge jump 108..50000100 count 49999993)
SELECT pg_temp.ap745_inv(jsonb_build_object('id', gen_random_uuid(), 'fy', 2026, 'prefix', 'GAP/', 'no', 101, 'date', '2026-07-05T12:00:00+05:30',
  'gr_id', :'g_carry', 'gr_no', 'AP-CARRY', 'cust', :'cust_intra', 'cust_name', 'AP745 Intra Co',
  'doc_type', 'bill_of_supply', 'pricing', 'ONE_TIME', 'total', 100.00, 'gstin', '24AAAAA0000A1Z5',
  'cgstin', '24BBBBB7451B1Z3', 'state', '24', 'pos', '24'),
  jsonb_build_object('disp', :'dq_i4', 'charge', 100.00, 'treatment', 'exempt_agri', 'taxable', 100.00, 'line_tax', 0)) AS inv_g1 \gset
SELECT pg_temp.ap745_inv(jsonb_build_object('id', gen_random_uuid(), 'fy', 2026, 'prefix', 'GAP/', 'no', 103, 'date', '2026-07-06T12:00:00+05:30',
  'gr_id', :'g_carry', 'gr_no', 'AP-CARRY', 'cust', :'cust_intra', 'cust_name', 'AP745 Intra Co',
  'doc_type', 'bill_of_supply', 'pricing', 'ONE_TIME', 'total', 100.00, 'gstin', '24AAAAA0000A1Z5',
  'cgstin', '24BBBBB7451B1Z3', 'state', '24', 'pos', '24'),
  jsonb_build_object('disp', :'dq_i5', 'charge', 100.00, 'treatment', 'exempt_agri', 'taxable', 100.00, 'line_tax', 0)) AS inv_g3 \gset
SELECT pg_temp.ap745_disp('AP-DG7',  '2026-07-07', :'g_carry'::uuid, :'cust_intra'::uuid, 'AP745 Intra Co', 1) AS dq_g7 \gset
SELECT pg_temp.ap745_disp('AP-DG50', '2026-07-08', :'g_carry'::uuid, :'cust_intra'::uuid, 'AP745 Intra Co', 1) AS dq_g50 \gset
SELECT pg_temp.ap745_inv(jsonb_build_object('id', gen_random_uuid(), 'fy', 2026, 'prefix', 'GAP/', 'no', 107, 'date', '2026-07-07T12:00:00+05:30',
  'gr_id', :'g_carry', 'gr_no', 'AP-CARRY', 'cust', :'cust_intra', 'cust_name', 'AP745 Intra Co',
  'doc_type', 'bill_of_supply', 'pricing', 'ONE_TIME', 'total', 100.00, 'gstin', '24AAAAA0000A1Z5',
  'cgstin', '24BBBBB7451B1Z3', 'state', '24', 'pos', '24'),
  jsonb_build_object('disp', :'dq_g7', 'charge', 100.00, 'treatment', 'exempt_agri', 'taxable', 100.00, 'line_tax', 0)) AS inv_g7 \gset
SELECT pg_temp.ap745_inv(jsonb_build_object('id', gen_random_uuid(), 'fy', 2026, 'prefix', 'GAP/', 'no', 50000101, 'date', '2026-07-08T12:00:00+05:30',
  'gr_id', :'g_carry', 'gr_no', 'AP-CARRY', 'cust', :'cust_intra', 'cust_name', 'AP745 Intra Co',
  'doc_type', 'bill_of_supply', 'pricing', 'ONE_TIME', 'total', 100.00, 'gstin', '24AAAAA0000A1Z5',
  'cgstin', '24BBBBB7451B1Z3', 'state', '24', 'pos', '24'),
  jsonb_build_object('disp', :'dq_g50', 'charge', 100.00, 'treatment', 'exempt_agri', 'taxable', 100.00, 'line_tax', 0)) AS inv_g50 \gset

SELECT pg_temp.ap745_pack(:'admin_claims'::jsonb, '2026-07-01', '2026-07-31') AS pack_jul \gset
SELECT pg_temp.ap745_assert(:'pack_jul'::jsonb->>'success' = 'true', 'pack July 2026: ' || left(:'pack_jul', 400));
SELECT pg_temp.ap745_assert(
  :'pack_jul'::jsonb#>'{data,missing_numbers}' = jsonb_build_array(
    to_jsonb('GAP/102'::text),
    jsonb_build_object('first', 'GAP/104', 'last', 'GAP/106', 'count', 3),
    jsonb_build_object('first', 'GAP/108', 'last', 'GAP/50000100', 'count', 49999993)
  ),
  'missing_numbers mismatch: ' || (:'pack_jul'::jsonb#>'{data,missing_numbers}')::text);

-- Also verify pure 60000001 -> 110000001 jump in August 2026 returns single {count: 49999999}
SELECT pg_temp.ap745_disp('AP-JH1',  '2026-08-01', :'g_carry'::uuid, :'cust_intra'::uuid, 'AP745 Intra Co', 1) AS dq_jh1 \gset
SELECT pg_temp.ap745_disp('AP-JH50', '2026-08-02', :'g_carry'::uuid, :'cust_intra'::uuid, 'AP745 Intra Co', 1) AS dq_jh50 \gset
SELECT pg_temp.ap745_inv(jsonb_build_object('id', gen_random_uuid(), 'fy', 2026, 'prefix', 'JMP/', 'no', 60000001, 'date', '2026-08-01T12:00:00+05:30',
  'gr_id', :'g_carry', 'gr_no', 'AP-CARRY', 'cust', :'cust_intra', 'cust_name', 'AP745 Intra Co',
  'doc_type', 'bill_of_supply', 'pricing', 'ONE_TIME', 'total', 100.00, 'gstin', '24AAAAA0000A1Z5',
  'cgstin', '24BBBBB7451B1Z3', 'state', '24', 'pos', '24'),
  jsonb_build_object('disp', :'dq_jh1', 'charge', 100.00, 'treatment', 'exempt_agri', 'taxable', 100.00, 'line_tax', 0)) AS inv_j1 \gset
SELECT pg_temp.ap745_inv(jsonb_build_object('id', gen_random_uuid(), 'fy', 2026, 'prefix', 'JMP/', 'no', 110000001, 'date', '2026-08-02T12:00:00+05:30',
  'gr_id', :'g_carry', 'gr_no', 'AP-CARRY', 'cust', :'cust_intra', 'cust_name', 'AP745 Intra Co',
  'doc_type', 'bill_of_supply', 'pricing', 'ONE_TIME', 'total', 100.00, 'gstin', '24AAAAA0000A1Z5',
  'cgstin', '24BBBBB7451B1Z3', 'state', '24', 'pos', '24'),
  jsonb_build_object('disp', :'dq_jh50', 'charge', 100.00, 'treatment', 'exempt_agri', 'taxable', 100.00, 'line_tax', 0)) AS inv_j50 \gset

SELECT pg_temp.ap745_pack(:'admin_claims'::jsonb, '2026-08-01', '2026-08-31') AS pack_aug \gset
SELECT pg_temp.ap745_assert(
  :'pack_aug'::jsonb#>'{data,missing_numbers}' = jsonb_build_array(
    jsonb_build_object('first', 'JMP/60000002', 'last', 'JMP/110000000', 'count', 49999999)
  ),
  'August huge jump missing_numbers mismatch: ' || (:'pack_aug'::jsonb#>'{data,missing_numbers}')::text);

ROLLBACK;
