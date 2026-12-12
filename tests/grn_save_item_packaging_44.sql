-- WH-44 (definitions/save_grn.sql, definitions/update_grn.sql):
-- save_grn and update_grn (on unlocked lines and newly added lines) derive/enforce each line's packaging word
-- from the matched catalog item (cleaned via warehouse_security.clean_packaging), falling back to the cleaned
-- caller-supplied packaging only when the catalog item has no configured packaging (NULL / blank).
-- Locked (dispatched/invoiced) lines preserve their stored historical packaging untouched and never spuriously
-- trip LOT_DISPATCHED or LOT_INVOICED if items.packaging changes later.
-- Fictional data; runs only in migrations.sh's disposable, network-disabled database; rolls back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.gp_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'grn packaging 44: %', label; END IF; END $$;

CREATE FUNCTION pg_temp.gp_call(statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  BEGIN EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN RETURN jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE); END;
  RETURN answer;
END $$;

CREATE FUNCTION pg_temp.gp_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.gp_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.gp_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
    WHERE p.mobile = warehouse_security.normalize_phone(phone) ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
END $$;

-- Structure, grants and security attributes preserved.
SELECT pg_temp.gp_assert(
    count(*) = 2
    AND bool_and(p.prosecdef
      AND pg_get_functiondef(p.oid) ~ ('BEGIN\s+PERFORM warehouse_security\.authorize_rpc\(''' || p.proname || ''',')
      AND p.proconfig = ARRAY['search_path=pg_catalog, public, extensions, utils, pg_temp', 'jit=off']
      AND has_function_privilege('authenticated', p.oid, 'EXECUTE')
      AND NOT has_function_privilege('anon', p.oid, 'EXECUTE')),
    'save_grn and update_grn keep SECURITY DEFINER, authorize_rpc first, search_path/jit and grants')
  FROM pg_proc p
  WHERE p.pronamespace = 'public'::regnamespace
    AND p.proname IN ('save_grn', 'update_grn');

-- Auth setup (fictional users).
INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'),
  ('demo_auth_enabled', 'false')
  ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
  msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST';

SELECT warehouse_security.bootstrap_first_admin('9888884401', 'GRN Packaging Administrator') AS admin_user \gset
SELECT id AS admin_profile FROM public.user_profiles WHERE auth_user_id = :'admin_user'::uuid \gset
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
  (gen_random_uuid(), '919888884402', 'GRN Packaging Staff', 'staff', true, 'approved'),
  (gen_random_uuid(), '919888884403', 'GRN Packaging Customer', 'customer', true, 'approved');
SELECT pg_temp.gp_login('9888884401') AS admin_claims \gset
SELECT pg_temp.gp_login('9888884402') AS staff_claims \gset
SELECT pg_temp.gp_login('9888884403') AS customer_claims \gset

-- Fixture customer and catalog items.
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.gp_assert(public.create_customer('GRN Packaging Orchard', '9888884411')->>'success' = 'true', 'customer');
SELECT pg_temp.gp_assert(public.create_item('Pack44 Apples', 'crate')->>'success' = 'true', 'item crate');
SELECT pg_temp.gp_assert(public.create_item('Pack44 Mangoes', 'box')->>'success' = 'true', 'item box');
RESET ROLE;

SELECT id AS cust_id FROM public.customers WHERE name = 'GRN Packaging Orchard' \gset
SELECT id AS item_crate FROM public.items WHERE name = 'Pack44 Apples' \gset
SELECT id AS item_box FROM public.items WHERE name = 'Pack44 Mangoes' \gset

-- Give item_crate uncleaned outer whitespace in items.packaging to prove clean_packaging(i.packaging) runs,
-- plus two legacy items without configured packaging (NULL and whitespace-only).
UPDATE public.items SET packaging = chr(160) || '  crate  ' WHERE id = :'item_crate'::uuid;
INSERT INTO public.items(name, packaging) VALUES
  ('Pack44 Legacy Null', NULL),
  ('Pack44 Legacy Blank', '   ');
SELECT id AS item_legacy FROM public.items WHERE name = 'Pack44 Legacy Null' \gset
SELECT id AS item_blank FROM public.items WHERE name = 'Pack44 Legacy Blank' \gset

-- ===========================================================================
-- Case 1 (save_grn): item's cleaned packaging wins over mismatched/NULL caller packaging;
-- possible_duplicate_grn sees the derived packaging.
-- ===========================================================================
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.save_grn(
  p_sender_name => 'Fixture Sender',
  p_supervisor_id => :'admin_profile'::uuid,
  p_supervisor_name => 'GRN Packaging Administrator',
  p_gr_no => 'G44-1',
  p_date => '2026-04-01T12:00:00Z',
  p_customer_id => :'cust_id'::uuid,
  p_customer_name => 'GRN Packaging Orchard',
  p_pricing_mode => 'MONTHLY',
  p_idempotency_key => 'gp44-save-1',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_crate', 'item_name', 'Pack44 Apples', 'packaging', 'bag', 'qty', 10, 'weight', 12, 'rack', 'A1', 'package_mark', '11'),
    jsonb_build_object('item_id', :'item_crate', 'item_name', 'Pack44 Apples', 'packaging', NULL,  'qty', 5,  'weight', 10, 'rack', 'A2', 'package_mark', '12')
  )) AS save1 \gset
SELECT public.save_grn(
  p_sender_name => 'Fixture Sender',
  p_supervisor_id => :'admin_profile'::uuid,
  p_supervisor_name => 'GRN Packaging Administrator',
  p_gr_no => 'G44-1-DUP',
  p_date => '2026-04-01T12:00:00Z',
  p_customer_id => :'cust_id'::uuid,
  p_customer_name => 'GRN Packaging Orchard',
  p_pricing_mode => 'MONTHLY',
  p_idempotency_key => 'gp44-save-dup',
  p_warn_duplicate => true,
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_crate', 'item_name', 'Pack44 Apples', 'packaging', 'sack', 'qty', 8, 'weight', 12, 'rack', 'A3')
  )) AS save1_dup \gset
RESET ROLE;

SELECT (:'save1'::jsonb#>>'{data,grn_id}')::uuid AS grn1 \gset
SELECT (:'save1'::jsonb#>>'{data,item_ids,0}')::uuid AS grn1_l0,
       (:'save1'::jsonb#>>'{data,item_ids,1}')::uuid AS grn1_l1 \gset

SELECT pg_temp.gp_assert(
    :'save1'::jsonb->>'success' = 'true'
    AND (SELECT packaging = 'crate' FROM public.goodsreceived_trl WHERE id = :'grn1_l0'::uuid)
    AND (SELECT packaging = 'crate' FROM public.goodsreceived_trl WHERE id = :'grn1_l1'::uuid),
  'Case 1: save_grn enforces cleaned item packaging over mismatched bag and NULL: ' || :'save1');

SELECT pg_temp.gp_assert(
    :'save1_dup'::jsonb->>'success' = 'false'
    AND :'save1_dup'::jsonb->>'reason' = 'POSSIBLE_DUPLICATE'
    AND NOT EXISTS (SELECT 1 FROM public.goodsreceived WHERE gr_no = 'G44-1-DUP'),
  'Case 1: possible_duplicate_grn compares derived item packaging (crate) even when callers pass bag vs sack: ' || :'save1_dup');

-- ===========================================================================
-- Case 2 (save_grn legacy NULL/blank-packaging item): caller packaging is cleaned and saved, or NULL stays NULL.
-- ===========================================================================
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.save_grn(
  p_sender_name => 'Fixture Sender',
  p_supervisor_id => :'admin_profile'::uuid,
  p_supervisor_name => 'GRN Packaging Administrator',
  p_gr_no => 'G44-2',
  p_date => '2026-04-01T12:00:00Z',
  p_customer_id => :'cust_id'::uuid,
  p_customer_name => 'GRN Packaging Orchard',
  p_pricing_mode => 'MONTHLY',
  p_idempotency_key => 'gp44-save-2',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_legacy', 'item_name', 'Pack44 Legacy Null',  'packaging', chr(160) || '  box  ', 'qty', 10, 'weight', 10, 'rack', 'B1'),
    jsonb_build_object('item_id', :'item_legacy', 'item_name', 'Pack44 Legacy Null',  'packaging', NULL,                  'qty', 10, 'weight', 10, 'rack', 'B2'),
    jsonb_build_object('item_id', :'item_legacy', 'item_name', 'Pack44 Legacy Null',  'packaging', '   ',                 'qty', 10, 'weight', 10, 'rack', 'B3'),
    jsonb_build_object('item_id', :'item_blank',  'item_name', 'Pack44 Legacy Blank', 'packaging', '  tin  ',             'qty', 10, 'weight', 10, 'rack', 'B4')
  )) AS save2 \gset
RESET ROLE;

SELECT (:'save2'::jsonb#>>'{data,grn_id}')::uuid AS grn2 \gset
SELECT (:'save2'::jsonb#>>'{data,item_ids,0}')::uuid AS grn2_l0,
       (:'save2'::jsonb#>>'{data,item_ids,1}')::uuid AS grn2_l1,
       (:'save2'::jsonb#>>'{data,item_ids,2}')::uuid AS grn2_l2,
       (:'save2'::jsonb#>>'{data,item_ids,3}')::uuid AS grn2_l3 \gset

SELECT pg_temp.gp_assert(
    :'save2'::jsonb->>'success' = 'true'
    AND (SELECT packaging = 'box' FROM public.goodsreceived_trl WHERE id = :'grn2_l0'::uuid)
    AND (SELECT packaging IS NULL  FROM public.goodsreceived_trl WHERE id = :'grn2_l1'::uuid)
    AND (SELECT packaging IS NULL  FROM public.goodsreceived_trl WHERE id = :'grn2_l2'::uuid)
    AND (SELECT packaging = 'tin' FROM public.goodsreceived_trl WHERE id = :'grn2_l3'::uuid),
  'Case 2: legacy NULL/blank-packaging item cleans and saves caller packaging (or NULL): ' || :'save2');

-- ===========================================================================
-- Case 3 (update_grn unlocked lines & newly added lines):
--   - mismatched/NULL packaging on unlocked line is overridden by item's packaging
--   - changing item_id updates packaging to the new item's packaging
--   - legacy NULL-packaging item keeps cleaned caller packaging (or NULL)
--   - newly added line enforces item's packaging over mismatched/NULL caller packaging
-- ===========================================================================
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.update_grn(
  p_grn_id => :'grn1'::uuid,
  p_items => jsonb_build_array(
    -- Existing line 0: same item_crate, mismatched caller packaging 'bag' -> becomes 'crate'
    jsonb_build_object('id', :'grn1_l0', 'item_id', :'item_crate', 'item_name', 'Pack44 Apples', 'packaging', 'bag', 'qty', 12, 'weight', 12, 'rack', 'A1', 'package_mark', '11'),
    -- Existing line 1: item_id changed from item_crate to item_box, stale caller packaging 'crate' -> becomes 'box'
    jsonb_build_object('id', :'grn1_l1', 'item_id', :'item_box', 'item_name', 'Pack44 Mangoes', 'packaging', 'crate', 'qty', 6, 'weight', 10, 'rack', 'A2', 'package_mark', '12'),
    -- New line (no id): item_crate with mismatched packaging 'sack' -> becomes 'crate'
    jsonb_build_object('item_id', :'item_crate', 'item_name', 'Pack44 Apples', 'packaging', 'sack', 'qty', 4, 'weight', 8, 'rack', 'A3', 'package_mark', '13'),
    -- New line (no id): item_crate with NULL packaging -> becomes 'crate'
    jsonb_build_object('item_id', :'item_crate', 'item_name', 'Pack44 Apples', 'packaging', NULL, 'qty', 3, 'weight', 8, 'rack', 'A4', 'package_mark', '14'),
    -- New line (no id): item_legacy with caller packaging '  carton  ' -> becomes 'carton'
    jsonb_build_object('item_id', :'item_legacy', 'item_name', 'Pack44 Legacy Null', 'packaging', '  carton  ', 'qty', 2, 'weight', 8, 'rack', 'A5', 'package_mark', '15')
  )) AS upd1 \gset

-- Also verify NULL packaging on an unlocked item_crate line and legacy edit on grn2.
SELECT public.update_grn(
  p_grn_id => :'grn2'::uuid,
  p_items => jsonb_build_array(
    jsonb_build_object('id', :'grn2_l0', 'item_id', :'item_legacy', 'item_name', 'Pack44 Legacy Null', 'packaging', '  drum  ', 'qty', 10, 'weight', 10, 'rack', 'B1'),
    jsonb_build_object('id', :'grn2_l1', 'item_id', :'item_legacy', 'item_name', 'Pack44 Legacy Null', 'packaging', '   ',      'qty', 10, 'weight', 10, 'rack', 'B2'),
    jsonb_build_object('id', :'grn2_l2', 'item_id', :'item_crate',  'item_name', 'Pack44 Apples',      'packaging', NULL,       'qty', 10, 'weight', 10, 'rack', 'B3'),
    jsonb_build_object('id', :'grn2_l3', 'item_id', :'item_blank',  'item_name', 'Pack44 Legacy Blank','packaging', NULL,       'qty', 10, 'weight', 10, 'rack', 'B4')
  )) AS upd2 \gset
RESET ROLE;

SELECT pg_temp.gp_assert(
    :'upd1'::jsonb->>'success' = 'true'
    AND (SELECT packaging = 'crate'  FROM public.goodsreceived_trl WHERE id = :'grn1_l0'::uuid)
    AND (SELECT item_id = :'item_box'::uuid AND packaging = 'box' FROM public.goodsreceived_trl WHERE id = :'grn1_l1'::uuid)
    AND (SELECT packaging = 'crate'  FROM public.goodsreceived_trl WHERE gr_id = :'grn1'::uuid AND package_mark = '13')
    AND (SELECT packaging = 'crate'  FROM public.goodsreceived_trl WHERE gr_id = :'grn1'::uuid AND package_mark = '14')
    AND (SELECT packaging = 'carton' FROM public.goodsreceived_trl WHERE gr_id = :'grn1'::uuid AND package_mark = '15')
    AND (SELECT bool_and((e->>'packaging') = 'crate')
         FROM jsonb_array_elements(:'upd1'::jsonb#>'{grn,items}') e
         WHERE e->>'package_mark' IN ('11', '13', '14')),
  'Case 3a: update_grn enforces item packaging on unlocked updates, item_id switches, and new lines: ' || :'upd1');

SELECT pg_temp.gp_assert(
    :'upd2'::jsonb->>'success' = 'true'
    AND (SELECT packaging = 'drum'  FROM public.goodsreceived_trl WHERE id = :'grn2_l0'::uuid)
    AND (SELECT packaging IS NULL   FROM public.goodsreceived_trl WHERE id = :'grn2_l1'::uuid)
    AND (SELECT packaging = 'crate' FROM public.goodsreceived_trl WHERE id = :'grn2_l2'::uuid)
    AND (SELECT packaging IS NULL   FROM public.goodsreceived_trl WHERE id = :'grn2_l3'::uuid),
  'Case 3b: update_grn handles legacy NULL/blank items and NULL caller packaging on item_crate: ' || :'upd2');

-- ===========================================================================
-- Case 4 (update_grn locked/dispatched and invoiced lines):
--   - Changing items.packaging after save does NOT overwrite a dispatched line's stored t.packaging
--     and does NOT spuriously trip LOT_DISPATCHED or LOT_INVOICED when editing unlocked fields/lines.
-- ===========================================================================
-- Restore clean 'crate' on item_crate before Case 4.
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.gp_assert(public.update_item(:'item_crate'::uuid, 'Pack44 Apples', 'crate')->>'success' = 'true', 'reset item_crate to crate');

-- 4a: Dispatched line (not invoiced).
SELECT public.save_grn(
  p_sender_name => 'Fixture Sender',
  p_supervisor_id => :'admin_profile'::uuid,
  p_supervisor_name => 'GRN Packaging Administrator',
  p_gr_no => 'G44-DISP',
  p_date => '2026-04-01T12:00:00Z',
  p_customer_id => :'cust_id'::uuid,
  p_customer_name => 'GRN Packaging Orchard',
  p_pricing_mode => 'MONTHLY',
  p_idempotency_key => 'gp44-disp-grn',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_crate', 'item_name', 'Pack44 Apples', 'packaging', 'crate', 'qty', 10, 'weight', 10, 'rack', 'D1', 'package_mark', '41'),
    jsonb_build_object('item_id', :'item_crate', 'item_name', 'Pack44 Apples', 'packaging', 'crate', 'qty', 10, 'weight', 10, 'rack', 'D2', 'package_mark', '42')
  )) AS save_disp \gset
SELECT (:'save_disp'::jsonb#>>'{data,grn_id}')::uuid AS grn_disp,
       (:'save_disp'::jsonb#>>'{data,item_ids,0}')::uuid AS line_disp,
       (:'save_disp'::jsonb#>>'{data,item_ids,1}')::uuid AS line_open \gset

SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object('disp_date', '2026-05-02', 'customer_id', :'cust_id', 'customer_name', 'GRN Packaging Orchard',
    'supervisor_id', :'admin_profile', 'supervisor_name', 'GRN Packaging Administrator', 'disp_no', 'D44-1'),
  ARRAY[jsonb_build_object('gr_trl_id', :'line_disp', 'disp_qty', 4)],
  0, 'gp44-disp-1') AS disp1 \gset
SELECT pg_temp.gp_assert(:'disp1'::jsonb->>'success' = 'true', 'dispatch 4 from line_disp: ' || :'disp1');

-- Now change catalog item_crate packaging from 'crate' to 'tray'.
SELECT pg_temp.gp_assert(public.update_item(:'item_crate'::uuid, 'Pack44 Apples', 'tray')->>'success' = 'true', 'change item_crate to tray');

-- Edit GRN: re-send line_disp with its stored 'crate' (changing unlocked weight/rack), and re-send unlocked line_open.
SELECT public.update_grn(
  p_grn_id => :'grn_disp'::uuid,
  p_items => jsonb_build_array(
    jsonb_build_object('id', :'line_disp', 'item_id', :'item_crate', 'item_name', 'Pack44 Apples', 'packaging', 'crate', 'qty', 10, 'weight', 25, 'rack', 'D9', 'package_mark', '41'),
    jsonb_build_object('id', :'line_open', 'item_id', :'item_crate', 'item_name', 'Pack44 Apples', 'packaging', 'crate', 'qty', 10, 'weight', 10, 'rack', 'D2', 'package_mark', '42')
  )) AS upd_disp_ok \gset

-- Attempting to send 'tray' for the dispatched line still trips LOT_DISPATCHED.
SELECT public.update_grn(
  p_grn_id => :'grn_disp'::uuid,
  p_items => jsonb_build_array(
    jsonb_build_object('id', :'line_disp', 'item_id', :'item_crate', 'item_name', 'Pack44 Apples', 'packaging', 'tray', 'qty', 10, 'weight', 25, 'rack', 'D9', 'package_mark', '41'),
    jsonb_build_object('id', :'line_open', 'item_id', :'item_crate', 'item_name', 'Pack44 Apples', 'packaging', 'tray', 'qty', 10, 'weight', 10, 'rack', 'D2', 'package_mark', '42')
  )) AS upd_disp_locked \gset
RESET ROLE;

SELECT pg_temp.gp_assert(
    :'upd_disp_ok'::jsonb->>'success' = 'true'
    AND (SELECT packaging = 'crate' AND weight = 25 AND rack = 'D9' FROM public.goodsreceived_trl WHERE id = :'line_disp'::uuid)
    AND (SELECT packaging = 'tray' FROM public.goodsreceived_trl WHERE id = :'line_open'::uuid),
  'Case 4a: dispatched line preserves historical crate without LOT_DISPATCHED while unlocked line updates to tray: ' || :'upd_disp_ok');

SELECT pg_temp.gp_assert(
    :'upd_disp_locked'::jsonb->>'success' = 'false'
    AND :'upd_disp_locked'::jsonb->>'reason' = 'LOT_DISPATCHED'
    AND :'upd_disp_locked'::jsonb->'fields' = '["packaging"]'::jsonb
    AND (SELECT packaging = 'crate' FROM public.goodsreceived_trl WHERE id = :'line_disp'::uuid),
  'Case 4a: explicitly changing dispatched line packaging still trips LOT_DISPATCHED: ' || :'upd_disp_locked');

-- 4b: Invoiced line.
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.save_grn(
  p_sender_name => 'Fixture Sender',
  p_supervisor_id => :'admin_profile'::uuid,
  p_supervisor_name => 'GRN Packaging Administrator',
  p_gr_no => 'G44-INV',
  p_date => '2026-04-01T12:00:00Z',
  p_customer_id => :'cust_id'::uuid,
  p_customer_name => 'GRN Packaging Orchard',
  p_pricing_mode => 'MONTHLY',
  p_idempotency_key => 'gp44-inv-grn',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_box', 'item_name', 'Pack44 Mangoes', 'packaging', 'box', 'qty', 5, 'weight', 10, 'rack', 'E1', 'package_mark', '51')
  )) AS save_inv \gset
SELECT (:'save_inv'::jsonb#>>'{data,grn_id}')::uuid AS grn_inv,
       (:'save_inv'::jsonb#>>'{data,item_ids,0}')::uuid AS line_inv \gset

SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object('disp_date', '2026-05-02', 'customer_id', :'cust_id', 'customer_name', 'GRN Packaging Orchard',
    'supervisor_id', :'admin_profile', 'supervisor_name', 'GRN Packaging Administrator', 'disp_no', 'D44-2'),
  ARRAY[jsonb_build_object('gr_trl_id', :'line_inv', 'disp_qty', 5)],
  0, 'gp44-disp-2') AS disp2 \gset
RESET ROLE;

SELECT id AS dt_inv FROM public.dispatch_trl WHERE disp_id = (:'disp2'::jsonb->>'dispatch_id')::uuid \gset

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.save_invoice(
  NULL::uuid,
  jsonb_build_object('inv_fin_year', 2026, 'inv_no', 44001, 'customer_id', :'cust_id', 'customer_name', 'GRN Packaging Orchard',
    'inv_date', '2026-06-20', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', :'grn_inv', 'gr_no', 'G44-INV'),
  ARRAY[jsonb_build_object('disp_trl_id', :'dt_inv', 'grn_item_id', :'line_inv', 'duration', 1, 'charge', 10, 'tax', 0, 'labour_rate', 2)]) AS inv_saved \gset
SELECT pg_temp.gp_assert(:'inv_saved'::jsonb->>'success' = 'true', 'invoice saved: ' || :'inv_saved');

-- Now change catalog item_box packaging from 'box' to 'carton'.
SELECT pg_temp.gp_assert(public.update_item(:'item_box'::uuid, 'Pack44 Mangoes', 'carton')->>'success' = 'true', 'change item_box to carton');

-- Edit unlocked note and rack on invoiced GRN while re-sending stored 'box': must succeed without LOT_INVOICED.
SELECT public.update_grn(
  p_grn_id => :'grn_inv'::uuid,
  p_note => 'updated after catalog change',
  p_items => jsonb_build_array(
    jsonb_build_object('id', :'line_inv', 'item_id', :'item_box', 'item_name', 'Pack44 Mangoes', 'packaging', 'box', 'qty', 5, 'weight', 10, 'rack', 'E9', 'package_mark', '51')
  )) AS upd_inv_ok \gset

-- Explicitly changing invoiced line packaging to 'carton' still trips LOT_INVOICED.
SELECT public.update_grn(
  p_grn_id => :'grn_inv'::uuid,
  p_items => jsonb_build_array(
    jsonb_build_object('id', :'line_inv', 'item_id', :'item_box', 'item_name', 'Pack44 Mangoes', 'packaging', 'carton', 'qty', 5, 'weight', 10, 'rack', 'E9', 'package_mark', '51')
  )) AS upd_inv_locked \gset
RESET ROLE;

SELECT pg_temp.gp_assert(
    :'upd_inv_ok'::jsonb->>'success' = 'true'
    AND (SELECT note = 'updated after catalog change' FROM public.goodsreceived WHERE id = :'grn_inv'::uuid)
    AND (SELECT packaging = 'box' AND rack = 'E9' FROM public.goodsreceived_trl WHERE id = :'line_inv'::uuid),
  'Case 4b: invoiced line edits rack/note without spurious LOT_INVOICED and preserves historical box: ' || :'upd_inv_ok');

SELECT pg_temp.gp_assert(
    :'upd_inv_locked'::jsonb->>'success' = 'false'
    AND :'upd_inv_locked'::jsonb->>'reason' = 'LOT_INVOICED'
    AND :'upd_inv_locked'::jsonb->'fields' = '["packaging"]'::jsonb
    AND (SELECT packaging = 'box' FROM public.goodsreceived_trl WHERE id = :'line_inv'::uuid),
  'Case 4b: explicitly changing invoiced line packaging still trips LOT_INVOICED: ' || :'upd_inv_locked');

-- 4c: partly_invoiced GRN (invoice_as_goods_leave enabled):
--   - Line 1 is dispatched and invoiced (historical packaging preserved).
--   - Line 2 is undispatched and uninvoiced (unlocked): changing line 2's item_id derives the new item's
--     packaging instead of keeping stale packaging (v_is_invoiced must not freeze unlocked lots).
UPDATE warehouse_security.charging_rule SET invoice_as_goods_leave = true WHERE id;

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.gp_assert(public.update_item(:'item_crate'::uuid, 'Pack44 Apples', 'crate')->>'success' = 'true', 'reset item_crate to crate for 4c');
SELECT pg_temp.gp_assert(public.update_item(:'item_box'::uuid, 'Pack44 Mangoes', 'box')->>'success' = 'true', 'reset item_box to box for 4c');

SELECT public.save_grn(
  p_sender_name => 'Fixture Sender',
  p_supervisor_id => :'admin_profile'::uuid,
  p_supervisor_name => 'GRN Packaging Administrator',
  p_gr_no => 'G44-PART',
  p_date => '2026-04-01T12:00:00Z',
  p_customer_id => :'cust_id'::uuid,
  p_customer_name => 'GRN Packaging Orchard',
  p_pricing_mode => 'MONTHLY',
  p_idempotency_key => 'gp44-part-grn',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_box', 'item_name', 'Pack44 Mangoes', 'packaging', 'box', 'qty', 5, 'weight', 10, 'rack', 'F1', 'package_mark', '61'),
    jsonb_build_object('item_id', :'item_box', 'item_name', 'Pack44 Mangoes', 'packaging', 'box', 'qty', 5, 'weight', 10, 'rack', 'F2', 'package_mark', '62')
  )) AS save_part \gset
SELECT pg_temp.gp_assert(:'save_part'::jsonb->>'success' = 'true', 'save G44-PART: ' || :'save_part');
SELECT (:'save_part'::jsonb#>>'{data,grn_id}')::uuid AS grn_part,
       (:'save_part'::jsonb#>>'{data,item_ids,0}')::uuid AS line_part_inv,
       (:'save_part'::jsonb#>>'{data,item_ids,1}')::uuid AS line_part_open \gset

SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object('disp_date', '2026-05-02', 'customer_id', :'cust_id', 'customer_name', 'GRN Packaging Orchard',
    'supervisor_id', :'admin_profile', 'supervisor_name', 'GRN Packaging Administrator', 'disp_no', 'D44-3'),
  ARRAY[jsonb_build_object('gr_trl_id', :'line_part_inv', 'disp_qty', 5)],
  0, 'gp44-disp-3') AS disp3 \gset
SELECT pg_temp.gp_assert(:'disp3'::jsonb->>'success' = 'true', 'dispatch 5 from line_part_inv: ' || :'disp3');
RESET ROLE;

SELECT id AS dt_part_inv FROM public.dispatch_trl WHERE disp_id = (:'disp3'::jsonb->>'dispatch_id')::uuid \gset

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.save_invoice(
  NULL::uuid,
  jsonb_build_object('inv_fin_year', 2026, 'inv_no', 44002, 'customer_id', :'cust_id', 'customer_name', 'GRN Packaging Orchard',
    'inv_date', '2026-06-20', 'total', 0, 'tax_amount', 0, 'labour', 0, 'discount', 0, 'duration_mode', 'legacy',
    'gr_id', :'grn_part', 'gr_no', 'G44-PART'),
  ARRAY[jsonb_build_object('disp_trl_id', :'dt_part_inv', 'grn_item_id', :'line_part_inv', 'duration', 1, 'charge', 10, 'tax', 0, 'labour_rate', 2)]) AS inv_part_saved \gset
SELECT pg_temp.gp_assert(:'inv_part_saved'::jsonb->>'success' = 'true', 'partly_invoiced invoice saved: ' || :'inv_part_saved');
RESET ROLE;

SELECT pg_temp.gp_assert(
    warehouse_security.grn_invoice_state(:'grn_part'::uuid) = 'partly_invoiced',
  'Case 4c setup: GRN is partly_invoiced');

-- Change catalog item_box packaging to 'carton' while keeping item_crate as 'crate'.
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.gp_assert(public.update_item(:'item_box'::uuid, 'Pack44 Mangoes', 'carton')->>'success' = 'true', 'change item_box to carton for 4c');

-- Edit partly_invoiced GRN: keep line_part_inv at historical 'box', and switch line_part_open to item_crate with stale 'box'.
SELECT public.update_grn(
  p_grn_id => :'grn_part'::uuid,
  p_items => jsonb_build_array(
    jsonb_build_object('id', :'line_part_inv',  'item_id', :'item_box',   'item_name', 'Pack44 Mangoes', 'packaging', 'box', 'qty', 5, 'weight', 10, 'rack', 'F1', 'package_mark', '61'),
    jsonb_build_object('id', :'line_part_open', 'item_id', :'item_crate', 'item_name', 'Pack44 Apples',  'packaging', 'box', 'qty', 5, 'weight', 10, 'rack', 'F2', 'package_mark', '62')
  )) AS upd_part_ok \gset
RESET ROLE;

SELECT pg_temp.gp_assert(
    :'upd_part_ok'::jsonb->>'success' = 'true'
    AND (SELECT item_id = :'item_box'::uuid AND packaging = 'box' FROM public.goodsreceived_trl WHERE id = :'line_part_inv'::uuid)
    AND (SELECT item_id = :'item_crate'::uuid AND packaging = 'crate' FROM public.goodsreceived_trl WHERE id = :'line_part_open'::uuid)
    AND (SELECT (e->>'packaging') = 'box' FROM jsonb_array_elements(:'upd_part_ok'::jsonb#>'{grn,items}') e WHERE e->>'id' = :'line_part_inv')
    AND (SELECT (e->>'packaging') = 'crate' FROM jsonb_array_elements(:'upd_part_ok'::jsonb#>'{grn,items}') e WHERE e->>'id' = :'line_part_open'),
  'Case 4c: partly_invoiced GRN preserves invoiced line packaging and derives new item packaging on unlocked line: ' || :'upd_part_ok');

-- ===========================================================================
-- Case 5: authorize_rpc refuses customer and anon on save_grn and update_grn.
-- ===========================================================================
SELECT set_config('request.jwt.claims', :'customer_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.gp_call(format(
  $q$SELECT public.save_grn(p_sender_name=>'x',p_supervisor_id=>%L::uuid,p_supervisor_name=>'x',p_gr_no=>'G44-NOPE',p_date=>now(),p_customer_id=>%L::uuid,p_customer_name=>'x',p_items=>'[]'::jsonb)$q$,
  :'admin_profile', :'cust_id')) AS cust_save \gset
SELECT pg_temp.gp_call(format(
  $q$SELECT public.update_grn(p_grn_id=>%L::uuid,p_items=>'[]'::jsonb)$q$,
  :'grn1')) AS cust_upd \gset
RESET ROLE;

SELECT set_config('request.jwt.claims', '{"role":"anon"}', true);
SET LOCAL ROLE anon;
SELECT pg_temp.gp_call(format(
  $q$SELECT public.save_grn(p_sender_name=>'x',p_supervisor_id=>%L::uuid,p_supervisor_name=>'x',p_gr_no=>'G44-ANON',p_date=>now(),p_customer_id=>%L::uuid,p_customer_name=>'x',p_items=>'[]'::jsonb)$q$,
  :'admin_profile', :'cust_id')) AS anon_save \gset
SELECT pg_temp.gp_call(format(
  $q$SELECT public.update_grn(p_grn_id=>%L::uuid,p_items=>'[]'::jsonb)$q$,
  :'grn1')) AS anon_upd \gset
RESET ROLE;

SELECT pg_temp.gp_assert(
    :'cust_save'::jsonb->>'state' = '42501'
    AND :'cust_upd'::jsonb->>'state' = '42501'
    AND :'anon_save'::jsonb->>'state' = '42501'
    AND :'anon_upd'::jsonb->>'state' = '42501',
  'Case 5: customer and anon refused by authorize_rpc: cust_save=' || :'cust_save' || ' cust_upd=' || :'cust_upd'
    || ' anon_save=' || :'anon_save' || ' anon_upd=' || :'anon_upd');

ROLLBACK;
