-- WH-605 (migration: item track weight): per-unit / non-weight items (items.track_weight).
--   * items.track_weight boolean NOT NULL DEFAULT true; authenticated SELECT privilege; 6-arg create_item / update_item without stale 5-arg overloads.
--   * create_item: p_track_weight defaults to true; p_track_weight = false skips give_standard_rate (rate_source = 'none'); staff may set p_track_weight (active, no rate, refuses p_rate_from_item / p_active = false); mismatched p_rate_from_item is refused pre-insert with INVALID_INPUT; matching p_track_weight = false copy works.
--   * update_item: omitted / NULL p_track_weight preserves existing track_weight; toggling true -> false preserves existing rates & historical GRN weights; blank-packaging exemption refused when track_weight changes; re-activating track_weight = false skips give_standard_rate.
--   * set_standard_rate (dry-run & apply) and warehouse_security.give_standard_rate skip track_weight = false items.
--   * Read RPCs (search_items_autocomplete, get_items, get_item, get_item_storage_prices, get_grn_details, get_grn_item_rates) & warehouse_sync.entity_rows expose track_weight.
--   * Flat rate [0, 100000] matches weight = 0 and legacy weight = 1 in find_storage_price, and item_rate_cover returns {"up_to": 100000}.
-- Fictional data; runs only in migrations.sh's disposable, network-disabled database; rolls back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.w_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'item track weight (WH-605): %', label; END IF; END $$;

CREATE FUNCTION pg_temp.w_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.w_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.w_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
    WHERE p.mobile = warehouse_security.normalize_phone(phone) ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
END $$;

CREATE FUNCTION pg_temp.w_as(claims jsonb, statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  PERFORM set_config('request.jwt.claims', claims::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN answer := jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE); END;
  EXECUTE 'RESET ROLE';
  RETURN answer;
END $$;

INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'),
  ('demo_auth_enabled', 'false')
  ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
  msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'TW605'
  WHERE id = (SELECT id FROM public.sms_config ORDER BY id DESC LIMIT 1);

SELECT warehouse_security.bootstrap_first_admin('9866660501', 'Track Weight Admin') AS admin_user \gset
SELECT id AS admin_profile FROM public.user_profiles WHERE auth_user_id = :'admin_user'::uuid \gset
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
  (gen_random_uuid(), '919866660502', 'Track Weight Supervisor', 'supervisor', true, 'approved'),
  (gen_random_uuid(), '919866660503', 'Track Weight Staff', 'staff', true, 'approved'),
  (gen_random_uuid(), '919866660504', 'Track Weight Customer', 'customer', true, 'approved');
SELECT id AS customer_profile FROM public.user_profiles WHERE mobile = '919866660504' \gset

SELECT pg_temp.w_login('9866660501') AS admin_claims \gset
SELECT pg_temp.w_login('919866660502') AS supervisor_claims \gset
SELECT pg_temp.w_login('919866660503') AS staff_claims \gset
SELECT pg_temp.w_login('919866660504') AS customer_claims \gset
SELECT warehouse_security.business_date(now()) AS today \gset

SELECT pg_temp.w_as(:'admin_claims'::jsonb, $q$SELECT public.create_customer('Track Weight Orchard', '9866660511')$q$) AS cust_res \gset
SELECT pg_temp.w_assert(:'cust_res'::jsonb->>'success' = 'true', 'fixture customer: ' || :'cust_res');
SELECT id AS cust_id FROM public.customers WHERE name = 'Track Weight Orchard' \gset
INSERT INTO public.users_customers_new(user_profile_id, customer_id, active) VALUES (:'customer_profile'::uuid, :'cust_id'::uuid, true);

-- ===========================================================================
-- 1. Schema default, column privileges, and no stale overloads
-- ===========================================================================
SELECT pg_temp.w_assert(
    EXISTS (
      SELECT 1 FROM pg_attribute a
      WHERE a.attrelid = 'public.items'::regclass AND a.attname = 'track_weight'
        AND NOT a.attisdropped AND a.attnotnull AND a.atttypid = 'boolean'::regtype
    )
    AND has_column_privilege('authenticated', 'public.items', 'track_weight', 'SELECT'),
  'items.track_weight is NOT NULL boolean and selectable by authenticated');

SELECT pg_temp.w_assert(
    (SELECT count(*) = 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'create_item')
    AND (SELECT pronargs = 6 AND pronargdefaults = 5 AND prosecdef
         AND has_function_privilege('authenticated', oid, 'EXECUTE')
         AND has_function_privilege('service_role', oid, 'EXECUTE')
         AND NOT has_function_privilege('anon', oid, 'EXECUTE')
         FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'create_item'),
  'create_item has single 6-arg SECURITY DEFINER overload with proper grants');

SELECT pg_temp.w_assert(
    (SELECT count(*) = 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'update_item')
    AND (SELECT pronargs = 6 AND pronargdefaults = 4 AND prosecdef
         AND has_function_privilege('authenticated', oid, 'EXECUTE')
         AND has_function_privilege('service_role', oid, 'EXECUTE')
         AND NOT has_function_privilege('anon', oid, 'EXECUTE')
         FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'update_item'),
  'update_item has single 6-arg SECURITY DEFINER overload with proper grants');

INSERT INTO public.items(name, packaging) VALUES ('TW Legacy Default', 'Bag');
SELECT pg_temp.w_assert(
    (SELECT track_weight = true FROM public.items WHERE name = 'TW Legacy Default'),
  'direct insert omitting track_weight defaults to true');

-- ===========================================================================
-- 2. Standard rate configured; create_item, staff inline, and role refusals
-- ===========================================================================
SELECT pg_temp.w_as(:'admin_claims'::jsonb,
  $q$SELECT public.set_standard_rate('[{"weight_min":0,"weight_max":50,"unit_price":4,"labour_rate":1,"tax_percent":5}]'::jsonb)$q$) AS std_init \gset
SELECT pg_temp.w_assert(:'std_init'::jsonb->>'success' = 'true', 'standard rate setup: ' || :'std_init');

-- Customer refused on create_item (2-arg and 6-arg) and update_item.
SELECT pg_temp.w_as(:'customer_claims'::jsonb, $q$SELECT public.create_item('Cust Refused 1', 'Bag')$q$) AS cust_c1 \gset
SELECT pg_temp.w_as(:'customer_claims'::jsonb, $q$SELECT public.create_item('Cust Refused 2', 'Tray', NULL, true, NULL, false)$q$) AS cust_c2 \gset
SELECT pg_temp.w_assert(
    :'cust_c1'::jsonb->>'state' = '42501'
    AND :'cust_c2'::jsonb->>'state' = '42501'
    AND NOT EXISTS (SELECT 1 FROM public.items WHERE name IN ('Cust Refused 1', 'Cust Refused 2')),
  'customer refused create_item (42501) and writes nothing');

-- Admin weight-tracked item (omitted p_track_weight defaults to true and gets standard rate).
SELECT pg_temp.w_as(:'admin_claims'::jsonb, $q$SELECT public.create_item('Test Potato', 'Bag')$q$) AS res_potato \gset
SELECT (:'res_potato'::jsonb#>>'{data,id}')::uuid AS potato_id \gset
SELECT pg_temp.w_assert(
    :'res_potato'::jsonb->>'success' = 'true'
    AND :'res_potato'::jsonb#>>'{data,track_weight}' = 'true'
    AND :'res_potato'::jsonb#>>'{data,rate_source}' = 'standard'
    AND (SELECT track_weight = true FROM public.items WHERE id = :'potato_id'::uuid)
    AND (SELECT count(*) = 1 FROM public.item_storage_prices WHERE item_id = :'potato_id'::uuid AND customer_id IS NULL),
  'create_item omitting p_track_weight defaults to true and assigns standard rate: ' || :'res_potato');

-- Admin per-unit item (p_track_weight := false skips standard rate even when facility standard rate exists).
SELECT pg_temp.w_as(:'admin_claims'::jsonb, $q$SELECT public.create_item('Test Egg', 'Tray', NULL, true, NULL, false)$q$) AS res_egg \gset
SELECT (:'res_egg'::jsonb#>>'{data,id}')::uuid AS egg_id \gset
SELECT pg_temp.w_assert(
    :'res_egg'::jsonb->>'success' = 'true'
    AND :'res_egg'::jsonb#>>'{data,track_weight}' = 'false'
    AND :'res_egg'::jsonb#>>'{data,rate_source}' = 'none'
    AND (SELECT track_weight = false FROM public.items WHERE id = :'egg_id'::uuid)
    AND NOT EXISTS (SELECT 1 FROM public.item_storage_prices WHERE item_id = :'egg_id'::uuid),
  'create_item with p_track_weight := false stores false and skips give_standard_rate: ' || :'res_egg');

-- Supervisor per-unit item.
SELECT pg_temp.w_as(:'supervisor_claims'::jsonb, $q$SELECT public.create_item('Sup Per Unit', 'Crate', NULL, true, NULL, false)$q$) AS res_sup \gset
SELECT (:'res_sup'::jsonb#>>'{data,id}')::uuid AS sup_flat_id \gset
SELECT pg_temp.w_assert(
    :'res_sup'::jsonb->>'success' = 'true'
    AND :'res_sup'::jsonb#>>'{data,track_weight}' = 'false'
    AND :'res_sup'::jsonb#>>'{data,rate_source}' = 'none'
    AND NOT EXISTS (SELECT 1 FROM public.item_storage_prices WHERE item_id = :'sup_flat_id'::uuid),
  'supervisor creates per-unit item with no standard rate: ' || :'res_sup');

-- Staff inline create_item with p_track_weight := false succeeds (active = true, rate_source = 'none'),
-- while passing p_rate_from_item or p_active = false is refused PERMISSION_DENIED.
SELECT pg_temp.w_as(:'staff_claims'::jsonb, $q$SELECT public.create_item('Test Quail Egg', 'Tray', NULL, true, NULL, false)$q$) AS res_quail \gset
SELECT (:'res_quail'::jsonb#>>'{data,id}')::uuid AS quail_egg_id \gset
SELECT pg_temp.w_assert(
    :'res_quail'::jsonb->>'success' = 'true'
    AND :'res_quail'::jsonb#>>'{data,active}' = 'true'
    AND :'res_quail'::jsonb#>>'{data,track_weight}' = 'false'
    AND :'res_quail'::jsonb#>>'{data,rate_source}' = 'none'
    AND (SELECT active = true AND track_weight = false FROM public.items WHERE id = :'quail_egg_id'::uuid)
    AND NOT EXISTS (SELECT 1 FROM public.item_storage_prices WHERE item_id = :'quail_egg_id'::uuid),
  'staff inline create_item with p_track_weight := false succeeds with no rate: ' || :'res_quail');

SELECT pg_temp.w_as(:'staff_claims'::jsonb, format($q$SELECT public.create_item('Staff Refused Copy', 'Tray', NULL, true, %L::uuid, false)$q$, :'egg_id')) AS staff_ref_copy \gset
SELECT pg_temp.w_as(:'staff_claims'::jsonb, $q$SELECT public.create_item('Staff Refused Inactive', 'Tray', NULL, false, NULL, false)$q$) AS staff_ref_inact \gset
SELECT pg_temp.w_assert(
    :'staff_ref_copy'::jsonb->>'error_code' = 'PERMISSION_DENIED'
    AND :'staff_ref_inact'::jsonb->>'error_code' = 'PERMISSION_DENIED'
    AND NOT EXISTS (SELECT 1 FROM public.items WHERE name IN ('Staff Refused Copy', 'Staff Refused Inactive')),
  'staff refused PERMISSION_DENIED when passing p_rate_from_item or p_active = false');

SELECT pg_temp.w_as(:'staff_claims'::jsonb, format($q$SELECT public.update_item(%L::uuid, 'Test Egg', 'Tray', NULL, true, true)$q$, :'egg_id')) AS staff_upd \gset
SELECT pg_temp.w_as(:'customer_claims'::jsonb, format($q$SELECT public.update_item(%L::uuid, 'Test Egg', 'Tray', NULL, true, true)$q$, :'egg_id')) AS cust_upd \gset
SELECT pg_temp.w_assert(
    :'staff_upd'::jsonb->>'state' = '42501'
    AND :'cust_upd'::jsonb->>'state' = '42501'
    AND (SELECT track_weight = false FROM public.items WHERE id = :'egg_id'::uuid),
  'staff and customer refused update_item (42501)');

-- ===========================================================================
-- 3. Flat rate [0, 100000] billing compatibility & p_rate_from_item matching/mismatching
-- ===========================================================================
SELECT pg_temp.w_as(:'admin_claims'::jsonb,
  format($q$SELECT public.replace_item_rates(%L::uuid, NULL, 'monthly', %L::date, '[{"weight_min":0,"weight_max":100000,"unit_price":12,"labour_rate":2,"tax_percent":5}]'::jsonb)$q$,
    :'egg_id', :'today')) AS egg_rate_res \gset
SELECT pg_temp.w_assert(:'egg_rate_res'::jsonb->>'success' = 'true', 'flat [0, 100000] rate saved on Test Egg: ' || :'egg_rate_res');

SELECT (public.find_storage_price(:'egg_id'::uuid, :'cust_id'::uuid, 0, :'today'::date, 'monthly')).unit_price AS p_zero,
       (public.find_storage_price(:'egg_id'::uuid, :'cust_id'::uuid, 1, :'today'::date, 'monthly')).unit_price AS p_legacy_one,
       warehouse_security.item_rate_cover(:'egg_id'::uuid) AS egg_cover \gset
SELECT pg_temp.w_assert(
    :p_zero = 12 AND :p_legacy_one = 12
    AND (:'egg_cover'::jsonb#>>'{monthly,up_to}')::int = 100000,
  'flat [0, 100000] matches weight = 0 and legacy weight = 1 in find_storage_price, and item_rate_cover returns up_to = 100000');

-- Mismatched p_rate_from_item must refuse pre-insert with INVALID_INPUT and insert NO row.
SELECT pg_temp.w_as(:'admin_claims'::jsonb,
  format($q$SELECT public.create_item('Bad Flat Copy', 'Tray', NULL, true, %L::uuid, false)$q$, :'potato_id')) AS bad_flat_copy \gset
SELECT pg_temp.w_as(:'admin_claims'::jsonb,
  format($q$SELECT public.create_item('Bad Weight Copy', 'Bag', NULL, true, %L::uuid, true)$q$, :'egg_id')) AS bad_weight_copy \gset
SELECT pg_temp.w_as(:'admin_claims'::jsonb,
  format($q$SELECT public.create_item('Bad Null Copy', 'Bag', NULL, true, %L::uuid, NULL)$q$, :'egg_id')) AS bad_null_copy \gset
SELECT pg_temp.w_assert(
    :'bad_flat_copy'::jsonb->>'success' = 'false' AND :'bad_flat_copy'::jsonb->>'error_code' = 'INVALID_INPUT'
    AND :'bad_weight_copy'::jsonb->>'success' = 'false' AND :'bad_weight_copy'::jsonb->>'error_code' = 'INVALID_INPUT'
    AND :'bad_null_copy'::jsonb->>'success' = 'false' AND :'bad_null_copy'::jsonb->>'error_code' = 'INVALID_INPUT'
    AND NOT EXISTS (SELECT 1 FROM public.items WHERE name IN ('Bad Flat Copy', 'Bad Weight Copy', 'Bad Null Copy')),
  'mismatched p_rate_from_item refused pre-insert with INVALID_INPUT and inserts no item');

-- Matching p_rate_from_item between two track_weight = false items copies the [0, 100000] flat rate.
SELECT pg_temp.w_as(:'admin_claims'::jsonb,
  format($q$SELECT public.create_item('Duck Egg', 'Tray', NULL, true, %L::uuid, false)$q$, :'egg_id')) AS good_flat_copy \gset
SELECT (:'good_flat_copy'::jsonb#>>'{data,id}')::uuid AS duck_egg_id \gset
SELECT pg_temp.w_assert(
    :'good_flat_copy'::jsonb->>'success' = 'true'
    AND :'good_flat_copy'::jsonb#>>'{data,track_weight}' = 'false'
    AND :'good_flat_copy'::jsonb#>>'{data,rate_source}' = 'copied'
    AND EXISTS (
      SELECT 1 FROM public.item_storage_prices
      WHERE item_id = :'duck_egg_id'::uuid AND customer_id IS NULL
        AND weight_min = 0 AND weight_max = 100000 AND unit_price = 12
    ),
  'matching p_rate_from_item on track_weight = false copies [0, 100000] flat rate: ' || :'good_flat_copy');

-- ===========================================================================
-- 4. update_item: preserve on NULL/omitted, toggle preserves rates/GRNs, blank-pkg rule, reactivation
-- ===========================================================================
-- Omitting p_track_weight or passing NULL preserves current track_weight.
SELECT pg_temp.w_as(:'admin_claims'::jsonb, format($q$SELECT public.update_item(%L::uuid, 'Test Egg', 'Tray')$q$, :'egg_id')) AS upd_egg_omit \gset
SELECT pg_temp.w_as(:'admin_claims'::jsonb, format($q$SELECT public.update_item(%L::uuid, 'Test Potato', 'Bag', NULL, NULL, NULL)$q$, :'potato_id')) AS upd_pot_null \gset
SELECT pg_temp.w_assert(
    :'upd_egg_omit'::jsonb->>'success' = 'true' AND :'upd_egg_omit'::jsonb#>>'{data,track_weight}' = 'false'
    AND :'upd_pot_null'::jsonb->>'success' = 'true' AND :'upd_pot_null'::jsonb#>>'{data,track_weight}' = 'true'
    AND (SELECT track_weight = false FROM public.items WHERE id = :'egg_id'::uuid)
    AND (SELECT track_weight = true FROM public.items WHERE id = :'potato_id'::uuid),
  'update_item preserves existing track_weight when p_track_weight is omitted or NULL');

-- Toggle weight-tracked item with existing multi-band rates & GRN history -> false leaves rates and GRN weights untouched.
SELECT pg_temp.w_as(:'admin_claims'::jsonb, $q$SELECT public.create_item('Toggle Spud', 'Bag')$q$) AS res_togglespud \gset
SELECT (:'res_togglespud'::jsonb#>>'{data,id}')::uuid AS toggle_spud_id \gset
SELECT pg_temp.w_as(:'admin_claims'::jsonb,
  format($q$SELECT public.replace_item_rates(%L::uuid, NULL, 'monthly', %L::date, '[{"weight_min":0,"weight_max":20,"unit_price":3,"labour_rate":1,"tax_percent":5},{"weight_min":21,"weight_max":100,"unit_price":5,"labour_rate":1.5,"tax_percent":5}]'::jsonb)$q$,
    :'toggle_spud_id', :'today')) AS toggle_rates \gset
SELECT pg_temp.w_assert(:'toggle_rates'::jsonb->>'success' = 'true', 'multi-band rates set on Toggle Spud');

SELECT pg_temp.w_as(:'staff_claims'::jsonb, format($q$
  SELECT public.save_grn(
    p_sender_name => 'Fixture Sender',
    p_supervisor_id => %L::uuid,
    p_supervisor_name => 'Track Weight Admin',
    p_gr_no => 'G605-HIST',
    p_date => now(),
    p_customer_id => %L::uuid,
    p_customer_name => 'Track Weight Orchard',
    p_pricing_mode => 'MONTHLY',
    p_idempotency_key => 'wh605-hist-1',
    p_items => jsonb_build_array(
      jsonb_build_object('item_id', %L, 'item_name', 'Toggle Spud', 'packaging', 'Bag', 'qty', 4, 'weight', 45, 'rack', 'H1', 'package_mark', 'HM1')
    )
  )$q$, :'admin_profile', :'cust_id', :'toggle_spud_id')) AS hist_grn \gset
SELECT (:'hist_grn'::jsonb#>>'{data,item_ids,0}')::uuid AS hist_line_id \gset
SELECT pg_temp.w_assert(:'hist_grn'::jsonb->>'success' = 'true', 'historical GRN saved: ' || :'hist_grn');

SELECT pg_temp.w_as(:'supervisor_claims'::jsonb,
  format($q$SELECT public.update_item(%L::uuid, 'Toggle Spud', 'Bag', NULL, NULL, false)$q$, :'toggle_spud_id')) AS toggled_off \gset
SELECT pg_temp.w_assert(
    :'toggled_off'::jsonb->>'success' = 'true'
    AND :'toggled_off'::jsonb#>>'{data,track_weight}' = 'false'
    AND (SELECT track_weight = false FROM public.items WHERE id = :'toggle_spud_id'::uuid)
    AND (SELECT count(*) = 2 AND string_agg(weight_min || '-' || weight_max, ',' ORDER BY weight_min) = '0-20,21-100'
         FROM public.item_storage_prices WHERE item_id = :'toggle_spud_id'::uuid AND customer_id IS NULL)
    AND (SELECT weight = 45 FROM public.goodsreceived_trl WHERE id = :'hist_line_id'::uuid),
  'toggling track_weight true -> false leaves existing rates and historical GRN weights untouched: ' || :'toggled_off');

-- Active-only blank-packaging exemption is refused when track_weight changes on an old item with NULL packaging.
INSERT INTO public.items(name, packaging, active, track_weight) VALUES ('Old Null Pkg', NULL, true, true);
SELECT id AS old_null_id FROM public.items WHERE name = 'Old Null Pkg' \gset
SELECT pg_temp.w_as(:'admin_claims'::jsonb, format($q$SELECT public.update_item(%L::uuid, 'Old Null Pkg', NULL, NULL, false, NULL)$q$, :'old_null_id')) AS null_pkg_off \gset
SELECT pg_temp.w_as(:'admin_claims'::jsonb, format($q$SELECT public.update_item(%L::uuid, 'Old Null Pkg', NULL, NULL, true, NULL)$q$, :'old_null_id')) AS null_pkg_on \gset
SELECT pg_temp.w_as(:'admin_claims'::jsonb, format($q$SELECT public.update_item(%L::uuid, 'Old Null Pkg', NULL, NULL, NULL, false)$q$, :'old_null_id')) AS null_pkg_tw \gset
SELECT pg_temp.w_assert(
    :'null_pkg_off'::jsonb->>'success' = 'true'
    AND :'null_pkg_on'::jsonb->>'success' = 'true'
    AND :'null_pkg_tw'::jsonb->>'success' = 'false'
    AND :'null_pkg_tw'::jsonb->>'error_code' = 'INVALID_INPUT'
    AND :'null_pkg_tw'::jsonb->>'message' = 'Packaging is required'
    AND (SELECT track_weight = true FROM public.items WHERE id = :'old_null_id'::uuid),
  'active-only blank-packaging exemption is refused when p_track_weight changes: ' || :'null_pkg_tw');

-- Re-activating an inactive track_weight = false item does NOT assign kg standard rates.
SELECT pg_temp.w_as(:'admin_claims'::jsonb, $q$SELECT public.create_item('Inactive Flat', 'Tray', NULL, false, NULL, false)$q$) AS res_inact_flat \gset
SELECT (:'res_inact_flat'::jsonb#>>'{data,id}')::uuid AS inact_flat_id \gset
SELECT pg_temp.w_as(:'admin_claims'::jsonb, format($q$SELECT public.update_item(%L::uuid, 'Inactive Flat', 'Tray', NULL, true, NULL)$q$, :'inact_flat_id')) AS react_flat \gset
SELECT pg_temp.w_assert(
    :'react_flat'::jsonb->>'success' = 'true'
    AND :'react_flat'::jsonb#>>'{data,active}' = 'true'
    AND :'react_flat'::jsonb#>>'{data,track_weight}' = 'false'
    AND (:'react_flat'::jsonb#>'{data,rate_source}') IS NULL
    AND NOT EXISTS (SELECT 1 FROM public.item_storage_prices WHERE item_id = :'inact_flat_id'::uuid),
  're-activating an inactive track_weight = false item assigns no kg standard rate: ' || :'react_flat');

-- ===========================================================================
-- 5. set_standard_rate (dry-run & apply) & warehouse_security.give_standard_rate
-- ===========================================================================
-- Add one unrated active track_weight = true item (staff-added so it has 0 rate rows).
SELECT pg_temp.w_as(:'staff_claims'::jsonb, $q$SELECT public.create_item('Unrated Weight Item', 'Bag', NULL, true, NULL, true)$q$) AS res_unrated_w \gset
SELECT (:'res_unrated_w'::jsonb#>>'{data,id}')::uuid AS unrated_w_id \gset
SELECT pg_temp.w_assert(
    :'res_unrated_w'::jsonb->>'success' = 'true'
    AND NOT EXISTS (SELECT 1 FROM public.item_storage_prices WHERE item_id = :'unrated_w_id'::uuid),
  'setup unrated active track_weight = true item');

SELECT count(*)::int AS expected_unrated_weight
  FROM public.items i
  WHERE i.active AND i.track_weight = true
    AND NOT EXISTS (SELECT 1 FROM public.item_storage_prices r WHERE r.item_id = i.id AND r.customer_id IS NULL) \gset
SELECT count(*)::int AS unrated_flat_count
  FROM public.items i
  WHERE i.active AND i.track_weight = false
    AND NOT EXISTS (SELECT 1 FROM public.item_storage_prices r WHERE r.item_id = i.id AND r.customer_id IS NULL) \gset
SELECT pg_temp.w_assert(:expected_unrated_weight = 1 AND :unrated_flat_count >= 3,
  'expected 1 unrated weight item and >=3 unrated flat items before set_standard_rate');

SELECT pg_temp.w_as(:'admin_claims'::jsonb,
  $q$SELECT public.set_standard_rate('[{"weight_min":0,"weight_max":60,"unit_price":6,"labour_rate":1.5,"tax_percent":5}]'::jsonb, NULL, true)$q$) AS dry_res \gset
SELECT pg_temp.w_assert(
    :'dry_res'::jsonb->>'success' = 'true'
    AND (:'dry_res'::jsonb#>>'{data,items_priced}')::int = :expected_unrated_weight,
  'set_standard_rate dry_run excludes track_weight = false items: ' || :'dry_res');

SELECT pg_temp.w_as(:'admin_claims'::jsonb,
  $q$SELECT public.set_standard_rate('[{"weight_min":0,"weight_max":60,"unit_price":6,"labour_rate":1.5,"tax_percent":5}]'::jsonb, NULL, false)$q$) AS apply_res \gset
SELECT pg_temp.w_assert(
    :'apply_res'::jsonb->>'success' = 'true'
    AND (:'apply_res'::jsonb#>>'{data,items_priced}')::int = :expected_unrated_weight
    AND EXISTS (SELECT 1 FROM public.item_storage_prices WHERE item_id = :'unrated_w_id'::uuid AND weight_max = 60 AND unit_price = 6)
    AND NOT EXISTS (SELECT 1 FROM public.item_storage_prices WHERE item_id IN (:'quail_egg_id'::uuid, :'sup_flat_id'::uuid, :'inact_flat_id'::uuid)),
  'set_standard_rate apply prices only track_weight = true items: ' || :'apply_res');

SELECT warehouse_security.give_standard_rate(:'quail_egg_id'::uuid, :'today'::date) AS direct_give \gset
SELECT pg_temp.w_assert(
    :direct_give = 0
    AND NOT EXISTS (SELECT 1 FROM public.item_storage_prices WHERE item_id = :'quail_egg_id'::uuid),
  'direct warehouse_security.give_standard_rate returns 0 and inserts nothing for track_weight = false');

-- ===========================================================================
-- 6. All 6 read RPCs + warehouse_sync.entity_rows exposure
-- ===========================================================================
SELECT pg_temp.w_as(:'staff_claims'::jsonb, format($q$
  SELECT public.save_grn(
    p_sender_name => 'Fixture Sender',
    p_supervisor_id => %L::uuid,
    p_supervisor_name => 'Track Weight Admin',
    p_gr_no => 'G605-MIX',
    p_date => now(),
    p_customer_id => %L::uuid,
    p_customer_name => 'Track Weight Orchard',
    p_pricing_mode => 'MONTHLY',
    p_idempotency_key => 'wh605-mix-1',
    p_items => jsonb_build_array(
      jsonb_build_object('item_id', %L, 'item_name', 'Test Egg', 'packaging', 'Tray', 'qty', 10, 'weight', 0, 'rack', 'R1', 'package_mark', 'M1'),
      jsonb_build_object('item_id', %L, 'item_name', 'Test Potato', 'packaging', 'Bag', 'qty', 5, 'weight', 50, 'rack', 'R2', 'package_mark', 'M2')
    )
  )$q$, :'admin_profile', :'cust_id', :'egg_id', :'potato_id')) AS mix_grn \gset
SELECT (:'mix_grn'::jsonb#>>'{data,grn_id}')::uuid AS mix_grn_id \gset
SELECT pg_temp.w_assert(:'mix_grn'::jsonb->>'success' = 'true', 'mixed GRN saved: ' || :'mix_grn');

-- 6.1 search_items_autocomplete
SELECT pg_temp.w_as(:'staff_claims'::jsonb, $q$SELECT public.search_items_autocomplete('Test ', true, 50)$q$) AS ac_res \gset
SELECT pg_temp.w_assert(
    (SELECT (e->>'track_weight')::boolean = false FROM jsonb_array_elements(:'ac_res'::jsonb->'items') e WHERE e->>'id' = :'egg_id')
    AND (SELECT (e->>'track_weight')::boolean = true FROM jsonb_array_elements(:'ac_res'::jsonb->'items') e WHERE e->>'id' = :'potato_id'),
  'search_items_autocomplete exposes accurate track_weight');

-- 6.2 get_items
SELECT pg_temp.w_as(:'customer_claims'::jsonb, $q$SELECT public.get_items('Test ', true, 50, 0)$q$) AS items_res \gset
SELECT pg_temp.w_assert(
    (SELECT (e->>'track_weight')::boolean = false FROM jsonb_array_elements(:'items_res'::jsonb#>'{data,items}') e WHERE e->>'id' = :'egg_id')
    AND (SELECT (e->>'track_weight')::boolean = true FROM jsonb_array_elements(:'items_res'::jsonb#>'{data,items}') e WHERE e->>'id' = :'potato_id'),
  'get_items exposes accurate track_weight');

-- 6.3 get_item
SELECT pg_temp.w_as(:'customer_claims'::jsonb, format($q$SELECT public.get_item(%L::uuid)$q$, :'egg_id')) AS item_egg \gset
SELECT pg_temp.w_as(:'customer_claims'::jsonb, format($q$SELECT public.get_item(%L::uuid)$q$, :'potato_id')) AS item_pot \gset
SELECT pg_temp.w_assert(
    :'item_egg'::jsonb#>>'{data,track_weight}' = 'false'
    AND :'item_pot'::jsonb#>>'{data,track_weight}' = 'true',
  'get_item exposes accurate track_weight');

-- 6.4 get_item_storage_prices
SELECT pg_temp.w_as(:'admin_claims'::jsonb,
  format($q$SELECT public.get_item_storage_prices(jsonb_build_object('item_ids', jsonb_build_array(%L, %L)), 'item_name', 'asc', 50, 0)$q$,
    :'egg_id', :'potato_id')) AS prices_res \gset
SELECT pg_temp.w_assert(
    :'prices_res'::jsonb->>'success' = 'true'
    AND (SELECT bool_and((e->>'item_track_weight')::boolean = false) FROM jsonb_array_elements(:'prices_res'::jsonb->'data') e WHERE e->>'item_id' = :'egg_id')
    AND (SELECT bool_and((e->>'item_track_weight')::boolean = true) FROM jsonb_array_elements(:'prices_res'::jsonb->'data') e WHERE e->>'item_id' = :'potato_id'),
  'get_item_storage_prices exposes accurate item_track_weight: ' || :'prices_res');

-- 6.5 get_grn_details (verified as admin and customer)
SELECT pg_temp.w_as(:'admin_claims'::jsonb, format($q$SELECT public.get_grn_details(%L::uuid)$q$, :'mix_grn_id')) AS grn_det_adm \gset
SELECT pg_temp.w_as(:'customer_claims'::jsonb, format($q$SELECT public.get_grn_details(%L::uuid)$q$, :'mix_grn_id')) AS grn_det_cust \gset
SELECT pg_temp.w_assert(
    (SELECT (e#>>'{item_details,track_weight}')::boolean = false FROM jsonb_array_elements(:'grn_det_adm'::jsonb#>'{data,grn,items}') e WHERE e#>>'{item_details,id}' = :'egg_id')
    AND (SELECT (e#>>'{item_details,track_weight}')::boolean = true FROM jsonb_array_elements(:'grn_det_adm'::jsonb#>'{data,grn,items}') e WHERE e#>>'{item_details,id}' = :'potato_id')
    AND (SELECT (e#>>'{item_details,track_weight}')::boolean = false FROM jsonb_array_elements(:'grn_det_cust'::jsonb#>'{data,grn,items}') e WHERE e#>>'{item_details,id}' = :'egg_id'),
  'get_grn_details exposes item_details.track_weight accurately');

-- 6.6 get_grn_item_rates (verified as staff and customer)
SELECT pg_temp.w_as(:'staff_claims'::jsonb, format($q$SELECT public.get_grn_item_rates(%L::uuid)$q$, :'mix_grn_id')) AS grn_rates_stf \gset
SELECT pg_temp.w_as(:'customer_claims'::jsonb, format($q$SELECT public.get_grn_item_rates(%L::uuid)$q$, :'mix_grn_id')) AS grn_rates_cust \gset
SELECT pg_temp.w_assert(
    (SELECT (e->>'track_weight')::boolean = false FROM jsonb_array_elements(:'grn_rates_stf'::jsonb#>'{data,rates}') e WHERE e->>'item_id' = :'egg_id')
    AND (SELECT (e->>'track_weight')::boolean = true FROM jsonb_array_elements(:'grn_rates_stf'::jsonb#>'{data,rates}') e WHERE e->>'item_id' = :'potato_id')
    AND (SELECT (e->>'track_weight')::boolean = false FROM jsonb_array_elements(:'grn_rates_cust'::jsonb#>'{data,rates}') e WHERE e->>'item_id' = :'egg_id'),
  'get_grn_item_rates exposes track_weight accurately');

-- 6.7 warehouse_sync.entity_rows('items', ...)
SELECT (SELECT body FROM warehouse_sync.entity_rows('admin', :'admin_profile'::uuid, NULL::uuid[], 'items', ARRAY[:'egg_id'], NULL::text, 10) LIMIT 1) AS sync_egg,
       (SELECT body FROM warehouse_sync.entity_rows('admin', :'admin_profile'::uuid, NULL::uuid[], 'items', ARRAY[:'potato_id'], NULL::text, 10) LIMIT 1) AS sync_pot \gset
SELECT pg_temp.w_assert(
    (:'sync_egg'::jsonb ? 'track_weight') AND (:'sync_egg'::jsonb->>'track_weight')::boolean = false
    AND (:'sync_pot'::jsonb ? 'track_weight') AND (:'sync_pot'::jsonb->>'track_weight')::boolean = true,
  'warehouse_sync.entity_rows exposes track_weight for items');

ROLLBACK;
