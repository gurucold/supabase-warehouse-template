-- WH-580, migration topic "grn prefixes stock quantity": get_grn_prefixes_with_stock also answers stock_quantity for each prefix, the sum of
-- goodsreceived_trl.stock over the lines the count uses (stock above 0, GRN not deleted, the customer filter, the same prefix rule).
-- prefix and grn_count stay as they were; the access stays as it was (administrators, supervisors and staff; a customer account is refused).
-- stock is an integer column, so there is no fractional case.
-- Fixture (written as the setup role, with the stock figures set directly):
--   customer K: ZQ1 lines 300, 250 and 0 | ZQ2 line 350 | zq3 line 1 | ZQ4 lines 0 and 0 (all dispatched) | ZQ5 line 500, deleted
--               AQ1 five lines of 7      | BQ1 line 0 (all dispatched) | CQ1 line 9, deleted
--               -> AQ: 1 GRN, 35     ZQ: 3 GRNs, 901     (no BQ, no CQ)
--   customer L: ZQ9 line 40 | LQ1 lines 2 and 3            -> LQ: 1 GRN, 5      ZQ: 1 GRN, 40
--   customer M: MQ1 line 0                                 -> nothing
-- An entry is written here as prefix:grn_count:stock_quantity.
-- Fictional data; runs only in migrations.sh's disposable, network-disabled database. Every row rolls back.
\set ON_ERROR_STOP on
BEGIN;
CREATE FUNCTION pg_temp.gq_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'grn prefixes stock quantity: %', label; END IF; END $$;
CREATE FUNCTION pg_temp.gq_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE challenge jsonb; login jsonb; claims jsonb;
BEGIN
  challenge := public.operator_prepare_otp(phone);
  PERFORM pg_temp.gq_assert(challenge->>'success' = 'true', 'challenge for ' || phone);
  PERFORM public.operator_finish_otp((challenge#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  login := public.operator_verify_otp(phone, challenge#>>'{data,otp_code}');
  PERFORM pg_temp.gq_assert(login#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', s.id)
    INTO claims FROM public.user_profiles p JOIN warehouse_security.refresh_sessions s ON s.user_id = p.auth_user_id
    WHERE p.mobile = warehouse_security.normalize_phone(phone) ORDER BY s.created_at DESC LIMIT 1;
  RETURN claims;
END $$;
-- The function's answer for a signed-in user (p_customer null = every customer).
CREATE FUNCTION pg_temp.gq_call(claims jsonb, p_customer uuid) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  PERFORM set_config('request.jwt.claims', claims::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN answer := public.get_grn_prefixes_with_stock(p_customer);
  EXCEPTION WHEN OTHERS THEN answer := jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE); END;
  EXECUTE 'RESET ROLE';
  RETURN answer;
END $$;
-- An answer's entries as prefix:grn_count:stock_quantity, in the order sent (the figures as the JSON text has them).
CREATE FUNCTION pg_temp.gq_list(answer jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg((e->>'prefix') || ':' || (e->>'grn_count') || ':' || COALESCE(e->>'stock_quantity', 'absent'), ',' ORDER BY n), '')
  FROM jsonb_array_elements(answer->'data') WITH ORDINALITY AS t(e, n) $$;
-- The entries the rule gives, from the tables: the count as before the migration (different GRNs with a line in stock) and the sum of those lines.
CREATE FUNCTION pg_temp.gq_from_tables(p_customer uuid) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(prefix || ':' || grns || ':' || stock, ',' ORDER BY prefix), '')
  FROM (SELECT COALESCE(NULLIF(upper(btrim(substring(g.gr_no from '^[^0-9]*'))), ''), left(btrim(g.gr_no), 1)) AS prefix,
               count(DISTINCT g.id) AS grns, sum(t.stock) AS stock
        FROM public.goodsreceived g JOIN public.goodsreceived_trl t ON t.gr_id = g.id
        WHERE g.deleted_at IS NULL AND t.stock > 0 AND btrim(COALESCE(g.gr_no, '')) <> '' AND (p_customer IS NULL OR g.customer_id = p_customer)
        GROUP BY 1) s $$;
INSERT INTO warehouse_security.auth_config(key, value) VALUES
 ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'), ('auth_mode', 'operator'), ('demo_auth_enabled', 'false')
 ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
 msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST';
SELECT warehouse_security.bootstrap_first_admin('9888885801', 'Stock Sum Administrator');
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
 (gen_random_uuid(), '919888885802', 'Stock Sum Supervisor', 'supervisor', true, 'approved'),
 (gen_random_uuid(), '919888885803', 'Stock Sum Staff', 'staff', true, 'approved'),
 (gen_random_uuid(), '919888885804', 'Stock Sum Account', 'customer', true, 'approved');
SELECT pg_temp.gq_login('9888885801') AS admin \gset
SELECT pg_temp.gq_login('9888885802') AS supervisor \gset
SELECT pg_temp.gq_login('9888885803') AS staff \gset
SELECT pg_temp.gq_login('9888885804') AS account \gset
-- Numbers are free text here (the facility's numbering is not what this test is about).
SELECT warehouse_security.apply_document_numbering('grn', '{"scheme":"free"}', NULL) AS _ \gset
INSERT INTO public.customers(name, mobile) VALUES ('Stock Sum Cold K', '9888885811') RETURNING id AS k \gset
INSERT INTO public.customers(name, mobile) VALUES ('Stock Sum Cold L', '9888885812') RETURNING id AS l \gset
INSERT INTO public.customers(name, mobile) VALUES ('Stock Sum Cold M', '9888885813') RETURNING id AS m \gset
INSERT INTO public.items(name, packaging) VALUES ('Stock Sum Garlic', 'Bag') RETURNING id AS garlic \gset
-- The customer account is K's own account: it is refused all the same.
INSERT INTO public.users_customers_new(user_profile_id, customer_id, active)
 SELECT id, :'k'::uuid, true FROM public.user_profiles WHERE mobile = '919888885804';
INSERT INTO public.goodsreceived(gr_no, customer_id, customer_name, date)
 SELECT v.gr_no, CASE v.c WHEN 'k' THEN :'k'::uuid WHEN 'l' THEN :'l'::uuid ELSE :'m'::uuid END, 'Stock Sum Cold ' || upper(v.c), now() - interval '2 days'
 FROM (VALUES ('ZQ1', 'k'), ('ZQ2', 'k'), ('zq3', 'k'), ('ZQ4', 'k'), ('ZQ5', 'k'), ('AQ1', 'k'), ('BQ1', 'k'), ('CQ1', 'k'),
              ('ZQ9', 'l'), ('LQ1', 'l'), ('MQ1', 'm')) v(gr_no, c);
INSERT INTO public.goodsreceived_trl(gr_id, item_id, item_name, qty, stock, package_mark)
 SELECT g.id, :'garlic'::uuid, 'Stock Sum Garlic', v.qty, v.stock, v.gr_no || '-' || v.n
 FROM (VALUES ('ZQ1', 1, 300, 300), ('ZQ1', 2, 400, 250), ('ZQ1', 3, 50, 0), ('ZQ2', 1, 350, 350), ('zq3', 1, 20, 1),
              ('ZQ4', 1, 60, 0), ('ZQ4', 2, 70, 0), ('ZQ5', 1, 500, 500),
              ('AQ1', 1, 7, 7), ('AQ1', 2, 7, 7), ('AQ1', 3, 7, 7), ('AQ1', 4, 7, 7), ('AQ1', 5, 7, 7),
              ('BQ1', 1, 80, 0), ('CQ1', 1, 9, 9),
              ('ZQ9', 1, 40, 40), ('LQ1', 1, 2, 2), ('LQ1', 2, 5, 3), ('MQ1', 1, 15, 0)) v(gr_no, n, qty, stock)
 JOIN public.goodsreceived g ON g.gr_no = v.gr_no AND g.customer_id IN (:'k'::uuid, :'l'::uuid, :'m'::uuid);
UPDATE public.goodsreceived SET deleted_at = now() WHERE gr_no IN ('ZQ5', 'CQ1') AND customer_id = :'k'::uuid;
SELECT pg_temp.gq_assert((SELECT count(*) || '/' || sum(t.stock) FROM public.goodsreceived g JOIN public.goodsreceived_trl t ON t.gr_id = g.id
  WHERE g.customer_id IN (:'k'::uuid, :'l'::uuid, :'m'::uuid)) = '19/1490', 'fixture: nineteen lines holding 1490 in all, deleted GRNs included');
SELECT pg_temp.gq_assert((SELECT count(*) FROM public.goodsreceived WHERE customer_id = :'k'::uuid AND deleted_at IS NOT NULL) = 2, 'fixture: two deleted GRNs');

SELECT pg_temp.gq_call(:'admin'::jsonb, :'k'::uuid) AS ak \gset
SELECT pg_temp.gq_call(:'admin'::jsonb, :'l'::uuid) AS al \gset
SELECT pg_temp.gq_call(:'admin'::jsonb, :'m'::uuid) AS am \gset
SELECT pg_temp.gq_call(:'admin'::jsonb, NULL) AS aa \gset
SELECT pg_temp.gq_call(:'supervisor'::jsonb, :'k'::uuid) AS sk \gset
SELECT pg_temp.gq_call(:'staff'::jsonb, :'k'::uuid) AS tk \gset
SELECT pg_temp.gq_call(:'staff'::jsonb, NULL) AS ta \gset
SELECT pg_temp.gq_call(:'account'::jsonb, :'k'::uuid) AS ck \gset
SELECT pg_temp.gq_call(:'account'::jsonb, NULL) AS ca \gset

-- Q1 The exact sum: several GRNs and several lines of one series are added up; a line with stock 0, a GRN with nothing left and a deleted GRN
--    add nothing to the sum and nothing to the count; a series with nothing left (BQ) or only a deleted GRN (CQ) is not sent. Ordered by prefix.
SELECT pg_temp.gq_assert(:'ak'::jsonb->>'success' = 'true', 'Q1 the administrator is answered: ' || :'ak');
SELECT pg_temp.gq_assert(pg_temp.gq_list(:'ak'::jsonb) = 'AQ:1:35,ZQ:3:901', 'Q1 customer K is AQ:1:35,ZQ:3:901, the server answered ' || pg_temp.gq_list(:'ak'::jsonb));
-- Q2 The count is the number of different GRNs, not of lines (AQ1 has five lines in stock), while the sum takes every one of those lines.
SELECT pg_temp.gq_assert((SELECT (e->>'grn_count') || '/' || (e->>'stock_quantity') FROM jsonb_array_elements(:'ak'::jsonb->'data') e WHERE e->>'prefix' = 'AQ') = '1/35',
 'Q2 one GRN with five lines of 7 is 1 GRN and 35: ' || :'ak');
-- Q3 Every entry of every answer has exactly the three keys; stock_quantity and grn_count are JSON numbers, whole and above 0.
SELECT pg_temp.gq_assert((SELECT count(*) = 4 + jsonb_array_length(:'aa'::jsonb->'data') AND bool_and(
    (SELECT array_agg(k ORDER BY k) FROM jsonb_object_keys(e) k) = ARRAY['grn_count', 'prefix', 'stock_quantity']
    AND jsonb_typeof(e->'stock_quantity') = 'number' AND jsonb_typeof(e->'grn_count') = 'number' AND jsonb_typeof(e->'prefix') = 'string'
    AND (e->>'stock_quantity') ~ '^[1-9][0-9]*$' AND (e->>'grn_count') ~ '^[1-9][0-9]*$')
  FROM (SELECT jsonb_array_elements(a->'data') AS e FROM (VALUES (:'ak'::jsonb), (:'al'::jsonb), (:'aa'::jsonb)) v(a)) s),
 'Q3 every entry is {prefix, grn_count, stock_quantity} with whole JSON numbers above 0: ' || :'ak' || :'al' || :'aa');
-- Q4 The customer filter holds for both figures: L's ZQ is its own GRN and stock, K's is not in it, and K's answer has none of L's.
SELECT pg_temp.gq_assert(pg_temp.gq_list(:'al'::jsonb) = 'LQ:1:5,ZQ:1:40', 'Q4 customer L is LQ:1:5,ZQ:1:40, the server answered ' || pg_temp.gq_list(:'al'::jsonb));
-- Q5 A customer with nothing in stock: an empty list, not an entry with 0 or null.
SELECT pg_temp.gq_assert(:'am'::jsonb->>'success' = 'true' AND :'am'::jsonb->'data' = '[]'::jsonb, 'Q5 customer M has no entry: ' || :'am');
-- Q6 Without a customer: every customer's lines. ZQ is K's and L's together; the whole answer is what the tables give (count as before the migration).
SELECT pg_temp.gq_assert(:'aa'::jsonb->>'success' = 'true', 'Q6 the all-customers answer: ' || :'aa');
SELECT pg_temp.gq_assert((SELECT (e->>'grn_count')::int >= 4 AND (e->>'stock_quantity')::bigint >= 941 FROM jsonb_array_elements(:'aa'::jsonb->'data') e WHERE e->>'prefix' = 'ZQ'),
 'Q6 ZQ of all customers holds K''s and L''s (4 GRNs, 941): ' || :'aa');
SELECT pg_temp.gq_assert(pg_temp.gq_list(:'aa'::jsonb) = pg_temp.gq_from_tables(NULL),
 'Q6 all customers: the tables give ' || pg_temp.gq_from_tables(NULL) || ', the server answered ' || pg_temp.gq_list(:'aa'::jsonb));
SELECT pg_temp.gq_assert((SELECT sum((e->>'stock_quantity')::bigint) FROM jsonb_array_elements(:'aa'::jsonb->'data') e)
 = (SELECT sum(t.stock) FROM public.goodsreceived g JOIN public.goodsreceived_trl t ON t.gr_id = g.id WHERE g.deleted_at IS NULL AND btrim(COALESCE(g.gr_no, '')) <> ''),
 'Q6 the sums add up to all the stock of the GRNs that are not deleted: ' || :'aa');
-- Q7 grn_count is what it was before the migration for the same rows (different GRNs with a line in stock, per prefix).
SELECT pg_temp.gq_assert(pg_temp.gq_list(:'ak'::jsonb) = pg_temp.gq_from_tables(:'k'::uuid) AND pg_temp.gq_list(:'al'::jsonb) = pg_temp.gq_from_tables(:'l'::uuid),
 'Q7 K and L as the tables give them: ' || pg_temp.gq_from_tables(:'k'::uuid) || ' and ' || pg_temp.gq_from_tables(:'l'::uuid));
-- Q8 A supervisor and staff are answered as the administrator is, with a customer and without.
SELECT pg_temp.gq_assert(:'sk'::jsonb = :'ak'::jsonb, 'Q8 a supervisor reads the same as the administrator: ' || :'sk');
SELECT pg_temp.gq_assert(:'tk'::jsonb = :'ak'::jsonb, 'Q8 staff read the same as the administrator: ' || :'tk');
SELECT pg_temp.gq_assert(:'ta'::jsonb = :'aa'::jsonb, 'Q8 staff read the same all-customers answer: ' || :'ta');
-- Q9 A customer account is refused as before, for its own customer too, and is sent no figure (the function answers the refusal, it does not raise).
SELECT pg_temp.gq_assert(:'ck'::jsonb->>'success' = 'false' AND :'ck'::jsonb#>>'{error,details}' = '42501' AND jsonb_typeof(:'ck'::jsonb->'data') = 'null'
  AND :'ck'::jsonb::text NOT LIKE '%stock_quantity%' AND :'ck'::jsonb::text NOT LIKE '%901%', 'Q9 a customer account is refused its own customer''s series (42501): ' || :'ck');
SELECT pg_temp.gq_assert(:'ca'::jsonb->>'success' = 'false' AND :'ca'::jsonb#>>'{error,details}' = '42501' AND jsonb_typeof(:'ca'::jsonb->'data') = 'null'
  AND :'ca'::jsonb::text NOT LIKE '%stock_quantity%', 'Q9 a customer account is refused every customer''s series (42501): ' || :'ca');
-- Q10 The figures follow the stock: 100 more leave ZQ2 and ZQ1's first line empties; then zq3's last one leaves and the GRN drops out of the count.
UPDATE public.goodsreceived_trl SET stock = 250 WHERE package_mark = 'ZQ2-1';
UPDATE public.goodsreceived_trl SET stock = 0 WHERE package_mark = 'ZQ1-1';
SELECT pg_temp.gq_assert(pg_temp.gq_list(pg_temp.gq_call(:'staff'::jsonb, :'k'::uuid)) = 'AQ:1:35,ZQ:3:501',
 'Q10 after 400 left two ZQ lines K is AQ:1:35,ZQ:3:501, the server answered ' || pg_temp.gq_list(pg_temp.gq_call(:'staff'::jsonb, :'k'::uuid)));
UPDATE public.goodsreceived_trl SET stock = 0 WHERE package_mark = 'zq3-1';
SELECT pg_temp.gq_assert(pg_temp.gq_list(pg_temp.gq_call(:'staff'::jsonb, :'k'::uuid)) = 'AQ:1:35,ZQ:2:500',
 'Q10 after zq3 emptied K is AQ:1:35,ZQ:2:500, the server answered ' || pg_temp.gq_list(pg_temp.gq_call(:'staff'::jsonb, :'k'::uuid)));
ROLLBACK;
