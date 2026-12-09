-- WH-578, migration topic "dues subtract unmatched payments": the Statement and "Customer dues" take a customer's payments that are matched to
-- no invoice off what is due on the invoices. Cases B1, B2 and B4 to B14 of the contract (acceptance check 3 was withdrawn: no B3).
--   unpaid    = what is due on the customer's live invoices, as before
--   unmatched = the customer's payments with no invoice, never below 0
--   taken off = the smaller of the two; due = unpaid - taken off; advance = unmatched - taken off
-- An answer's five amounts are written here as
--   invoices_unpaid_amount / unlinked_paid_amount / unlinked_taken_off_amount / invoices_amount / advance_paid_amount
-- with two decimals; "absent" is a key the answer does not have, "null" a key sent as null.
-- Written BEFORE the build. A wrong fixture stops the suite at once ("fixture: ..."); the cases are all run and the suite fails at the end
-- with the list of every case that did not hold and what the server answered, so one run shows them all.
-- An unmatched payment is a row with no invoice and no paid_on, as the import writes one. Invoices are inserted as the setup role with their
-- totals (one GRN header without lots each, so the customer has no goods). Fictional data; runs only in migrations.sh's disposable,
-- network-disabled database. All rows roll back.
\set ON_ERROR_STOP on
BEGIN;
-- For case B11 only (an unmatched row below 0, older data): taken away before any row of this transaction is written; it rolls back.
ALTER TABLE public.payments DROP CONSTRAINT IF EXISTS payments_amount_positive;
CREATE FUNCTION pg_temp.du_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'dues subtract unmatched, fixture: %', label; END IF; END $$;
CREATE TEMP TABLE du_result(seq serial PRIMARY KEY, id text NOT NULL, ok boolean NOT NULL, detail text) ON COMMIT DROP;
CREATE FUNCTION pg_temp.du_check(p_id text, p_ok boolean, p_detail text) RETURNS void LANGUAGE sql AS $$
  INSERT INTO du_result(id, ok, detail) VALUES (p_id, COALESCE(p_ok, false), p_detail) $$;
CREATE FUNCTION pg_temp.du_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.du_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.du_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
    WHERE p.mobile = warehouse_security.normalize_phone(phone) ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
END $$;
-- One statement as a signed-in user; a refusal is answered as { raised, state }.
CREATE FUNCTION pg_temp.du_as(claims jsonb, statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  PERFORM set_config('request.jwt.claims', claims::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN answer := jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE); END;
  EXECUTE 'RESET ROLE';
  RETURN answer;
END $$;
CREATE FUNCTION pg_temp.du_statement(claims jsonb, p_customer uuid) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.du_as(claims, format('SELECT public.get_customer_statement(%L::uuid)', p_customer)) $$;
CREATE FUNCTION pg_temp.du_dues(claims jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.du_as(claims, 'SELECT public.get_customer_dues()') $$;
CREATE FUNCTION pg_temp.du_dues_for(claims jsonb, p_customer uuid) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.du_as(claims, format('SELECT public.get_customer_dues_for(%L::uuid)', p_customer)) $$;
-- A customer's row of the list (null when the list does not have the customer), and an invoice's row of a statement.
CREATE FUNCTION pg_temp.du_row(dues jsonb, p_customer uuid) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_path_query_first(dues, '$.customers[*] ? (@.customer_id == $c)', jsonb_build_object('c', p_customer::text)) $$;
CREATE FUNCTION pg_temp.du_invoice_row(statement jsonb, p_invoice uuid) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_path_query_first(statement, '$.invoices[*] ? (@.id == $i)', jsonb_build_object('i', p_invoice::text)) $$;
-- One amount as text with two decimals (an amount with more decimals is shown as sent, so it never equals an expected text).
CREATE FUNCTION pg_temp.du_amt(a jsonb, k text) RETURNS text LANGUAGE sql AS $$
  SELECT CASE WHEN a IS NULL OR jsonb_typeof(a) <> 'object' THEN 'no answer'
              WHEN NOT a ? k THEN 'absent'
              WHEN jsonb_typeof(a->k) = 'null' THEN 'null'
              WHEN jsonb_typeof(a->k) <> 'number' THEN 'not a number'
              WHEN (a->>k)::numeric = round((a->>k)::numeric, 2) THEN round((a->>k)::numeric, 2)::text
              ELSE a->>k END $$;
-- The five amounts of a statement (its due is figures.invoices_amount) or of a dues row.
CREATE FUNCTION pg_temp.du_five(a jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT pg_temp.du_amt(a, 'invoices_unpaid_amount') || ' / ' || pg_temp.du_amt(a, 'unlinked_paid_amount') || ' / ' || pg_temp.du_amt(a, 'unlinked_taken_off_amount')
         || ' / ' || pg_temp.du_amt(CASE WHEN a ? 'figures' THEN a->'figures' ELSE a END, 'invoices_amount') || ' / ' || pg_temp.du_amt(a, 'advance_paid_amount') $$;
CREATE FUNCTION pg_temp.du_expect_five(p_id text, a jsonb, expected text) RETURNS void LANGUAGE sql AS $$
  SELECT pg_temp.du_check(p_id, pg_temp.du_five(a) = expected, format('expected %s, the server answered %s', expected, pg_temp.du_five(a))) $$;
CREATE FUNCTION pg_temp.du_same_keys(o jsonb, keys text[]) RETURNS boolean LANGUAGE sql AS $$
  SELECT (SELECT array_agg(k ORDER BY k) FROM jsonb_object_keys(o) k) = (SELECT array_agg(k ORDER BY k) FROM unnest(keys) k) $$;
CREATE FUNCTION pg_temp.du_keys(o jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE((SELECT string_agg(k, ',' ORDER BY k) FROM jsonb_object_keys(o) k), 'no object') $$;
-- The rule itself: 'due / taken_off / advance' as the function answers them (numeric(14,2): two decimals in the text).
CREATE FUNCTION pg_temp.du_rule(p_unpaid numeric, p_unmatched numeric) RETURNS text LANGUAGE plpgsql AS $$
DECLARE v text;
BEGIN
  EXECUTE 'SELECT r.due::text || '' / '' || r.taken_off::text || '' / '' || r.advance::text FROM warehouse_security.due_after_unmatched($1, $2) r'
    INTO v USING p_unpaid, p_unmatched;
  RETURN COALESCE(v, 'no row');
EXCEPTION WHEN undefined_function THEN RETURN 'there is no function warehouse_security.due_after_unmatched(numeric, numeric)';
END $$;
CREATE FUNCTION pg_temp.du_expect_rule(p_unpaid numeric, p_unmatched numeric, expected text) RETURNS void LANGUAGE sql AS $$
  SELECT pg_temp.du_check(format('B13 due_after_unmatched(%s, %s)', COALESCE(p_unpaid::text, 'NULL'), COALESCE(p_unmatched::text, 'NULL')),
    pg_temp.du_rule(p_unpaid, p_unmatched) = expected, format('expected %s, got %s', expected, pg_temp.du_rule(p_unpaid, p_unmatched))) $$;

-- ===== the set =====
INSERT INTO warehouse_security.auth_config(key, value) VALUES
 ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'), ('auth_mode', 'operator'), ('demo_auth_enabled', 'false')
 ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
 msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST';
SELECT warehouse_security.bootstrap_first_admin('9888889501', 'Dues Subtract Administrator') AS boot \gset
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
 (gen_random_uuid(), '919888889502', 'Dues Subtract Staff', 'staff', true, 'approved'),
 (gen_random_uuid(), '919888889503', 'Dues Subtract Account K', 'customer', true, 'approved');
SELECT pg_temp.du_login('9888889501') AS admin \gset
SELECT pg_temp.du_login('9888889502') AS staff \gset
SELECT pg_temp.du_login('9888889503') AS account \gset
SELECT id AS admin_profile FROM public.user_profiles WHERE mobile = '919888889501' \gset
SELECT warehouse_security.business_date(now()) AS today \gset
SELECT warehouse_security.financial_year(:'today'::date) AS fin_year \gset
INSERT INTO public.customers(name, mobile) VALUES ('Dues Subtract Kappa', '9888889511') RETURNING id AS k \gset
INSERT INTO public.customers(name, mobile) VALUES ('Dues Subtract Lambda', '9888889512') RETURNING id AS l \gset
INSERT INTO public.customers(name, mobile) VALUES ('Dues Subtract Mu', '9888889513') RETURNING id AS m \gset
INSERT INTO public.customers(name, mobile) VALUES ('Dues Subtract Nu', '9888889514') RETURNING id AS n \gset
INSERT INTO public.customers(name, mobile) VALUES ('Dues Subtract Pi', '9888889515') RETURNING id AS p \gset
INSERT INTO public.customers(name, mobile) VALUES ('Dues Subtract Rho', '9888889516') RETURNING id AS q \gset
INSERT INTO public.customers(name, mobile) VALUES ('Dues Subtract Sigma', '9888889517') RETURNING id AS r \gset
INSERT INTO public.customers(name, mobile) VALUES ('Dues Subtract Tau', '9888889518') RETURNING id AS s \gset
INSERT INTO public.users_customers_new(user_profile_id, customer_id, active)
 SELECT pr.id, :'k'::uuid, true FROM public.user_profiles pr WHERE pr.mobile = '919888889503';

-- A live invoice of a total for a customer, on its own GRN header without lots; answers the invoice's id.
CREATE FUNCTION pg_temp.du_invoice(p_no integer, p_customer uuid, p_total numeric) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE v_gr uuid; v_id uuid; v_name text;
BEGIN
  SELECT c.name INTO v_name FROM public.customers c WHERE c.id = p_customer;
  INSERT INTO public.goodsreceived(gr_no, customer_id, customer_name, date) VALUES ('DU' || p_no, p_customer, v_name, now() - interval '30 days') RETURNING id INTO v_gr;
  INSERT INTO public.invoice(inv_fin_year, inv_no, gr_id, gr_no, customer_id, customer_name, inv_date, labour, tax_amount, total, discount)
  VALUES (warehouse_security.financial_year(warehouse_security.business_date(now())), 578000 + p_no, v_gr, 'DU' || p_no, p_customer, v_name, now() - interval '20 days', 0, 0, p_total, 0)
  RETURNING id INTO v_id;
  RETURN v_id;
END $$;
-- A payment matched to no invoice, as the import writes one (no invoice, no paid_on).
CREATE FUNCTION pg_temp.du_unmatched(p_no text, p_customer uuid, p_amount numeric) RETURNS void LANGUAGE sql AS $$
  INSERT INTO public.payments(payment_no, payment_date, customer_id, customer_name, amount, payment_mode)
  SELECT p_no, now() - interval '5 days', c.id, c.name, p_amount, 'cash' FROM public.customers c WHERE c.id = p_customer $$;

-- M's goods: 10 bags received 40 days ago at a general rate, all in store, so M has an in-store figure.
INSERT INTO public.items(name, packaging) VALUES ('Dues Subtract Potato', 'Bag') RETURNING id AS item \gset
SELECT pg_temp.du_as(:'admin'::jsonb, format($q$SELECT public.replace_item_rates(%L::uuid, NULL, 'monthly', %L::date,
  '[{"weight_min":0,"weight_max":100,"unit_price":5,"labour_rate":2,"tax_percent":5}]'::jsonb)$q$, :'item', (:'today'::date - 600)::text)) AS rate \gset
SELECT pg_temp.du_assert(:'rate'::jsonb->>'success' = 'true', 'the rate is saved: ' || :'rate');
SELECT pg_temp.du_as(:'admin'::jsonb, format($q$SELECT public.save_grn(p_sender_name=>'Fixture Sender',p_supervisor_id=>%L::uuid,p_supervisor_name=>'Fixture Supervisor',
  p_gr_no=>'DUES1',p_date=>%L::timestamptz,p_customer_id=>%L::uuid,p_customer_name=>'Dues Subtract Mu',p_pricing_mode=>'MONTHLY',p_idempotency_key=>'du-578-grn',
  p_items=>%L::jsonb)$q$, :'admin_profile', (:'today'::date - 40)::text || 'T12:00:00Z', :'m',
  jsonb_build_array(jsonb_build_object('item_id', :'item', 'item_name', 'Dues Subtract Potato', 'packaging', 'Bag', 'qty', 10, 'weight', 50, 'rack', 'R1'))::text)) AS grn \gset
SELECT pg_temp.du_assert(:'grn'::jsonb->>'success' = 'true', 'M''s GRN is saved: ' || :'grn');

-- Record payments on.
SELECT pg_temp.du_as(:'admin'::jsonb, 'SELECT public.set_record_payments(true)') AS pay_on \gset
SELECT pg_temp.du_assert(:'pay_on'::jsonb->>'success' = 'true' AND warehouse_security.payments_enabled(), 'Record payments is on: ' || :'pay_on');

-- Before any invoice of this suite: the list is answered, M is on it with an in-store figure, and the total to compare with later.
SELECT pg_temp.du_dues(:'admin'::jsonb) AS d0 \gset
SELECT pg_temp.du_assert(:'d0'::jsonb->>'success' = 'true', 'the dues list is answered: ' || :'d0');
SELECT (:'d0'::jsonb#>>'{totals,invoices_amount}')::numeric AS total0 \gset
SELECT COALESCE((pg_temp.du_row(:'d0'::jsonb, :'m'::uuid)->>'not_invoiced_in_store')::numeric, 0) AS m_store \gset
SELECT pg_temp.du_assert(:'m_store'::numeric > 0, 'M has an in-store figure above 0 before its invoice: ' || :'m_store');

-- ===== B13: the rule =====
SELECT pg_temp.du_expect_rule(5000, 1000, '4000.00 / 1000.00 / 0.00');
SELECT pg_temp.du_expect_rule(5000, 6000, '0.00 / 5000.00 / 1000.00');
SELECT pg_temp.du_expect_rule(0, 250.50, '0.00 / 0.00 / 250.50');
SELECT pg_temp.du_expect_rule(99.99, 0, '99.99 / 0.00 / 0.00');
SELECT pg_temp.du_expect_rule(NULL, NULL, '0.00 / 0.00 / 0.00');
-- Not an RPC: immutable, and neither anon nor authenticated may call it.
SELECT pg_temp.du_check('B13 due_after_unmatched is immutable and not callable by anon or authenticated',
  (SELECT count(*) = 1 AND bool_and(f.provolatile = 'i' AND NOT has_function_privilege('anon', f.oid, 'EXECUTE') AND NOT has_function_privilege('authenticated', f.oid, 'EXECUTE'))
     FROM pg_proc f JOIN pg_namespace ns ON ns.oid = f.pronamespace WHERE ns.nspname = 'warehouse_security' AND f.proname = 'due_after_unmatched'),
  (SELECT 'functions of that name: ' || count(*) || COALESCE('; volatility ' || string_agg(f.provolatile::text, ',') || '; anon ' || string_agg(has_function_privilege('anon', f.oid, 'EXECUTE')::text, ',')
          || '; authenticated ' || string_agg(has_function_privilege('authenticated', f.oid, 'EXECUTE')::text, ','), '')
     FROM pg_proc f JOIN pg_namespace ns ON ns.oid = f.pronamespace WHERE ns.nspname = 'warehouse_security' AND f.proname = 'due_after_unmatched'));

-- ===== B1: K owes 5000.00 on one invoice and has 1000.00 unmatched: due 4000.00 =====
SELECT pg_temp.du_invoice(1, :'k'::uuid, 5000.00) AS inv_k \gset
SELECT pg_temp.du_unmatched('DU-K-1', :'k'::uuid, 1000.00);
SELECT pg_temp.du_assert((warehouse_security.invoice_payment_state(:'inv_k'::uuid)->>'due_amount')::numeric = 5000.00
  AND warehouse_security.unlinked_payments_total(:'k'::uuid, NULL, NULL) = 1000.00, 'K has 5000.00 unpaid on its invoice and 1000.00 unmatched');
SELECT pg_temp.du_statement(:'admin'::jsonb, :'k'::uuid) AS st_k, pg_temp.du_dues_for(:'admin'::jsonb, :'k'::uuid) AS for_k, pg_temp.du_dues(:'admin'::jsonb) AS d1 \gset
SELECT pg_temp.du_assert(:'st_k'::jsonb->>'success' = 'true' AND :'for_k'::jsonb->>'success' = 'true' AND :'d1'::jsonb->>'success' = 'true',
  'K''s statement, K''s dues and the list are answered: ' || :'st_k' || :'for_k');
SELECT pg_temp.du_assert((:'st_k'::jsonb#>>'{figures,not_invoiced_left}')::numeric = 0 AND (:'st_k'::jsonb#>>'{figures,not_invoiced_in_store}')::numeric = 0, 'K has no goods: ' || :'st_k');
SELECT pg_temp.du_expect_five('B1 statement', :'st_k'::jsonb, '5000.00 / 1000.00 / 1000.00 / 4000.00 / 0.00');
SELECT pg_temp.du_expect_five('B1 dues row (get_customer_dues_for)', :'for_k'::jsonb->'customer', '5000.00 / 1000.00 / 1000.00 / 4000.00 / 0.00');
SELECT pg_temp.du_expect_five('B1 dues row (get_customer_dues)', pg_temp.du_row(:'d1'::jsonb, :'k'::uuid), '5000.00 / 1000.00 / 1000.00 / 4000.00 / 0.00');
SELECT pg_temp.du_check('B1 K is listed', (:'for_k'::jsonb->>'listed')::boolean AND pg_temp.du_row(:'d1'::jsonb, :'k'::uuid) IS NOT NULL, 'listed: ' || COALESCE(:'for_k'::jsonb->>'listed', 'absent'));
-- The invoice itself does not change: still 5000.00 due, nothing paid.
SELECT pg_temp.du_check('B1 the invoice row keeps due_amount 5000.00 and payment_status due',
  (SELECT (i->>'due_amount')::numeric = 5000.00 AND (i->>'paid_amount')::numeric = 0 AND i->>'payment_status' = 'due' AND (i->>'total')::numeric = 5000.00
     FROM (SELECT pg_temp.du_invoice_row(:'st_k'::jsonb, :'inv_k'::uuid) AS i) x),
  'the invoice row: ' || COALESCE(pg_temp.du_invoice_row(:'st_k'::jsonb, :'inv_k'::uuid)::text, 'not in the statement'));

-- ===== B10: a cancelled invoice of 700.00 and a deleted one of 300.00 add nothing =====
SELECT pg_temp.du_invoice(2, :'k'::uuid, 700.00) AS inv_k_cancelled, pg_temp.du_invoice(3, :'k'::uuid, 300.00) AS inv_k_deleted \gset
UPDATE public.invoice SET cancelled_at = now(), cancelled_by = :'admin_profile'::uuid, cancel_reason = 'Fixture: raised by mistake' WHERE id = :'inv_k_cancelled'::uuid;
UPDATE public.invoice SET deleted_at = now() WHERE id = :'inv_k_deleted'::uuid;
SELECT pg_temp.du_assert((SELECT count(*) = 3 AND count(*) FILTER (WHERE cancelled_at IS NOT NULL) = 1 AND count(*) FILTER (WHERE deleted_at IS NOT NULL) = 1
  FROM public.invoice WHERE customer_id = :'k'::uuid), 'K has one live, one cancelled and one deleted invoice');
SELECT pg_temp.du_statement(:'admin'::jsonb, :'k'::uuid) AS st_k10, pg_temp.du_dues_for(:'admin'::jsonb, :'k'::uuid) AS for_k10 \gset
SELECT pg_temp.du_expect_five('B10 statement, with a cancelled and a deleted invoice', :'st_k10'::jsonb, '5000.00 / 1000.00 / 1000.00 / 4000.00 / 0.00');
SELECT pg_temp.du_expect_five('B10 dues row, with a cancelled and a deleted invoice', :'for_k10'::jsonb->'customer', '5000.00 / 1000.00 / 1000.00 / 4000.00 / 0.00');

-- ===== B4: N has 2000.00 recorded on its invoice of 5000.00 and no unmatched payment: nothing changes but the new keys =====
SELECT pg_temp.du_invoice(4, :'n'::uuid, 5000.00) AS inv_n \gset
SELECT pg_temp.du_as(:'admin'::jsonb, format($q$SELECT public.record_payment(%L::uuid, %L::date, 2000.00, 'cash')$q$, :'inv_n', (:'today'::date - 10)::text)) AS paid_n \gset
SELECT pg_temp.du_assert(:'paid_n'::jsonb->>'success' = 'true', '2000.00 is recorded on N''s invoice: ' || :'paid_n');
SELECT pg_temp.du_statement(:'admin'::jsonb, :'n'::uuid) AS st_n, pg_temp.du_dues_for(:'admin'::jsonb, :'n'::uuid) AS for_n \gset
-- What both answers hold today, written out (the keys this card adds are left out of the comparison).
SELECT pg_temp.du_check('B4 every key the statement has today keeps its value',
  :'st_n'::jsonb ?& ARRAY['success','as_of','today','customer','record_payments','invoices_basis','figures','lots_without_rate','unlinked_paid_amount','left','in_store','invoices']
  AND :'st_n'::jsonb->>'success' = 'true' AND :'st_n'::jsonb->>'today' = :'today' AND (:'st_n'::jsonb->>'record_payments')::boolean AND :'st_n'::jsonb->>'invoices_basis' = 'due'
  AND :'st_n'::jsonb->'customer' = jsonb_build_object('id', :'n'::uuid, 'name', 'Dues Subtract Nu', 'active', true)
  AND :'st_n'::jsonb->'figures' = jsonb_build_object('invoices_amount', 3000.00, 'not_invoiced_left', 0, 'not_invoiced_in_store', 0)
  AND (:'st_n'::jsonb->>'lots_without_rate')::int = 0 AND (:'st_n'::jsonb->>'unlinked_paid_amount')::numeric = 0
  AND :'st_n'::jsonb->'left' = '[]'::jsonb AND :'st_n'::jsonb->'in_store' = '[]'::jsonb AND jsonb_array_length(:'st_n'::jsonb->'invoices') = 1
  AND (SELECT (i->>'total')::numeric = 5000.00 AND (i->>'paid_amount')::numeric = 2000.00 AND (i->>'due_amount')::numeric = 3000.00 AND i->>'payment_status' = 'part_paid'
         FROM (SELECT pg_temp.du_invoice_row(:'st_n'::jsonb, :'inv_n'::uuid) AS i) x),
  'the statement: ' || :'st_n');
SELECT pg_temp.du_check('B4 every key the dues row has today keeps its value',
  :'for_n'::jsonb->>'success' = 'true' AND (:'for_n'::jsonb->>'listed')::boolean AND :'for_n'::jsonb->>'invoices_basis' = 'due' AND (:'for_n'::jsonb->>'record_payments')::boolean
  AND (:'for_n'::jsonb->'customer') - ARRAY['invoices_unpaid_amount','unlinked_taken_off_amount','advance_paid_amount']
      = jsonb_build_object('customer_id', :'n'::uuid, 'name', 'Dues Subtract Nu', 'active', true, 'invoices_amount', 3000.00, 'not_invoiced_left', 0,
                           'not_invoiced_in_store', 0, 'lots_without_rate', 0, 'unlinked_paid_amount', 0),
  'the answer: ' || :'for_n');
SELECT pg_temp.du_expect_five('B4 statement: the new keys of a customer with no unmatched payment', :'st_n'::jsonb, '3000.00 / 0.00 / 0.00 / 3000.00 / 0.00');
SELECT pg_temp.du_expect_five('B4 dues row: the new keys of a customer with no unmatched payment', :'for_n'::jsonb->'customer', '3000.00 / 0.00 / 0.00 / 3000.00 / 0.00');
SELECT pg_temp.du_check('B4 the statement has today''s keys and the three new ones, no other',
  pg_temp.du_same_keys(:'st_n'::jsonb, ARRAY['success','as_of','today','customer','record_payments','invoices_basis','figures','lots_without_rate','unlinked_paid_amount','left','in_store','invoices',
    'invoices_unpaid_amount','unlinked_taken_off_amount','advance_paid_amount'])
  AND pg_temp.du_same_keys(:'st_n'::jsonb->'figures', ARRAY['invoices_amount','not_invoiced_left','not_invoiced_in_store']),
  'statement keys: ' || pg_temp.du_keys(:'st_n'::jsonb) || '; figures keys: ' || pg_temp.du_keys(:'st_n'::jsonb->'figures'));
SELECT pg_temp.du_check('B4 the dues row has today''s keys and the three new ones, no other',
  pg_temp.du_same_keys(:'for_n'::jsonb->'customer', ARRAY['customer_id','name','active','invoices_amount','not_invoiced_left','not_invoiced_in_store','lots_without_rate','unlinked_paid_amount',
    'invoices_unpaid_amount','unlinked_taken_off_amount','advance_paid_amount']),
  'row keys: ' || pg_temp.du_keys(:'for_n'::jsonb->'customer'));

-- ===== B5: the total is the sum of the lowered rows: K 4000.00 + N 3000.00 + L 2500.00 = 9500.00 =====
SELECT pg_temp.du_invoice(5, :'l'::uuid, 2500.00) AS inv_l \gset
SELECT pg_temp.du_dues(:'admin'::jsonb) AS d5 \gset
SELECT pg_temp.du_assert(:'d5'::jsonb->>'success' = 'true', 'the dues list is answered: ' || :'d5');
SELECT pg_temp.du_check('B5 the total rises by 9500.00 for K (4000.00), N (3000.00) and L (2500.00), and is the sum of the rows',
  (:'d5'::jsonb#>>'{totals,invoices_amount}')::numeric - :'total0'::numeric = 9500.00
  AND (:'d5'::jsonb#>>'{totals,invoices_amount}')::numeric = (SELECT sum((c->>'invoices_amount')::numeric) FROM jsonb_array_elements(:'d5'::jsonb->'customers') c)
  AND (pg_temp.du_row(:'d5'::jsonb, :'k'::uuid)->>'invoices_amount')::numeric = 4000.00 AND (pg_temp.du_row(:'d5'::jsonb, :'n'::uuid)->>'invoices_amount')::numeric = 3000.00
  AND (pg_temp.du_row(:'d5'::jsonb, :'l'::uuid)->>'invoices_amount')::numeric = 2500.00,
  format('the total rose by %s; rows K %s, N %s, L %s; sum of all rows %s', (:'d5'::jsonb#>>'{totals,invoices_amount}')::numeric - :'total0'::numeric,
    pg_temp.du_row(:'d5'::jsonb, :'k'::uuid)->>'invoices_amount', pg_temp.du_row(:'d5'::jsonb, :'n'::uuid)->>'invoices_amount', pg_temp.du_row(:'d5'::jsonb, :'l'::uuid)->>'invoices_amount',
    (SELECT sum((c->>'invoices_amount')::numeric) FROM jsonb_array_elements(:'d5'::jsonb->'customers') c)));
SELECT pg_temp.du_check('B5 the totals gain no key', pg_temp.du_same_keys(:'d5'::jsonb->'totals', ARRAY['invoices_amount','not_invoiced_left','not_invoiced_in_store']),
  'totals keys: ' || pg_temp.du_keys(:'d5'::jsonb->'totals'));

-- ===== B12: K's own account sees B1's figures; staff and the account are refused what they are refused today =====
SELECT pg_temp.du_statement(:'account'::jsonb, :'k'::uuid) AS st_account \gset
SELECT pg_temp.du_assert(:'st_account'::jsonb->>'success' = 'true', 'K''s account reads K''s statement: ' || :'st_account');
SELECT pg_temp.du_expect_five('B12 the customer account''s own statement', :'st_account'::jsonb, '5000.00 / 1000.00 / 1000.00 / 4000.00 / 0.00');
SELECT pg_temp.du_check('B12 the account''s statement equals the administrator''s',
  (:'st_account'::jsonb - 'as_of') = (pg_temp.du_statement(:'admin'::jsonb, :'k'::uuid) - 'as_of'), 'the account''s: ' || :'st_account');
SELECT pg_temp.du_check('B12 staff are refused the statement (42501)', pg_temp.du_statement(:'staff'::jsonb, :'k'::uuid)->>'state' = '42501',
  pg_temp.du_statement(:'staff'::jsonb, :'k'::uuid)::text);
SELECT pg_temp.du_check('B12 a customer account is refused get_customer_dues (42501)', pg_temp.du_dues(:'account'::jsonb)->>'state' = '42501', pg_temp.du_dues(:'account'::jsonb)::text);
SELECT pg_temp.du_check('B12 a customer account is refused get_customer_dues_for (42501)', pg_temp.du_dues_for(:'account'::jsonb, :'k'::uuid)->>'state' = '42501',
  pg_temp.du_dues_for(:'account'::jsonb, :'k'::uuid)::text);
SELECT pg_temp.du_check('B12 a customer account is refused another customer''s statement (42501)', pg_temp.du_statement(:'account'::jsonb, :'l'::uuid)->>'state' = '42501',
  pg_temp.du_statement(:'account'::jsonb, :'l'::uuid)::text);

-- ===== B2: a second unmatched payment of 5000.00 (6000.00 in all): due 0.00, 1000.00 paid in advance =====
SELECT pg_temp.du_unmatched('DU-K-2', :'k'::uuid, 5000.00);
SELECT pg_temp.du_assert(warehouse_security.unlinked_payments_total(:'k'::uuid, NULL, NULL) = 6000.00, 'K has 6000.00 unmatched');
SELECT pg_temp.du_statement(:'admin'::jsonb, :'k'::uuid) AS st_k2, pg_temp.du_dues_for(:'admin'::jsonb, :'k'::uuid) AS for_k2, pg_temp.du_dues(:'admin'::jsonb) AS d2 \gset
SELECT pg_temp.du_assert(:'st_k2'::jsonb->>'success' = 'true' AND :'for_k2'::jsonb->>'success' = 'true' AND :'d2'::jsonb->>'success' = 'true', 'K''s answers after the second payment: ' || :'st_k2' || :'for_k2');
SELECT pg_temp.du_expect_five('B2 statement', :'st_k2'::jsonb, '5000.00 / 6000.00 / 5000.00 / 0.00 / 1000.00');
SELECT pg_temp.du_expect_five('B2 dues row (get_customer_dues_for)', :'for_k2'::jsonb->'customer', '5000.00 / 6000.00 / 5000.00 / 0.00 / 1000.00');

-- ===== B7: K owes nothing on any figure and has only an advance: not on the list; its own answer and its statement still open =====
SELECT pg_temp.du_check('B7 K is absent from get_customer_dues', pg_temp.du_row(:'d2'::jsonb, :'k'::uuid) IS NULL,
  'K''s row: ' || COALESCE(pg_temp.du_row(:'d2'::jsonb, :'k'::uuid)::text, 'none'));
SELECT pg_temp.du_check('B7 get_customer_dues_for(K) answers listed false', :'for_k2'::jsonb->>'listed' = 'false', 'listed: ' || COALESCE(:'for_k2'::jsonb->>'listed', 'absent'));
SELECT pg_temp.du_check('B7 K''s statement still lists the invoice with 5000.00 due',
  (SELECT (i->>'due_amount')::numeric = 5000.00 AND i->>'payment_status' = 'due' FROM (SELECT pg_temp.du_invoice_row(:'st_k2'::jsonb, :'inv_k'::uuid) AS i) x),
  'the invoice row: ' || COALESCE(pg_temp.du_invoice_row(:'st_k2'::jsonb, :'inv_k'::uuid)::text, 'not in the statement'));
-- B5, second half: with K covered the total is N 3000.00 + L 2500.00 = 5500.00; K's advance of 1000.00 is not taken off it.
SELECT pg_temp.du_check('B5 with K fully covered the total rises by 5500.00 only (the advance is not taken off it)',
  (:'d2'::jsonb#>>'{totals,invoices_amount}')::numeric - :'total0'::numeric = 5500.00
  AND (:'d2'::jsonb#>>'{totals,invoices_amount}')::numeric = (SELECT sum((c->>'invoices_amount')::numeric) FROM jsonb_array_elements(:'d2'::jsonb->'customers') c),
  format('the total rose by %s; sum of all rows %s', (:'d2'::jsonb#>>'{totals,invoices_amount}')::numeric - :'total0'::numeric,
    (SELECT sum((c->>'invoices_amount')::numeric) FROM jsonb_array_elements(:'d2'::jsonb->'customers') c)));

-- ===== B8: M is as K (5000.00 unpaid, 6000.00 unmatched) and has stock in store: listed, due 0.00, advance 1000.00, the in-store figure as before =====
SELECT pg_temp.du_invoice(6, :'m'::uuid, 5000.00) AS inv_m \gset
SELECT pg_temp.du_unmatched('DU-M-1', :'m'::uuid, 1000.00), pg_temp.du_unmatched('DU-M-2', :'m'::uuid, 5000.00);
SELECT pg_temp.du_dues(:'admin'::jsonb) AS d8, pg_temp.du_dues_for(:'admin'::jsonb, :'m'::uuid) AS for_m \gset
SELECT pg_temp.du_assert(:'d8'::jsonb->>'success' = 'true' AND :'for_m'::jsonb->>'success' = 'true', 'M''s answers: ' || :'for_m');
SELECT pg_temp.du_expect_five('B8 M''s row on the list', pg_temp.du_row(:'d8'::jsonb, :'m'::uuid), '5000.00 / 6000.00 / 5000.00 / 0.00 / 1000.00');
SELECT pg_temp.du_check('B8 M is listed with its in-store figure unchanged',
  (:'for_m'::jsonb->>'listed')::boolean AND (pg_temp.du_row(:'d8'::jsonb, :'m'::uuid)->>'not_invoiced_in_store')::numeric = :'m_store'::numeric
  AND (pg_temp.du_row(:'d8'::jsonb, :'m'::uuid)->>'not_invoiced_left')::numeric = 0,
  format('listed %s; in store %s (before: %s)', :'for_m'::jsonb->>'listed', pg_temp.du_row(:'d8'::jsonb, :'m'::uuid)->>'not_invoiced_in_store', :'m_store'));

-- ===== B6: the order runs on the lowered figure: P (5000.00 unpaid, 4500.00 unmatched: due 500.00), Q 3000.00, R 1000.00 → Q, R, P =====
SELECT pg_temp.du_invoice(7, :'p'::uuid, 5000.00) AS inv_p, pg_temp.du_invoice(8, :'q'::uuid, 3000.00) AS inv_q, pg_temp.du_invoice(9, :'r'::uuid, 1000.00) AS inv_r \gset
SELECT pg_temp.du_unmatched('DU-P-1', :'p'::uuid, 4500.00);
SELECT pg_temp.du_dues(:'admin'::jsonb) AS d6 \gset
SELECT pg_temp.du_assert(:'d6'::jsonb->>'success' = 'true', 'the dues list is answered: ' || :'d6');
SELECT pg_temp.du_expect_five('B6 P''s row', pg_temp.du_row(:'d6'::jsonb, :'p'::uuid), '5000.00 / 4500.00 / 4500.00 / 500.00 / 0.00');
SELECT pg_temp.du_check('B6 the list orders Q (3000.00), R (1000.00), P (500.00)',
  (SELECT array_agg(c.entry->>'customer_id' ORDER BY c.place) FROM jsonb_array_elements(:'d6'::jsonb->'customers') WITH ORDINALITY c(entry, place)
    WHERE c.entry->>'customer_id' IN (:'p', :'q', :'r')) = ARRAY[:'q', :'r', :'p']::text[],
  'the order: ' || COALESCE((SELECT string_agg((c.entry->>'name') || ' ' || (c.entry->>'invoices_amount'), ', ' ORDER BY c.place)
    FROM jsonb_array_elements(:'d6'::jsonb->'customers') WITH ORDINALITY c(entry, place) WHERE c.entry->>'customer_id' IN (:'p', :'q', :'r')), 'none of the three listed'));

-- ===== B14: for every customer of the set, the dues row's five amounts are the statement's five, and the three sums hold =====
SELECT pg_temp.du_check('B14 each customer''s dues row and statement give the same five amounts, and due + taken off = unpaid, taken off + advance = unmatched, due or advance is 0',
  bool_and(x.row_five = x.statement_five AND x.row_five !~ 'absent|null|no answer|not a number'
    AND (x.r->>'invoices_amount')::numeric + (x.r->>'unlinked_taken_off_amount')::numeric = (x.r->>'invoices_unpaid_amount')::numeric
    AND (x.r->>'unlinked_taken_off_amount')::numeric + (x.r->>'advance_paid_amount')::numeric = (x.r->>'unlinked_paid_amount')::numeric
    AND ((x.r->>'invoices_amount')::numeric = 0 OR (x.r->>'advance_paid_amount')::numeric = 0)),
  string_agg(format('%s: row %s, statement %s', x.name, x.row_five, x.statement_five), '; ' ORDER BY x.name))
  FROM (SELECT c.name, f.r, pg_temp.du_five(f.r) AS row_five, pg_temp.du_five(pg_temp.du_statement(:'admin'::jsonb, c.id)) AS statement_five
          FROM public.customers c CROSS JOIN LATERAL (SELECT pg_temp.du_dues_for(:'admin'::jsonb, c.id)->'customer' AS r) f
         WHERE c.id IN (:'k', :'l', :'m', :'n', :'p', :'q', :'r')) x;

-- ===== B9: Record payments off: nothing is taken off; the figure is this year's invoiced total and the four payment amounts are null =====
SELECT pg_temp.du_as(:'admin'::jsonb, 'SELECT public.set_record_payments(false)') AS pay_off \gset
SELECT pg_temp.du_assert(:'pay_off'::jsonb->>'success' = 'true' AND NOT warehouse_security.payments_enabled(), 'Record payments is off: ' || :'pay_off');
SELECT pg_temp.du_statement(:'admin'::jsonb, :'k'::uuid) AS st_k9, pg_temp.du_dues_for(:'admin'::jsonb, :'k'::uuid) AS for_k9 \gset
SELECT pg_temp.du_assert(:'st_k9'::jsonb->>'success' = 'true' AND :'for_k9'::jsonb->>'success' = 'true', 'K''s answers with payments off: ' || :'st_k9' || :'for_k9');
SELECT pg_temp.du_check('B9 payments off: the basis is "invoiced"', :'st_k9'::jsonb->>'invoices_basis' = 'invoiced' AND :'for_k9'::jsonb->>'invoices_basis' = 'invoiced'
  AND NOT (:'st_k9'::jsonb->>'record_payments')::boolean, format('statement %s, dues %s', :'st_k9'::jsonb->>'invoices_basis', :'for_k9'::jsonb->>'invoices_basis'));
SELECT pg_temp.du_expect_five('B9 payments off: statement (invoiced 5000.00, the payment amounts null)', :'st_k9'::jsonb, 'null / null / null / 5000.00 / null');
SELECT pg_temp.du_expect_five('B9 payments off: dues row (invoiced 5000.00, the payment amounts null)', :'for_k9'::jsonb->'customer', 'null / null / null / 5000.00 / null');
SELECT pg_temp.du_check('B9 payments off: K is listed by its invoiced total', :'for_k9'::jsonb->>'listed' = 'true', 'listed: ' || COALESCE(:'for_k9'::jsonb->>'listed', 'absent'));
SELECT pg_temp.du_as(:'admin'::jsonb, 'SELECT public.set_record_payments(true)') AS pay_on_again \gset
SELECT pg_temp.du_assert(:'pay_on_again'::jsonb->>'success' = 'true' AND warehouse_security.payments_enabled(), 'Record payments is on again: ' || :'pay_on_again');

-- ===== B11: an unmatched sum below 0 counts as 0: it never raises the due =====
SELECT pg_temp.du_check('B11 due_after_unmatched(5000, -500) takes nothing off and adds nothing', pg_temp.du_rule(5000, -500) = '5000.00 / 0.00 / 0.00',
  'expected 5000.00 / 0.00 / 0.00, got ' || pg_temp.du_rule(5000, -500));
-- S owes 5000.00 and has unmatched rows of 1000.00 and -1500.00. Since migration 139 the table refuses an amount of 0 or less
-- (payments_amount_positive), so such a row can only be older data: the check was taken away at the top of this transaction to place one.
SELECT pg_temp.du_invoice(10, :'s'::uuid, 5000.00) AS inv_s \gset
SELECT pg_temp.du_unmatched('DU-S-1', :'s'::uuid, 1000.00), pg_temp.du_unmatched('DU-S-2', :'s'::uuid, -1500.00);
SELECT pg_temp.du_assert(warehouse_security.unlinked_payments_total(:'s'::uuid, NULL, NULL) = -500.00, 'S has an unmatched sum of -500.00');
SELECT pg_temp.du_statement(:'admin'::jsonb, :'s'::uuid) AS st_s, pg_temp.du_dues_for(:'admin'::jsonb, :'s'::uuid) AS for_s \gset
SELECT pg_temp.du_assert(:'st_s'::jsonb->>'success' = 'true' AND :'for_s'::jsonb->>'success' = 'true', 'S''s answers: ' || :'st_s' || :'for_s');
SELECT pg_temp.du_expect_five('B11 statement, unmatched sum -500.00', :'st_s'::jsonb, '5000.00 / -500.00 / 0.00 / 5000.00 / 0.00');
SELECT pg_temp.du_expect_five('B11 dues row, unmatched sum -500.00', :'for_s'::jsonb->'customer', '5000.00 / -500.00 / 0.00 / 5000.00 / 0.00');

-- ===== the result =====
DO $$
DECLARE v_failed text; v_count integer; v_all integer;
BEGIN
  SELECT count(*), count(*) FILTER (WHERE NOT ok), string_agg(format(E'\n  [%s] %s', id, detail), '' ORDER BY seq) FILTER (WHERE NOT ok)
    INTO v_all, v_count, v_failed FROM du_result;
  IF v_all < 40 THEN RAISE EXCEPTION 'dues subtract unmatched: only % checks ran', v_all; END IF;
  IF v_count > 0 THEN RAISE EXCEPTION 'dues subtract unmatched (WH-578): % of % checks failed:%', v_count, v_all, v_failed; END IF;
END $$;
ROLLBACK;
\echo 'Dues subtract unmatched payments (WH-578): the rule, the statement, the dues rows, list, order and total, payments off and a sum below 0 passed.'
