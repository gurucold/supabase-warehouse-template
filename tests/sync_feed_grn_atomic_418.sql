-- WH-418: atomic GRN delivery across overlapping server saves (contract ~/ws/fresh/product/tech/sync-grn-atomic-closure.md).
-- Contract-first suite (failing until Dev builds topic migration "sync_grn_atomic_closure").
-- tests/migrations.sh pipes tests/fixtures/gst_details.sql and tests/sync_feed_contract.sql in front of this file, in the sync
-- feed database; this file commits. Fictional data only (phone range 988888418x).
--
-- Covers:
--   A1. change_log.grn_id tagging (grn_images, grn_rates, grn_replacements, lot_rate kind 'grn'/'lot'/'item'),
--       partial index warehouse_sync.change_log_grn_xid, and warehouse_sync.expand() grn_lock fan-out restriction.
--   A2. public.get_sync_changes(text, text, integer, boolean) signature, defaults, owner, volatility, privileges, format = 8,
--       2/3/4-arg callers, anon refusal, and warehouse_sync.ahead_grn_log(text, uuid[], xid8, uuid[]).
--   A3. Pagination split via p_limit (Path 1 forward closure) for admin, staff, and customer, without premature money marks,
--       plus customer role isolation.
\set ON_ERROR_STOP on

-- Local helper to apply a single raw get_sync_changes answer to pg_temp.sf_copy / sf_device / sf_entry / sf_event.
CREATE FUNCTION pg_temp.atomic_apply_ans(p text, pull_no int, page_no int, ans jsonb) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  d record;
  changes jsonb := COALESCE(ans->pg_temp.sf('f_changes'), '[]'::jsonb);
  x jsonb;
  op text;
  ent text;
  dup text;
BEGIN
  SELECT * INTO d FROM pg_temp.sf_device WHERE phone = p;
  PERFORM pg_temp.sf_assert(d.phone IS NOT NULL, 'no phone ' || p);
  PERFORM pg_temp.sf_assert(ans->>pg_temp.sf('f_success') = 'true', p || ' changes failed: ' || left(COALESCE(ans::text, 'NULL'), 400));
  INSERT INTO pg_temp.sf_answer(phone, pull, page, kind, answer) VALUES (p, pull_no, page_no, 'changes', ans);
  SELECT string_agg(k, ', ') INTO dup FROM (
    SELECT (c->>pg_temp.sf('f_e')) || ':' || (c->>pg_temp.sf('f_id')) AS k
    FROM jsonb_array_elements(changes) c GROUP BY 1 HAVING count(*) > 1
  ) t;
  PERFORM pg_temp.sf_assert(dup IS NULL, p || ': duplicate (e, id) in one page: ' || COALESCE(dup, ''));
  INSERT INTO pg_temp.sf_entry(phone, pull, page, e, id, op, entry)
    SELECT p, pull_no, page_no, c->>pg_temp.sf('f_e'), c->>pg_temp.sf('f_id'), c->>pg_temp.sf('f_op'), c
    FROM jsonb_array_elements(changes) c;
  FOR x IN SELECT c FROM jsonb_array_elements(changes) c LOOP
    op := x->>pg_temp.sf('f_op');
    ent := x->>pg_temp.sf('f_e');
    IF op = pg_temp.sf('op_upsert') THEN
      PERFORM pg_temp.sf_assert(jsonb_typeof(x->pg_temp.sf('f_row')) = 'object' AND x->>pg_temp.sf('f_v') ~ '^[0-9a-f]{16}$',
        p || ': upsert carries row and v: ' || left(x::text, 300));
      INSERT INTO pg_temp.sf_copy(slot, e, id, v, row)
        VALUES (p, ent, x->>pg_temp.sf('f_id'), x->>pg_temp.sf('f_v'), x->pg_temp.sf('f_row'))
        ON CONFLICT ON CONSTRAINT sf_copy_pkey DO UPDATE SET v = excluded.v, row = excluded.row;
    ELSIF op = pg_temp.sf('op_delete') THEN
      PERFORM pg_temp.sf_remove(p, ent, x->>pg_temp.sf('f_id'));
    ELSIF op = pg_temp.sf('op_stale') AND ent = pg_temp.sf('e_money') THEN
      INSERT INTO pg_temp.sf_event(phone, pull, kind, detail) VALUES (p, pull_no, 'stale', x->>pg_temp.sf('f_id'));
    ELSE
      RAISE EXCEPTION 'sync feed: % got unexpected entry %', p, x;
    END IF;
  END LOOP;
  UPDATE pg_temp.sf_device
    SET position = ans->>pg_temp.sf('f_position'), as_of = ans->>pg_temp.sf('f_as_of'), pulls = GREATEST(pulls, pull_no)
    WHERE phone = p;
END $$;

-- ---------------------------------------------------------------------------------------------------------------------------------
-- Fixture: staff, customers, items, item rates, assignments.
-- ---------------------------------------------------------------------------------------------------------------------------------
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
 (gen_random_uuid(), '919888884182', 'Atomic 418 Staff', 'staff', true, 'approved'),
 (gen_random_uuid(), '919888884183', 'Atomic 418 Supervisor', 'supervisor', true, 'approved'),
 (gen_random_uuid(), '919888884184', 'Atomic 418 North Reader', 'customer', true, 'approved'),
 (gen_random_uuid(), '919888884185', 'Atomic 418 South Reader', 'customer', true, 'approved');
SELECT pg_temp.sf_login('9888884182') AS staff_claims \gset
SELECT pg_temp.sf_login('9888884183') AS sup_claims \gset
SELECT pg_temp.sf_login('9888884184') AS c1_claims \gset
SELECT pg_temp.sf_login('9888884185') AS c2_claims \gset
SELECT pg_temp.sf_assert(
  pg_temp.sf_as(:'sf_admin_claims'::jsonb, 'SELECT public.create_customer(''Atomic 418 North'', ''9888884186'')')->>'success' = 'true'
  AND pg_temp.sf_as(:'sf_admin_claims'::jsonb, 'SELECT public.create_customer(''Atomic 418 South'', ''9888884187'')')->>'success' = 'true'
  AND pg_temp.sf_as(:'sf_admin_claims'::jsonb, 'SELECT public.create_item(''Atomic 418 Rice'', ''Bag'')')->>'success' = 'true'
  AND pg_temp.sf_as(:'sf_admin_claims'::jsonb, 'SELECT public.create_item(''Atomic 418 Wheat'', ''Bag'')')->>'success' = 'true',
  'fixture customers and items');
SELECT id AS north FROM public.customers WHERE name = 'Atomic 418 North' \gset
SELECT id AS south FROM public.customers WHERE name = 'Atomic 418 South' \gset
SELECT id AS rice FROM public.items WHERE name = 'Atomic 418 Rice' \gset
SELECT id AS wheat FROM public.items WHERE name = 'Atomic 418 Wheat' \gset
SELECT pg_temp.sf_assert(
  pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT to_jsonb(public.assign_customer_to_user(%L, %L::uuid, %L))', '919888884184', :'north', 'WH-418 fixture'))::text = 'true'
  AND pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT to_jsonb(public.assign_customer_to_user(%L, %L::uuid, %L))', '919888884185', :'south', 'WH-418 fixture'))::text = 'true',
  'customer assignments');

-- =================================================================================================================================
-- A1. change_log.grn_id tagging + partial index change_log_grn_xid + no extra grn_lock fan-out
-- =================================================================================================================================
SELECT pg_temp.sf_assert(
  EXISTS (
    SELECT 1 FROM pg_index i
    JOIN pg_class c ON c.oid = i.indexrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'warehouse_sync'
      AND c.relname = 'change_log_grn_xid'
      AND i.indrelid = 'warehouse_sync.change_log'::regclass
      AND i.indpred IS NOT NULL
      AND pg_get_indexdef(i.indexrelid) ~ '\(grn_id, xid\)'
      AND pg_get_expr(i.indpred, i.indrelid) = '(grn_id IS NOT NULL)'
  ),
  'A1: partial index warehouse_sync.change_log_grn_xid (grn_id, xid) WHERE grn_id IS NOT NULL exists');

SELECT pg_temp.sf_save_grn(:'sf_admin_claims'::jsonb, 'A418-1', :'north'::uuid, pg_temp.sf_lines(:'rice'::uuid, 2, 'A1R', 20)) AS g_a1 \gset
SELECT id AS l_a1_1 FROM public.goodsreceived_trl WHERE gr_id = :'g_a1' AND package_mark = 'A1R1' \gset

-- grn_images INSERT / UPDATE / DELETE -> grn_id = g_a1
INSERT INTO storage.buckets(id, name, public) VALUES ('grn-images', 'grn-images', false) ON CONFLICT (id) DO NOTHING;
BEGIN;
SELECT pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.register_grn_image_upload(%L::uuid, %L, %L, 32, %L)', :'g_a1', 'header', 'a1-1.webp', 'image/webp')) AS r_img1 \gset
SELECT pg_current_xact_id()::text AS x_img1_i \gset
COMMIT;
SELECT (:'r_img1'::jsonb->>'image_id') AS img1_id, (:'r_img1'::jsonb->>'upload_token') AS img1_tok, (:'r_img1'::jsonb->>'storage_path') AS img1_path \gset

INSERT INTO storage.objects(bucket_id, name) VALUES ('grn-images', :'img1_path');
BEGIN;
SELECT pg_temp.sf_assert(pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.confirm_grn_image_upload(%L::uuid, %L::uuid)', :'img1_id', :'img1_tok'))->>'success' = 'true',
  'confirm img1');
SELECT pg_current_xact_id()::text AS x_img1_u \gset
COMMIT;

-- Register and confirm a second header photo so D15 permits deleting it.
SELECT pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.register_grn_image_upload(%L::uuid, %L, %L, 32, %L)', :'g_a1', 'header', 'a1-2.webp', 'image/webp')) AS r_img2 \gset
SELECT (:'r_img2'::jsonb->>'image_id') AS img2_id, (:'r_img2'::jsonb->>'upload_token') AS img2_tok, (:'r_img2'::jsonb->>'storage_path') AS img2_path \gset
INSERT INTO storage.objects(bucket_id, name) VALUES ('grn-images', :'img2_path');
SELECT pg_temp.sf_assert(pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.confirm_grn_image_upload(%L::uuid, %L::uuid)', :'img2_id', :'img2_tok'))->>'success' = 'true',
  'confirm img2');
BEGIN;
SELECT pg_temp.sf_assert(pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.delete_grn_image(%L::uuid)', :'img2_id'))->>'success' = 'true',
  'delete img2');
SELECT pg_current_xact_id()::text AS x_img2_d \gset
COMMIT;

SELECT pg_temp.sf_assert(
  (SELECT op = 'I' AND grn_id = :'g_a1'::uuid FROM warehouse_sync.change_log WHERE xid = :'x_img1_i'::xid8 AND tbl = 'grn_images' AND row_key = :'img1_id')
  AND (SELECT op = 'U' AND grn_id = :'g_a1'::uuid FROM warehouse_sync.change_log WHERE xid = :'x_img1_u'::xid8 AND tbl = 'grn_images' AND row_key = :'img1_id')
  AND (SELECT op = 'D' AND grn_id = :'g_a1'::uuid FROM warehouse_sync.change_log WHERE xid = :'x_img2_d'::xid8 AND tbl = 'grn_images' AND row_key = :'img2_id'),
  'A1: grn_images I/U/D log rows carry grn_id = g_a1');

-- grn_rates INSERT / UPDATE / DELETE -> grn_id = g_a1, and lot_rate kind='grn' -> grn_id = g_a1
BEGIN;
INSERT INTO public.grn_rates(gr_id, item_id, price_type, weight_min, weight_max, unit_price, labour_rate, tax_percent)
  VALUES (:'g_a1'::uuid, :'rice'::uuid, 'monthly', 0, 100, 5, 2, 5)
  RETURNING id::text AS rate_a1_id \gset
SELECT pg_current_xact_id()::text AS x_rate_i \gset
COMMIT;
BEGIN;
UPDATE public.grn_rates SET unit_price = 8 WHERE id = :'rate_a1_id'::uuid;
SELECT pg_current_xact_id()::text AS x_rate_u \gset
COMMIT;
BEGIN;
DELETE FROM public.grn_rates WHERE id = :'rate_a1_id'::uuid;
SELECT pg_current_xact_id()::text AS x_rate_d \gset
COMMIT;

SELECT pg_temp.sf_assert(
  (SELECT op = 'I' AND grn_id = :'g_a1'::uuid FROM warehouse_sync.change_log WHERE xid = :'x_rate_i'::xid8 AND tbl = 'grn_rates' AND row_key = :'rate_a1_id')
  AND (SELECT op = 'U' AND grn_id = :'g_a1'::uuid FROM warehouse_sync.change_log WHERE xid = :'x_rate_u'::xid8 AND tbl = 'grn_rates' AND row_key = :'rate_a1_id')
  AND (SELECT op = 'D' AND grn_id = :'g_a1'::uuid FROM warehouse_sync.change_log WHERE xid = :'x_rate_d'::xid8 AND tbl = 'grn_rates' AND row_key = :'rate_a1_id'),
  'A1: grn_rates I/U/D log rows carry grn_id = g_a1');
SELECT pg_temp.sf_assert(
  (SELECT grn_id = :'g_a1'::uuid FROM warehouse_sync.change_log
    WHERE xid = :'x_rate_i'::xid8 AND tbl = 'lot_rate' AND row_key = 'grn:' || :'g_a1' || ':' || :'rice'),
  'A1: lot_rate kind=''grn'' log row carries grn_id = g_a1');

-- grn_replacements INSERT / UPDATE / DELETE -> grn_id = g_a1
SELECT updated_at AS load_a1 FROM public.goodsreceived WHERE id = :'g_a1' \gset
SELECT pg_temp.sf_assert(pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.apply_grn_changes(%L::uuid, %L::jsonb, %L)', :'g_a1',
  jsonb_build_object('v', 1, 'grnId', :'g_a1', 'loadedAt', :'load_a1', 'recordedAt', now(),
    'header', jsonb_build_object('note', jsonb_build_object('from', NULL, 'to', 'A1 admin note'))), 'a418-rep-1'))->>'success' = 'true',
  'apply_grn_changes admin note');
BEGIN;
SELECT pg_temp.sf_assert(pg_temp.sf_as(:'staff_claims'::jsonb, format('SELECT public.apply_grn_changes(%L::uuid, %L::jsonb, %L)', :'g_a1',
  jsonb_build_object('v', 1, 'grnId', :'g_a1', 'loadedAt', :'load_a1', 'recordedAt', now(),
    'header', jsonb_build_object('note', jsonb_build_object('from', NULL, 'to', 'A1 staff note'))), 'a418-rep-2'))->>'success' = 'true',
  'apply_grn_changes staff note replacement');
SELECT pg_current_xact_id()::text AS x_rep_i \gset
COMMIT;
SELECT id::text AS rep_a1_id FROM warehouse_security.grn_replacements WHERE request_key = 'a418-rep-2' \gset
BEGIN;
SELECT pg_temp.sf_assert(pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.mark_grn_replacements_checked(%L::uuid, ARRAY[%L]::uuid[])', :'g_a1', :'rep_a1_id'))->>'success' = 'true',
  'check replacement');
SELECT pg_current_xact_id()::text AS x_rep_u \gset
COMMIT;
BEGIN;
DELETE FROM warehouse_security.grn_replacements WHERE id = :'rep_a1_id'::uuid;
SELECT pg_current_xact_id()::text AS x_rep_d \gset
COMMIT;

SELECT pg_temp.sf_assert(
  (SELECT op = 'I' AND grn_id = :'g_a1'::uuid FROM warehouse_sync.change_log WHERE xid = :'x_rep_i'::xid8 AND tbl = 'grn_replacements' AND row_key = :'rep_a1_id')
  AND (SELECT op = 'U' AND grn_id = :'g_a1'::uuid FROM warehouse_sync.change_log WHERE xid = :'x_rep_u'::xid8 AND tbl = 'grn_replacements' AND row_key = :'rep_a1_id')
  AND (SELECT op = 'D' AND grn_id = :'g_a1'::uuid FROM warehouse_sync.change_log WHERE xid = :'x_rep_d'::xid8 AND tbl = 'grn_replacements' AND row_key = :'rep_a1_id'),
  'A1: grn_replacements I/U/D log rows carry grn_id = g_a1');

-- lot_rate kind='lot' -> grn_id = g_a1; lot_rate kind='item' -> grn_id IS NULL
BEGIN;
SELECT pg_temp.sf_dispatch(:'sf_admin_claims'::jsonb, 'A418D1', :'l_a1_1'::uuid, 2) AS disp_a1 \gset
SELECT pg_current_xact_id()::text AS x_disp_lot \gset
COMMIT;
BEGIN;
SELECT pg_temp.sf_assert(pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.replace_item_rates(%L::uuid, %L::uuid, %L, %L::date, %L::jsonb)',
  :'wheat', :'north', 'monthly', '2026-01-01', '[{"weight_min":0,"weight_max":100,"unit_price":6,"labour_rate":2,"tax_percent":5}]'))->>'success' = 'true',
  'item rate for wheat');
SELECT pg_current_xact_id()::text AS x_item_rate \gset
COMMIT;

SELECT pg_temp.sf_assert(
  (SELECT grn_id = :'g_a1'::uuid FROM warehouse_sync.change_log
    WHERE xid = :'x_disp_lot'::xid8 AND tbl = 'lot_rate' AND row_key = 'lot:' || :'l_a1_1')
  AND (SELECT grn_id IS NULL FROM warehouse_sync.change_log
    WHERE xid = :'x_item_rate'::xid8 AND tbl = 'lot_rate' AND row_key = 'item:' || :'wheat' || ':' || :'north'),
  'A1: lot_rate kind=''lot'' carries grn_id = g_a1 and kind=''item'' stays NULL');

-- expand() emits grn_lock ONLY for goodsreceived, goodsreceived_trl, grn_lock — NOT for grn_images, grn_rates, grn_replacements.
SELECT pg_temp.sf_assert(
  NOT EXISTS (SELECT 1 FROM warehouse_sync.expand('admin', ARRAY(SELECT l FROM warehouse_sync.change_log l WHERE l.xid = :'x_img1_u'::xid8 AND l.tbl = 'grn_images')) WHERE e = 'grn_lock')
  AND EXISTS (SELECT 1 FROM warehouse_sync.expand('admin', ARRAY(SELECT l FROM warehouse_sync.change_log l WHERE l.xid = :'x_img1_u'::xid8 AND l.tbl = 'grn_images')) WHERE e = 'grn_images' AND id = :'img1_id')
  AND NOT EXISTS (SELECT 1 FROM warehouse_sync.expand('admin', ARRAY(SELECT l FROM warehouse_sync.change_log l WHERE l.xid = :'x_rate_i'::xid8 AND l.tbl = 'grn_rates')) WHERE e = 'grn_lock')
  AND EXISTS (SELECT 1 FROM warehouse_sync.expand('admin', ARRAY(SELECT l FROM warehouse_sync.change_log l WHERE l.xid = :'x_rate_i'::xid8 AND l.tbl = 'grn_rates')) WHERE e = 'grn_rates' AND id = :'rate_a1_id')
  AND NOT EXISTS (SELECT 1 FROM warehouse_sync.expand('admin', ARRAY(SELECT l FROM warehouse_sync.change_log l WHERE l.xid = :'x_rep_i'::xid8 AND l.tbl = 'grn_replacements')) WHERE e = 'grn_lock')
  AND EXISTS (SELECT 1 FROM warehouse_sync.expand('admin', ARRAY(SELECT l FROM warehouse_sync.change_log l WHERE l.xid = :'x_rep_i'::xid8 AND l.tbl = 'grn_replacements')) WHERE e = 'grn_replacements' AND id = :'rep_a1_id')
  AND EXISTS (SELECT 1 FROM warehouse_sync.expand('admin', ARRAY(SELECT l FROM warehouse_sync.change_log l WHERE l.tbl = 'goodsreceived' AND l.row_key = :'g_a1' LIMIT 1)) WHERE e = 'grn_lock' AND id = :'g_a1')
  AND EXISTS (SELECT 1 FROM warehouse_sync.expand('admin', ARRAY(SELECT l FROM warehouse_sync.change_log l WHERE l.tbl = 'goodsreceived_trl' AND l.row_key = :'l_a1_1' LIMIT 1)) WHERE e = 'grn_lock' AND id = :'g_a1')
  AND EXISTS (SELECT 1 FROM warehouse_sync.expand('admin', ARRAY(SELECT l FROM warehouse_sync.change_log l WHERE l.tbl = 'grn_lock' AND l.row_key = :'g_a1' LIMIT 1)) WHERE e = 'grn_lock' AND id = :'g_a1'),
  'A1: expand() emits grn_lock only for goodsreceived, goodsreceived_trl, grn_lock (not grn_images, grn_rates, grn_replacements)');

-- End-to-end grn_images-only pull produces zero grn_lock entries.
SELECT pg_temp.sf_phone('a1_obs', :'sf_admin_claims'::jsonb);
SELECT pg_temp.sf_first_load('a1_obs');
SELECT pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.register_grn_image_upload(%L::uuid, %L, %L, 32, %L)', :'g_a1', 'header', 'a1-only.webp', 'image/webp')) AS r_img_only \gset
SELECT (:'r_img_only'::jsonb->>'image_id') AS img_only_id, (:'r_img_only'::jsonb->>'upload_token') AS img_only_tok, (:'r_img_only'::jsonb->>'storage_path') AS img_only_path \gset
INSERT INTO storage.objects(bucket_id, name) VALUES ('grn-images', :'img_only_path');
SELECT pg_temp.sf_assert(pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.confirm_grn_image_upload(%L::uuid, %L::uuid)', :'img_only_id', :'img_only_tok'))->>'success' = 'true',
  'confirm img_only');
SELECT pg_temp.sf_pull('a1_obs');
SELECT pg_temp.sf_assert(
  pg_temp.sf_ops('a1_obs', 'grn_images', :'img_only_id', pg_temp.sf_last_pull('a1_obs')) = 'upsert'
  AND pg_temp.sf_ops('a1_obs', 'grn_lock', :'g_a1', pg_temp.sf_last_pull('a1_obs')) = '',
  'A1: end-to-end grn_images-only pull emits grn_images without extra grn_lock');

-- =================================================================================================================================
-- A2. get_sync_changes 4-arg signature + p_after_reload default + privileges + format stays 8 + ahead_grn_log
-- =================================================================================================================================
SELECT pg_temp.sf_assert(
  (SELECT count(*) = 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'get_sync_changes')
  AND EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'get_sync_changes'
      AND pg_get_function_identity_arguments(p.oid) = 'p_position text, p_copy text, p_limit integer, p_after_reload boolean'
      AND pg_get_function_arguments(p.oid) = 'p_position text, p_copy text, p_limit integer DEFAULT 2000, p_after_reload boolean DEFAULT false'
      AND p.pronargdefaults = 2
      AND pg_get_userbyid(p.proowner) = 'supabase_admin'
      AND p.provolatile = 's'
      AND p.prosecdef = true
      AND NOT has_function_privilege('public', p.oid, 'EXECUTE')
      AND NOT has_function_privilege('anon', p.oid, 'EXECUTE')
      AND has_function_privilege('authenticated', p.oid, 'EXECUTE')
      AND has_function_privilege('service_role', p.oid, 'EXECUTE')
  ),
  'A2: public.get_sync_changes(text, text, integer DEFAULT 2000, boolean DEFAULT false) signature, owner, volatility, and grants');

SELECT pg_temp.sf_assert(
  (SELECT format = 8 FROM warehouse_sync.state)
  AND (SELECT pg_get_expr(adbin, adrelid) = '8' FROM pg_attrdef d JOIN pg_attribute a ON a.attrelid = d.adrelid AND a.attnum = d.adnum
       WHERE d.adrelid = 'warehouse_sync.state'::regclass AND a.attname = 'format'),
  'A2: warehouse_sync.state.format remains 8 (no format bump)');

SELECT pg_temp.sf_assert(
  EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'warehouse_sync' AND p.proname = 'ahead_grn_log'
      AND pg_get_function_identity_arguments(p.oid) = 'p_role text, p_customers uuid[], p_from xid8, p_grns uuid[]'
      AND pg_get_userbyid(p.proowner) = 'supabase_admin'
      AND p.provolatile = 's'
      AND p.prosecdef = true
      AND NOT has_function_privilege('public', p.oid, 'EXECUTE')
      AND NOT has_function_privilege('anon', p.oid, 'EXECUTE')
      AND NOT has_function_privilege('authenticated', p.oid, 'EXECUTE')
  ),
  'A2: warehouse_sync.ahead_grn_log(text, uuid[], xid8, uuid[]) exists as STABLE SECURITY DEFINER internal helper');

SELECT position AS a2_pos, copy AS a2_copy FROM pg_temp.sf_device WHERE phone = 'a1_obs' \gset
SELECT pg_temp.sf_assert(
  (pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.get_sync_changes(%L, %L)', :'a2_pos', :'a2_copy'))->>'success') = 'true'
  AND (pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.get_sync_changes(p_position => %L, p_copy => %L)', :'a2_pos', :'a2_copy'))->>'success') = 'true'
  AND (pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.get_sync_changes(%L, %L, 2000)', :'a2_pos', :'a2_copy'))->>'success') = 'true'
  AND (pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.get_sync_changes(p_position => %L, p_copy => %L, p_limit => 2000)', :'a2_pos', :'a2_copy'))->>'success') = 'true'
  AND (pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.get_sync_changes(%L, %L, 2000, false)', :'a2_pos', :'a2_copy'))->>'success') = 'true'
  AND (pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.get_sync_changes(%L, %L, 2000, true)', :'a2_pos', :'a2_copy'))->>'format') = '8',
  'A2: 2-arg, 3-arg, and 4-arg positional/named calls succeed with format = 8');

SELECT pg_temp.sf_try('anon', NULL, format('SELECT public.get_sync_changes(%L, %L, 2000, true)', :'a2_pos', :'a2_copy')) AS anon_4arg \gset
SELECT pg_temp.sf_assert(:'anon_4arg'::jsonb ? 'sqlstate', 'A2: anon is refused 4-arg get_sync_changes: ' || :'anon_4arg');

-- =================================================================================================================================
-- A3. Pagination split via p_limit (Path 1 closure) + zero premature money marks + customer role isolation
-- =================================================================================================================================
SELECT jsonb_build_array(jsonb_build_object('scope', 'grn', 'item_id', :'rice', 'weight_min', 0, 'weight_max', 100, 'unit_price', 5, 'labour_rate', 2, 'tax_percent', 5)) AS a3_rates \gset
SELECT pg_temp.sf_save_grn(:'sf_admin_claims'::jsonb, 'A418-3', :'north'::uuid, pg_temp.sf_lines(:'rice'::uuid, 3, 'A3L', 10), :'a3_rates'::jsonb) AS g_a3 \gset
SELECT pg_temp.sf_save_grn(:'sf_admin_claims'::jsonb, 'A418-3S', :'south'::uuid, pg_temp.sf_lines(:'rice'::uuid, 1, 'A3S', 10)) AS g_a3_other \gset
SELECT id AS lot_a3_1 FROM public.goodsreceived_trl WHERE gr_id = :'g_a3' AND package_mark = 'A3L1' \gset
SELECT id AS lot_a3_2k FROM public.goodsreceived_trl WHERE gr_id = :'g_a3' AND package_mark = 'A3L2' \gset
SELECT id AS lot_a3_3 FROM public.goodsreceived_trl WHERE gr_id = :'g_a3' AND package_mark = 'A3L3' \gset
SELECT id AS rate_a3 FROM public.grn_rates WHERE gr_id = :'g_a3' AND item_id = :'rice' \gset

-- Two confirmed header photos on g_a3 (so one can be kept while the other is deleted in T2) + initial field mark for replacement.
SELECT pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.register_grn_image_upload(%L::uuid, %L, %L, 32, %L)', :'g_a3', 'header', 'a3-keep.webp', 'image/webp')) AS r_keep \gset
SELECT (:'r_keep'::jsonb->>'image_id') AS img_a3_keep, (:'r_keep'::jsonb->>'upload_token') AS tok_keep, (:'r_keep'::jsonb->>'storage_path') AS path_keep \gset
INSERT INTO storage.objects(bucket_id, name) VALUES ('grn-images', :'path_keep');
SELECT pg_temp.sf_assert(pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.confirm_grn_image_upload(%L::uuid, %L::uuid)', :'img_a3_keep', :'tok_keep'))->>'success' = 'true', 'confirm a3-keep');

SELECT pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.register_grn_image_upload(%L::uuid, %L, %L, 32, %L)', :'g_a3', 'header', 'a3-del.webp', 'image/webp')) AS r_del \gset
SELECT (:'r_del'::jsonb->>'image_id') AS img_a3_del, (:'r_del'::jsonb->>'upload_token') AS tok_del, (:'r_del'::jsonb->>'storage_path') AS path_del \gset
INSERT INTO storage.objects(bucket_id, name) VALUES ('grn-images', :'path_del');
SELECT pg_temp.sf_assert(pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.confirm_grn_image_upload(%L::uuid, %L::uuid)', :'img_a3_del', :'tok_del'))->>'success' = 'true', 'confirm a3-del');

SELECT updated_at AS load_a3 FROM public.goodsreceived WHERE id = :'g_a3' \gset
SELECT pg_temp.sf_assert(pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.apply_grn_changes(%L::uuid, %L::jsonb, %L)', :'g_a3',
  jsonb_build_object('v', 1, 'grnId', :'g_a3', 'loadedAt', :'load_a3', 'recordedAt', now(),
    'header', jsonb_build_object('note', jsonb_build_object('from', NULL, 'to', 'A3 admin note'))), 'a418-a3-rep-1'))->>'success' = 'true',
  'initial note mark for A3');

-- First-load admin, staff, c1 (North only), c2 (South only).
SELECT pg_temp.sf_phone('a3_admin', :'sf_admin_claims'::jsonb);
SELECT pg_temp.sf_phone('a3_staff', :'staff_claims'::jsonb);
SELECT pg_temp.sf_phone('a3_c1', :'c1_claims'::jsonb);
SELECT pg_temp.sf_phone('a3_c2', :'c2_claims'::jsonb);
SELECT pg_temp.sf_first_load(p) FROM unnest(ARRAY['a3_admin', 'a3_staff', 'a3_c1', 'a3_c2']) p;

-- T1 touches g_a3 via grn_images (no money mark in T1, so any money mark on page 1 would be a premature T2 leak!).
BEGIN;
UPDATE public.grn_images SET display_order = 1 WHERE id = :'img_a3_keep'::uuid;
SELECT pg_current_xact_id()::text AS t1_xid \gset
COMMIT;

-- 12 unrelated committed item creations push T2 beyond small_limit = 10 for ALL roles (admin, staff, customer).
SELECT pg_temp.sf_assert(pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.create_item(%L, %L)', 'Atomic 418 Filler ' || g, 'Bag'))->>'success' = 'true',
  'filler item ' || g)
  FROM generate_series(1, 12) g;

-- T2 modifies g_a3 (header + L1 rack + add L2 + delete L3 + add/confirm photo + delete photo + update rate + create replacement)
-- and also updates South's g_a3_other for customer isolation testing.
BEGIN;
SELECT pg_temp.sf_assert(pg_temp.sf_as(:'staff_claims'::jsonb, format('SELECT public.apply_grn_changes(%L::uuid, %L::jsonb, %L)', :'g_a3',
  jsonb_build_object('v', 1, 'grnId', :'g_a3', 'loadedAt', :'load_a3', 'recordedAt', now(),
    'header', jsonb_build_object('note', jsonb_build_object('from', NULL, 'to', 'A3 staff note'))), 'a418-a3-rep-2'))->>'success' = 'true',
  'T2 replacement');
SELECT pg_temp.sf_update_grn(:'sf_admin_claims'::jsonb, :'g_a3'::uuid,
  (SELECT jsonb_agg(CASE l->>'package_mark' WHEN 'A3L1' THEN l || '{"rack":"R99"}' ELSE l END)
   FROM jsonb_array_elements(pg_temp.sf_current_lines(:'g_a3'::uuid)) l WHERE l->>'package_mark' <> 'A3L3')
  || jsonb_build_array(jsonb_build_object('item_id', :'rice', 'item_name', 'Atomic 418 Rice', 'packaging', 'Bag', 'qty', 6, 'weight', 5, 'rack', 'R5', 'package_mark', 'A3N2')),
  :'north'::uuid);
UPDATE public.goodsreceived SET sender_name = 'A3 T2 Sender' WHERE id = :'g_a3'::uuid;
SELECT pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.register_grn_image_upload(%L::uuid, %L, %L, 32, %L)', :'g_a3', 'header', 'a3-add.webp', 'image/webp')) AS r_add \gset
INSERT INTO storage.objects(bucket_id, name) VALUES ('grn-images', :'r_add'::jsonb->>'storage_path');
SELECT pg_temp.sf_assert(pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.confirm_grn_image_upload(%L::uuid, %L::uuid)',
  :'r_add'::jsonb->>'image_id', :'r_add'::jsonb->>'upload_token'))->>'success' = 'true', 'T2 confirm a3-add');
SELECT pg_temp.sf_assert(pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.delete_grn_image(%L::uuid)', :'img_a3_del'))->>'success' = 'true',
  'T2 delete a3-del');
UPDATE public.grn_rates SET unit_price = 19 WHERE id = :'rate_a3'::uuid;
UPDATE public.goodsreceived SET sender_name = 'South T2 Sender' WHERE id = :'g_a3_other'::uuid;
SELECT pg_current_xact_id()::text AS t2_xid \gset
COMMIT;

SELECT (:'r_add'::jsonb->>'image_id') AS img_a3_add \gset
SELECT id::text AS lot_a3_new FROM public.goodsreceived_trl WHERE gr_id = :'g_a3' AND package_mark = 'A3N2' \gset
SELECT id::text AS rep_a3 FROM warehouse_security.grn_replacements WHERE request_key = 'a418-a3-rep-2' \gset

-- Direct ahead_grn_log check: customer role never returns South's GRN even if South's GRN id is passed in p_grns.
SELECT pg_temp.sf_assert(
  EXISTS (SELECT 1 FROM warehouse_sync.ahead_grn_log('customer', ARRAY[:'north'::uuid], :'t2_xid'::xid8, ARRAY[:'g_a3'::uuid, :'g_a3_other'::uuid]) l WHERE l.grn_id = :'g_a3'::uuid)
  AND NOT EXISTS (SELECT 1 FROM warehouse_sync.ahead_grn_log('customer', ARRAY[:'north'::uuid], :'t2_xid'::xid8, ARRAY[:'g_a3'::uuid, :'g_a3_other'::uuid]) l WHERE l.grn_id = :'g_a3_other'::uuid),
  'A3: ahead_grn_log isolates customer rows to p_customers');

-- Page 1 with small_limit = 10 for admin, staff, and c1: T2 is at xid >= v_end (more = true), yet g_a3's entire family arrives on page 1!
SELECT pg_temp.sf_changes_once('a3_admin', NULL, NULL, 10) AS p1_admin \gset
SELECT pg_temp.sf_changes_once('a3_staff', NULL, NULL, 10) AS p1_staff \gset
SELECT pg_temp.sf_changes_once('a3_c1', NULL, NULL, 10) AS p1_c1 \gset

SELECT pg_temp.atomic_apply_ans('a3_admin', 1, 1, :'p1_admin'::jsonb);
SELECT pg_temp.atomic_apply_ans('a3_staff', 1, 1, :'p1_staff'::jsonb);
SELECT pg_temp.atomic_apply_ans('a3_c1', 1, 1, :'p1_c1'::jsonb);

SELECT pg_temp.sf_assert(
  (:'p1_admin'::jsonb->>'more')::boolean AND (:'p1_admin'::jsonb->>'position')::xid8 <= :'t2_xid'::xid8
  AND (:'p1_staff'::jsonb->>'more')::boolean AND (:'p1_staff'::jsonb->>'position')::xid8 <= :'t2_xid'::xid8
  AND (:'p1_c1'::jsonb->>'more')::boolean AND (:'p1_c1'::jsonb->>'position')::xid8 <= :'t2_xid'::xid8,
  'A3: page 1 with limit 10 returns more = true and stops before T2');

-- All three roles see g_a3 completely at T2's state on page 1, with zero premature money marks.
SELECT pg_temp.sf_assert(
  pg_temp.sf_ops(p, 'goodsreceived', :'g_a3', 1) = 'upsert'
  AND (SELECT row->>'sender_name' = 'A3 T2 Sender' FROM pg_temp.sf_copy WHERE slot = p AND e = 'goodsreceived' AND id = :'g_a3')
  AND pg_temp.sf_ops(p, 'goodsreceived_trl', :'lot_a3_1', 1) = 'upsert'
  AND (SELECT row->>'rack' = 'R99' FROM pg_temp.sf_copy WHERE slot = p AND e = 'goodsreceived_trl' AND id = :'lot_a3_1')
  AND pg_temp.sf_ops(p, 'goodsreceived_trl', :'lot_a3_new', 1) = 'upsert'
  AND :'lot_a3_new' = ANY (pg_temp.sf_held(p, 'goodsreceived_trl'))
  AND pg_temp.sf_ops(p, 'goodsreceived_trl', :'lot_a3_3', 1) = 'delete'
  AND NOT (:'lot_a3_3' = ANY (pg_temp.sf_held(p, 'goodsreceived_trl')))
  AND pg_temp.sf_ops(p, 'grn_images', :'img_a3_add', 1) = 'upsert'
  AND :'img_a3_add' = ANY (pg_temp.sf_held(p, 'grn_images'))
  AND pg_temp.sf_ops(p, 'grn_images', :'img_a3_del', 1) = 'delete'
  AND NOT (:'img_a3_del' = ANY (pg_temp.sf_held(p, 'grn_images')))
  AND NOT EXISTS (SELECT 1 FROM pg_temp.sf_event WHERE phone = p AND pull = 1 AND kind = 'stale'),
  'A3: ' || p || ' received G, L1, L2 (upsert), L3 (delete), photo add/delete together on page 1 with zero premature money marks')
  FROM unnest(ARRAY['a3_admin', 'a3_staff', 'a3_c1']) p;

-- Role-specific GRN-family entries on page 1 and customer isolation.
SELECT pg_temp.sf_assert(
  pg_temp.sf_ops('a3_admin', 'grn_rates', :'rate_a3', 1) = 'upsert'
  AND (SELECT (row->>'unit_price')::numeric = 19 FROM pg_temp.sf_copy WHERE slot = 'a3_admin' AND e = 'grn_rates' AND id = :'rate_a3')
  AND pg_temp.sf_ops('a3_admin', 'grn_replacements', :'rep_a3', 1) = 'upsert'
  AND pg_temp.sf_ops('a3_admin', 'grn_lock', :'g_a3', 1) = 'upsert'
  AND pg_temp.sf_ops('a3_staff', 'grn_replacements', :'rep_a3', 1) = 'upsert'
  AND pg_temp.sf_ops('a3_staff', 'grn_lock', :'g_a3', 1) = 'upsert'
  AND pg_temp.sf_ops('a3_staff', 'grn_rates', :'rate_a3', 1) = '',
  'A3: admin/staff receive rate (admin only), replacement, and lock together on page 1');

SELECT pg_temp.sf_assert(
  pg_temp.sf_ops('a3_c1', 'grn_rates', :'rate_a3', 1) = 'upsert'
  AND (SELECT (row->>'unit_price')::numeric = 19 FROM pg_temp.sf_copy WHERE slot = 'a3_c1' AND e = 'grn_rates' AND id = :'rate_a3')
  AND pg_temp.sf_ops('a3_c1', 'grn_replacements', :'rep_a3', 1) = ''
  AND pg_temp.sf_ops('a3_c1', 'grn_lock', :'g_a3', 1) = ''
  AND pg_temp.sf_ops('a3_c1', 'goodsreceived', :'g_a3_other', 1) = ''
  AND NOT (:'g_a3_other' = ANY (pg_temp.sf_held('a3_c1', 'goodsreceived'))),
  'A3: customer receives own grn_rates on page 1, never staff-hidden entities or South''s GRN');

-- Finishing catch-up converges cleanly and delivers the money mark on the subsequent pull.
SELECT pg_temp.sf_pull(p) FROM unnest(ARRAY['a3_admin', 'a3_staff', 'a3_c1', 'a3_c2']) p;
SELECT pg_temp.sf_assert(pg_temp.sf_diff(p) = '', 'A3: copy of ' || p || ' converges cleanly: ' || pg_temp.sf_diff(p))
  FROM unnest(ARRAY['a3_admin', 'a3_staff', 'a3_c1', 'a3_c2']) p;
SELECT pg_temp.sf_assert(
  EXISTS (SELECT 1 FROM pg_temp.sf_event WHERE phone = 'a3_admin' AND pull = 2 AND kind = 'stale' AND detail = :'north')
  AND EXISTS (SELECT 1 FROM pg_temp.sf_event WHERE phone = 'a3_c1' AND pull = 2 AND kind = 'stale' AND detail = :'north')
  AND NOT EXISTS (SELECT 1 FROM pg_temp.sf_event WHERE phone = 'a3_staff' AND kind = 'stale'),
  'A3: money mark arrives on the subsequent pull for admin and c1 (never staff)');

\echo 'WH-418 atomic GRN closure (A1, A2, A3) checks passed.'
