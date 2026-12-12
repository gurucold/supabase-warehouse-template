-- WH-17 (migration topic "grn list page first"): page-first rewrite of public.get_grn_list with
-- four supporting indexes and SET jit TO 'off'.
-- Covers:
--   1. The 4 indexes on public.goodsreceived and public.goodsreceived_trl, plus function settings/grants.
--   2. Exact JSON envelope, item keys, 0-item GRN (LEFT JOIN), weight*stock math, invoice_state & imported flags.
--   3. All 3 query paths (unfiltered header sort, filtered header sort, aggregate sort) across all 6 sort fields
--      ('date', 'gr_no', 'customer', 'qty', 'stock', 'weight') in both 'asc' and 'desc', with deterministic
--      tie-breaking (ga.gr_no ASC, ga.id ASC) and natural document_number_sort_key ordering on gr_no.
--   4. Pagination (p_limit / p_offset clamping, page slices, has_more boundary & bigint offset) where summary
--      totals reflect ALL matching GRNs, not only the current page.
--   5. Every p_filters branch (date bounds, gr_no, search_grn_no, search_customer, customer_ids, grn_ids,
--      invoiced true/false/partly_invoiced, out_of_stock, supervisor_ids) + empty result set.
--   6. Error codes (INVALID_SORT_FIELD, INVALID_SORT_ORDER, INVALID_DATE_RANGE) & role/authorization checks
--      (admin/supervisor/staff allowed; customer & unauthenticated refused by authorize_rpc; anon no EXECUTE).
-- Fictional data; runs only in migrations.sh's disposable, network-disabled database; every row rolls back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.pf_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF NOT COALESCE(ok, false) THEN
    RAISE EXCEPTION 'grn list page first 17: %', label;
  END IF;
END $$;

CREATE FUNCTION pg_temp.pf_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE challenge jsonb; login jsonb; claims jsonb;
BEGIN
  challenge := public.operator_prepare_otp(phone);
  PERFORM pg_temp.pf_assert(challenge->>'success' = 'true', 'challenge for ' || phone);
  PERFORM public.operator_finish_otp((challenge#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  login := public.operator_verify_otp(phone, challenge#>>'{data,otp_code}');
  PERFORM pg_temp.pf_assert(login#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', s.id)
    INTO claims
    FROM public.user_profiles p
    JOIN warehouse_security.refresh_sessions s ON s.user_id = p.auth_user_id
   WHERE p.mobile = warehouse_security.normalize_phone(phone)
   ORDER BY s.created_at DESC
   LIMIT 1;
  RETURN claims;
END $$;

CREATE FUNCTION pg_temp.pf_as(claims jsonb, statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  PERFORM set_config('request.jwt.claims', COALESCE(claims::text, ''), true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN
    EXECUTE 'RESET ROLE';
    RETURN jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE);
  END;
  EXECUTE 'RESET ROLE';
  RETURN answer;
END $$;

CREATE FUNCTION pg_temp.pf_numbers(answer jsonb) RETURNS text[] LANGUAGE sql IMMUTABLE AS $$
  SELECT COALESCE(array_agg(e->>'gr_no' ORDER BY ord), '{}')
    FROM jsonb_array_elements(COALESCE(answer#>'{data,grns}', '[]'::jsonb)) WITH ORDINALITY AS t(e, ord)
   WHERE e->>'gr_no' LIKE 'GPF%'
$$;

CREATE FUNCTION pg_temp.pf_all_ids(answer jsonb) RETURNS uuid[] LANGUAGE sql IMMUTABLE AS $$
  SELECT COALESCE(array_agg((e->>'id')::uuid ORDER BY ord), '{}')
    FROM jsonb_array_elements(COALESCE(answer#>'{data,grns}', '[]'::jsonb)) WITH ORDINALITY AS t(e, ord)
$$;

CREATE FUNCTION pg_temp.pf_summary(answer jsonb) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT concat_ws('/',
    answer#>>'{data,pagination,total_count}',
    answer#>>'{data,pagination,has_more}',
    answer#>>'{data,summary,total_grns}',
    answer#>>'{data,summary,total_items}',
    answer#>>'{data,summary,total_qty}',
    answer#>>'{data,summary,total_stock}',
    answer#>>'{data,summary,total_weight}')
$$;

-- ---------------------------------------------------------------------------
-- 1. Indexes, function signature, jit=off, SECURITY DEFINER, grants
-- ---------------------------------------------------------------------------
SELECT pg_temp.pf_assert(
  (SELECT count(*) = 3
     FROM pg_indexes
    WHERE schemaname = 'public' AND tablename = 'goodsreceived'
      AND indexname IN ('idx_goodsreceived_list_date_desc', 'idx_goodsreceived_list_no_desc', 'idx_goodsreceived_list_no_asc'))
  AND (SELECT count(*) = 1
         FROM pg_indexes
        WHERE schemaname = 'public' AND tablename = 'goodsreceived_trl'
          AND indexname = 'idx_goodsreceived_trl_gr_totals'
          AND indexdef LIKE '%INCLUDE (qty, stock, weight)%')
  AND (SELECT bool_and(i.indisvalid AND i.indisready)
         FROM pg_index i
         JOIN pg_class c ON c.oid = i.indexrelid
         JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'public'
          AND c.relname IN ('idx_goodsreceived_list_date_desc', 'idx_goodsreceived_list_no_desc', 'idx_goodsreceived_list_no_asc', 'idx_goodsreceived_trl_gr_totals')),
  'all 4 WH-17 supporting indexes exist, are valid, and include expected columns');

SELECT pg_temp.pf_assert(
  count(*) = 1
  AND bool_and(p.prosecdef)
  AND bool_and('jit=off' = ANY(p.proconfig))
  AND bool_and(pg_get_functiondef(p.oid) ~ 'BEGIN\s+PERFORM warehouse_security\.authorize_rpc\(''get_grn_list'',')
  AND bool_and(has_function_privilege('authenticated', p.oid, 'EXECUTE'))
  AND bool_and(has_function_privilege('service_role', p.oid, 'EXECUTE'))
  AND bool_and(NOT has_function_privilege('anon', p.oid, 'EXECUTE'))
  AND bool_and(NOT has_function_privilege('public', p.oid, 'EXECUTE')),
  'get_grn_list is single, SECURITY DEFINER, jit=off, guarded by authorize_rpc, and granted only to authenticated/service_role')
  FROM pg_proc p
 WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'get_grn_list';

-- ---------------------------------------------------------------------------
-- 2. Fixture
-- ---------------------------------------------------------------------------
INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'),
  ('demo_auth_enabled', 'false')
  ON CONFLICT (key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config
   SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
       msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST'
 WHERE id = (SELECT id FROM public.sms_config ORDER BY id DESC LIMIT 1);

SELECT warehouse_security.bootstrap_first_admin('9888881701', 'PF Sup B') AS admin_user \gset
SELECT id AS sup_b FROM public.user_profiles WHERE auth_user_id = :'admin_user'::uuid \gset
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
  (gen_random_uuid(), '919888881702', 'PF Sup A', 'supervisor', true, 'approved'),
  (gen_random_uuid(), '919888881703', 'PF Staff', 'staff', true, 'approved'),
  (gen_random_uuid(), '919888881704', 'PF Customer', 'customer', true, 'approved');
SELECT id AS sup_a FROM public.user_profiles WHERE mobile = '919888881702' \gset
SELECT pg_temp.pf_login('9888881701') AS admin_claims \gset
SELECT pg_temp.pf_login('919888881702') AS sup_claims \gset
SELECT pg_temp.pf_login('919888881703') AS staff_claims \gset
SELECT pg_temp.pf_login('919888881704') AS cust_claims \gset

SELECT warehouse_security.apply_document_numbering('grn', '{"scheme":"free"}', NULL) AS _ \gset
INSERT INTO public.customers(name, mobile) VALUES ('PageFirst Alpha', '9888881711') RETURNING id AS alpha \gset
INSERT INTO public.customers(name, mobile) VALUES ('PageFirst Beta', '9888881712') RETURNING id AS beta \gset
INSERT INTO public.items(name, packaging) VALUES ('PageFirst Cumin', 'Bag') RETURNING id AS cumin \gset
INSERT INTO public.users_customers_new(user_profile_id, customer_id, active)
  SELECT id, :'alpha'::uuid, true FROM public.user_profiles WHERE mobile = '919888881704';

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;

-- GPF9: Alpha, sup_a, 2026-04-01 10:00 IST, 2 lines (10x5 + 20x10), 10 dispatched of line 2 -> items=2, qty=30, stock=20, weight=150
SELECT pg_temp.pf_assert(public.save_grn(
  p_gr_no => 'GPF9', p_date => '2026-04-01T10:00:00+05:30'::timestamptz,
  p_customer_id => :'alpha'::uuid, p_customer_name => 'PageFirst Alpha',
  p_sender_name => 'PF Sender', p_supervisor_id => :'sup_a'::uuid, p_supervisor_name => 'PF Sup A',
  p_pricing_mode => 'MONTHLY', p_idempotency_key => 'wh17-gpf9',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'cumin', 'item_name', 'PageFirst Cumin', 'packaging', 'Bag', 'qty', 10, 'weight', 5, 'package_mark', 'GPF9-L1'),
    jsonb_build_object('item_id', :'cumin', 'item_name', 'PageFirst Cumin', 'packaging', 'Bag', 'qty', 20, 'weight', 10, 'package_mark', 'GPF9-L2')
  ))->>'success' = 'true', 'save GPF9');

-- GPF10: Alpha, sup_a, 2026-04-01 10:00 IST (exact date tie with GPF9), 1 line (10x5), all 10 dispatched & invoiced -> items=1, qty=10, stock=0, weight=0
SELECT pg_temp.pf_assert(public.save_grn(
  p_gr_no => 'GPF10', p_date => '2026-04-01T10:00:00+05:30'::timestamptz,
  p_customer_id => :'alpha'::uuid, p_customer_name => 'PageFirst Alpha',
  p_sender_name => 'PF Sender', p_supervisor_id => :'sup_a'::uuid, p_supervisor_name => 'PF Sup A',
  p_pricing_mode => 'MONTHLY', p_idempotency_key => 'wh17-gpf10',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'cumin', 'item_name', 'PageFirst Cumin', 'packaging', 'Bag', 'qty', 10, 'weight', 5, 'package_mark', 'GPF10-L1')
  ))->>'success' = 'true', 'save GPF10');

-- GPF100: Beta, sup_b, 2026-04-02 10:00 IST, 1 line (15x10) -> items=1, qty=15, stock=15, weight=150 (ties weight with GPF9)
SELECT pg_temp.pf_assert(public.save_grn(
  p_gr_no => 'GPF100', p_date => '2026-04-02T10:00:00+05:30'::timestamptz,
  p_customer_id => :'beta'::uuid, p_customer_name => 'PageFirst Beta',
  p_sender_name => 'PF Sender', p_supervisor_id => :'sup_b'::uuid, p_supervisor_name => 'PF Sup B',
  p_pricing_mode => 'MONTHLY', p_idempotency_key => 'wh17-gpf100',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'cumin', 'item_name', 'PageFirst Cumin', 'packaging', 'Bag', 'qty', 15, 'weight', 10, 'package_mark', 'GPF100-L1')
  ))->>'success' = 'true', 'save GPF100');

-- GPF2: Beta, sup_b, 2026-04-03 10:00 IST, 1 line (30x2) -> items=1, qty=30, stock=30, weight=60 (ties qty=30 with GPF9, customer with GPF100)
SELECT pg_temp.pf_assert(public.save_grn(
  p_gr_no => 'GPF2', p_date => '2026-04-03T10:00:00+05:30'::timestamptz,
  p_customer_id => :'beta'::uuid, p_customer_name => 'PageFirst Beta',
  p_sender_name => 'PF Sender', p_supervisor_id => :'sup_b'::uuid, p_supervisor_name => 'PF Sup B',
  p_pricing_mode => 'MONTHLY', p_idempotency_key => 'wh17-gpf2',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'cumin', 'item_name', 'PageFirst Cumin', 'packaging', 'Bag', 'qty', 30, 'weight', 2, 'package_mark', 'GPF2-L1')
  ))->>'success' = 'true', 'save GPF2');

-- GPF4: Alpha, sup_a, 2026-04-05 10:00 IST, 1 line (20x4) -> items=1, qty=20, stock=20, weight=80 (ties stock=20 with GPF9)
SELECT pg_temp.pf_assert(public.save_grn(
  p_gr_no => 'GPF4', p_date => '2026-04-05T10:00:00+05:30'::timestamptz,
  p_customer_id => :'alpha'::uuid, p_customer_name => 'PageFirst Alpha',
  p_sender_name => 'PF Sender', p_supervisor_id => :'sup_a'::uuid, p_supervisor_name => 'PF Sup A',
  p_pricing_mode => 'MONTHLY', p_idempotency_key => 'wh17-gpf4',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'cumin', 'item_name', 'PageFirst Cumin', 'packaging', 'Bag', 'qty', 20, 'weight', 4, 'package_mark', 'GPF4-L1')
  ))->>'success' = 'true', 'save GPF4');

RESET ROLE;

-- GPF3: Alpha, sup_b, 2026-04-04 10:00 IST, 0 items (LEFT JOIN behavior; ties stock=0 & weight=0 with GPF10)
INSERT INTO public.goodsreceived (gr_no, date, customer_id, customer_name, supervisor_id, supervisor_name, sender_name, pricing_mode)
VALUES ('GPF3', '2026-04-04T10:00:00+05:30'::timestamptz, :'alpha'::uuid, 'PageFirst Alpha', :'sup_b'::uuid, 'PF Sup B', 'PF Sender', 'MONTHLY');

SELECT id AS gpf9_id FROM public.goodsreceived WHERE gr_no = 'GPF9' \gset
SELECT id AS gpf10_id FROM public.goodsreceived WHERE gr_no = 'GPF10' \gset
SELECT id AS gpf2_id FROM public.goodsreceived WHERE gr_no = 'GPF2' \gset
SELECT id AS gpf3_id FROM public.goodsreceived WHERE gr_no = 'GPF3' \gset
SELECT id AS gpf9_l2 FROM public.goodsreceived_trl WHERE gr_id = :'gpf9_id'::uuid AND package_mark = 'GPF9-L2' \gset
SELECT id AS gpf10_l1 FROM public.goodsreceived_trl WHERE gr_id = :'gpf10_id'::uuid AND package_mark = 'GPF10-L1' \gset

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;

SELECT pg_temp.pf_assert(public.create_dispatch_with_stock_check(
  jsonb_build_object('disp_no', 'GPFD9', 'disp_date', '2026-04-10T12:00:00+05:30',
    'customer_id', :'alpha', 'customer_name', 'PageFirst Alpha', 'supervisor_id', :'sup_b', 'supervisor_name', 'PF Sup B'),
  ARRAY[jsonb_build_object('gr_trl_id', :'gpf9_l2', 'disp_qty', 10)], false, 0, 'wh17-disp-9')->>'success' = 'true',
  'dispatch 10 from GPF9-L2');

SELECT pg_temp.pf_assert(public.create_dispatch_with_stock_check(
  jsonb_build_object('disp_no', 'GPFD10', 'disp_date', '2026-04-10T12:00:00+05:30',
    'customer_id', :'alpha', 'customer_name', 'PageFirst Alpha', 'supervisor_id', :'sup_b', 'supervisor_name', 'PF Sup B'),
  ARRAY[jsonb_build_object('gr_trl_id', :'gpf10_l1', 'disp_qty', 10)], false, 0, 'wh17-disp-10')->>'success' = 'true',
  'dispatch 10 from GPF10-L1');

RESET ROLE;
SELECT dt.id AS gpf10_dt FROM public.dispatch_trl dt WHERE dt.gr_trl_id = :'gpf10_l1'::uuid \gset
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;

SELECT pg_temp.pf_assert(public.save_invoice(
  NULL::uuid,
  jsonb_build_object('inv_no', 91701, 'inv_fin_year', 2026, 'customer_id', :'alpha', 'customer_name', 'PageFirst Alpha',
    'inv_date', '2026-04-11T12:00:00+05:30', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0,
    'duration_mode', 'legacy', 'gr_id', :'gpf10_id', 'gr_no', 'GPF10'),
  ARRAY[jsonb_build_object('disp_trl_id', :'gpf10_dt', 'grn_item_id', :'gpf10_l1', 'duration', 1, 'charge', 10, 'tax', 0, 'labour_rate', 2)])->>'success' = 'true',
  'invoice GPF10');

RESET ROLE;

-- ---------------------------------------------------------------------------
-- 3. Unfiltered header-sort & aggregate-sort paths match exact table totals and paginate deterministically
-- ---------------------------------------------------------------------------
SELECT
  (SELECT count(*) FROM public.goodsreceived)::text || '/' ||
  (SELECT count(*) FROM public.goodsreceived_trl)::text || '/' ||
  (SELECT COALESCE(sum(qty), 0) FROM public.goodsreceived_trl)::text || '/' ||
  (SELECT COALESCE(sum(stock), 0) FROM public.goodsreceived_trl)::text || '/' ||
  (SELECT COALESCE(sum(weight::numeric * stock), 0) FROM public.goodsreceived_trl)::text AS db_totals \gset

SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''date'', ''desc'', 200, 0, ''{}''::jsonb)') AS unf_full \gset
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''date'', ''desc'', 2, 0, ''{}''::jsonb)') AS unf_p0 \gset
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''date'', ''desc'', 2, 2, ''{}''::jsonb)') AS unf_p1 \gset
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''date'', ''desc'', 2, 4, ''{}''::jsonb)') AS unf_p2 \gset
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''gr_no'', ''asc'', 200, 0, ''{}''::jsonb)') AS unf_grno \gset
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''qty'', ''desc'', 200, 0, ''{}''::jsonb)') AS unf_qty \gset

SELECT pg_temp.pf_assert(
  :'unf_full'::jsonb->>'success' = 'true'
  AND (SELECT concat_ws('/',
        :'unf_full'::jsonb#>>'{data,summary,total_grns}',
        :'unf_full'::jsonb#>>'{data,summary,total_items}',
        :'unf_full'::jsonb#>>'{data,summary,total_qty}',
        :'unf_full'::jsonb#>>'{data,summary,total_stock}',
        :'unf_full'::jsonb#>>'{data,summary,total_weight}')) = :'db_totals'
  AND :'unf_p0'::jsonb->'data'->'summary' = :'unf_full'::jsonb->'data'->'summary'
  AND :'unf_p1'::jsonb->'data'->'summary' = :'unf_full'::jsonb->'data'->'summary'
  AND :'unf_p2'::jsonb->'data'->'summary' = :'unf_full'::jsonb->'data'->'summary'
  AND :'unf_grno'::jsonb->'data'->'summary' = :'unf_full'::jsonb->'data'->'summary'
  AND :'unf_qty'::jsonb->'data'->'summary' = :'unf_full'::jsonb->'data'->'summary',
  'unfiltered header-sort and aggregate-sort summaries equal exact database totals across pages');

SELECT pg_temp.pf_assert(
  (pg_temp.pf_all_ids(:'unf_p0'::jsonb) || pg_temp.pf_all_ids(:'unf_p1'::jsonb) || pg_temp.pf_all_ids(:'unf_p2'::jsonb))
  = (pg_temp.pf_all_ids(:'unf_full'::jsonb))[1:6]
  AND jsonb_array_length(:'unf_p0'::jsonb#>'{data,grns}') = 2
  AND jsonb_array_length(:'unf_p1'::jsonb#>'{data,grns}') = 2
  AND jsonb_array_length(:'unf_p2'::jsonb#>'{data,grns}') = 2
  AND pg_temp.pf_numbers(:'unf_grno'::jsonb) = ARRAY['GPF2', 'GPF3', 'GPF4', 'GPF9', 'GPF10', 'GPF100'],
  'unfiltered pagination pages slice full ordered result without drift and gr_no uses natural sort');

-- ---------------------------------------------------------------------------
-- 4. JSON shape, exact row keys & 0-item GRN / invoice_state / weight*stock values
-- ---------------------------------------------------------------------------
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''date'', ''desc'', 50, 0, ''{"gr_no":"GPF"}''::jsonb)') AS f_date_desc \gset
SELECT pg_temp.pf_assert(
  (SELECT array_agg(k ORDER BY k COLLATE "C") FROM jsonb_object_keys(:'f_date_desc'::jsonb->'data') k)
    = ARRAY['filters_applied', 'grns', 'pagination', 'summary']
  AND (SELECT array_agg(k ORDER BY k COLLATE "C") FROM jsonb_object_keys(:'f_date_desc'::jsonb#>'{data,pagination}') k)
    = ARRAY['has_more', 'limit', 'offset', 'total_count']
  AND (SELECT array_agg(k ORDER BY k COLLATE "C") FROM jsonb_object_keys(:'f_date_desc'::jsonb#>'{data,summary}') k)
    = ARRAY['total_grns', 'total_items', 'total_qty', 'total_stock', 'total_weight']
  AND (SELECT bool_and(
        (SELECT array_agg(k ORDER BY k COLLATE "C") FROM jsonb_object_keys(e) k)
          = ARRAY['customer_id', 'customer_name', 'date', 'gr_no', 'id', 'imported', 'invoice_state',
                  'invoiced', 'items_count', 'supervisor_id', 'supervisor_name', 'total_qty', 'total_stock', 'total_weight'])
       FROM jsonb_array_elements(:'f_date_desc'::jsonb#>'{data,grns}') e),
  'exact JSON keys on data, pagination, summary and every GRN row');

SELECT pg_temp.pf_assert(
  (SELECT concat_ws('/', e->>'items_count', e->>'total_qty', e->>'total_stock', e->>'total_weight', e->>'invoice_state', e->>'imported')
     FROM jsonb_array_elements(:'f_date_desc'::jsonb#>'{data,grns}') e WHERE e->>'gr_no' = 'GPF9') = '2/30/20/150/not_invoiced/false'
  AND (SELECT concat_ws('/', e->>'items_count', e->>'total_qty', e->>'total_stock', e->>'total_weight', e->>'invoice_state', e->>'invoiced')
         FROM jsonb_array_elements(:'f_date_desc'::jsonb#>'{data,grns}') e WHERE e->>'gr_no' = 'GPF10') = '1/10/0/0/invoiced/true'
  AND (SELECT concat_ws('/', e->>'items_count', e->>'total_qty', e->>'total_stock', e->>'total_weight', e->>'invoice_state')
         FROM jsonb_array_elements(:'f_date_desc'::jsonb#>'{data,grns}') e WHERE e->>'gr_no' = 'GPF3') = '0/0/0/0/not_invoiced',
  'row values check out for multi-line partially dispatched GPF9, invoiced GPF10, and 0-item GPF3');

-- ---------------------------------------------------------------------------
-- 5. All 6 sort fields (asc/desc) with deterministic tie-breakers
-- ---------------------------------------------------------------------------
SELECT pg_temp.pf_assert(
  pg_temp.pf_numbers(:'f_date_desc'::jsonb) = ARRAY['GPF4', 'GPF3', 'GPF2', 'GPF100', 'GPF10', 'GPF9']
  AND pg_temp.pf_numbers(pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''date'', ''asc'', 50, 0, ''{"gr_no":"GPF"}''::jsonb)'))
    = ARRAY['GPF10', 'GPF9', 'GPF100', 'GPF2', 'GPF3', 'GPF4']
  AND pg_temp.pf_numbers(pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''gr_no'', ''asc'', 50, 0, ''{"gr_no":"GPF"}''::jsonb)'))
    = ARRAY['GPF2', 'GPF3', 'GPF4', 'GPF9', 'GPF10', 'GPF100']
  AND pg_temp.pf_numbers(pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''gr_no'', ''desc'', 50, 0, ''{"gr_no":"GPF"}''::jsonb)'))
    = ARRAY['GPF100', 'GPF10', 'GPF9', 'GPF4', 'GPF3', 'GPF2']
  AND pg_temp.pf_numbers(pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''customer'', ''asc'', 50, 0, ''{"gr_no":"GPF"}''::jsonb)'))
    = ARRAY['GPF10', 'GPF3', 'GPF4', 'GPF9', 'GPF100', 'GPF2']
  AND pg_temp.pf_numbers(pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''customer'', ''desc'', 50, 0, ''{"gr_no":"GPF"}''::jsonb)'))
    = ARRAY['GPF100', 'GPF2', 'GPF10', 'GPF3', 'GPF4', 'GPF9']
  AND pg_temp.pf_numbers(pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''qty'', ''desc'', 50, 0, ''{"gr_no":"GPF"}''::jsonb)'))
    = ARRAY['GPF2', 'GPF9', 'GPF4', 'GPF100', 'GPF10', 'GPF3']
  AND pg_temp.pf_numbers(pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''qty'', ''asc'', 50, 0, ''{"gr_no":"GPF"}''::jsonb)'))
    = ARRAY['GPF3', 'GPF10', 'GPF100', 'GPF4', 'GPF2', 'GPF9']
  AND pg_temp.pf_numbers(pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''stock'', ''desc'', 50, 0, ''{"gr_no":"GPF"}''::jsonb)'))
    = ARRAY['GPF2', 'GPF4', 'GPF9', 'GPF100', 'GPF10', 'GPF3']
  AND pg_temp.pf_numbers(pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''stock'', ''asc'', 50, 0, ''{"gr_no":"GPF"}''::jsonb)'))
    = ARRAY['GPF10', 'GPF3', 'GPF100', 'GPF4', 'GPF9', 'GPF2']
  AND pg_temp.pf_numbers(pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''weight'', ''desc'', 50, 0, ''{"gr_no":"GPF"}''::jsonb)'))
    = ARRAY['GPF100', 'GPF9', 'GPF4', 'GPF2', 'GPF10', 'GPF3']
  AND pg_temp.pf_numbers(pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''weight'', ''asc'', 50, 0, ''{"gr_no":"GPF"}''::jsonb)'))
    = ARRAY['GPF10', 'GPF3', 'GPF2', 'GPF4', 'GPF100', 'GPF9'],
  'all 6 sort fields asc/desc and tie-breakers match exact order');

-- NULL sort params normalize to defaults ('date', 'desc') without DATABASE_ERROR
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''date'', ''asc'', 50, 0, ''{"gr_no":"GPF"}''::jsonb)') AS f_date_asc \gset
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''gr_no'', ''desc'', 50, 0, ''{"gr_no":"GPF"}''::jsonb)') AS f_grno_desc \gset
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, NULL, NULL, 50, 0, ''{"gr_no":"GPF"}''::jsonb)') AS f_null_both \gset
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, NULL, ''asc'', 50, 0, ''{"gr_no":"GPF"}''::jsonb)') AS f_null_col \gset
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''gr_no'', NULL, 50, 0, ''{"gr_no":"GPF"}''::jsonb)') AS f_null_ord \gset
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, NULL, NULL, 2, 0, ''{}''::jsonb)') AS unf_null_both \gset

SELECT pg_temp.pf_assert(
  :'f_null_both'::jsonb->>'success' = 'true'
  AND :'f_null_both'::jsonb = :'f_date_desc'::jsonb
  AND pg_temp.pf_numbers(:'f_null_both'::jsonb) = ARRAY['GPF4', 'GPF3', 'GPF2', 'GPF100', 'GPF10', 'GPF9']
  AND :'f_null_col'::jsonb->>'success' = 'true'
  AND :'f_null_col'::jsonb = :'f_date_asc'::jsonb
  AND pg_temp.pf_numbers(:'f_null_col'::jsonb) = ARRAY['GPF10', 'GPF9', 'GPF100', 'GPF2', 'GPF3', 'GPF4']
  AND :'f_null_ord'::jsonb->>'success' = 'true'
  AND :'f_null_ord'::jsonb = :'f_grno_desc'::jsonb
  AND pg_temp.pf_numbers(:'f_null_ord'::jsonb) = ARRAY['GPF100', 'GPF10', 'GPF9', 'GPF4', 'GPF3', 'GPF2']
  AND :'unf_null_both'::jsonb->>'success' = 'true'
  AND :'unf_null_both'::jsonb = :'unf_p0'::jsonb
  AND pg_temp.pf_all_ids(:'unf_null_both'::jsonb) = pg_temp.pf_all_ids(:'unf_p0'::jsonb),
  'NULL p_sort_by and p_sort_order default to date/desc without DATABASE_ERROR on filtered and unfiltered paths');

-- ---------------------------------------------------------------------------
-- 6. Pagination across pages: summary stays across ALL matching GRNs, has_more exact
-- ---------------------------------------------------------------------------
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''weight'', ''desc'', 2, 0, ''{"gr_no":"GPF"}''::jsonb)') AS wp0 \gset
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''weight'', ''desc'', 2, 2, ''{"gr_no":"GPF"}''::jsonb)') AS wp1 \gset
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''weight'', ''desc'', 2, 4, ''{"gr_no":"GPF"}''::jsonb)') AS wp2 \gset
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''weight'', ''desc'', 2, 6, ''{"gr_no":"GPF"}''::jsonb)') AS wp3 \gset
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''date'', ''desc'', 2, 4, ''{"gr_no":"GPF"}''::jsonb)') AS dp2 \gset
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''date'', ''desc'', 200, 2147483600, ''{"gr_no":"GPF"}''::jsonb)') AS far_off \gset

SELECT pg_temp.pf_assert(
  pg_temp.pf_numbers(:'wp0'::jsonb) = ARRAY['GPF100', 'GPF9'] AND pg_temp.pf_summary(:'wp0'::jsonb) = '6/true/6/6/105/85/440'
  AND pg_temp.pf_numbers(:'wp1'::jsonb) = ARRAY['GPF4', 'GPF2'] AND pg_temp.pf_summary(:'wp1'::jsonb) = '6/true/6/6/105/85/440'
  AND pg_temp.pf_numbers(:'wp2'::jsonb) = ARRAY['GPF10', 'GPF3'] AND pg_temp.pf_summary(:'wp2'::jsonb) = '6/false/6/6/105/85/440'
  AND pg_temp.pf_numbers(:'wp3'::jsonb) = '{}' AND pg_temp.pf_summary(:'wp3'::jsonb) = '6/false/6/6/105/85/440'
  AND pg_temp.pf_numbers(:'dp2'::jsonb) = ARRAY['GPF10', 'GPF9'] AND pg_temp.pf_summary(:'dp2'::jsonb) = '6/false/6/6/105/85/440'
  AND :'far_off'::jsonb->>'success' = 'true' AND pg_temp.pf_numbers(:'far_off'::jsonb) = '{}' AND pg_temp.pf_summary(:'far_off'::jsonb) = '6/false/6/6/105/85/440',
  'paged header and aggregate sorts keep full matching summary totals and exact has_more without bigint overflow');

-- ---------------------------------------------------------------------------
-- 7. Filters & empty result set
-- ---------------------------------------------------------------------------
SELECT pg_temp.pf_assert(
  pg_temp.pf_numbers(pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''gr_no'', ''asc'', 50, 0, ''{"search_grn_no":"  GPF1  "}''::jsonb)'))
    = ARRAY['GPF10', 'GPF100']
  AND pg_temp.pf_numbers(pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''gr_no'', ''asc'', 50, 0, ''{"gr_no":"GPF","search_customer":"  Beta  "}''::jsonb)'))
    = ARRAY['GPF2', 'GPF100']
  AND pg_temp.pf_numbers(pg_temp.pf_as(:'staff_claims'::jsonb, format('SELECT public.get_grn_list(NULL, NULL, ''gr_no'', ''asc'', 50, 0, %L::jsonb)',
      jsonb_build_object('customer_ids', jsonb_build_array(:'alpha')))))
    = ARRAY['GPF3', 'GPF4', 'GPF9', 'GPF10']
  AND pg_temp.pf_numbers(pg_temp.pf_as(:'staff_claims'::jsonb, format('SELECT public.get_grn_list(NULL, NULL, ''gr_no'', ''asc'', 50, 0, %L::jsonb)',
      jsonb_build_object('grn_ids', jsonb_build_array(:'gpf9_id', :'gpf2_id')))))
    = ARRAY['GPF2', 'GPF9']
  AND pg_temp.pf_numbers(pg_temp.pf_as(:'staff_claims'::jsonb, format('SELECT public.get_grn_list(NULL, NULL, ''gr_no'', ''asc'', 50, 0, %L::jsonb)',
      jsonb_build_object('gr_no', 'GPF', 'supervisor_ids', jsonb_build_array(:'sup_a')))))
    = ARRAY['GPF4', 'GPF9', 'GPF10']
  AND pg_temp.pf_numbers(pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''gr_no'', ''asc'', 50, 0, ''{"gr_no":"GPF","out_of_stock":true}''::jsonb)'))
    = ARRAY['GPF3', 'GPF10']
  AND pg_temp.pf_numbers(pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''gr_no'', ''asc'', 50, 0, ''{"gr_no":"GPF","out_of_stock":false}''::jsonb)'))
    = ARRAY['GPF2', 'GPF3', 'GPF4', 'GPF9', 'GPF10', 'GPF100']
  AND pg_temp.pf_numbers(pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''gr_no'', ''asc'', 50, 0, ''{"gr_no":"GPF","invoiced":true}''::jsonb)'))
    = ARRAY['GPF10']
  AND pg_temp.pf_numbers(pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''gr_no'', ''asc'', 50, 0, ''{"gr_no":"GPF","invoiced":false}''::jsonb)'))
    = ARRAY['GPF2', 'GPF3', 'GPF4', 'GPF9', 'GPF100']
  AND pg_temp.pf_numbers(pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''gr_no'', ''asc'', 50, 0, ''{"gr_no":"GPF","invoiced":"partly_invoiced"}''::jsonb)'))
    = '{}'
  AND pg_temp.pf_numbers(pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(''2026-04-02''::date, ''2026-04-04''::date, ''date'', ''asc'', 50, 0, ''{"gr_no":"GPF"}''::jsonb)'))
    = ARRAY['GPF100', 'GPF2', 'GPF3'],
  'all filter branches return expected GRNs');

SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''date'', ''desc'', 50, 0, ''{"gr_no":"GPF-NONE"}''::jsonb)') AS empty_hdr \gset
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''weight'', ''desc'', 50, 0, ''{"gr_no":"GPF-NONE"}''::jsonb)') AS empty_agg \gset
SELECT pg_temp.pf_assert(
  :'empty_hdr'::jsonb->>'success' = 'true' AND :'empty_hdr'::jsonb#>'{data,grns}' = '[]'::jsonb
  AND pg_temp.pf_summary(:'empty_hdr'::jsonb) = '0/false/0/0/0/0/0'
  AND :'empty_agg'::jsonb->>'success' = 'true' AND :'empty_agg'::jsonb#>'{data,grns}' = '[]'::jsonb
  AND pg_temp.pf_summary(:'empty_agg'::jsonb) = '0/false/0/0/0/0/0',
  'empty result set returns [] and zero summary on both header and aggregate paths');

-- ---------------------------------------------------------------------------
-- 8. Clamping, error codes, and authorization checks
-- ---------------------------------------------------------------------------
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''date'', ''desc'', 0, -5, ''{"gr_no":"GPF"}''::jsonb)') AS clamp_low \gset
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''date'', ''desc'', 500, 0, ''{"gr_no":"GPF"}''::jsonb)') AS clamp_high \gset
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''invalid_col'', ''desc'', 50, 0, ''{}''::jsonb)') AS err_sort \gset
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''date'', ''sideways'', 50, 0, ''{}''::jsonb)') AS err_order \gset
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(''2026-04-05''::date, ''2026-04-01''::date, ''date'', ''desc'', 50, 0, ''{}''::jsonb)') AS err_dates \gset

SELECT pg_temp.pf_assert(
  :'clamp_low'::jsonb#>>'{data,pagination,limit}' = '50' AND :'clamp_low'::jsonb#>>'{data,pagination,offset}' = '0'
  AND :'clamp_high'::jsonb#>>'{data,pagination,limit}' = '200'
  AND :'err_sort'::jsonb->>'success' = 'false' AND :'err_sort'::jsonb#>>'{error,code}' = 'INVALID_SORT_FIELD'
  AND :'err_order'::jsonb->>'success' = 'false' AND :'err_order'::jsonb#>>'{error,code}' = 'INVALID_SORT_ORDER'
  AND :'err_dates'::jsonb->>'success' = 'false' AND :'err_dates'::jsonb#>>'{error,code}' = 'INVALID_DATE_RANGE',
  'limit/offset clamping and validation error codes match');

SELECT pg_temp.pf_as(:'admin_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''weight'', ''desc'', 50, 0, ''{"gr_no":"GPF"}''::jsonb)') AS adm_res \gset
SELECT pg_temp.pf_as(:'sup_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''weight'', ''desc'', 50, 0, ''{"gr_no":"GPF"}''::jsonb)') AS sup_res \gset
SELECT pg_temp.pf_as(:'staff_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''weight'', ''desc'', 50, 0, ''{"gr_no":"GPF"}''::jsonb)') AS stf_res \gset
SELECT pg_temp.pf_as(:'cust_claims'::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''date'', ''desc'', 50, 0, ''{"gr_no":"GPF"}''::jsonb)') AS cust_res \gset
SELECT pg_temp.pf_as(NULL::jsonb, 'SELECT public.get_grn_list(NULL, NULL, ''date'', ''desc'', 50, 0, ''{"gr_no":"GPF"}''::jsonb)') AS unauth_res \gset

SELECT pg_temp.pf_assert(
  :'adm_res'::jsonb->>'success' = 'true'
  AND :'sup_res'::jsonb = :'adm_res'::jsonb
  AND :'stf_res'::jsonb = :'adm_res'::jsonb
  AND :'cust_res'::jsonb->>'success' = 'false'
  AND jsonb_typeof(:'cust_res'::jsonb->'data') = 'null'
  AND :'cust_res'::jsonb#>>'{error,details}' = 'Staff access required'
  AND :'cust_res'::jsonb::text NOT LIKE '%GPF%'
  AND :'unauth_res'::jsonb->>'success' = 'false'
  AND jsonb_typeof(:'unauth_res'::jsonb->'data') = 'null'
  AND :'unauth_res'::jsonb#>>'{error,details}' = 'Active account required',
  'admin, supervisor and staff match; customer and unauthenticated callers are refused by authorize_rpc');

ROLLBACK;
SELECT 'grn list page first 17: passed' AS result;
