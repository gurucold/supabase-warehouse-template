-- WH-203, topic migration "accountant pack wider period cancellation" (migration 259):
-- A later pack made after a cancellation whose period covers the document's date and ends strictly after the pre-cancel pack
-- (b.period_to > a.period_to, with b.period_to < p_from and b.made_at > c.cancelled_at + 10 min) stops subsequent periods from
-- repeating the cancellation as 'exported', while remaking the same pre-cancel period (WH-158 criterion 14, Option B) or an
-- earlier-ending pack still lets the next period carry it.
-- What the suite guards (label prefix):
--   W1  Card scenario: Oct pack (1 Oct-31 Oct) made 1 Nov, SRT/201 (5 Oct) cancelled 3 Nov, wider Q3 pack (1 Oct-31 Dec) made 2 Jan
--       carries it as in_period, and Jan pack (1 Jan-31 Jan) omits it (both admin and supervisor)
--   W2  Earlier-ending or same-period pack made after cancel (Sep pack 1 Sep-30 Sep, partial pack 1 Sep-15 Oct, or remade Oct pack
--       1 Oct-31 Oct per WH-158 criterion 14 Option B) does NOT stop Jan pack from listing SRT/201 as 'exported'
--   W3  Helper boundaries (warehouse_security.accountant_pack_cancellations): 10-minute cancel slack, b.period_to < p_from, minimal
--       wider pack (b.period_to = a.period_to + 1 day), and multiple pre-cancel packs a1/a2
--   W4  Existing authorization & privilege guards: staff and customer refused on get_accountant_pack (42501); helper has no app grant
-- Fictional data; runs only in migrations.sh's disposable, network-disabled database. Every row rolls back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.wp_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF NOT COALESCE(ok, false) THEN
    RAISE EXCEPTION 'accountant pack wider period cancellation: %', label;
  END IF;
END $$;

CREATE FUNCTION pg_temp.wp_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.wp_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.wp_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p
    JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
   WHERE p.mobile = warehouse_security.normalize_phone(phone)
   ORDER BY r.created_at DESC
   LIMIT 1;
  RETURN claims;
END $$;

CREATE FUNCTION pg_temp.wp_as(claims jsonb, statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  PERFORM set_config('request.jwt.claims', claims::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN
    RESET ROLE;
    RETURN jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE);
  END;
  RESET ROLE;
  RETURN answer;
END $$;

CREATE FUNCTION pg_temp.wp_pack(claims jsonb, p_from text, p_to text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.wp_as(claims, format('SELECT public.get_accountant_pack(%L::date, %L::date)', p_from, p_to))
$$;

CREATE FUNCTION pg_temp.wp_canc_of(pack jsonb, num text) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
  SELECT c FROM jsonb_array_elements(pack#>'{data,cancellations}') c WHERE c->>'number' = num LIMIT 1
$$;

-- Replaces accountant_packs with the given [{from, to, minutes}] (relative to cancel_at) and returns SRT/201's cancellation reason.
CREATE FUNCTION pg_temp.wp_reason(p_packs jsonb, p_from date, p_to date) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text; x timestamptz := '2025-11-03T11:00:00+05:30';
BEGIN
  SET LOCAL session_replication_role = replica;
  DELETE FROM warehouse_security.accountant_packs;
  INSERT INTO warehouse_security.accountant_packs(period_from, period_to, made_at)
    SELECT (e->>'from')::date, (e->>'to')::date, x + (e->>'minutes')::numeric * interval '1 minute'
      FROM jsonb_array_elements(p_packs) e;
  RESET session_replication_role;
  SELECT c->>'reason' INTO r
    FROM jsonb_array_elements(warehouse_security.accountant_pack_cancellations(p_from, p_to, '2026-02-15T10:00:00+05:30'::timestamptz)) c
   WHERE c->>'number' = 'SRT/201';
  RETURN COALESCE(r, 'none');
END $$;

-- ===== Auth, SMS, profiles and catalog/GST setup =====
INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'),
  ('demo_auth_enabled', 'false')
  ON CONFLICT (key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config
   SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
       msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST'
 WHERE id = (SELECT id FROM public.sms_config ORDER BY id DESC LIMIT 1);

SELECT warehouse_security.bootstrap_first_admin('9888882031', 'Wider Pack Admin') AS admin_user \gset
SELECT id AS admin_profile FROM public.user_profiles WHERE auth_user_id = :'admin_user'::uuid \gset
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
  (gen_random_uuid(), '919888882032', 'Wider Pack Supervisor', 'supervisor', true, 'approved'),
  (gen_random_uuid(), '919888882033', 'Wider Pack Staff', 'staff', true, 'approved'),
  (gen_random_uuid(), '919888882034', 'Wider Pack Customer User', 'customer', true, 'approved');

SELECT pg_temp.wp_login('9888882031') AS admin_claims \gset
SELECT pg_temp.wp_login('919888882032') AS sup_claims \gset
SELECT pg_temp.wp_login('919888882033') AS staff_claims \gset
SELECT pg_temp.wp_login('919888882034') AS cust_claims \gset
SELECT set_config('wp.admin_claims', :'admin_claims', true) AS c1 \gset

INSERT INTO public.customers(name, mobile, gst, state)
  VALUES ('Wider Pack Traders', '9888882035', '24DDDDD3333D1Z5', 'Gujarat')
  RETURNING id AS cust_id \gset
INSERT INTO public.items(name, packaging) VALUES ('Wider Pack Sesame', 'Bag') RETURNING id AS item_id \gset
INSERT INTO public.users_customers_new(user_profile_id, customer_id, active)
  SELECT id, :'cust_id'::uuid, true FROM public.user_profiles WHERE mobile = '919888882034';

SELECT pg_temp.wp_assert(pg_temp.wp_as(:'admin_claims'::jsonb, format($q$SELECT public.replace_item_rates(%L::uuid, NULL, 'monthly', '2025-01-01'::date,
  '[{"weight_min":0,"weight_max":100,"unit_price":5,"labour_rate":1,"tax_percent":5}]'::jsonb)$q$, :'item_id'))->>'success' = 'true', 'rates');
SELECT pg_temp.wp_assert(pg_temp.wp_as(:'admin_claims'::jsonb,
  $q$SELECT public.set_gst_details('{"registered":true,"gstin":"24AAAAA0000A1Z5","address":"1 Demo Road, Demo City","legal_name":"Wider Pack Cold Storage"}'::jsonb)$q$)->>'success' = 'true',
  'GST details');

-- ===== GRN, dispatches and FY 2025-26 invoices =====
CREATE FUNCTION pg_temp.wp_disp(p_no text, p_date text, p_gr uuid, p_cust uuid, p_qty int) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE r jsonb; v_id uuid;
BEGIN
  PERFORM set_config('request.jwt.claims', current_setting('wp.admin_claims'), true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  r := public.create_dispatch_with_stock_check(
    jsonb_build_object('customer_id', p_cust, 'customer_name', 'Wider Pack Traders',
      'supervisor_id', (SELECT id FROM public.user_profiles WHERE mobile = '919888882031'),
      'supervisor_name', 'Wider Pack Admin', 'disp_date', p_date, 'disp_no', p_no),
    ARRAY[jsonb_build_object('gr_trl_id', (SELECT t.id FROM public.goodsreceived_trl t WHERE t.gr_id = p_gr), 'disp_qty', p_qty)],
    0, 'wp-disp-' || p_no);
  EXECUTE 'RESET ROLE';
  IF r->>'success' <> 'true' THEN RAISE EXCEPTION 'dispatch % failed: %', p_no, r; END IF;
  SELECT t.id INTO v_id FROM public.dispatch_trl t JOIN public.dispatch d ON d.id = t.disp_id WHERE d.disp_no = p_no;
  RETURN v_id;
END $$;

CREATE FUNCTION pg_temp.wp_inv(p_no int, p_date text, p_gr uuid, p_cust uuid, p_disp uuid) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE v_id uuid := gen_random_uuid();
BEGIN
  PERFORM set_config('session_replication_role', 'replica', true);
  INSERT INTO public.invoice(id, inv_fin_year, inv_no, inv_prefix, gr_id, gr_no, customer_id, customer_name, inv_date, pricing_mode,
      labour, tax_amount, total, discount, doc_type, gst_supplier_gstin, gst_sac_storage, gst_sac_labour,
      gst_customer_gstin, gst_customer_state, gst_place_of_supply, gst_tax_head, cgst_amount, sgst_amount)
  VALUES (v_id, 2025, p_no, 'SRT/', p_gr, 'WP203-G1', p_cust, 'Wider Pack Traders', p_date::timestamptz, 'MONTHLY',
      10.00, 5.00, 105.00, 0.00, 'tax_invoice', '24AAAAA0000A1Z5', '996721', '996719',
      '24DDDDD3333D1Z5', '24', '24', 'cgst_sgst', 2.50, 2.50);
  INSERT INTO public.invoice_trl(invoice_id, disp_trl_id, duration, no_of_days, labour_rate, charge, tax, gst_treatment,
      taxable_value, line_tax, cgst_amount, sgst_amount)
  VALUES (v_id, p_disp, 1, 30, 1.00, 90.00, 5, 'taxable', 100.00, 5.00, 2.50, 2.50);
  PERFORM set_config('session_replication_role', 'origin', true);
  RETURN v_id;
END $$;

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.wp_assert(public.save_grn(
  p_sender_name => 'Fixture Sender', p_supervisor_id => :'admin_profile'::uuid, p_supervisor_name => 'Wider Pack Admin',
  p_gr_no => 'WP203-G1', p_date => '2025-09-15T12:00:00+05:30'::timestamptz,
  p_customer_id => :'cust_id'::uuid, p_customer_name => 'Wider Pack Traders', p_pricing_mode => 'MONTHLY',
  p_idempotency_key => 'wp203-grn-1',
  p_items => jsonb_build_array(jsonb_build_object(
    'item_id', :'item_id', 'item_name', 'Wider Pack Sesame', 'packaging', 'Bag', 'qty', 100, 'weight', 50, 'rack', 'WP1'))
)->>'success' = 'true', 'fixture GRN');
RESET ROLE;
SELECT id AS grn_id FROM public.goodsreceived WHERE gr_no = 'WP203-G1' \gset

SELECT pg_temp.wp_disp('WP203-D1', '2025-10-04', :'grn_id'::uuid, :'cust_id'::uuid, 10) AS d_oct \gset
SELECT pg_temp.wp_disp('WP203-D2', '2025-11-10', :'grn_id'::uuid, :'cust_id'::uuid, 10) AS d_nov \gset
SELECT pg_temp.wp_disp('WP203-D3', '2026-01-10', :'grn_id'::uuid, :'cust_id'::uuid, 10) AS d_jan \gset
SELECT pg_temp.wp_disp('WP203-D4', '2026-02-10', :'grn_id'::uuid, :'cust_id'::uuid, 10) AS d_feb \gset

-- SRT/201 (5 Oct 2025) is cancelled on 3 Nov 2025; SRT/202 (Nov), SRT/203 (Jan), SRT/204 (Feb) keep each month non-empty.
SELECT pg_temp.wp_inv(201, '2025-10-05T12:00:00+05:30', :'grn_id'::uuid, :'cust_id'::uuid, :'d_oct'::uuid) AS inv_oct \gset
SELECT pg_temp.wp_inv(202, '2025-11-15T12:00:00+05:30', :'grn_id'::uuid, :'cust_id'::uuid, :'d_nov'::uuid) AS inv_nov \gset
SELECT pg_temp.wp_inv(203, '2026-01-15T12:00:00+05:30', :'grn_id'::uuid, :'cust_id'::uuid, :'d_jan'::uuid) AS inv_jan \gset
SELECT pg_temp.wp_inv(204, '2026-02-15T12:00:00+05:30', :'grn_id'::uuid, :'cust_id'::uuid, :'d_feb'::uuid) AS inv_feb \gset

-- Cancel SRT/201 through cancel_invoice, then backdate cancelled_at to 3 Nov 2025 11:00 IST.
SELECT pg_temp.wp_as(:'admin_claims'::jsonb, format($q$SELECT public.cancel_invoice(%L::uuid, 'Entered twice', NULL)$q$, :'inv_oct')) AS c_oct \gset
SELECT pg_temp.wp_assert(:'c_oct'::jsonb->>'success' = 'true', 'SRT/201 cancelled: ' || :'c_oct');
SET LOCAL session_replication_role = replica;
UPDATE public.invoice SET cancelled_at = '2025-11-03T11:00:00+05:30' WHERE id = :'inv_oct'::uuid;
RESET session_replication_role;

-- ===== W1. Card scenario: Oct pack (1 Nov) -> cancel (3 Nov) -> Q3 wider pack (2 Jan) carries it -> Jan pack omits it =====
SELECT pg_temp.wp_pack(:'admin_claims'::jsonb, '2025-10-01', '2025-10-31') AS pack_oct \gset
SELECT pg_temp.wp_assert(:'pack_oct'::jsonb->>'success' = 'true', 'W1 fixture: Oct pack made: ' || left(:'pack_oct', 200));
SET LOCAL session_replication_role = replica;
UPDATE warehouse_security.accountant_packs
   SET made_at = '2025-11-01T10:00:00+05:30'
 WHERE period_from = '2025-10-01' AND period_to = '2025-10-31';
RESET session_replication_role;

-- Q3 wider pack (1 Oct - 31 Dec) made 2 Jan carries SRT/201 as in_period.
SELECT pg_temp.wp_pack(:'admin_claims'::jsonb, '2025-10-01', '2025-12-31') AS pack_q3 \gset
SELECT pg_temp.wp_assert(:'pack_q3'::jsonb->>'success' = 'true'
  AND pg_temp.wp_canc_of(:'pack_q3'::jsonb, 'SRT/201')->>'reason' = 'in_period'
  AND pg_temp.wp_canc_of(:'pack_q3'::jsonb, 'SRT/201')->>'cancelled_on' = '2025-11-03',
  'W1: wider Q3 pack (1 Oct-31 Dec) carries SRT/201 as in_period: ' || left(:'pack_q3', 300));
SET LOCAL session_replication_role = replica;
UPDATE warehouse_security.accountant_packs
   SET made_at = '2026-01-02T10:00:00+05:30'
 WHERE period_from = '2025-10-01' AND period_to = '2025-12-31';
RESET session_replication_role;

-- Jan pack (1 Jan - 31 Jan) made after Q3 omits SRT/201 (both admin and supervisor).
SELECT pg_temp.wp_pack(:'admin_claims'::jsonb, '2026-01-01', '2026-01-31') AS pack_jan_adm \gset
SELECT pg_temp.wp_pack(:'sup_claims'::jsonb, '2026-01-01', '2026-01-31') AS pack_jan_sup \gset
SELECT pg_temp.wp_assert(:'pack_jan_adm'::jsonb->>'success' = 'true'
  AND pg_temp.wp_canc_of(:'pack_jan_adm'::jsonb, 'SRT/201') IS NULL
  AND jsonb_array_length(:'pack_jan_adm'::jsonb#>'{data,cancellations}') = 0,
  'W1: Jan pack (admin) omits SRT/201 already carried by wider Q3 pack: ' || (:'pack_jan_adm'::jsonb#>'{data,cancellations}')::text);
SELECT pg_temp.wp_assert(:'pack_jan_sup'::jsonb->>'success' = 'true'
  AND pg_temp.wp_canc_of(:'pack_jan_sup'::jsonb, 'SRT/201') IS NULL,
  'W1: Jan pack (supervisor) omits SRT/201 already carried by wider Q3 pack: ' || (:'pack_jan_sup'::jsonb#>'{data,cancellations}')::text);

-- ===== W2. Earlier-ending or same-period pack made after cancel does NOT stop repeat (Option B / WH-158 criterion 14) =====
-- W2a: Same-period remake of Oct (1 Oct-31 Oct) made after cancel on 5 Nov still lets Jan carry SRT/201 as exported.
SET LOCAL session_replication_role = replica;
DELETE FROM warehouse_security.accountant_packs;
INSERT INTO warehouse_security.accountant_packs(period_from, period_to, made_at)
  VALUES ('2025-10-01', '2025-10-31', '2025-11-01T10:00:00+05:30');
RESET session_replication_role;

SELECT pg_temp.wp_pack(:'admin_claims'::jsonb, '2025-10-01', '2025-10-31') AS pack_oct_remake \gset
SELECT pg_temp.wp_assert(:'pack_oct_remake'::jsonb->>'success' = 'true'
  AND pg_temp.wp_canc_of(:'pack_oct_remake'::jsonb, 'SRT/201')->>'reason' = 'in_period',
  'W2a: remade Oct pack carries SRT/201 as in_period');
SET LOCAL session_replication_role = replica;
UPDATE warehouse_security.accountant_packs
   SET made_at = '2025-11-05T10:00:00+05:30'
 WHERE period_from = '2025-10-01' AND period_to = '2025-10-31' AND made_at > '2025-11-03T11:00:00+05:30';
RESET session_replication_role;

SELECT pg_temp.wp_pack(:'admin_claims'::jsonb, '2026-01-01', '2026-01-31') AS pack_jan_after_remake \gset
SELECT pg_temp.wp_assert(:'pack_jan_after_remake'::jsonb->>'success' = 'true'
  AND pg_temp.wp_canc_of(:'pack_jan_after_remake'::jsonb, 'SRT/201')->>'reason' = 'exported',
  'W2a: remaking same Oct (1 Oct-31 Oct) after cancel keeps WH-158 crit 14 — Jan still lists SRT/201 as exported: '
  || (:'pack_jan_after_remake'::jsonb#>'{data,cancellations}')::text);

-- W2b: Earlier-ending packs made after cancel (Sep 1-30 Sep, and 1 Sep-15 Oct which covers doc_date 5 Oct but ends before 31 Oct)
-- also do NOT stop Jan from listing SRT/201 as exported.
SET LOCAL session_replication_role = replica;
DELETE FROM warehouse_security.accountant_packs;
INSERT INTO warehouse_security.accountant_packs(period_from, period_to, made_at) VALUES
  ('2025-10-01', '2025-10-31', '2025-11-01T10:00:00+05:30'),
  ('2025-09-01', '2025-09-30', '2025-11-05T10:00:00+05:30'),
  ('2025-09-01', '2025-10-15', '2025-11-06T10:00:00+05:30');
RESET session_replication_role;

SELECT pg_temp.wp_pack(:'admin_claims'::jsonb, '2026-01-01', '2026-01-31') AS pack_jan_after_earlier \gset
SELECT pg_temp.wp_assert(:'pack_jan_after_earlier'::jsonb->>'success' = 'true'
  AND pg_temp.wp_canc_of(:'pack_jan_after_earlier'::jsonb, 'SRT/201')->>'reason' = 'exported',
  'W2b: earlier-ending packs (Sep, 1 Sep-15 Oct) after cancel do NOT stop Jan listing SRT/201 as exported: '
  || (:'pack_jan_after_earlier'::jsonb#>'{data,cancellations}')::text);

-- ===== W3. Helper boundary cases: 10-minute cancel slack, b.period_to < p_from, minimal wider period, multi-pack a =====
-- Wider Q3 pack (1 Oct-31 Dec) made within the 10-minute slack (+5m, and exact +10m boundary) does NOT suppress Jan.
SELECT pg_temp.wp_assert(
  pg_temp.wp_reason('[{"from":"2025-10-01","to":"2025-10-31","minutes":-2880},{"from":"2025-10-01","to":"2025-12-31","minutes":5}]',
    '2026-01-01', '2026-01-31') = 'exported',
  'W3: wider Q3 pack made 5 minutes after cancel (within 10m slack) does NOT stop Jan');
SELECT pg_temp.wp_assert(
  pg_temp.wp_reason('[{"from":"2025-10-01","to":"2025-10-31","minutes":-2880},{"from":"2025-10-01","to":"2025-12-31","minutes":10}]',
    '2026-01-01', '2026-01-31') = 'exported',
  'W3: wider Q3 pack made at exact 10m slack boundary does NOT stop Jan');

-- Wider Q3 pack made after slack (+15m) with b.period_to (31 Dec) > a.period_to (31 Oct) AND < p_from (1 Jan) DOES stop Jan.
SELECT pg_temp.wp_assert(
  pg_temp.wp_reason('[{"from":"2025-10-01","to":"2025-10-31","minutes":-2880},{"from":"2025-10-01","to":"2025-12-31","minutes":15}]',
    '2026-01-01', '2026-01-31') = 'none',
  'W3: wider Q3 pack made 15m after cancel (past slack, period_to < p_from) stops Jan');

-- Minimal wider pack (b.period_to = 1 Nov = a.period_to + 1 day) past slack stops Jan.
SELECT pg_temp.wp_assert(
  pg_temp.wp_reason('[{"from":"2025-10-01","to":"2025-10-31","minutes":-2880},{"from":"2025-10-01","to":"2025-11-01","minutes":15}]',
    '2026-01-01', '2026-01-31') = 'none',
  'W3: wider pack ending 1 day after Oct (1 Oct-1 Nov) past slack stops Jan');

-- Wider pack whose period_to reaches or passes p_from (1 Jan or 31 Jan) does NOT satisfy b.period_to < p_from -> Jan still carries it.
SELECT pg_temp.wp_assert(
  pg_temp.wp_reason('[{"from":"2025-10-01","to":"2025-10-31","minutes":-2880},{"from":"2025-10-01","to":"2026-01-01","minutes":1440}]',
    '2026-01-01', '2026-01-31') = 'exported',
  'W3: wider pack ending on p_from (1 Jan) does NOT satisfy b.period_to < p_from');
SELECT pg_temp.wp_assert(
  pg_temp.wp_reason('[{"from":"2025-10-01","to":"2025-10-31","minutes":-2880},{"from":"2025-10-01","to":"2026-01-31","minutes":1440}]',
    '2026-01-01', '2026-01-31') = 'exported',
  'W3: wider pack ending after p_from (31 Jan) does NOT satisfy b.period_to < p_from');

-- Multiple pre-cancel covering packs (a1 ending 31 Oct, a2 ending 2 Nov): a later pack ending 1 Nov is wider than a1 but NOT wider than a2.
SELECT pg_temp.wp_assert(
  pg_temp.wp_reason('[{"from":"2025-10-01","to":"2025-10-31","minutes":-2880},{"from":"2025-10-01","to":"2025-11-02","minutes":-1440},{"from":"2025-10-01","to":"2025-11-01","minutes":15}]',
    '2026-01-01', '2026-01-31') = 'exported',
  'W3: pack ending between two pre-cancel packs (1 Nov vs 31 Oct / 2 Nov) does not satisfy all a -> exported');
SELECT pg_temp.wp_assert(
  pg_temp.wp_reason('[{"from":"2025-10-01","to":"2025-10-31","minutes":-2880},{"from":"2025-10-01","to":"2025-11-02","minutes":-1440},{"from":"2025-10-01","to":"2025-12-31","minutes":15}]',
    '2026-01-01', '2026-01-31') = 'none',
  'W3: Q3 pack ending strictly after widest pre-cancel pack (31 Dec > 2 Nov) -> none');

-- ===== W4. Existing authorization & privilege guards =====
SELECT pg_temp.wp_as(:'staff_claims'::jsonb, $q$SELECT public.get_accountant_pack('2026-01-01'::date, '2026-01-31'::date)$q$) AS pack_staff,
       pg_temp.wp_as(:'cust_claims'::jsonb, $q$SELECT public.get_accountant_pack('2026-01-01'::date, '2026-01-31'::date)$q$) AS pack_cust \gset
SELECT pg_temp.wp_assert(
  :'pack_staff'::jsonb->>'state' = '42501'
  AND :'pack_cust'::jsonb->>'state' = '42501',
  'W4: staff and customer refused on get_accountant_pack (42501): staff=' || :'pack_staff' || ', cust=' || :'pack_cust');

SELECT pg_temp.wp_assert(
  NOT has_function_privilege('public', 'warehouse_security.accountant_pack_cancellations(date,date,timestamptz)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'warehouse_security.accountant_pack_cancellations(date,date,timestamptz)', 'EXECUTE')
  AND NOT has_function_privilege('authenticated', 'warehouse_security.accountant_pack_cancellations(date,date,timestamptz)', 'EXECUTE')
  AND NOT has_function_privilege('service_role', 'warehouse_security.accountant_pack_cancellations(date,date,timestamptz)', 'EXECUTE')
  AND (SELECT pg_get_userbyid(proowner) = 'supabase_admin'
         FROM pg_proc
        WHERE oid = 'warehouse_security.accountant_pack_cancellations(date,date,timestamptz)'::regprocedure),
  'W4: helper remains owned by supabase_admin with EXECUTE revoked from all app/public roles');

ROLLBACK;
\echo 'WH-203 accountant pack wider period cancellation checks passed.'
