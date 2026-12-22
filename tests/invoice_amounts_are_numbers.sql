-- WH-727 (invoice_amounts_are_numbers):
--   An edited invoice checks its discount with validate_invoice_input before anything is written,
--   matching save_invoice: NaN, Infinity, -Infinity, and values outside [-99999999, 99999999]
--   return {success:false, error:'Invalid invoice data', validation_errors:[...]} with no reason or error_code.
--   The table constraint invoice_amounts_are_numbers refuses NaN in discount, total, tax_amount, and labour (23514)
--   while allowing NULL on nullable columns.
--   get_customer_dues totals remain finite numbers after refused edits.
-- Fictional data; runs only in migrations.sh's disposable, network-disabled database. All rows roll back.
\set ON_ERROR_STOP on
BEGIN;
UPDATE warehouse_security.document_numbering SET "check" = false WHERE document_type <> 'invoice';

CREATE FUNCTION pg_temp.nan_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'invoice_amounts_are_numbers: %', label; END IF; END $$;

CREATE FUNCTION pg_temp.nan_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.nan_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.nan_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
    WHERE p.mobile = warehouse_security.normalize_phone(phone) ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
END $$;

CREATE FUNCTION pg_temp.nan_call(statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  BEGIN EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN RETURN jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE); END;
  RETURN answer;
END $$;

CREATE FUNCTION pg_temp.nan_save(p_head jsonb, p_lines jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.nan_call(format('SELECT public.save_invoice(NULL::uuid,%L::jsonb,ARRAY(SELECT jsonb_array_elements(%L::jsonb)))', p_head, p_lines)) $$;

CREATE FUNCTION pg_temp.nan_update(p_id uuid, p_head jsonb, p_lines jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.nan_call(format('SELECT public.update_invoice(%L::uuid,%L::jsonb,ARRAY(SELECT jsonb_array_elements(%L::jsonb)))', p_id, p_head, p_lines)) $$;

CREATE FUNCTION pg_temp.nan_snapshot(p_id uuid) RETURNS text LANGUAGE sql SECURITY DEFINER AS $$
  SELECT COALESCE((SELECT concat_ws('|', inv_no, discount::text, total::text, tax_amount::text, labour::text, COALESCE(notes, ''), updated_at::text)
    FROM public.invoice WHERE id = p_id), '(none)') $$;

-- Setup auth, admin, staff, customer login.
INSERT INTO warehouse_security.auth_config(key, value) VALUES
 ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
 ('auth_mode', 'operator'), ('demo_auth_enabled', 'false')
 ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
 msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST'
 WHERE id = (SELECT id FROM public.sms_config ORDER BY id DESC LIMIT 1);

SELECT warehouse_security.bootstrap_first_admin('9666666701', 'NanTest Administrator') AS admin_user \gset
SELECT id AS admin_profile FROM public.user_profiles WHERE auth_user_id = :'admin_user'::uuid \gset
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
 (gen_random_uuid(), '919666666702', 'NanTest Staff', 'staff', true, 'approved'),
 (gen_random_uuid(), '919666666703', 'NanTest Customer User', 'customer', true, 'approved');
SELECT pg_temp.nan_login('9666666701') AS admin_claims \gset
SELECT pg_temp.nan_login('9666666702') AS staff_claims \gset
SELECT pg_temp.nan_login('9666666703') AS cust_claims \gset

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.nan_assert(public.create_customer('NanTest Customer A', '9666666711')->>'success' = 'true'
  AND public.create_item('NanTest Potatoes', 'Bag')->>'success' = 'true', 'fixture customer and item');
RESET ROLE;

SELECT id AS cust_a FROM public.customers WHERE name = 'NanTest Customer A' \gset
SELECT id AS item_p FROM public.items WHERE name = 'NanTest Potatoes' \gset
INSERT INTO public.users_customers_new(user_profile_id, customer_id, active)
  SELECT id, :'cust_a'::uuid, true FROM public.user_profiles WHERE mobile = '919666666703';

-- Two GRNs: one for save_invoice checks, one invoiced for update_invoice checks.
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.nan_assert(public.save_grn(
  p_sender_name => 'Fixture Sender', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'NanTest Administrator',
  p_gr_no => 'NAN1', p_date => '2026-04-01T12:00:00Z', p_customer_id => :'cust_a'::uuid, p_customer_name => 'NanTest Customer A',
  p_pricing_mode => 'MONTHLY',
  p_items => jsonb_build_array(jsonb_build_object('item_id', :'item_p', 'item_name', 'NanTest Potatoes', 'packaging', 'Bag', 'qty', 100, 'weight', 10, 'rack', 'R1', 'package_mark', 'NAN1-P'))
)->>'success' = 'true', 'GRN NAN1');
SELECT pg_temp.nan_assert(public.save_grn(
  p_sender_name => 'Fixture Sender', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'NanTest Administrator',
  p_gr_no => 'NAN2', p_date => '2026-04-01T12:00:00Z', p_customer_id => :'cust_a'::uuid, p_customer_name => 'NanTest Customer A',
  p_pricing_mode => 'MONTHLY',
  p_items => jsonb_build_array(jsonb_build_object('item_id', :'item_p', 'item_name', 'NanTest Potatoes', 'packaging', 'Bag', 'qty', 100, 'weight', 10, 'rack', 'R2', 'package_mark', 'NAN2-P'))
)->>'success' = 'true', 'GRN NAN2');
RESET ROLE;

SELECT id AS grn1 FROM public.goodsreceived WHERE gr_no = 'NAN1' \gset
SELECT id AS lot1 FROM public.goodsreceived_trl WHERE gr_id = :'grn1'::uuid \gset
SELECT id AS grn2 FROM public.goodsreceived WHERE gr_no = 'NAN2' \gset
SELECT id AS lot2 FROM public.goodsreceived_trl WHERE gr_id = :'grn2'::uuid \gset

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object('disp_no', 'ND1', 'disp_date', '2026-05-02', 'customer_id', :'cust_a', 'customer_name', 'NanTest Customer A',
    'supervisor_id', :'admin_profile', 'supervisor_name', 'NanTest Administrator'),
  ARRAY[jsonb_build_object('gr_trl_id', :'lot1', 'disp_qty', 100)], 0, 'nan-nd1') AS d1 \gset
SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object('disp_no', 'ND2', 'disp_date', '2026-05-02', 'customer_id', :'cust_a', 'customer_name', 'NanTest Customer A',
    'supervisor_id', :'admin_profile', 'supervisor_name', 'NanTest Administrator'),
  ARRAY[jsonb_build_object('gr_trl_id', :'lot2', 'disp_qty', 100)], 0, 'nan-nd2') AS d2 \gset
SELECT pg_temp.nan_assert(:'d1'::jsonb->>'success' = 'true' AND :'d2'::jsonb->>'success' = 'true', 'dispatches created');
RESET ROLE;

SELECT jsonb_build_array(jsonb_build_object('disp_trl_id', dt.id, 'grn_item_id', dt.gr_trl_id, 'duration', 1, 'charge', 1, 'tax', 0, 'labour_rate', 0)) AS lines1
  FROM public.dispatch_trl dt WHERE dt.disp_id = (:'d1'::jsonb->>'dispatch_id')::uuid \gset
SELECT jsonb_build_array(jsonb_build_object('disp_trl_id', dt.id, 'grn_item_id', dt.gr_trl_id, 'duration', 1, 'charge', 1, 'tax', 0, 'labour_rate', 0)) AS lines2
  FROM public.dispatch_trl dt WHERE dt.disp_id = (:'d2'::jsonb->>'dispatch_id')::uuid \gset

SELECT jsonb_build_object('inv_no', 72701, 'inv_fin_year', 2026, 'customer_id', :'cust_a', 'customer_name', 'NanTest Customer A',
  'inv_date', '2026-05-02T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
  'gr_id', :'grn1', 'gr_no', 'NAN1') AS head1 \gset
SELECT jsonb_build_object('inv_no', 72702, 'inv_fin_year', 2026, 'customer_id', :'cust_a', 'customer_name', 'NanTest Customer A',
  'inv_date', '2026-05-02T12:00:00Z', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
  'gr_id', :'grn2', 'gr_no', 'NAN2') AS head2 \gset

-- Save invoice 72701 cleanly (total = 100.00).
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.nan_save(:'head1'::jsonb, :'lines1'::jsonb) AS saved1 \gset
RESET ROLE;
SELECT pg_temp.nan_assert(:'saved1'::jsonb->>'success' = 'true', 'initial invoice 72701 saved: ' || :'saved1');
SELECT (:'saved1'::jsonb->>'invoice_id')::uuid AS inv1 \gset
SELECT pg_temp.nan_snapshot(:'inv1'::uuid) AS before_inv1 \gset

-- ===========================================================================
-- 1. save_invoice and update_invoice refuse NaN, Infinity, -Infinity, +/-100000000
-- ===========================================================================
CREATE TEMP TABLE nan_ctx (inv1 uuid, head1 jsonb, head2 jsonb, lines1 jsonb, lines2 jsonb, before_snap text);
INSERT INTO nan_ctx VALUES (:'inv1'::uuid, :'head1'::jsonb, :'head2'::jsonb, :'lines1'::jsonb, :'lines2'::jsonb, :'before_inv1');
GRANT SELECT ON nan_ctx TO authenticated;

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
DO $$
DECLARE
  ctx record;
  c record;
  res_save jsonb;
  res_upd jsonb;
  err jsonb;
BEGIN
  SELECT * INTO ctx FROM nan_ctx;
  FOR c IN
    SELECT * FROM (VALUES
      ('"NaN"'::jsonb,        'discount', 'discount must be <= 99999999. Got: NaN'),
      ('"nan"'::jsonb,        'discount', 'discount must be <= 99999999. Got: NaN'),
      ('" NaN "'::jsonb,      'discount', 'discount must be <= 99999999. Got: NaN'),
      ('"Infinity"'::jsonb,   'discount', 'discount must be <= 99999999. Got: Infinity'),
      ('"-Infinity"'::jsonb,  'discount', 'discount must be >= -99999999. Got: -Infinity'),
      ('100000000'::jsonb,    'discount', 'discount must be <= 99999999. Got: 100000000'),
      ('-100000000'::jsonb,   'discount', 'discount must be >= -99999999. Got: -100000000')
    ) AS t(val, field, expected_err)
  LOOP
    -- save_invoice (GRN NAN2, unsaved)
    res_save := pg_temp.nan_save(ctx.head2 || jsonb_build_object('discount', c.val), ctx.lines2);
    PERFORM pg_temp.nan_assert(
      res_save->>'success' = 'false'
      AND res_save->>'error' = 'Invalid invoice data'
      AND NOT (res_save ? 'error_code')
      AND NOT (res_save ? 'reason')
      AND jsonb_typeof(res_save->'validation_errors') = 'array'
      AND (res_save->'validation_errors'->0->>'field') = c.field
      AND (res_save->'validation_errors'->0->>'error') = c.expected_err,
      format('save_invoice discount=%s expected %s, got: %s', c.val, c.expected_err, res_save));

    -- update_invoice (invoice 72701, no expected_total)
    res_upd := pg_temp.nan_update(ctx.inv1, ctx.head1 || jsonb_build_object('discount', c.val), ctx.lines1);
    PERFORM pg_temp.nan_assert(
      res_upd->>'success' = 'false'
      AND res_upd->>'error' = 'Invalid invoice data'
      AND NOT (res_upd ? 'error_code')
      AND NOT (res_upd ? 'reason')
      AND jsonb_typeof(res_upd->'validation_errors') = 'array'
      AND (res_upd->'validation_errors'->0->>'field') = c.field
      AND (res_upd->'validation_errors'->0->>'error') = c.expected_err,
      format('update_invoice discount=%s expected %s, got: %s', c.val, c.expected_err, res_upd));
  END LOOP;
END $$;
RESET ROLE;

-- Verify nothing was written by any refused save or update.
SELECT pg_temp.nan_assert(NOT EXISTS (SELECT 1 FROM public.invoice WHERE inv_no = 72702),
  'no invoice 72702 written by refused save_invoice calls');
SELECT pg_temp.nan_assert(pg_temp.nan_snapshot(:'inv1'::uuid) = :'before_inv1',
  'invoice 72701 unchanged after refused update_invoice calls');

-- ===========================================================================
-- 2. Other invalid inputs on update_invoice: 99999999, "abc", missing customer_id
-- ===========================================================================
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
DO $$
DECLARE
  ctx record;
  res jsonb;
BEGIN
  SELECT * INTO ctx FROM nan_ctx;

  res := pg_temp.nan_update(ctx.inv1, ctx.head1 || jsonb_build_object('discount', 99999999), ctx.lines1);
  PERFORM pg_temp.nan_assert(
    res->>'success' = 'false' AND COALESCE(res->>'raised', res->>'error', '') LIKE '%Discount exceeds the invoice amount%',
    'update_invoice discount=99999999 refused for exceeding invoice amount: ' || res::text);

  res := pg_temp.nan_update(ctx.inv1, ctx.head1 || jsonb_build_object('discount', 'abc'), ctx.lines1);
  PERFORM pg_temp.nan_assert(
    res->>'success' = 'false'
    AND res->>'error' = 'Invalid invoice data'
    AND (res->'validation_errors'->0->>'field') = 'invoice_data',
    'update_invoice discount="abc" refused as Invalid invoice data (field invoice_data): ' || res::text);

  res := pg_temp.nan_update(ctx.inv1, ctx.head1 - 'customer_id', ctx.lines1);
  PERFORM pg_temp.nan_assert(
    res->>'success' = 'false'
    AND res->>'error' = 'Invalid invoice data'
    AND (res->'validation_errors'->0->>'field') = 'customer_id',
    'update_invoice missing customer_id refused as Invalid invoice data (field customer_id): ' || res::text);
END $$;
RESET ROLE;

SELECT pg_temp.nan_assert(pg_temp.nan_snapshot(:'inv1'::uuid) = :'before_inv1',
  'invoice 72701 still unchanged after 99999999, abc, missing customer_id');

-- ===========================================================================
-- 3. Staff role edit with reason + "NaN" refused; unauthorized role refused
-- ===========================================================================
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
DO $$
DECLARE
  ctx record;
  res jsonb;
BEGIN
  SELECT * INTO ctx FROM nan_ctx;
  res := pg_temp.nan_update(ctx.inv1, ctx.head1 || jsonb_build_object('discount', 'NaN', 'discount_reason', 'Manual adjustment'), ctx.lines1);
  PERFORM pg_temp.nan_assert(
    res->>'success' = 'false'
    AND res->>'error' = 'Invalid invoice data'
    AND (res->'validation_errors'->0->>'field') = 'discount'
    AND (res->'validation_errors'->0->>'error') = 'discount must be <= 99999999. Got: NaN',
    'staff update_invoice with reason + NaN refused: ' || res::text);
END $$;
RESET ROLE;

SELECT set_config('request.jwt.claims', :'cust_claims', true);
SET LOCAL ROLE authenticated;
DO $$
DECLARE
  ctx record;
  res jsonb;
BEGIN
  SELECT * INTO ctx FROM nan_ctx;
  res := pg_temp.nan_update(ctx.inv1, ctx.head1 || jsonb_build_object('discount', 10), ctx.lines1);
  PERFORM pg_temp.nan_assert(
    COALESCE(res->>'success', 'false') = 'false' AND (res ? 'raised' OR res->>'error_code' IN ('WH403', '42501') OR res->>'error' IS NOT NULL),
    'customer role refused on update_invoice: ' || res::text);
END $$;
RESET ROLE;

SELECT pg_temp.nan_assert(pg_temp.nan_snapshot(:'inv1'::uuid) = :'before_inv1',
  'invoice 72701 unchanged after staff NaN and customer calls');

-- ===========================================================================
-- 4. Normal update_invoice values succeed; get_customer_dues totals stay finite
-- ===========================================================================
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
DO $$
DECLARE
  ctx record;
  c record;
  res jsonb;
  dues jsonb;
BEGIN
  SELECT * INTO ctx FROM nan_ctx;
  FOR c IN
    SELECT * FROM (VALUES
      ('10'::jsonb,       90.00),
      ('0'::jsonb,        100.00),
      ('"10.50"'::jsonb,  89.50),
      ('-20'::jsonb,      120.00),
      ('""'::jsonb,       100.00),
      ('null'::jsonb,     100.00)
    ) AS t(val, expected_total)
  LOOP
    res := pg_temp.nan_update(ctx.inv1, ctx.head1 || jsonb_build_object('discount', c.val), ctx.lines1);
    PERFORM pg_temp.nan_assert(res->>'success' = 'true',
      format('normal update_invoice discount=%s succeeded, got: %s', c.val, res));
  END LOOP;

  -- Omitted discount key
  res := pg_temp.nan_update(ctx.inv1, ctx.head1 - 'discount', ctx.lines1);
  PERFORM pg_temp.nan_assert(res->>'success' = 'true', 'normal update_invoice omitted discount succeeded: ' || res::text);

  -- get_customer_dues totals stay finite numbers (not NaN)
  dues := public.get_customer_dues();
  PERFORM pg_temp.nan_assert(dues->>'success' = 'true', 'get_customer_dues succeeded: ' || dues::text);
  PERFORM pg_temp.nan_assert(
    (dues#>>'{totals,invoices_amount}') IS DISTINCT FROM 'NaN'
    AND (dues#>>'{totals,invoices_amount}')::numeric <> 'NaN'::numeric
    AND (dues#>>'{totals,invoices_amount}')::numeric = 100,
    'get_customer_dues totals.invoices_amount is finite 100: ' || (dues->'totals')::text);
END $$;
RESET ROLE;

-- ===========================================================================
-- 5. Direct UPDATE public.invoice refuses NaN on all 4 columns (23514), allows NULL
-- ===========================================================================
DO $$
DECLARE
  v_inv uuid;
  v_col text;
  v_state text;
  v_msg text;
BEGIN
  SELECT inv1 INTO v_inv FROM nan_ctx;
  FOREACH v_col IN ARRAY ARRAY['discount', 'total', 'tax_amount', 'labour'] LOOP
    v_state := NULL;
    v_msg := NULL;
    BEGIN
      EXECUTE format('UPDATE public.invoice SET %I = ''NaN''::numeric WHERE id = $1', v_col) USING v_inv;
    EXCEPTION WHEN OTHERS THEN
      v_state := SQLSTATE;
      v_msg := SQLERRM;
    END;
    PERFORM pg_temp.nan_assert(
      v_state = '23514' AND v_msg LIKE '%invoice_amounts_are_numbers%',
      format('direct UPDATE %I = NaN must raise 23514 invoice_amounts_are_numbers, got state=%s msg=%s', v_col, v_state, v_msg));
  END LOOP;

  -- NULL stays allowed on nullable columns.
  UPDATE public.invoice SET discount = NULL, total = NULL, tax_amount = NULL, labour = NULL WHERE id = v_inv;
  PERFORM pg_temp.nan_assert(
    (SELECT discount IS NULL AND total IS NULL AND tax_amount IS NULL AND labour IS NULL FROM public.invoice WHERE id = v_inv),
    'NULL stays allowed on discount, total, tax_amount, and labour');
END $$;

ROLLBACK;
