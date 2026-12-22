-- WH-726 (paid_invoice_keeps_customer):
--   Product ruling: rule 1 as written, NO exception for pre-release moved invoices.
--   1. A paid invoice (part-paid, full-paid, or old accounting link paid_on IS NULL) cannot be moved
--      to another customer's GRN -> WH409 INVOICE_HAS_PAYMENTS with exact Design text and NO payments key.
--      Moving it to another GRN of the SAME customer succeeds and keeps the payment.
--   2. One document of a live GST pair (same financial year, partner not cancelled) cannot be moved
--      to ANY other GRN (same or other customer, paid or unpaid) -> WH409 INVOICE_PAIR_OTHER_GRN
--      with exact Design text.
--   3. Pair check runs before payments check, both before GRN_HAS_STOCK, and after STALE_RECORD.
-- Fictional data; runs only in migrations.sh's disposable, network-disabled database. All rows roll back.
\set ON_ERROR_STOP on
BEGIN;
UPDATE warehouse_security.document_numbering SET "check" = false WHERE document_type <> 'invoice';

CREATE FUNCTION pg_temp.pkc_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'paid_invoice_keeps_customer: %', label; END IF; END $$;

CREATE FUNCTION pg_temp.pkc_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.pkc_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.pkc_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
    WHERE p.mobile = warehouse_security.normalize_phone(phone) ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
END $$;

CREATE FUNCTION pg_temp.pkc_call(statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  BEGIN EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN RETURN jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE); END;
  RETURN answer;
END $$;

CREATE FUNCTION pg_temp.pkc_update(p_id uuid, p_head jsonb, p_lines jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.pkc_call(format('SELECT public.update_invoice(%L::uuid,%L::jsonb,ARRAY(SELECT jsonb_array_elements(%L::jsonb)))', p_id, p_head, p_lines)) $$;

CREATE FUNCTION pg_temp.pkc_inv_state(p_id uuid) RETURNS text LANGUAGE sql SECURITY DEFINER AS $$
  SELECT concat_ws('|', gr_id::text, gr_no, customer_id::text, customer_name, COALESCE(notes, ''), total::text)
    FROM public.invoice WHERE id = p_id $$;

-- Setup auth, admin, staff, customers, item.
INSERT INTO warehouse_security.auth_config(key, value) VALUES
 ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
 ('auth_mode', 'operator'), ('demo_auth_enabled', 'false')
 ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
 msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST'
 WHERE id = (SELECT id FROM public.sms_config ORDER BY id DESC LIMIT 1);

SELECT warehouse_security.bootstrap_first_admin('9666667701', 'PKC Administrator') AS admin_user \gset
SELECT id AS admin_profile FROM public.user_profiles WHERE auth_user_id = :'admin_user'::uuid \gset
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
 (gen_random_uuid(), '919666667702', 'PKC Staff', 'staff', true, 'approved');
SELECT pg_temp.pkc_login('9666667701') AS admin_claims \gset
SELECT pg_temp.pkc_login('9666667702') AS staff_claims \gset

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.set_record_payments(true) AS pay_on \gset
SELECT pg_temp.pkc_assert(:'pay_on'::jsonb->>'success' = 'true', 'payments enabled');
SELECT pg_temp.pkc_assert(
  public.create_customer('PKC Customer A', '9666667711')->>'success' = 'true'
  AND public.create_customer('PKC Customer B', '9666667712')->>'success' = 'true'
  AND public.create_item('PKC Onions', 'Bag')->>'success' = 'true',
  'customers and item created');
RESET ROLE;

UPDATE warehouse_security.charging_rule SET invoice_as_goods_leave = true WHERE id;

SELECT id AS cust_a FROM public.customers WHERE name = 'PKC Customer A' \gset
SELECT id AS cust_b FROM public.customers WHERE name = 'PKC Customer B' \gset
SELECT id AS item_o FROM public.items WHERE name = 'PKC Onions' \gset

-- Helper to create a GRN + dispatch and return jsonb {grn_id, gr_no, lot_id, disp_id, lines}.
CREATE FUNCTION pg_temp.pkc_make(p_no text, p_cust uuid, p_cname text, p_item uuid, p_admin uuid, p_qty int, p_disp_qty int, p_disp_no text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_grn jsonb; v_gid uuid; v_lid uuid; v_d jsonb; v_lines jsonb;
BEGIN
  v_grn := public.save_grn(
    p_sender_name => 'Fixture Sender', p_supervisor_id => p_admin, p_supervisor_name => 'PKC Administrator',
    p_gr_no => p_no, p_date => '2026-04-01T12:00:00Z', p_customer_id => p_cust, p_customer_name => p_cname,
    p_pricing_mode => 'MONTHLY',
    p_items => jsonb_build_array(jsonb_build_object('item_id', p_item, 'item_name', 'PKC Onions', 'packaging', 'Bag', 'qty', p_qty, 'weight', 10, 'rack', 'R1', 'package_mark', p_no || '-M')));
  IF v_grn->>'success' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'fixture GRN % failed: %', p_no, v_grn; END IF;
  SELECT g.id, t.id INTO v_gid, v_lid FROM public.goodsreceived g JOIN public.goodsreceived_trl t ON t.gr_id = g.id WHERE g.gr_no = p_no;
  v_d := public.create_dispatch_with_stock_check(
    jsonb_build_object('disp_no', p_disp_no, 'disp_date', '2026-05-02', 'customer_id', p_cust, 'customer_name', p_cname,
      'supervisor_id', p_admin, 'supervisor_name', 'PKC Administrator'),
    ARRAY[jsonb_build_object('gr_trl_id', v_lid, 'disp_qty', p_disp_qty)], 0, 'pkc-' || p_disp_no);
  IF v_d->>'success' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'fixture dispatch % failed: %', p_disp_no, v_d; END IF;
  SELECT jsonb_agg(jsonb_build_object('disp_trl_id', dt.id, 'grn_item_id', dt.gr_trl_id, 'duration', 1, 'charge', 10, 'tax', 0, 'labour_rate', 0))
    INTO v_lines FROM public.dispatch_trl dt WHERE dt.disp_id = (v_d->>'dispatch_id')::uuid;
  RETURN jsonb_build_object('grn_id', v_gid, 'gr_no', p_no, 'lot_id', v_lid, 'disp_id', v_d->>'dispatch_id', 'lines', v_lines);
END $$;

-- Build A1 (full), A2 (full), B1 (full), B2 (partial, stock left), P1 (full, two dispatches for pair).
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.pkc_make('A1', :'cust_a'::uuid, 'PKC Customer A', :'item_o'::uuid, :'admin_profile'::uuid, 10, 10, 'PKC-DA1') AS a1 \gset
SELECT pg_temp.pkc_make('A2', :'cust_a'::uuid, 'PKC Customer A', :'item_o'::uuid, :'admin_profile'::uuid, 10, 10, 'PKC-DA2') AS a2 \gset
SELECT pg_temp.pkc_make('B1', :'cust_b'::uuid, 'PKC Customer B', :'item_o'::uuid, :'admin_profile'::uuid, 10, 10, 'PKC-DB1') AS b1 \gset
SELECT pg_temp.pkc_make('B2', :'cust_b'::uuid, 'PKC Customer B', :'item_o'::uuid, :'admin_profile'::uuid, 20, 10, 'PKC-DB2') AS b2 \gset
SELECT pg_temp.pkc_make('P1', :'cust_a'::uuid, 'PKC Customer A', :'item_o'::uuid, :'admin_profile'::uuid, 20, 10, 'PKC-DP1A') AS p1 \gset
SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object('disp_no', 'PKC-DP1B', 'disp_date', '2026-05-02', 'customer_id', :'cust_a', 'customer_name', 'PKC Customer A',
    'supervisor_id', :'admin_profile', 'supervisor_name', 'PKC Administrator'),
  ARRAY[jsonb_build_object('gr_trl_id', (:'p1'::jsonb->>'lot_id')::uuid, 'disp_qty', 10)], 0, 'pkc-dp1b') AS p1_d2 \gset
SELECT pg_temp.pkc_assert(:'p1_d2'::jsonb->>'success' = 'true', 'second dispatch for P1');
RESET ROLE;

SELECT jsonb_agg(jsonb_build_object('disp_trl_id', dt.id, 'grn_item_id', dt.gr_trl_id, 'duration', 1, 'charge', 10, 'tax', 0, 'labour_rate', 0)) AS p1_lines2
  FROM public.dispatch_trl dt WHERE dt.disp_id = (:'p1_d2'::jsonb->>'dispatch_id')::uuid \gset

-- Create unpaid invoice 72601 on A1 (total = 100.00), and GST pair 72602/72603 on P1.
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.save_invoice(NULL::uuid,
  jsonb_build_object('inv_no', 72601, 'inv_fin_year', 2026, 'customer_id', :'cust_a', 'customer_name', 'PKC Customer A',
    'inv_date', '2026-05-02T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', :'a1'::jsonb->>'grn_id', 'gr_no', 'A1'),
  ARRAY(SELECT jsonb_array_elements(:'a1'::jsonb->'lines'))) AS saved_single \gset
SELECT public.save_invoice(NULL::uuid,
  jsonb_build_object('inv_no', 72602, 'inv_fin_year', 2026, 'customer_id', :'cust_a', 'customer_name', 'PKC Customer A',
    'inv_date', '2026-05-02T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', :'p1'::jsonb->>'grn_id', 'gr_no', 'P1'),
  ARRAY(SELECT jsonb_array_elements(:'p1'::jsonb->'lines'))) AS saved_p1 \gset
SELECT public.save_invoice(NULL::uuid,
  jsonb_build_object('inv_no', 72603, 'inv_fin_year', 2026, 'customer_id', :'cust_a', 'customer_name', 'PKC Customer A',
    'inv_date', '2026-05-02T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', :'p1'::jsonb->>'grn_id', 'gr_no', 'P1'),
  ARRAY(SELECT jsonb_array_elements(:'p1_lines2'::jsonb))) AS saved_p2 \gset
RESET ROLE;

SELECT pg_temp.pkc_assert(:'saved_single'::jsonb->>'success' = 'true' AND :'saved_p1'::jsonb->>'success' = 'true' AND :'saved_p2'::jsonb->>'success' = 'true',
  'initial invoices saved');
SELECT (:'saved_single'::jsonb->>'invoice_id')::uuid AS inv_s \gset
SELECT (:'saved_p1'::jsonb->>'invoice_id')::uuid AS inv_p1 \gset
SELECT (:'saved_p2'::jsonb->>'invoice_id')::uuid AS inv_p2 \gset

-- Link pair both ways.
UPDATE public.invoice SET linked_invoice_id = :'inv_p2'::uuid WHERE id = :'inv_p1'::uuid;
UPDATE public.invoice SET linked_invoice_id = :'inv_p1'::uuid WHERE id = :'inv_p2'::uuid;

-- Helper context table for PL/pgSQL blocks.
CREATE TEMP TABLE pkc_ctx (
  cust_a uuid, cust_b uuid,
  a1 jsonb, a2 jsonb, b1 jsonb, b2 jsonb, p1 jsonb, p1_lines2 jsonb,
  inv_s uuid, inv_p1 uuid, inv_p2 uuid
);
INSERT INTO pkc_ctx VALUES (
  :'cust_a'::uuid, :'cust_b'::uuid,
  :'a1'::jsonb, :'a2'::jsonb, :'b1'::jsonb, :'b2'::jsonb, :'p1'::jsonb, :'p1_lines2'::jsonb,
  :'inv_s'::uuid, :'inv_p1'::uuid, :'inv_p2'::uuid
);
GRANT SELECT ON pkc_ctx TO authenticated;
-- Turn off invoice_as_goods_leave so D9 stock check (GRN_HAS_STOCK) fires on B2 (stock left) for ordering tests.
UPDATE warehouse_security.charging_rule SET invoice_as_goods_leave = false;

-- ===========================================================================
-- 1. Unpaid invoice: move to B2 (stock left) -> GRN_HAS_STOCK; move to B1 -> succeeds, then back to A1
-- ===========================================================================
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
DO $$
DECLARE ctx record; res jsonb;
BEGIN
  SELECT * INTO ctx FROM pkc_ctx;
  res := pg_temp.pkc_update(ctx.inv_s, jsonb_build_object('inv_no', 72601, 'inv_fin_year', 2026, 'customer_id', ctx.cust_b, 'customer_name', 'PKC Customer B',
    'inv_date', '2026-05-02T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', ctx.b2->>'grn_id', 'gr_no', 'B2'), ctx.b2->'lines');
  PERFORM pg_temp.pkc_assert(res->>'reason' = 'GRN_HAS_STOCK', 'unpaid to B2 with stock left gives GRN_HAS_STOCK: ' || res::text);

  res := pg_temp.pkc_update(ctx.inv_s, jsonb_build_object('inv_no', 72601, 'inv_fin_year', 2026, 'customer_id', ctx.cust_b, 'customer_name', 'PKC Customer B',
    'inv_date', '2026-05-02T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', ctx.b1->>'grn_id', 'gr_no', 'B1'), ctx.b1->'lines');
  PERFORM pg_temp.pkc_assert(res->>'success' = 'true', 'unpaid move to B1 succeeds: ' || res::text);

  -- Move back to A1 for paid tests.
  res := pg_temp.pkc_update(ctx.inv_s, jsonb_build_object('inv_no', 72601, 'inv_fin_year', 2026, 'customer_id', ctx.cust_a, 'customer_name', 'PKC Customer A',
    'inv_date', '2026-05-02T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', ctx.a1->>'grn_id', 'gr_no', 'A1'), ctx.a1->'lines');
  PERFORM pg_temp.pkc_assert(res->>'success' = 'true', 'unpaid move back to A1 succeeds: ' || res::text);
END $$;
RESET ROLE;

-- ===========================================================================
-- 2. Part-paid and full-paid invoice moved to B1 or B2 -> WH409 INVOICE_HAS_PAYMENTS, NO payments key
-- ===========================================================================
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.record_payment(:'inv_s'::uuid, DATE '2026-05-05', 40, 'cash') AS pay_part \gset
RESET ROLE;
SELECT pg_temp.pkc_assert(:'pay_part'::jsonb->>'success' = 'true', 'part payment recorded');
SELECT pg_temp.pkc_inv_state(:'inv_s'::uuid) AS state_paid_a1 \gset
SELECT updated_at::text AS upd_at_a1 FROM public.invoice WHERE id = :'inv_s'::uuid \gset

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
DO $$
DECLARE ctx record; res jsonb; expected_msg text;
BEGIN
  SELECT * INTO ctx FROM pkc_ctx;
  expected_msg := 'This invoice has payments recorded, so it can''t be moved to another customer. Choose GRN A1 again, or another GRN of PKC Customer A.';

  -- Part-paid -> B1
  res := pg_temp.pkc_update(ctx.inv_s, jsonb_build_object('inv_no', 72601, 'inv_fin_year', 2026, 'customer_id', ctx.cust_b, 'customer_name', 'PKC Customer B',
    'inv_date', '2026-05-02T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', ctx.b1->>'grn_id', 'gr_no', 'B1'), ctx.b1->'lines');
  PERFORM pg_temp.pkc_assert(
    res->>'success' = 'false' AND res->>'error_code' = 'WH409' AND res->>'reason' = 'INVOICE_HAS_PAYMENTS'
    AND res->>'error' = expected_msg AND res->>'message' = expected_msg
    AND (res->>'invoice_id')::uuid = ctx.inv_s AND (res->>'inv_no')::int = 72601 AND (res->>'inv_fin_year')::int = 2026
    AND res->>'invoice_label' = '72601' AND res->>'saved_gr_no' = 'A1' AND res->>'saved_customer_name' = 'PKC Customer A'
    AND NOT (res ? 'payments'),
    'part-paid move to B1 exact refusal with NO payments key: ' || res::text);

  -- Paid -> B2 (stock left): INVOICE_HAS_PAYMENTS before GRN_HAS_STOCK
  res := pg_temp.pkc_update(ctx.inv_s, jsonb_build_object('inv_no', 72601, 'inv_fin_year', 2026, 'customer_id', ctx.cust_b, 'customer_name', 'PKC Customer B',
    'inv_date', '2026-05-02T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', ctx.b2->>'grn_id', 'gr_no', 'B2'), ctx.b2->'lines');
  PERFORM pg_temp.pkc_assert(
    res->>'reason' = 'INVOICE_HAS_PAYMENTS' AND NOT (res ? 'payments'),
    'paid move to B2 returns INVOICE_HAS_PAYMENTS before GRN_HAS_STOCK: ' || res::text);

  -- Paid -> B1 with customer A in payload: INVOICE_HAS_PAYMENTS
  res := pg_temp.pkc_update(ctx.inv_s, jsonb_build_object('inv_no', 72601, 'inv_fin_year', 2026, 'customer_id', ctx.cust_a, 'customer_name', 'PKC Customer A',
    'inv_date', '2026-05-02T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', ctx.b1->>'grn_id', 'gr_no', 'B1'), ctx.b1->'lines');
  PERFORM pg_temp.pkc_assert(
    res->>'reason' = 'INVOICE_HAS_PAYMENTS' AND NOT (res ? 'payments'),
    'paid move to B1 with customer A in payload returns INVOICE_HAS_PAYMENTS: ' || res::text);

  -- Paid with stale expected_updated_at -> STALE_RECORD before payments
  res := pg_temp.pkc_update(ctx.inv_s, jsonb_build_object('inv_no', 72601, 'inv_fin_year', 2026, 'customer_id', ctx.cust_b, 'customer_name', 'PKC Customer B',
    'inv_date', '2026-05-02T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', ctx.b1->>'grn_id', 'gr_no', 'B1', 'expected_updated_at', '2020-01-01T00:00:00Z'), ctx.b1->'lines');
  PERFORM pg_temp.pkc_assert(res->>'reason' = 'STALE_RECORD', 'stale expected_updated_at refused before payments: ' || res::text);
END $$;
RESET ROLE;

SELECT pg_temp.pkc_assert(pg_temp.pkc_inv_state(:'inv_s'::uuid) = :'state_paid_a1',
  'invoice unchanged after refused part-paid moves');

-- Staff role moving paid invoice to B1 -> refused INVOICE_HAS_PAYMENTS with NO payments key.
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
DO $$
DECLARE ctx record; res jsonb;
BEGIN
  SELECT * INTO ctx FROM pkc_ctx;
  res := pg_temp.pkc_update(ctx.inv_s, jsonb_build_object('inv_no', 72601, 'inv_fin_year', 2026, 'customer_id', ctx.cust_b, 'customer_name', 'PKC Customer B',
    'inv_date', '2026-05-02T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', ctx.b1->>'grn_id', 'gr_no', 'B1'), ctx.b1->'lines');
  PERFORM pg_temp.pkc_assert(
    res->>'success' = 'false' AND res->>'error_code' = 'WH409' AND res->>'reason' = 'INVOICE_HAS_PAYMENTS'
    AND NOT (res ? 'payments'),
    'staff moving paid invoice to B1 refused INVOICE_HAS_PAYMENTS with NO payments key: ' || res::text);
END $$;
RESET ROLE;

-- Full-paid (remaining 60) moved to B1 -> refused INVOICE_HAS_PAYMENTS.
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.record_payment(:'inv_s'::uuid, DATE '2026-05-05', 60, 'cash') AS pay_full \gset
DO $$
DECLARE ctx record; res jsonb;
BEGIN
  SELECT * INTO ctx FROM pkc_ctx;
  res := pg_temp.pkc_update(ctx.inv_s, jsonb_build_object('inv_no', 72601, 'inv_fin_year', 2026, 'customer_id', ctx.cust_b, 'customer_name', 'PKC Customer B',
    'inv_date', '2026-05-02T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', ctx.b1->>'grn_id', 'gr_no', 'B1'), ctx.b1->'lines');
  PERFORM pg_temp.pkc_assert(
    res->>'success' = 'false' AND res->>'error_code' = 'WH409' AND res->>'reason' = 'INVOICE_HAS_PAYMENTS'
    AND NOT (res ? 'payments'),
    'full-paid move to B1 refused: ' || res::text);

  -- Paid edited on same GRN (note/discount/date) -> succeeds (keep total >= paid 100 by using discount -10).
  res := pg_temp.pkc_update(ctx.inv_s, jsonb_build_object('inv_no', 72601, 'inv_fin_year', 2026, 'customer_id', ctx.cust_a, 'customer_name', 'PKC Customer A',
    'inv_date', '2026-05-03T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', -10, 'notes', 'same grn edit', 'duration_mode', 'legacy',
    'gr_id', ctx.a1->>'grn_id', 'gr_no', 'A1'), ctx.a1->'lines');
  PERFORM pg_temp.pkc_assert(res->>'success' = 'true', 'paid edited on same GRN succeeds: ' || res::text);

  -- Paid moved to A2 of SAME customer -> succeeds, payment stays, A1 free, A2 invoiced.
  res := pg_temp.pkc_update(ctx.inv_s, jsonb_build_object('inv_no', 72601, 'inv_fin_year', 2026, 'customer_id', ctx.cust_a, 'customer_name', 'PKC Customer A',
    'inv_date', '2026-05-03T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', ctx.a2->>'grn_id', 'gr_no', 'A2'), ctx.a2->'lines');
  PERFORM pg_temp.pkc_assert(res->>'success' = 'true', 'paid moved to A2 of same customer succeeds: ' || res::text);
END $$;
RESET ROLE;

SELECT pg_temp.pkc_assert(
  (SELECT count(*) = 2 FROM public.payments WHERE invoice_id = :'inv_s'::uuid)
  AND (SELECT gr_id = (:'a2'::jsonb->>'grn_id')::uuid FROM public.invoice WHERE id = :'inv_s'::uuid)
  AND NOT EXISTS (SELECT 1 FROM public.invoice WHERE gr_id = (:'a1'::jsonb->>'grn_id')::uuid AND deleted_at IS NULL AND cancelled_at IS NULL)
  AND EXISTS (SELECT 1 FROM public.invoice WHERE gr_id = (:'a2'::jsonb->>'grn_id')::uuid AND deleted_at IS NULL AND cancelled_at IS NULL),
  'payment stays on invoice, A1 free, A2 invoiced after same-customer move');

-- ===========================================================================
-- 3. Payment with paid_on IS NULL refuses move to B1; deleting payment lets move succeed
-- ===========================================================================
UPDATE public.payments SET paid_on = NULL WHERE invoice_id = :'inv_s'::uuid;
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
DO $$
DECLARE ctx record; res jsonb;
BEGIN
  SELECT * INTO ctx FROM pkc_ctx;
  res := pg_temp.pkc_update(ctx.inv_s, jsonb_build_object('inv_no', 72601, 'inv_fin_year', 2026, 'customer_id', ctx.cust_b, 'customer_name', 'PKC Customer B',
    'inv_date', '2026-05-03T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', ctx.b1->>'grn_id', 'gr_no', 'B1'), ctx.b1->'lines');
  PERFORM pg_temp.pkc_assert(
    res->>'reason' = 'INVOICE_HAS_PAYMENTS' AND NOT (res ? 'payments'),
    'paid_on IS NULL payment still refuses move to B1: ' || res::text);
END $$;
RESET ROLE;

-- Pre-release wrongly moved invoice (invoice already on B1 while payment still has customer A):
-- Product ruled NO exception — attempting to move back to A1 is refused INVOICE_HAS_PAYMENTS.
UPDATE public.invoice SET gr_id = (:'b1'::jsonb->>'grn_id')::uuid, gr_no = 'B1',
  customer_id = :'cust_b'::uuid, customer_name = 'PKC Customer B'
  WHERE id = :'inv_s'::uuid;
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
DO $$
DECLARE ctx record; res jsonb;
BEGIN
  SELECT * INTO ctx FROM pkc_ctx;
  res := pg_temp.pkc_update(ctx.inv_s, jsonb_build_object('inv_no', 72601, 'inv_fin_year', 2026, 'customer_id', ctx.cust_a, 'customer_name', 'PKC Customer A',
    'inv_date', '2026-05-03T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', ctx.a1->>'grn_id', 'gr_no', 'A1'), ctx.a1->'lines');
  PERFORM pg_temp.pkc_assert(
    res->>'success' = 'false' AND res->>'error_code' = 'WH409' AND res->>'reason' = 'INVOICE_HAS_PAYMENTS'
    AND res->>'saved_gr_no' = 'B1' AND res->>'saved_customer_name' = 'PKC Customer B'
    AND NOT (res ? 'payments'),
    'pre-release wrongly moved invoice moving back to A1 is refused (Product ruling: no exception): ' || res::text);
END $$;
RESET ROLE;

-- Payment deleted first -> move succeeds.
DELETE FROM public.payments WHERE invoice_id = :'inv_s'::uuid;
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
DO $$
DECLARE ctx record; res jsonb;
BEGIN
  SELECT * INTO ctx FROM pkc_ctx;
  res := pg_temp.pkc_update(ctx.inv_s, jsonb_build_object('inv_no', 72601, 'inv_fin_year', 2026, 'customer_id', ctx.cust_a, 'customer_name', 'PKC Customer A',
    'inv_date', '2026-05-03T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', ctx.a1->>'grn_id', 'gr_no', 'A1'), ctx.a1->'lines');
  PERFORM pg_temp.pkc_assert(res->>'success' = 'true', 'after deleting payment, move succeeds: ' || res::text);
END $$;
RESET ROLE;

-- ===========================================================================
-- 4. Live GST pair (same FY): either document, paid or unpaid, to A2 or B1 -> INVOICE_PAIR_OTHER_GRN
-- ===========================================================================
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
DO $$
DECLARE ctx record; res jsonb; expected_msg text;
BEGIN
  SELECT * INTO ctx FROM pkc_ctx;
  expected_msg := 'This invoice has two documents, 72602 and 72603, so its GRN can''t be changed. Choose GRN P1 again.';

  -- First doc unpaid -> A2 (same customer)
  res := pg_temp.pkc_update(ctx.inv_p1, jsonb_build_object('inv_no', 72602, 'inv_fin_year', 2026, 'customer_id', ctx.cust_a, 'customer_name', 'PKC Customer A',
    'inv_date', '2026-05-02T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', ctx.a2->>'grn_id', 'gr_no', 'A2'), ctx.a2->'lines');
  PERFORM pg_temp.pkc_assert(
    res->>'success' = 'false' AND res->>'error_code' = 'WH409' AND res->>'reason' = 'INVOICE_PAIR_OTHER_GRN'
    AND res->>'error' = expected_msg AND res->>'message' = expected_msg
    AND res->>'first' = '72602' AND res->>'second' = '72603'
    AND (res->>'invoice_id')::uuid = ctx.inv_p1 AND (res->>'linked_invoice_id')::uuid = ctx.inv_p2
    AND res->>'saved_gr_no' = 'P1',
    'pair first doc unpaid to A2 exact refusal: ' || res::text);

  -- Second doc unpaid -> B1 (other customer)
  res := pg_temp.pkc_update(ctx.inv_p2, jsonb_build_object('inv_no', 72603, 'inv_fin_year', 2026, 'customer_id', ctx.cust_b, 'customer_name', 'PKC Customer B',
    'inv_date', '2026-05-02T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', ctx.b1->>'grn_id', 'gr_no', 'B1'), ctx.b1->'lines');
  PERFORM pg_temp.pkc_assert(
    res->>'success' = 'false' AND res->>'error_code' = 'WH409' AND res->>'reason' = 'INVOICE_PAIR_OTHER_GRN'
    AND res->>'first' = '72602' AND res->>'second' = '72603'
    AND (res->>'invoice_id')::uuid = ctx.inv_p2 AND (res->>'linked_invoice_id')::uuid = ctx.inv_p1
    AND res->>'saved_gr_no' = 'P1',
    'pair second doc unpaid to B1 exact refusal: ' || res::text);

  -- Pair edited on same GRN -> succeeds
  res := pg_temp.pkc_update(ctx.inv_p1, jsonb_build_object('inv_no', 72602, 'inv_fin_year', 2026, 'customer_id', ctx.cust_a, 'customer_name', 'PKC Customer A',
    'inv_date', '2026-05-04T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'notes', 'pair same grn', 'duration_mode', 'legacy',
    'gr_id', ctx.p1->>'grn_id', 'gr_no', 'P1'), ctx.p1->'lines');
  PERFORM pg_temp.pkc_assert(res->>'success' = 'true', 'pair edited on same GRN succeeds: ' || res::text);
END $$;
RESET ROLE;

-- Paid pair moving to B1 -> INVOICE_PAIR_OTHER_GRN (pair before payments); other FY + other GRN -> INVOICE_PAIR_OTHER_GRN.
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.record_payment(:'inv_p1'::uuid, DATE '2026-05-05', 10, 'cash') AS pay_pair \gset
DO $$
DECLARE ctx record; res jsonb;
BEGIN
  SELECT * INTO ctx FROM pkc_ctx;
  res := pg_temp.pkc_update(ctx.inv_p1, jsonb_build_object('inv_no', 72602, 'inv_fin_year', 2026, 'customer_id', ctx.cust_b, 'customer_name', 'PKC Customer B',
    'inv_date', '2026-05-04T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', ctx.b1->>'grn_id', 'gr_no', 'B1'), ctx.b1->'lines');
  PERFORM pg_temp.pkc_assert(res->>'reason' = 'INVOICE_PAIR_OTHER_GRN', 'paid pair to B1 returns pair refusal before payments: ' || res::text);

  -- Other financial year AND other GRN -> INVOICE_PAIR_OTHER_GRN
  res := pg_temp.pkc_update(ctx.inv_p1, jsonb_build_object('inv_no', 72602, 'inv_fin_year', 2026, 'customer_id', ctx.cust_b, 'customer_name', 'PKC Customer B',
    'inv_date', '2027-04-05T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', ctx.b1->>'grn_id', 'gr_no', 'B1'), ctx.b1->'lines');
  PERFORM pg_temp.pkc_assert(res->>'reason' = 'INVOICE_PAIR_OTHER_GRN', 'pair other FY + other GRN returns INVOICE_PAIR_OTHER_GRN: ' || res::text);
END $$;
RESET ROLE;

-- Cancelled partner -> moves like a single invoice (paid to B1 -> INVOICE_HAS_PAYMENTS; unpaid to A2 -> succeeds).
UPDATE public.invoice SET cancelled_at = now(), cancelled_by = :'admin_profile'::uuid, cancel_reason = 'Cancelled partner fixture' WHERE id = :'inv_p2'::uuid;
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
DO $$
DECLARE ctx record; res jsonb;
BEGIN
  SELECT * INTO ctx FROM pkc_ctx;
  res := pg_temp.pkc_update(ctx.inv_p1, jsonb_build_object('inv_no', 72602, 'inv_fin_year', 2026, 'customer_id', ctx.cust_b, 'customer_name', 'PKC Customer B',
    'inv_date', '2026-05-04T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', ctx.b1->>'grn_id', 'gr_no', 'B1'), ctx.b1->'lines');
  PERFORM pg_temp.pkc_assert(res->>'reason' = 'INVOICE_HAS_PAYMENTS' AND NOT (res ? 'payments'),
    'cancelled partner paid move to B1 returns INVOICE_HAS_PAYMENTS: ' || res::text);
END $$;
RESET ROLE;

DELETE FROM public.payments WHERE invoice_id = :'inv_p1'::uuid;
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
DO $$
DECLARE ctx record; res jsonb;
BEGIN
  SELECT * INTO ctx FROM pkc_ctx;
  res := pg_temp.pkc_update(ctx.inv_p1, jsonb_build_object('inv_no', 72602, 'inv_fin_year', 2026, 'customer_id', ctx.cust_b, 'customer_name', 'PKC Customer B',
    'inv_date', '2026-05-04T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', ctx.b1->>'grn_id', 'gr_no', 'B1'), ctx.b1->'lines');
  PERFORM pg_temp.pkc_assert(res->>'success' = 'true', 'cancelled partner unpaid move to free B1 succeeds: ' || res::text);
END $$;
RESET ROLE;

ROLLBACK;
