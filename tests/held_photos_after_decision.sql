-- WH-520, backend topic "held photos after decision" (migration held_photos_after_decision): photos that go with a held GRN or dispatch (a
-- photos item with no decision of its own) and are handed over AFTER that item was decided take its decision at once; a rejected photos item
-- still takes its photos (register, confirm, mark missing, and the file write); items left stuck before the migration are settled by its backfill.
-- Written from migrations/*_held_photos_after_decision.sql and its card. Fictional data; runs only in migrations.sh (real Storage tables and the
-- policies of scripts/configure-storage.sql are there); everything rolls back.
-- What the suite guards (label prefix):
--   LA  late hand-over after ACCEPT: the follower is accepted at once (answer and row), its header and line photo land on the GRN once each, a
--       photo marked missing is linked to the GRN, and the follower is not in the holding list
--   LR  late hand-over after REJECT (a GRN, a dispatch): the follower is rejected with the parent's reason; register, file write, confirm and mark
--       missing work and attach nothing
--   PR  a photo still registered (not uploaded) when the item is rejected: its file may be written and it is confirmed afterwards
--   GD  guards that stay: a rejected GRN item still refuses photos, another staff person and a customer account are refused, a follower of a
--       held item and a photos item that follows nothing stay held
--   BF  the backfill (a copy of the migration's DO block, kept identical by tests/held_photos_after_decision_backfill.test.mjs): stuck followers of
--       an accepted item are accepted and their confirmed photos attached once, those of a rejected item are rejected, those of a held item stay
\set ON_ERROR_STOP on
BEGIN;
CREATE FUNCTION pg_temp.hd_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'held photos after decision: %', label; END IF; END $$;
CREATE FUNCTION pg_temp.hd_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.hd_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.hd_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
    WHERE p.mobile = warehouse_security.normalize_phone(phone) ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
END $$;
-- The jsonb answer of a statement run as the signed-in caller, or {"raised": message, "state": sqlstate}.
CREATE FUNCTION pg_temp.hd_as(claims jsonb, statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  PERFORM set_config('request.jwt.claims', claims::text, true);
  PERFORM set_config('storage.operation', 'storage.object.upload', true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN answer := jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE); END;
  EXECUTE 'RESET ROLE';
  RETURN answer;
END $$;
-- A data statement as the signed-in caller: 'rows:<n>' or 'raised:<sqlstate>'.
CREATE FUNCTION pg_temp.hd_sql(claims jsonb, statement text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE n integer; result text;
BEGIN
  PERFORM set_config('request.jwt.claims', claims::text, true);
  PERFORM set_config('storage.operation', 'storage.object.upload', true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN EXECUTE statement; GET DIAGNOSTICS n = ROW_COUNT; result := 'rows:' || n;
  EXCEPTION WHEN OTHERS THEN result := 'raised:' || SQLSTATE; END;
  EXECUTE 'RESET ROLE';
  RETURN result;
END $$;
CREATE FUNCTION pg_temp.hd_ok(a jsonb) RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT NOT (a ? 'raised') AND a->>'success' = 'true' $$;
CREATE FUNCTION pg_temp.hd_refused(a jsonb, code text) RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
  SELECT NOT (a ? 'raised') AND a->>'success' IS DISTINCT FROM 'true' AND a::text LIKE '%' || code || '%' $$;
CREATE FUNCTION pg_temp.hd_hid(key text) RETURNS uuid LANGUAGE sql AS $$ SELECT id FROM public.held_items WHERE request_key = key $$;
CREATE FUNCTION pg_temp.hd_state(key text) RETURNS text LANGUAGE sql AS $$ SELECT state FROM public.held_items WHERE request_key = key $$;
CREATE FUNCTION pg_temp.hd_photo_state(held uuid, cid text) RETURNS text LANGUAGE sql AS $$
  SELECT state FROM public.held_item_photos WHERE held_id = held AND client_photo_id = cid $$;
CREATE FUNCTION pg_temp.hd_reg(claims jsonb, held uuid, cid text, role text, fname text, line text DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.hd_as(claims, format('SELECT public.register_held_photo_upload(%L::uuid, %L, %L, %L, 100::integer, %L, %L)',
    held, cid, role, fname, 'image/jpeg', line)) $$;
CREATE FUNCTION pg_temp.hd_confirm(claims jsonb, held uuid, cid text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.hd_as(claims, format('SELECT public.confirm_held_photo_upload(%L::uuid, %L)', held, cid)) $$;
CREATE FUNCTION pg_temp.hd_mark(claims jsonb, held uuid, cid text, role text, line text DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.hd_as(claims, format('SELECT public.mark_held_photo_missing(%L::uuid, %L, %L, %L, %L)', held, cid, role, line, 'gone')) $$;
CREATE FUNCTION pg_temp.hd_put(claims jsonb, bucket text, name text) RETURNS text LANGUAGE sql AS $$
  SELECT pg_temp.hd_sql(claims, format('INSERT INTO storage.objects(bucket_id, name) VALUES (%L, %L)', bucket, name)) $$;
CREATE FUNCTION pg_temp.hd_del(claims jsonb, bucket text, name text) RETURNS text LANGUAGE sql AS $$
  SELECT pg_temp.hd_sql(claims, format('DELETE FROM storage.objects WHERE bucket_id = %L AND name = %L', bucket, name)) $$;
CREATE FUNCTION pg_temp.hd_access(claims jsonb, bucket text, name text, write boolean) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.hd_as(claims, format('SELECT to_jsonb(warehouse_security.held_photo_file_access(%L, %L, %L::boolean))', bucket, name, write)) $$;
-- Registers a photo and uploads its file as its recorder; answers the registration.
CREATE FUNCTION pg_temp.hd_reg_put(claims jsonb, held uuid, cid text, role text, fname text, line text DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r jsonb; put text;
BEGIN
  r := pg_temp.hd_reg(claims, held, cid, role, fname, line);
  IF NOT pg_temp.hd_ok(r) THEN RAISE EXCEPTION 'held photos after decision: fixture: register % failed: %', cid, r; END IF;
  put := pg_temp.hd_put(claims, CASE role WHEN 'dispatch' THEN 'dispatch-images' ELSE 'grn-images' END, r->>'storage_path');
  IF put <> 'rows:1' THEN RAISE EXCEPTION 'held photos after decision: fixture: upload of % answered %', cid, put; END IF;
  RETURN r;
END $$;
CREATE FUNCTION pg_temp.hd_item(key text, kind text, seq int, cust uuid, body jsonb, extra jsonb DEFAULT '{}'::jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('request_key', key, 'kind', kind, 'body', body, 'seq', seq, 'recorded_at', now() - interval '2 hours',
    'what', jsonb_build_object('document', kind, 'number', key), 'customer_id', cust,
    'refusal', jsonb_build_object('code', 'STOCK_SHORT', 'reason', 'Insufficient stock')) || extra $$;
CREATE FUNCTION pg_temp.hd_grn_body(cust uuid, item uuid, no text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('args', jsonb_build_object('p_sender_name', 'Late Sender',
    'p_supervisor_id', (SELECT id FROM public.user_profiles WHERE name = 'Late Administrator'), 'p_supervisor_name', 'Late Administrator',
    'p_gr_no', no, 'p_date', '2026-04-01T12:00:00Z', 'p_customer_id', cust, 'p_customer_name', 'Late Customer A', 'p_pricing_mode', 'ONE_TIME',
    'p_issue_number', no = '', 'p_recorded_at', now() - interval '2 hours',
    'p_items', jsonb_build_array(jsonb_build_object('item_id', item, 'item_name', 'Late Cumin', 'packaging', 'Bag', 'qty', 2, 'weight', 10, 'rack', 'N1', 'package_mark', 'NM')))) $$;
CREATE FUNCTION pg_temp.hd_disp_body(cust uuid) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('args', jsonb_build_object('p_dispatch_data', jsonb_build_object('customer_id', cust))) $$;
CREATE FUNCTION pg_temp.hd_hold(claims jsonb, items jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.hd_as(claims, format('SELECT public.hold_items(%L::jsonb, NULL::uuid)', items)) $$;
-- A photos item that goes with the item of request key parent.
CREATE FUNCTION pg_temp.hd_follower(key text, seq int, cust uuid, parent text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.hd_item(key, 'photos', seq, cust, jsonb_build_object('note', 'photos of ' || parent), jsonb_build_object('follows_key', parent, 'refusal', NULL)) $$;
CREATE FUNCTION pg_temp.hd_decide(claims jsonb, id uuid, action text, key text, reason text DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.hd_as(claims, format('SELECT public.decide_held_item(%L::uuid, %L, %L, %L, NULL::jsonb)', id, action, key, reason)) $$;
-- A held GRN of the recorder, and its id.
CREATE FUNCTION pg_temp.hd_grn_item(key text, seq int, cust uuid, item uuid) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.hd_item(key, 'newGrn', seq, cust, pg_temp.hd_grn_body(cust, item, upper(key))) $$;

-- ===== people and the catalogue =====
INSERT INTO warehouse_security.auth_config(key, value) VALUES
 ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'), ('auth_mode', 'operator'), ('demo_auth_enabled', 'false')
 ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
 msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST'
 WHERE id = (SELECT id FROM public.sms_config ORDER BY id DESC LIMIT 1);
SELECT warehouse_security.bootstrap_first_admin('9888885201', 'Late Administrator') AS admin_user \gset
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
 (gen_random_uuid(), '919888885202', 'Late Staff', 'staff', true, 'approved'),
 (gen_random_uuid(), '919888885203', 'Late Second Staff', 'staff', true, 'approved'),
 (gen_random_uuid(), '919888885204', 'Late Customer Account', 'customer', true, 'approved');
SELECT pg_temp.hd_login('9888885201') AS admin_claims \gset
SELECT pg_temp.hd_login('9888885202') AS staff_claims \gset
SELECT pg_temp.hd_login('9888885203') AS staff2_claims \gset
SELECT pg_temp.hd_login('9888885204') AS customer_claims \gset
SELECT id AS admin_profile FROM public.user_profiles WHERE auth_user_id = :'admin_user'::uuid \gset
SELECT id AS staff_profile FROM public.user_profiles WHERE mobile = '919888885202' \gset
SELECT pg_temp.hd_assert(pg_temp.hd_as(:'admin_claims'::jsonb, $q$SELECT public.create_customer('Late Customer A', '9888885211')$q$)->>'success' = 'true', 'customer');
SELECT pg_temp.hd_assert(pg_temp.hd_as(:'admin_claims'::jsonb, $q$SELECT public.create_item('Late Cumin', 'Bag')$q$)->>'success' = 'true', 'item');
SELECT id AS ca FROM public.customers WHERE name = 'Late Customer A' \gset
SELECT id AS item_id FROM public.items WHERE name = 'Late Cumin' \gset

-- ===== LA. A photos item handed over after its GRN was ACCEPTED =====
SELECT pg_temp.hd_hold(:'staff_claims'::jsonb, jsonb_build_array(pg_temp.hd_grn_item('hd-a1', 1, :'ca'::uuid, :'item_id'::uuid))) AS la_hold \gset
SELECT pg_temp.hd_assert(:'la_hold'::jsonb->>'success' = 'true', 'fixture: hd-a1 handed over: ' || :'la_hold');
SELECT pg_temp.hd_decide(:'admin_claims'::jsonb, pg_temp.hd_hid('hd-a1'), 'accept', 'hd-dk-a1') AS la_accept \gset
SELECT id AS a_grn FROM public.goodsreceived WHERE request_key = 'hd-a1' \gset
SELECT id AS a_line FROM public.goodsreceived_trl WHERE gr_id = :'a_grn'::uuid \gset
SELECT pg_temp.hd_assert(pg_temp.hd_ok(:'la_accept'::jsonb) AND pg_temp.hd_state('hd-a1') = 'accepted' AND :'a_grn' IS NOT NULL, 'fixture: hd-a1 accepted: ' || :'la_accept');
SELECT pg_temp.hd_hold(:'staff_claims'::jsonb, jsonb_build_array(pg_temp.hd_follower('hd-a1p', 2, :'ca'::uuid, 'hd-a1'))) AS la_late \gset
SELECT pg_temp.hd_hid('hd-a1p') AS a1p \gset
SELECT pg_temp.hd_assert(:'la_late'::jsonb->>'success' = 'true' AND :'la_late'::jsonb#>>'{held,0,state}' = 'accepted' AND :'la_late'::jsonb#>>'{held,0,id}' = :'a1p',
  'LA: hold_items answers the late photos item as accepted: ' || :'la_late');
SELECT pg_temp.hd_assert((SELECT state = 'accepted' AND NOT needs_decision AND kind = 'photos' AND decided_by = :'admin_profile'::uuid
    AND decided_at = (SELECT decided_at FROM public.held_items WHERE request_key = 'hd-a1') AND result->>'grn_id' = :'a_grn'
    AND result = (SELECT result FROM public.held_items WHERE request_key = 'hd-a1')
    AND item_mapping = (SELECT item_mapping FROM public.held_items WHERE request_key = 'hd-a1') AND item_mapping -> 0 ->> 'item_id' = :'a_line'
  FROM public.held_items WHERE id = :'a1p'::uuid), 'LA: the late photos item carries its GRN''s decision (state, who, when, result, line mapping)');
-- Its photos land on the GRN the accept made: the header photo and the line photo, once each, by the recorder.
SELECT pg_temp.hd_reg_put(:'staff_claims'::jsonb, :'a1p'::uuid, 'a-h', 'header', 'a-h.jpg') AS la_h \gset
SELECT pg_temp.hd_reg_put(:'staff_claims'::jsonb, :'a1p'::uuid, 'a-l', 'item', 'a-l.jpg', 'index:0') AS la_l \gset
SELECT pg_temp.hd_confirm(:'staff_claims'::jsonb, :'a1p'::uuid, 'a-h') AS la_ch \gset
SELECT pg_temp.hd_confirm(:'staff_claims'::jsonb, :'a1p'::uuid, 'a-l') AS la_cl \gset
SELECT pg_temp.hd_confirm(:'staff_claims'::jsonb, :'a1p'::uuid, 'a-h') AS la_ch2 \gset
SELECT pg_temp.hd_confirm(:'staff_claims'::jsonb, :'a1p'::uuid, 'a-l') AS la_cl2 \gset
SELECT pg_temp.hd_assert(pg_temp.hd_ok(:'la_ch'::jsonb) AND pg_temp.hd_ok(:'la_cl'::jsonb) AND pg_temp.hd_ok(:'la_ch2'::jsonb) AND pg_temp.hd_ok(:'la_cl2'::jsonb)
  AND :'la_ch'::jsonb->>'status' = 'confirmed', 'LA: the confirms answer success: ' || :'la_ch' || ' / ' || :'la_cl');
SELECT pg_temp.hd_assert((SELECT count(*) = 1 AND bool_and(image_type = 'header' AND grn_item_id IS NULL AND status = 'confirmed' AND uploaded_by = :'staff_profile'::uuid)
    FROM public.grn_images WHERE grn_id = :'a_grn'::uuid AND storage_path = :'la_h'::jsonb->>'storage_path'),
  'LA: the late header photo is on the GRN once, uploaded by the recorder, after a repeated confirm');
SELECT pg_temp.hd_assert((SELECT count(*) = 1 AND bool_and(image_type = 'item' AND grn_item_id = :'a_line'::uuid AND status = 'confirmed' AND uploaded_by = :'staff_profile'::uuid)
    FROM public.grn_images WHERE grn_id = :'a_grn'::uuid AND storage_path = :'la_l'::jsonb->>'storage_path'),
  'LA: the late line photo is on the saved line once, uploaded by the recorder, after a repeated confirm');
SELECT pg_temp.hd_assert((SELECT count(*) = 2 FROM public.grn_images WHERE grn_id = :'a_grn'::uuid)
  AND (SELECT count(*) = 2 AND bool_and(document_id = :'a_grn'::uuid AND state = 'confirmed') FROM public.held_item_photos WHERE held_id = :'a1p'::uuid),
  'LA: the GRN holds exactly the two photos and both held rows are linked to it');
-- A photo that is gone from the phone is marked missing: it keeps its record, linked to the GRN.
SELECT pg_temp.hd_reg(:'staff_claims'::jsonb, :'a1p'::uuid, 'a-m', 'header', 'a-m.jpg') AS la_m \gset
SELECT pg_temp.hd_mark(:'staff_claims'::jsonb, :'a1p'::uuid, 'a-m', 'header') AS la_mark \gset
SELECT pg_temp.hd_assert(pg_temp.hd_ok(:'la_m'::jsonb) AND pg_temp.hd_ok(:'la_mark'::jsonb) AND :'la_mark'::jsonb->>'status' = 'missing'
  AND (SELECT state = 'missing' AND document_id = :'a_grn'::uuid FROM public.held_item_photos WHERE held_id = :'a1p'::uuid AND client_photo_id = 'a-m')
  AND (SELECT count(*) = 2 FROM public.grn_images WHERE grn_id = :'a_grn'::uuid), 'LA: a late photo marked missing keeps state missing, linked to the GRN, and adds no image: ' || :'la_mark');
-- It is settled: not in the holding list, and it takes no decision of its own.
SELECT pg_temp.hd_as(:'admin_claims'::jsonb, 'SELECT public.get_held_items(100, 0)') AS la_list \gset
SELECT pg_temp.hd_assert(:'la_list'::jsonb->>'success' = 'true' AND NOT jsonb_path_exists(:'la_list'::jsonb, '$.rows[*] ? (@.id == $i)', jsonb_build_object('i', :'a1p')),
  'LA: the late photos item is not in the holding list: ' || :'la_list');
SELECT pg_temp.hd_assert(pg_temp.hd_refused(pg_temp.hd_decide(:'admin_claims'::jsonb, :'a1p'::uuid, 'reject', 'hd-dk-a1p', 'Late'), 'HELD_ALREADY_DECIDED')
  AND pg_temp.hd_state('hd-a1p') = 'accepted', 'LA: the late photos item cannot be decided again');

-- ===== LR. A photos item handed over after its GRN or dispatch was REJECTED =====
SELECT pg_temp.hd_hold(:'staff_claims'::jsonb, jsonb_build_array(
  pg_temp.hd_grn_item('hd-r1', 3, :'ca'::uuid, :'item_id'::uuid),
  pg_temp.hd_item('hd-r2', 'newDispatch', 4, :'ca'::uuid, pg_temp.hd_disp_body(:'ca'::uuid)))) AS lr_hold \gset
SELECT pg_temp.hd_assert(:'lr_hold'::jsonb->>'success' = 'true', 'fixture: hd-r1 and hd-r2 handed over: ' || :'lr_hold');
SELECT pg_temp.hd_assert(pg_temp.hd_ok(pg_temp.hd_decide(:'admin_claims'::jsonb, pg_temp.hd_hid('hd-r1'), 'reject', 'hd-dk-r1', 'Duplicate'))
  AND pg_temp.hd_ok(pg_temp.hd_decide(:'admin_claims'::jsonb, pg_temp.hd_hid('hd-r2'), 'reject', 'hd-dk-r2', 'Wrong customer')), 'fixture: hd-r1 and hd-r2 rejected');
SELECT pg_temp.hd_hold(:'staff_claims'::jsonb, jsonb_build_array(pg_temp.hd_follower('hd-r1p', 5, :'ca'::uuid, 'hd-r1'), pg_temp.hd_follower('hd-r2p', 6, :'ca'::uuid, 'hd-r2'))) AS lr_late \gset
SELECT pg_temp.hd_hid('hd-r1p') AS r1p, pg_temp.hd_hid('hd-r2p') AS r2p \gset
SELECT pg_temp.hd_assert(:'lr_late'::jsonb#>>'{held,0,state}' = 'rejected' AND :'lr_late'::jsonb#>>'{held,1,state}' = 'rejected', 'LR: hold_items answers both late photos items as rejected: ' || :'lr_late');
SELECT pg_temp.hd_assert((SELECT c.state = 'rejected' AND c.decided_by = :'admin_profile'::uuid AND c.decided_at = p.decided_at AND c.reject_reason = 'Duplicate' AND c.result IS NULL
    AND NOT c.needs_decision FROM public.held_items c, public.held_items p WHERE c.request_key = 'hd-r1p' AND p.request_key = 'hd-r1')
  AND (SELECT c.state = 'rejected' AND c.reject_reason = 'Wrong customer' FROM public.held_items c WHERE c.request_key = 'hd-r2p'),
  'LR: each late photos item takes its parent''s rejection (who, when, reason)');
-- The GRN's photos are kept with the rejected item: register, write the file, confirm, mark missing; nothing is attached anywhere.
SELECT pg_temp.hd_reg(:'staff_claims'::jsonb, :'r1p'::uuid, 'r-h', 'header', 'r-h.jpg') AS lr_reg \gset
SELECT pg_temp.hd_assert(pg_temp.hd_ok(:'lr_reg'::jsonb) AND :'lr_reg'::jsonb->>'status' = 'pending' AND :'lr_reg'::jsonb->>'bucket' = 'grn-images', 'LR: a rejected photos item takes a registration: ' || :'lr_reg');
SELECT pg_temp.hd_assert(pg_temp.hd_access(:'staff_claims'::jsonb, 'grn-images', :'lr_reg'::jsonb->>'storage_path', true) = 'true'
  AND pg_temp.hd_put(:'staff_claims'::jsonb, 'grn-images', :'lr_reg'::jsonb->>'storage_path') = 'rows:1', 'LR: the recorder may write the pending file of a rejected photos item');
SELECT pg_temp.hd_confirm(:'staff_claims'::jsonb, :'r1p'::uuid, 'r-h') AS lr_conf \gset
SELECT pg_temp.hd_assert(pg_temp.hd_ok(:'lr_conf'::jsonb) AND :'lr_conf'::jsonb->>'status' = 'confirmed' AND pg_temp.hd_photo_state(:'r1p'::uuid, 'r-h') = 'confirmed'
  AND (SELECT document_id IS NULL AND attached_at IS NULL FROM public.held_item_photos WHERE held_id = :'r1p'::uuid AND client_photo_id = 'r-h')
  AND NOT EXISTS (SELECT 1 FROM public.grn_images WHERE storage_path = :'lr_reg'::jsonb->>'storage_path')
  AND NOT EXISTS (SELECT 1 FROM public.goodsreceived WHERE request_key IN ('hd-r1', 'hd-r1p')), 'LR: the photo is confirmed and kept with the rejected item, on no GRN: ' || :'lr_conf');
SELECT pg_temp.hd_assert(pg_temp.hd_access(:'staff_claims'::jsonb, 'grn-images', :'lr_reg'::jsonb->>'storage_path', true) = 'false'
  AND pg_temp.hd_access(:'staff_claims'::jsonb, 'grn-images', :'lr_reg'::jsonb->>'storage_path', false) = 'true', 'LR: once confirmed the file is read-only to its recorder');
SELECT pg_temp.hd_reg(:'staff_claims'::jsonb, :'r1p'::uuid, 'r-m', 'header', 'r-m.jpg') AS lr_m \gset
SELECT pg_temp.hd_mark(:'staff_claims'::jsonb, :'r1p'::uuid, 'r-m', 'header') AS lr_mark \gset
SELECT pg_temp.hd_assert(pg_temp.hd_ok(:'lr_mark'::jsonb) AND :'lr_mark'::jsonb->>'status' = 'missing'
  AND (SELECT state = 'missing' AND document_id IS NULL FROM public.held_item_photos WHERE held_id = :'r1p'::uuid AND client_photo_id = 'r-m'),
  'LR: a photo of a rejected photos item can be marked missing, linked to no document: ' || :'lr_mark');
-- The dispatch's photo (bucket dispatch-images).
SELECT pg_temp.hd_reg_put(:'staff_claims'::jsonb, :'r2p'::uuid, 'r-d', 'dispatch', 'r-d.jpg') AS lr_d \gset
SELECT pg_temp.hd_confirm(:'staff_claims'::jsonb, :'r2p'::uuid, 'r-d') AS lr_dc \gset
SELECT pg_temp.hd_assert(:'lr_d'::jsonb->>'bucket' = 'dispatch-images' AND pg_temp.hd_ok(:'lr_dc'::jsonb) AND pg_temp.hd_photo_state(:'r2p'::uuid, 'r-d') = 'confirmed'
  AND NOT EXISTS (SELECT 1 FROM public.dispatch_images WHERE storage_path = :'lr_d'::jsonb->>'storage_path'),
  'LR: a rejected dispatch''s late photo is registered, written and confirmed in dispatch-images and attached to nothing: ' || :'lr_dc');
-- The file of a photo kept with a rejected item is not deletable by a manager.
SELECT pg_temp.hd_assert(pg_temp.hd_del(:'admin_claims'::jsonb, 'grn-images', :'lr_reg'::jsonb->>'storage_path') = 'rows:0'
  AND EXISTS (SELECT 1 FROM storage.objects WHERE bucket_id = 'grn-images' AND name = :'lr_reg'::jsonb->>'storage_path'), 'LR: a manager cannot delete the file kept with the rejected item');

-- ===== PR. A photo still on the phone (registered, not uploaded) when its item is rejected =====
SELECT pg_temp.hd_hold(:'staff_claims'::jsonb, jsonb_build_array(
  pg_temp.hd_grn_item('hd-p1', 7, :'ca'::uuid, :'item_id'::uuid), pg_temp.hd_follower('hd-p1p', 8, :'ca'::uuid, 'hd-p1'))) AS pr_hold \gset
SELECT pg_temp.hd_assert(:'pr_hold'::jsonb->>'success' = 'true' AND :'pr_hold'::jsonb#>>'{held,1,state}' = 'held', 'fixture: hd-p1 and its photos item handed over, both held: ' || :'pr_hold');
SELECT pg_temp.hd_hid('hd-p1p') AS p1p \gset
SELECT pg_temp.hd_reg(:'staff_claims'::jsonb, :'p1p'::uuid, 'p-pend', 'header', 'p-pend.jpg') AS pr_reg \gset
SELECT pg_temp.hd_assert(pg_temp.hd_ok(:'pr_reg'::jsonb), 'fixture: the photo is registered before the rejection: ' || :'pr_reg');
SELECT pg_temp.hd_assert(pg_temp.hd_ok(pg_temp.hd_decide(:'admin_claims'::jsonb, pg_temp.hd_hid('hd-p1'), 'reject', 'hd-dk-p1', 'Wrong lot'))
  AND pg_temp.hd_state('hd-p1p') = 'rejected' AND pg_temp.hd_photo_state(:'p1p'::uuid, 'p-pend') = 'pending', 'fixture: the item and its photos item are rejected, the photo is still pending');
SELECT pg_temp.hd_assert(pg_temp.hd_access(:'staff_claims'::jsonb, 'grn-images', :'pr_reg'::jsonb->>'storage_path', true) = 'true'
  AND pg_temp.hd_put(:'staff_claims'::jsonb, 'grn-images', :'pr_reg'::jsonb->>'storage_path') = 'rows:1',
  'PR: the file registered before the rejection can still be written');
SELECT pg_temp.hd_confirm(:'staff_claims'::jsonb, :'p1p'::uuid, 'p-pend') AS pr_conf \gset
SELECT pg_temp.hd_assert(pg_temp.hd_ok(:'pr_conf'::jsonb) AND :'pr_conf'::jsonb->>'status' = 'confirmed' AND pg_temp.hd_photo_state(:'p1p'::uuid, 'p-pend') = 'confirmed'
  AND NOT EXISTS (SELECT 1 FROM public.grn_images WHERE storage_path = :'pr_reg'::jsonb->>'storage_path'), 'PR: and confirmed, kept with the rejected item: ' || :'pr_conf');
SELECT pg_temp.hd_reg_put(:'staff_claims'::jsonb, :'p1p'::uuid, 'p-new', 'header', 'p-new.jpg') AS pr_new \gset
SELECT pg_temp.hd_assert(pg_temp.hd_ok(pg_temp.hd_confirm(:'staff_claims'::jsonb, :'p1p'::uuid, 'p-new')) AND pg_temp.hd_photo_state(:'p1p'::uuid, 'p-new') = 'confirmed',
  'PR: a photo first registered after the rejection is taken as well');

-- ===== GD. What stays as it was =====
-- A rejected GRN (not a photos item) still refuses every photo call, and its pending file still cannot be written.
SELECT pg_temp.hd_hold(:'staff_claims'::jsonb, jsonb_build_array(pg_temp.hd_grn_item('hd-g1', 9, :'ca'::uuid, :'item_id'::uuid))) AS gd_hold \gset
SELECT pg_temp.hd_hid('hd-g1') AS g1 \gset
SELECT pg_temp.hd_reg(:'staff_claims'::jsonb, :'g1'::uuid, 'g-pend', 'header', 'g-pend.jpg') AS gd_reg \gset
SELECT pg_temp.hd_assert(pg_temp.hd_ok(:'gd_reg'::jsonb)
  AND pg_temp.hd_ok(pg_temp.hd_decide(:'admin_claims'::jsonb, :'g1'::uuid, 'reject', 'hd-dk-g1', 'Duplicate')), 'fixture: hd-g1 has a pending photo and is rejected');
SELECT pg_temp.hd_assert(pg_temp.hd_refused(pg_temp.hd_reg(:'staff_claims'::jsonb, :'g1'::uuid, 'g-new', 'header', 'g-new.jpg'), 'HELD_ALREADY_DECIDED')
  AND pg_temp.hd_refused(pg_temp.hd_confirm(:'staff_claims'::jsonb, :'g1'::uuid, 'g-pend'), 'HELD_ALREADY_DECIDED')
  AND pg_temp.hd_refused(pg_temp.hd_mark(:'staff_claims'::jsonb, :'g1'::uuid, 'g-pend', 'header'), 'HELD_ALREADY_DECIDED'),
  'GD: a rejected GRN item still refuses register, confirm and mark missing as HELD_ALREADY_DECIDED');
SELECT pg_temp.hd_assert(pg_temp.hd_photo_state(:'g1'::uuid, 'g-pend') = 'pending' AND (SELECT count(*) = 1 FROM public.held_item_photos WHERE held_id = :'g1'::uuid)
  AND pg_temp.hd_access(:'staff_claims'::jsonb, 'grn-images', :'gd_reg'::jsonb->>'storage_path', true) = 'false'
  AND pg_temp.hd_put(:'staff_claims'::jsonb, 'grn-images', :'gd_reg'::jsonb->>'storage_path') = 'raised:42501',
  'GD: the refused calls wrote nothing and the pending file of a rejected GRN item is still not writable');
-- Only the recorder (or the administrator who moved the item) and only a warehouse role may add photos, to a rejected photos item too.
SELECT pg_temp.hd_assert(pg_temp.hd_refused(pg_temp.hd_reg(:'staff2_claims'::jsonb, :'r1p'::uuid, 'o-1', 'header', 'o-1.jpg'), 'HELD_PHOTO_NOT_YOURS')
  AND pg_temp.hd_refused(pg_temp.hd_confirm(:'staff2_claims'::jsonb, :'r1p'::uuid, 'r-m'), 'HELD_PHOTO_NOT_YOURS')
  AND pg_temp.hd_refused(pg_temp.hd_reg(:'staff2_claims'::jsonb, :'a1p'::uuid, 'o-2', 'header', 'o-2.jpg'), 'HELD_PHOTO_NOT_YOURS'),
  'GD: another staff person is refused HELD_PHOTO_NOT_YOURS on a rejected and on an accepted late photos item');
SELECT pg_temp.hd_assert(pg_temp.hd_reg(:'customer_claims'::jsonb, :'r1p'::uuid, 'o-3', 'header', 'o-3.jpg') ? 'raised'
  AND NOT EXISTS (SELECT 1 FROM public.held_item_photos WHERE client_photo_id IN ('o-1', 'o-2', 'o-3')), 'GD: a customer account is refused and no refused call wrote a row');
-- A photos item that follows an item still held stays held (the trigger does not touch it), and one that follows nothing needs its own decision.
SELECT pg_temp.hd_hold(:'staff_claims'::jsonb, jsonb_build_array(pg_temp.hd_grn_item('hd-g2', 10, :'ca'::uuid, :'item_id'::uuid))) AS gd_h2 \gset
SELECT pg_temp.hd_hold(:'staff_claims'::jsonb, jsonb_build_array(pg_temp.hd_follower('hd-g2p', 11, :'ca'::uuid, 'hd-g2'),
  pg_temp.hd_item('hd-g3', 'photos', 12, :'ca'::uuid, jsonb_build_object('note', 'alone'), jsonb_build_object('refusal', NULL)))) AS gd_h3 \gset
SELECT pg_temp.hd_assert(:'gd_h3'::jsonb#>>'{held,0,state}' = 'held' AND :'gd_h3'::jsonb#>>'{held,1,state}' = 'held'
  AND (SELECT state = 'held' AND decided_by IS NULL AND decided_at IS NULL AND result IS NULL AND NOT needs_decision FROM public.held_items WHERE request_key = 'hd-g2p')
  AND (SELECT state = 'held' AND decided_by IS NULL AND needs_decision AND follows IS NULL FROM public.held_items WHERE request_key = 'hd-g3'),
  'GD: a follower of a held item and a photos item that follows nothing stay held: ' || :'gd_h3');
-- Deciding the parent still settles its waiting photos item (accept attaches nothing here: no photos).
SELECT pg_temp.hd_assert(pg_temp.hd_ok(pg_temp.hd_decide(:'admin_claims'::jsonb, pg_temp.hd_hid('hd-g2'), 'reject', 'hd-dk-g2', 'Duplicate'))
  AND pg_temp.hd_state('hd-g2p') = 'rejected' AND pg_temp.hd_state('hd-g3') = 'held', 'GD: rejecting hd-g2 rejects its photos item and leaves the unrelated hd-g3 held');

-- ===== BF. The backfill settles followers left held behind a decided item =====
-- Build the stuck state as it was before the migration: the trigger is off while the followers are handed over.
SELECT pg_temp.hd_hold(:'staff_claims'::jsonb, jsonb_build_array(
  pg_temp.hd_grn_item('hd-b1', 13, :'ca'::uuid, :'item_id'::uuid), pg_temp.hd_grn_item('hd-b2', 14, :'ca'::uuid, :'item_id'::uuid),
  pg_temp.hd_grn_item('hd-b3', 15, :'ca'::uuid, :'item_id'::uuid))) AS bf_hold \gset
SELECT pg_temp.hd_assert(pg_temp.hd_ok(pg_temp.hd_decide(:'admin_claims'::jsonb, pg_temp.hd_hid('hd-b1'), 'accept', 'hd-dk-b1'))
  AND pg_temp.hd_ok(pg_temp.hd_decide(:'admin_claims'::jsonb, pg_temp.hd_hid('hd-b2'), 'reject', 'hd-dk-b2', 'Out of date')), 'fixture: hd-b1 accepted, hd-b2 rejected, hd-b3 held');
SELECT id AS b1_grn FROM public.goodsreceived WHERE request_key = 'hd-b1' \gset
SELECT id AS b1_line FROM public.goodsreceived_trl WHERE gr_id = :'b1_grn'::uuid \gset
ALTER TABLE public.held_items DISABLE TRIGGER held_follower_takes_decision;
SELECT pg_temp.hd_hold(:'staff_claims'::jsonb, jsonb_build_array(pg_temp.hd_follower('hd-b1p', 16, :'ca'::uuid, 'hd-b1'),
  pg_temp.hd_follower('hd-b2p', 17, :'ca'::uuid, 'hd-b2'), pg_temp.hd_follower('hd-b3p', 18, :'ca'::uuid, 'hd-b3'))) AS bf_late \gset
ALTER TABLE public.held_items ENABLE TRIGGER held_follower_takes_decision;
SELECT pg_temp.hd_hid('hd-b1p') AS b1p, pg_temp.hd_hid('hd-b2p') AS b2p, pg_temp.hd_hid('hd-b3p') AS b3p \gset
SELECT pg_temp.hd_assert(:'bf_late'::jsonb->>'success' = 'true' AND pg_temp.hd_state('hd-b1p') = 'held' AND pg_temp.hd_state('hd-b2p') = 'held' AND pg_temp.hd_state('hd-b3p') = 'held',
  'fixture: the three followers are stuck held behind decided or held items: ' || :'bf_late');
-- Photos uploaded while the follower was stuck: two confirmed (header, line), one still pending, and one confirmed under the rejected parent.
SELECT pg_temp.hd_reg_put(:'staff_claims'::jsonb, :'b1p'::uuid, 'b-h', 'header', 'b-h.jpg') AS bf_h \gset
SELECT pg_temp.hd_reg_put(:'staff_claims'::jsonb, :'b1p'::uuid, 'b-l', 'item', 'b-l.jpg', 'index:0') AS bf_l \gset
SELECT pg_temp.hd_reg_put(:'staff_claims'::jsonb, :'b1p'::uuid, 'b-pend', 'header', 'b-pend.jpg') AS bf_p \gset
SELECT pg_temp.hd_reg_put(:'staff_claims'::jsonb, :'b2p'::uuid, 'b2-h', 'header', 'b2-h.jpg') AS bf_h2 \gset
SELECT pg_temp.hd_assert(pg_temp.hd_ok(pg_temp.hd_confirm(:'staff_claims'::jsonb, :'b1p'::uuid, 'b-h')) AND pg_temp.hd_ok(pg_temp.hd_confirm(:'staff_claims'::jsonb, :'b1p'::uuid, 'b-l'))
  AND pg_temp.hd_ok(pg_temp.hd_confirm(:'staff_claims'::jsonb, :'b2p'::uuid, 'b2-h')), 'fixture: b-h, b-l and b2-h confirmed while stuck');
SELECT pg_temp.hd_assert(NOT EXISTS (SELECT 1 FROM public.grn_images WHERE grn_id = :'b1_grn'::uuid) AND (SELECT item_mapping IS NULL AND result IS NULL FROM public.held_items WHERE id = :'b1p'::uuid),
  'fixture: nothing is attached yet and the stuck follower has no decision');

-- The migration's backfill (identical text, checked by tests/held_photos_after_decision_backfill.test.mjs), run twice.
-- BEGIN backfill copy
DO $backfill$
DECLARE
  v_ids uuid[];
  v_id uuid;
  v_photo text;
BEGIN
  WITH settled AS (
    UPDATE public.held_items c
       SET state = p.state, decided_by = p.decided_by, decided_at = p.decided_at, reject_reason = p.reject_reason, result = p.result,
           item_mapping = p.item_mapping
      FROM public.held_items p
     WHERE p.id = c.follows AND c.kind = 'photos' AND NOT c.needs_decision AND c.state = 'held' AND p.state <> 'held'
    RETURNING c.id, c.state)
  SELECT array_agg(s.id) INTO v_ids FROM settled s WHERE s.state = 'accepted';

  FOREACH v_id IN ARRAY COALESCE(v_ids, ARRAY[]::uuid[]) LOOP
    -- Photos uploaded while the item was stuck: attached one by one as a late confirm attaches them (held_attach_one takes a photo that is
    -- not yet confirmed, and writes nothing when its document or line is gone).
    FOR v_photo IN SELECT x.client_photo_id FROM public.held_item_photos x
                    WHERE x.held_id = v_id AND x.state = 'confirmed' AND x.attached_at IS NULL ORDER BY x.created_at, x.client_photo_id LOOP
      UPDATE public.held_item_photos x SET state = 'pending' WHERE x.held_id = v_id AND x.client_photo_id = v_photo;
      PERFORM warehouse_security.held_attach_one(v_id, v_photo);
      UPDATE public.held_item_photos x SET state = 'confirmed' WHERE x.held_id = v_id AND x.client_photo_id = v_photo;
    END LOOP;
    PERFORM warehouse_security.held_attach_late(v_id);
  END LOOP;
END $backfill$;
DO $backfill$
DECLARE
  v_ids uuid[];
  v_id uuid;
  v_photo text;
BEGIN
  WITH settled AS (
    UPDATE public.held_items c
       SET state = p.state, decided_by = p.decided_by, decided_at = p.decided_at, reject_reason = p.reject_reason, result = p.result,
           item_mapping = p.item_mapping
      FROM public.held_items p
     WHERE p.id = c.follows AND c.kind = 'photos' AND NOT c.needs_decision AND c.state = 'held' AND p.state <> 'held'
    RETURNING c.id, c.state)
  SELECT array_agg(s.id) INTO v_ids FROM settled s WHERE s.state = 'accepted';

  FOREACH v_id IN ARRAY COALESCE(v_ids, ARRAY[]::uuid[]) LOOP
    -- Photos uploaded while the item was stuck: attached one by one as a late confirm attaches them (held_attach_one takes a photo that is
    -- not yet confirmed, and writes nothing when its document or line is gone).
    FOR v_photo IN SELECT x.client_photo_id FROM public.held_item_photos x
                    WHERE x.held_id = v_id AND x.state = 'confirmed' AND x.attached_at IS NULL ORDER BY x.created_at, x.client_photo_id LOOP
      UPDATE public.held_item_photos x SET state = 'pending' WHERE x.held_id = v_id AND x.client_photo_id = v_photo;
      PERFORM warehouse_security.held_attach_one(v_id, v_photo);
      UPDATE public.held_item_photos x SET state = 'confirmed' WHERE x.held_id = v_id AND x.client_photo_id = v_photo;
    END LOOP;
    PERFORM warehouse_security.held_attach_late(v_id);
  END LOOP;
END $backfill$;
-- END backfill copy

SELECT pg_temp.hd_assert(pg_temp.hd_state('hd-b1p') = 'accepted' AND pg_temp.hd_state('hd-b2p') = 'rejected' AND pg_temp.hd_state('hd-b3p') = 'held',
  'BF: the follower of the accepted item is accepted, that of the rejected item rejected, that of the held item left held');
SELECT pg_temp.hd_assert((SELECT c.decided_by = :'admin_profile'::uuid AND c.decided_at = p.decided_at AND c.result = p.result AND c.result->>'grn_id' = :'b1_grn'
    AND c.item_mapping = p.item_mapping AND c.item_mapping -> 0 ->> 'item_id' = :'b1_line' FROM public.held_items c, public.held_items p WHERE c.request_key = 'hd-b1p' AND p.request_key = 'hd-b1')
  AND (SELECT c.decided_by = :'admin_profile'::uuid AND c.decided_at = p.decided_at AND c.reject_reason = 'Out of date' AND c.result IS NULL
    FROM public.held_items c, public.held_items p WHERE c.request_key = 'hd-b2p' AND p.request_key = 'hd-b2')
  AND (SELECT decided_by IS NULL AND result IS NULL FROM public.held_items WHERE request_key = 'hd-b3p'),
  'BF: the settled followers carry their parent''s decision (who, when, reason, result, mapping); the held one is untouched');
SELECT pg_temp.hd_assert((SELECT count(*) = 1 AND bool_and(image_type = 'header' AND grn_item_id IS NULL AND status = 'confirmed' AND uploaded_by = :'staff_profile'::uuid)
    FROM public.grn_images WHERE grn_id = :'b1_grn'::uuid AND storage_path = :'bf_h'::jsonb->>'storage_path')
  AND (SELECT count(*) = 1 AND bool_and(image_type = 'item' AND grn_item_id = :'b1_line'::uuid AND status = 'confirmed' AND uploaded_by = :'staff_profile'::uuid)
    FROM public.grn_images WHERE grn_id = :'b1_grn'::uuid AND storage_path = :'bf_l'::jsonb->>'storage_path')
  AND (SELECT count(*) = 2 FROM public.grn_images WHERE grn_id = :'b1_grn'::uuid),
  'BF: the two confirmed photos are on the GRN once each after two runs, the line photo on its line');
SELECT pg_temp.hd_assert((SELECT count(*) = 2 AND bool_and(state = 'confirmed' AND attached_at IS NOT NULL AND document_id = :'b1_grn'::uuid) FROM public.held_item_photos
    WHERE held_id = :'b1p'::uuid AND client_photo_id IN ('b-h', 'b-l'))
  AND pg_temp.hd_photo_state(:'b1p'::uuid, 'b-pend') = 'pending'
  AND NOT EXISTS (SELECT 1 FROM public.grn_images WHERE storage_path = :'bf_p'::jsonb->>'storage_path'),
  'BF: the attached photos are linked and marked attached; the photo still pending is not attached');
SELECT pg_temp.hd_assert((SELECT count(*) = 0 FROM public.grn_images WHERE storage_path = :'bf_h2'::jsonb->>'storage_path')
  AND pg_temp.hd_photo_state(:'b2p'::uuid, 'b2-h') = 'confirmed', 'BF: the photo under the rejected item is kept and attached to nothing');
-- The late photo that was still pending can now be confirmed on the accepted follower and lands on the GRN once.
SELECT pg_temp.hd_confirm(:'staff_claims'::jsonb, :'b1p'::uuid, 'b-pend') AS bf_pc \gset
SELECT pg_temp.hd_assert(pg_temp.hd_ok(:'bf_pc'::jsonb) AND (SELECT count(*) = 1 FROM public.grn_images WHERE grn_id = :'b1_grn'::uuid AND storage_path = :'bf_p'::jsonb->>'storage_path'),
  'BF: the photo that was pending is confirmed afterwards and lands on the GRN once: ' || :'bf_pc');
-- Nothing is left held behind a decided item.
SELECT pg_temp.hd_assert(NOT EXISTS (SELECT 1 FROM public.held_items c JOIN public.held_items p ON p.id = c.follows
    WHERE c.kind = 'photos' AND NOT c.needs_decision AND c.state = 'held' AND p.state <> 'held'), 'BF: no waiting photos item is held behind a decided item');
ROLLBACK;
\echo 'WH-520 held photos after decision checks passed.'
