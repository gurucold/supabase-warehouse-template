-- SQL regression suite for WH-765 L21 (migration 321: item_search_keeps_limit)
-- and WH-766 r1 (migration 320: customer_lists_by_page marker & get_grn_dispatches).
--
-- Covers:
--   1. WH-765 L21 (public.search_items_autocomplete(text, boolean, integer, boolean)):
--      - N-1 compat (p_keep_limit omitted / false): returns ALL 25 matching active rows
--        even when p_limit => 20, matching pre-321 behavior.
--      - p_keep_limit => true with 25 hits & p_limit => 20: returns at most 20 rows,
--        best hits first (rank 1 exact > rank 1 prefix > rank 2 contains > rank 3 pack/desc),
--        and exact total_count = 25.
--      - Exactly 20 hits boundary (p_active_only => true vs false with an inactive item):
--        returns 20 rows and total_count = 20 (active) vs 20 rows and total_count = 21 (all).
--      - Multi-word cross-field search ("W765L21 egg trey", "trey W765L21 egg", extra spaces):
--        matches 'W765L21 Egg Special' (packaging 'Trey'), excludes 'Bag' items,
--        and ranks name||' '||packaging prefix (rank 4) ahead of other word matches (rank 5).
--      - Empty, whitespace-only, NULL, and wildcard ('%', '_') search safety:
--        no error thrown; '%' and '_' stay ILIKE wildcards per migration 321 contract.
--      - Permissions & hygiene: authenticated & service_role allowed; anon refused (42501);
--        SECURITY DEFINER with pinned search_path.
--   2. WH-766 r1 (migration 320):
--      - get_customer_dispatch_list definition carries WH-551 marker (plus WH-539, WH-537, WH-563)
--        so idempotent migration reruns skip cleanly.
--      - get_grn_dispatches returns zero NULL elements inside data.items for valid lots.
--
-- Strictly fictional data. Runs inside a single rolled-back transaction in migrations.sh.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.t_assert(ok boolean, label text) RETURNS void
  LANGUAGE plpgsql AS $$
BEGIN
  IF NOT COALESCE(ok, false) THEN
    RAISE EXCEPTION 'wh765_l21_item_search: %', label;
  END IF;
END $$;

CREATE FUNCTION pg_temp.t_sqlstate(p_sql text) RETURNS text
  LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE p_sql;
  RETURN 'OK';
EXCEPTION WHEN OTHERS THEN
  RETURN SQLSTATE;
END $$;

CREATE FUNCTION pg_temp.t_send(p_phone text, p_source inet DEFAULT NULL::inet) RETURNS jsonb
  LANGUAGE plpgsql AS $$
DECLARE
  v_challenge jsonb := public.operator_prepare_otp(p_phone, p_source);
BEGIN
  IF v_challenge->>'success' = 'true' THEN
    PERFORM public.operator_finish_otp((v_challenge#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  END IF;
  RETURN v_challenge;
END $$;

CREATE FUNCTION pg_temp.t_login(p_phone text, p_source inet DEFAULT NULL::inet) RETURNS jsonb
  LANGUAGE plpgsql AS $$
DECLARE
  v_challenge jsonb;
  v_login jsonb;
  v_claims jsonb;
BEGIN
  v_challenge := pg_temp.t_send(p_phone, p_source);
  PERFORM pg_temp.t_assert(v_challenge->>'success' = 'true', 'challenge prepared for ' || p_phone || ': ' || v_challenge::text);
  v_login := public.operator_verify_otp(p_phone, v_challenge#>>'{data,otp_code}', NULL, NULL, p_source);
  PERFORM pg_temp.t_assert(v_login#>>'{data,action}' = 'login', 'login succeeded for ' || p_phone || ': ' || v_login::text);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id)
    INTO v_claims
    FROM public.user_profiles p
    JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
   WHERE p.mobile = warehouse_security.normalize_phone(p_phone)
   ORDER BY r.created_at DESC
   LIMIT 1;
  RETURN v_claims;
END $$;

-- ---------------------------------------------------------------------------
-- Auth, SMS and role setup
-- ---------------------------------------------------------------------------
INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'),
  ('demo_auth_enabled', 'false'),
  ('otp_global_hourly_cap', '500'),
  ('otp_unknown_hourly_cap', '100'),
  ('otp_source_hourly_sends', '30'),
  ('otp_source_hourly_failures', '20'),
  ('otp_phone_daily_cap', '30'),
  ('otp_trusted_daily_reserve', '10')
  ON CONFLICT (key) DO UPDATE SET value = excluded.value;

UPDATE public.sms_config
   SET provider = 'msg91',
       production_mode = true,
       msg91_auth_key = 'isolated-test-key',
       msg91_template_id = '000000000000000000000001',
       msg91_pe_id = '0000000000000000001',
       msg91_sender_id = 'CITEST';

UPDATE warehouse_security.operator_otp_global_limit
   SET hourly_count = 0, unknown_count = 0, window_started = now()
 WHERE id;

SELECT warehouse_security.bootstrap_first_admin('9876500001', 'L21 Test Admin') AS admin_uid \gset

INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
  (gen_random_uuid(), '919876500002', 'L21 Test Staff', 'staff', true, 'approved');

SELECT id AS admin_profile_id FROM public.user_profiles WHERE mobile = '919876500001' \gset
SELECT pg_temp.t_login('9876500001') AS admin_claims \gset
SELECT pg_temp.t_login('9876500002') AS staff_claims \gset

-- ---------------------------------------------------------------------------
-- Fixtures: 25 active items matching 'W765L21 Egg' (+ 1 inactive)
--   Rank 1 (18): 'W765L21 Egg' (exact), 'W765L21 Egg 01'..'16', 'W765L21 Egg Special' (Trey)
--   Rank 2 (4):  'Mid W765L21 Egg A'..'D'
--   Rank 3 (3):  'Zzz Desc Match', 'Zzz Pack Match', 'Zzz Pack Match 2'
--   Inactive (1): 'W765L21 Egg Inactive'
-- ---------------------------------------------------------------------------
INSERT INTO public.items(name, packaging, description, active) VALUES
  ('W765L21 Egg', 'Bag', 'exact name match', true),
  ('W765L21 Egg Special', 'Trey', 'special trey egg', true),
  ('W765L21 Egg Inactive', 'Bag', 'inactive item', false);

INSERT INTO public.items(name, packaging, description, active)
SELECT 'W765L21 Egg ' || lpad(g::text, 2, '0'), 'Bag', 'prefix match', true
  FROM generate_series(1, 16) g;

INSERT INTO public.items(name, packaging, description, active) VALUES
  ('Mid W765L21 Egg A', 'Bag', 'contains match', true),
  ('Mid W765L21 Egg B', 'Bag', 'contains match', true),
  ('Mid W765L21 Egg C', 'Bag', 'contains match', true),
  ('Mid W765L21 Egg D', 'Bag', 'contains match', true),
  ('Zzz Pack Match', 'W765L21 Egg Crate', 'packaging only match', true),
  ('Zzz Pack Match 2', 'W765L21 Egg Box', 'packaging only match 2', true),
  ('Zzz Desc Match', 'Box', 'description W765L21 Egg only', true);

-- Fixtures: exact 20-hit boundary for 'W765B20' (+ 1 inactive)
INSERT INTO public.items(name, packaging, description, active)
SELECT 'W765B20 Item ' || lpad(g::text, 2, '0'), 'Bag', 'boundary item', true
  FROM generate_series(1, 20) g;

INSERT INTO public.items(name, packaging, description, active) VALUES
  ('W765B20 Item Inactive', 'Bag', 'boundary inactive', false);

-- Fixtures: rank 4 (name || ' ' || packaging prefix) vs rank 5 (other multi-word)
INSERT INTO public.items(name, packaging, description, active) VALUES
  ('W765M4 Item', 'Trey', 'rank 4 prefix', true),
  ('W765M4 Extra Item', 'Trey', 'rank 5 contains', true);

-- Fixtures: valid customer + GRN with 2 lots for WH-766 r1 get_grn_dispatches check
INSERT INTO public.customers(name, mobile, active)
  VALUES ('W766R1 Fixture Customer', '9876510001', true)
  RETURNING id AS cust_id \gset

SELECT id AS sample_item_id FROM public.items WHERE name = 'W765L21 Egg' \gset

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;

SELECT public.save_grn(
  p_sender_name => 'Fixture Sender',
  p_supervisor_id => :'admin_profile_id'::uuid,
  p_supervisor_name => 'L21 Test Admin',
  p_gr_no => 'A7661',
  p_date => '2026-10-10T10:00:00Z'::timestamptz,
  p_customer_id => :'cust_id'::uuid,
  p_customer_name => 'W766R1 Fixture Customer',
  p_pricing_mode => 'MONTHLY',
  p_idempotency_key => 'wh765-l21-wh766-r1-grn',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'sample_item_id', 'item_name', 'W765L21 Egg', 'packaging', 'Bag',
                       'qty', 10, 'weight', 20, 'package_mark', 'R1-LOT-1'),
    jsonb_build_object('item_id', :'sample_item_id', 'item_name', 'W765L21 Egg', 'packaging', 'Bag',
                       'qty', 15, 'weight', 25, 'package_mark', 'R1-LOT-2')
  )
) AS grn_r1_res \gset
SELECT pg_temp.t_assert(:'grn_r1_res'::jsonb->>'success' = 'true', 'save grn A7661: ' || :'grn_r1_res');

RESET ROLE;

SELECT g.id AS grn_r1_id FROM public.goodsreceived g WHERE g.gr_no = 'A7661' \gset

-- ===========================================================================
-- 1. WH-765 L21: search_items_autocomplete
-- ===========================================================================
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;

-- 1a. N-1 compat: omitting p_keep_limit (default false) returns ALL 25 active hits despite p_limit => 20
SELECT public.search_items_autocomplete(
  p_search_query => 'W765L21 Egg',
  p_active_only  => true,
  p_limit        => 20
) AS res_n1 \gset

SELECT pg_temp.t_assert(
  (:'res_n1'::jsonb->>'total_count')::integer = 25
  AND jsonb_array_length(:'res_n1'::jsonb->'items') = 25
  AND NOT EXISTS (
    SELECT 1 FROM jsonb_array_elements(:'res_n1'::jsonb->'items') e
     WHERE e->>'name' = 'W765L21 Egg Inactive'
  ),
  'WH-765 L21 N-1 compat: omitting p_keep_limit returns all 25 active rows and excludes inactive: ' || (:'res_n1'::jsonb->>'total_count')
);

-- 1b. New app: p_keep_limit => true, p_limit => 20 returns 20 best rows + total_count = 25
SELECT public.search_items_autocomplete(
  p_search_query => 'W765L21 Egg',
  p_active_only  => true,
  p_limit        => 20,
  p_keep_limit   => true
) AS res_limited \gset

SELECT pg_temp.t_assert(
  (:'res_limited'::jsonb->>'total_count')::integer = 25
  AND jsonb_array_length(:'res_limited'::jsonb->'items') = 20,
  'WH-765 L21 limited: returns 20 rows and exact total_count=25'
);

-- Verify exact ranking order: exact name first, then '01'..'16', then 'Special', then Rank 2 'A','B'
SELECT pg_temp.t_assert(
  (:'res_limited'::jsonb#>>'{items,0,name}') = 'W765L21 Egg'
  AND (:'res_limited'::jsonb#>>'{items,1,name}') = 'W765L21 Egg 01'
  AND (:'res_limited'::jsonb#>>'{items,16,name}') = 'W765L21 Egg 16'
  AND (:'res_limited'::jsonb#>>'{items,17,name}') = 'W765L21 Egg Special'
  AND (:'res_limited'::jsonb#>>'{items,18,name}') = 'Mid W765L21 Egg A'
  AND (:'res_limited'::jsonb#>>'{items,19,name}') = 'Mid W765L21 Egg B',
  'WH-765 L21 ranking: top 20 ordered exact > prefix > contains (rank 1..2): ' || (:'res_limited'::jsonb->'items')::text
);

-- Verify Rank 3 (packaging/description only) appear after Rank 2 in full N-1 result
SELECT pg_temp.t_assert(
  (:'res_n1'::jsonb#>>'{items,20,name}') = 'Mid W765L21 Egg C'
  AND (:'res_n1'::jsonb#>>'{items,21,name}') = 'Mid W765L21 Egg D'
  AND (:'res_n1'::jsonb#>>'{items,22,name}') = 'Zzz Desc Match'
  AND (:'res_n1'::jsonb#>>'{items,23,name}') = 'Zzz Pack Match'
  AND (:'res_n1'::jsonb#>>'{items,24,name}') = 'Zzz Pack Match 2',
  'WH-765 L21 ranking: rank 3 packaging/desc matches trail rank 2'
);

-- 1c. p_active_only => false includes the inactive item (total_count = 26)
SELECT public.search_items_autocomplete(
  p_search_query => 'W765L21 Egg',
  p_active_only  => false,
  p_limit        => 50,
  p_keep_limit   => true
) AS res_inc_inactive \gset

SELECT pg_temp.t_assert(
  (:'res_inc_inactive'::jsonb->>'total_count')::integer = 26
  AND EXISTS (
    SELECT 1 FROM jsonb_array_elements(:'res_inc_inactive'::jsonb->'items') e
     WHERE e->>'name' = 'W765L21 Egg Inactive'
  ),
  'WH-765 L21 active_only=false: includes inactive item (total_count=26)'
);

-- 1d. Exactly 20 hits boundary
SELECT public.search_items_autocomplete(
  p_search_query => 'W765B20',
  p_active_only  => true,
  p_limit        => 20,
  p_keep_limit   => true
) AS res_b20_active \gset

SELECT public.search_items_autocomplete(
  p_search_query => 'W765B20',
  p_active_only  => false,
  p_limit        => 20,
  p_keep_limit   => true
) AS res_b20_all \gset

SELECT pg_temp.t_assert(
  (:'res_b20_active'::jsonb->>'total_count')::integer = 20
  AND jsonb_array_length(:'res_b20_active'::jsonb->'items') = 20
  AND (:'res_b20_all'::jsonb->>'total_count')::integer = 21
  AND jsonb_array_length(:'res_b20_all'::jsonb->'items') = 20,
  'WH-765 L21 boundary 20: active returns 20/20 (no truncation); include-inactive returns 20/21'
);

-- 1e. Multi-word cross-field search ("W765L21 egg trey", "trey W765L21 egg", extra whitespace)
SELECT public.search_items_autocomplete('W765L21 egg trey', true, 20, true) AS res_mw_fwd \gset
SELECT public.search_items_autocomplete('trey W765L21 egg', true, 20, true) AS res_mw_rev \gset
SELECT public.search_items_autocomplete('  W765L21   egg   trey  ', true, 20, true) AS res_mw_ws \gset

SELECT pg_temp.t_assert(
  (:'res_mw_fwd'::jsonb->>'total_count')::integer = 1
  AND (:'res_mw_fwd'::jsonb#>>'{items,0,name}') = 'W765L21 Egg Special'
  AND (:'res_mw_rev'::jsonb->>'total_count')::integer = 1
  AND (:'res_mw_rev'::jsonb#>>'{items,0,name}') = 'W765L21 Egg Special'
  AND (:'res_mw_ws'::jsonb->>'total_count')::integer = 1
  AND (:'res_mw_ws'::jsonb#>>'{items,0,name}') = 'W765L21 Egg Special',
  'WH-765 L21 multi-word cross-field: both word orders and extra whitespace match only Egg Special (Trey), not Bag items'
);

-- Rank 4 (name || ' ' || packaging prefix) before Rank 5 (other multi-word match)
SELECT public.search_items_autocomplete('W765M4 Item Trey', true, 20, true) AS res_mw_rank \gset
SELECT pg_temp.t_assert(
  (:'res_mw_rank'::jsonb->>'total_count')::integer = 2
  AND (:'res_mw_rank'::jsonb#>>'{items,0,name}') = 'W765M4 Item'
  AND (:'res_mw_rank'::jsonb#>>'{items,1,name}') = 'W765M4 Extra Item',
  'WH-765 L21 rank 4 vs rank 5: name+packaging prefix precedes other word match'
);

-- 1f. Empty, spaces-only, NULL, and wildcard ('%', '_') safety
-- Note: Migration 321 explicitly keeps '%' and '_' as ILIKE wildcards ("as before").
SELECT public.search_items_autocomplete('', true, 5, true) AS res_empty \gset
SELECT public.search_items_autocomplete('   ', true, 5, true) AS res_spaces \gset
SELECT public.search_items_autocomplete(NULL, true, 5, true) AS res_null \gset
SELECT public.search_items_autocomplete('W765L21_Egg', true, 50, true) AS res_under \gset
SELECT public.search_items_autocomplete('W765L21%Special', true, 50, true) AS res_pct \gset

SELECT pg_temp.t_assert(
  jsonb_array_length(:'res_empty'::jsonb->'items') = 5
  AND (:'res_empty'::jsonb->>'total_count')::integer >= 25
  AND jsonb_array_length(:'res_spaces'::jsonb->'items') = 0
  AND (:'res_spaces'::jsonb->>'total_count')::integer = 0
  AND jsonb_array_length(:'res_null'::jsonb->'items') = 5
  AND (:'res_null'::jsonb->>'total_count')::integer >= 25,
  'WH-765 L21 empty/whitespace/NULL search: no error, empty/NULL respect p_limit=5 with keep_limit=true, spaces-only returns 0'
);

SELECT pg_temp.t_assert(
  (:'res_under'::jsonb->>'total_count')::integer = 25
  AND (:'res_pct'::jsonb->>'total_count')::integer = 1
  AND (:'res_pct'::jsonb#>>'{items,0,name}') = 'W765L21 Egg Special',
  'WH-765 L21 wildcard chars: _ and % do not throw and behave as ILIKE wildcards per migration 321'
);

RESET ROLE;

-- 1g. Permissions & function hygiene
SET LOCAL ROLE anon;
SELECT pg_temp.t_assert(
  pg_temp.t_sqlstate($q$SELECT public.search_items_autocomplete('W765L21', true, 20, true)$q$) = '42501',
  'WH-765 L21 auth: anon refused execute with 42501'
);
RESET ROLE;

SET LOCAL ROLE service_role;
SELECT pg_temp.t_assert(
  (public.search_items_autocomplete('W765L21 Egg', true, 20, true)->>'total_count')::integer = 25,
  'WH-765 L21 auth: service_role may execute search_items_autocomplete'
);
RESET ROLE;

SELECT pg_temp.t_assert(
  NOT has_function_privilege('anon', 'public.search_items_autocomplete(text, boolean, integer, boolean)', 'EXECUTE')
  AND has_function_privilege('authenticated', 'public.search_items_autocomplete(text, boolean, integer, boolean)', 'EXECUTE')
  AND has_function_privilege('service_role', 'public.search_items_autocomplete(text, boolean, integer, boolean)', 'EXECUTE')
  AND to_regprocedure('public.search_items_autocomplete(text, boolean, integer)') IS NULL,
  'WH-765 L21 grants: only 4-arg signature exists; anon denied, authenticated & service_role granted'
);

SELECT pg_temp.t_assert(
  EXISTS (
    SELECT 1
      FROM pg_proc p
     WHERE p.oid = 'public.search_items_autocomplete(text, boolean, integer, boolean)'::regprocedure
       AND p.prosecdef = true
       AND 'search_path=pg_catalog, public, extensions, utils, pg_temp' = ANY (p.proconfig)
  ),
  'WH-765 L21 hygiene: SECURITY DEFINER with pinned search_path'
);

-- ===========================================================================
-- 2. WH-766 r1 (migration 320): marker comments & get_grn_dispatches no NULLs
-- ===========================================================================
SELECT pg_temp.t_assert(
  pg_get_functiondef('public.get_customer_dispatch_list(uuid, integer, integer, boolean)'::regprocedure) LIKE '%WH-551%'
  AND pg_get_functiondef('public.get_customer_dispatch_list(uuid, integer, integer, boolean)'::regprocedure) LIKE '%WH-539%'
  AND pg_get_functiondef('public.get_customer_dispatch_list(uuid, integer, integer, boolean)'::regprocedure) LIKE '%WH-537%'
  AND pg_get_functiondef('public.get_customer_dispatch_list(uuid, integer, integer, boolean)'::regprocedure) LIKE '%WH-563%',
  'WH-766 r1: get_customer_dispatch_list carries WH-551/WH-539/WH-537/WH-563 marker comments'
);

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;

SELECT public.get_grn_dispatches(:'grn_r1_id'::uuid) AS gd_r1 \gset
SELECT pg_temp.t_assert(
  :'gd_r1'::jsonb->>'success' = 'true'
  AND jsonb_array_length(:'gd_r1'::jsonb#>'{data,items}') = 2
  AND NOT EXISTS (
    SELECT 1
      FROM jsonb_array_elements(:'gd_r1'::jsonb#>'{data,items}') item
     WHERE jsonb_typeof(item) <> 'object'
        OR item IS NULL
        OR item = 'null'::jsonb
        OR NOT (item ? 'grn_item_id')
        OR jsonb_typeof(item->'dispatches') <> 'array'
  ),
  'WH-766 r1: get_grn_dispatches returns zero NULL elements in data.items for valid lots: ' || :'gd_r1'
);

RESET ROLE;

ROLLBACK;
