-- WH-748 (migration 305): audit_log entries for missing dispute-critical changes.
--   S11 (users_customers_new): assign customer, update assignment, remove customer, and delete_user_account each write audit_log rows naming actor, login, and customer.
--   S12 (grn_rates): insert writes 1 audit row (without created_by/created_at/updated_by/updated_at); update writes old & new (without created_by/created_at);
--        no-op update writes 0 extra rows; delete logs full removed row.
--   S13 (grn_images / dispatch_images): deleting a confirmed photo logs file name, document id, and actor (omitting file_size, mime_type, display_order, updated_at, status, upload_token);
--        deleting a GRN with confirmed photos logs them; deleting a 'pending' unfinished upload writes NO audit row.
--   S26: set_gst_details, apply_facility_legal, set_accountant_ledgers store auth.uid() (not user_profiles.id) as user_id.
--   Security: staff and customer roles cannot read public.audit_log (42501 / permission denied).
-- Fictional data. Runs only in migrations.sh's disposable database. Rolled back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.au748_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF NOT COALESCE(ok, false) THEN
    RAISE EXCEPTION 'wh748_audit_missing_entries: %', label;
  END IF;
END $$;

CREATE FUNCTION pg_temp.au748_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.au748_assert(c->>'success' = 'true', 'challenge prepared for ' || phone || ': ' || COALESCE(c::text, 'NULL'));
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.au748_assert(l#>>'{data,action}' = 'login', 'login for ' || phone || ': ' || COALESCE(l::text, 'NULL'));
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p
    JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
   WHERE p.mobile = warehouse_security.normalize_phone(phone)
   ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
END $$;

CREATE FUNCTION pg_temp.au748_as_err(claims jsonb, statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_err text; v_state text;
BEGIN
  PERFORM set_config('request.jwt.claims', claims::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    EXECUTE statement;
    EXECUTE 'RESET ROLE';
    RETURN jsonb_build_object('ok', true);
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT, v_state = RETURNED_SQLSTATE;
    EXECUTE 'RESET ROLE';
    RETURN jsonb_build_object('ok', false, 'raised', v_err, 'state', v_state);
  END;
END $$;

-- Auth fixtures
INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'), ('demo_auth_enabled', 'false')
  ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
  msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST';

SELECT warehouse_security.bootstrap_first_admin('9874800001', 'AU748 Admin') AS admin_auth \gset
SELECT id AS admin_profile FROM public.user_profiles WHERE auth_user_id = :'admin_auth'::uuid \gset
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
  (gen_random_uuid(), '919874800002', 'AU748 Staff', 'staff', true, 'approved'),
  (gen_random_uuid(), '919874800003', 'AU748 Customer A', 'customer', true, 'approved'),
  (gen_random_uuid(), '919874800004', 'AU748 Customer B', 'customer', true, 'approved');
SELECT auth_user_id AS cust_a_auth, id AS cust_a_profile FROM public.user_profiles WHERE mobile = '919874800003' \gset
SELECT auth_user_id AS cust_b_auth, id AS cust_b_profile FROM public.user_profiles WHERE mobile = '919874800004' \gset

SELECT pg_temp.au748_login('9874800001') AS admin_claims \gset
SELECT pg_temp.au748_login('9874800002') AS staff_claims \gset
SELECT pg_temp.au748_login('9874800003') AS cust_a_claims \gset
SELECT pg_temp.au748_login('9874800004') AS cust_b_claims \gset

-- Confirm admin_auth != admin_profile so S26 assertion is non-vacuous
SELECT pg_temp.au748_assert(:'admin_auth'::uuid <> :'admin_profile'::uuid, 'fixture: auth_user_id must differ from profile id');

INSERT INTO public.customers(name, mobile) VALUES ('AU748 Traders One', '9874800011') RETURNING id AS cust1 \gset
INSERT INTO public.customers(name, mobile) VALUES ('AU748 Traders Two', '9874800012') RETURNING id AS cust2 \gset
INSERT INTO public.items(name, packaging) VALUES ('AU748 Spice', 'Bag') RETURNING id AS item_id \gset

CREATE TEMP TABLE seen_audit(id uuid PRIMARY KEY);
INSERT INTO seen_audit SELECT id FROM public.audit_log;

-- ===== 1. S11: users_customers_new (assign, update, remove, delete_user_account) =====
SELECT set_config('request.jwt.claims', :'admin_claims', true);
INSERT INTO public.users_customers_new(user_profile_id, customer_id, customer_name, assigned_by, active)
VALUES (:'cust_a_profile'::uuid, :'cust1'::uuid, 'AU748 Traders One', :'admin_profile'::uuid, true)
RETURNING id AS ucn_a1 \gset

SELECT pg_temp.au748_assert(
  (SELECT count(*) FROM public.audit_log a
    WHERE NOT EXISTS (SELECT 1 FROM seen_audit s WHERE s.id = a.id)
      AND a.table_name = 'users_customers_new' AND a.action = 'INSERT'
      AND a.user_id = :'admin_auth'::uuid
      AND a.new_data->>'user_profile_id' = :'cust_a_profile'
      AND a.new_data->>'customer_id' = :'cust1') = 1,
  'S11: assign customer must write 1 audit_log INSERT naming actor, login, and customer');

-- Update active=false then back to true (reactivate)
UPDATE public.users_customers_new SET active = false WHERE id = :'ucn_a1'::uuid;
SELECT pg_temp.au748_assert(
  (SELECT count(*) FROM public.audit_log a
    WHERE NOT EXISTS (SELECT 1 FROM seen_audit s WHERE s.id = a.id)
      AND a.table_name = 'users_customers_new' AND a.action = 'UPDATE'
      AND a.user_id = :'admin_auth'::uuid
      AND (a.old_data->>'active')::boolean = true
      AND (a.new_data->>'active')::boolean = false) = 1,
  'S11: disabling assignment must write 1 audit_log UPDATE with old/new active');

-- Delete assignment directly (remove customer)
DELETE FROM public.users_customers_new WHERE id = :'ucn_a1'::uuid;
SELECT pg_temp.au748_assert(
  (SELECT count(*) FROM public.audit_log a
    WHERE NOT EXISTS (SELECT 1 FROM seen_audit s WHERE s.id = a.id)
      AND a.table_name = 'users_customers_new' AND a.action = 'DELETE'
      AND a.user_id = :'admin_auth'::uuid
      AND a.old_data->>'user_profile_id' = :'cust_a_profile'
      AND a.old_data->>'customer_id' = :'cust1') = 1,
  'S11: removing customer must write 1 audit_log DELETE naming actor, login, and customer');

-- Assign Customer B then call delete_user_account() as Customer B
INSERT INTO public.users_customers_new(user_profile_id, customer_id, customer_name, assigned_by, active)
VALUES (:'cust_b_profile'::uuid, :'cust2'::uuid, 'AU748 Traders Two', :'admin_profile'::uuid, true);
INSERT INTO seen_audit SELECT id FROM public.audit_log WHERE NOT EXISTS (SELECT 1 FROM seen_audit s WHERE s.id = audit_log.id);

SELECT set_config('request.jwt.claims', :'cust_b_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.delete_user_account() AS del_acct_res \gset
RESET ROLE;
SELECT pg_temp.au748_assert(:'del_acct_res'::jsonb->>'success' = 'true', 'delete_user_account failed: ' || :'del_acct_res');
SELECT pg_temp.au748_assert(
  (SELECT count(*) FROM public.audit_log a
    WHERE NOT EXISTS (SELECT 1 FROM seen_audit s WHERE s.id = a.id)
      AND a.table_name = 'users_customers_new' AND a.action = 'DELETE'
      AND a.user_id = :'cust_b_auth'::uuid
      AND a.old_data->>'user_profile_id' = :'cust_b_profile'
      AND a.old_data->>'customer_id' = :'cust2') = 1,
  'S11: delete_user_account must write 1 audit_log DELETE on users_customers_new naming actor, login, and customer');

-- ===== 2. S12: grn_rates (insert, update, no-op update, delete) =====
INSERT INTO seen_audit SELECT id FROM public.audit_log WHERE NOT EXISTS (SELECT 1 FROM seen_audit s WHERE s.id = audit_log.id);
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.save_grn(
  p_sender_name => 'AU748 Sender',
  p_supervisor_id => :'admin_profile'::uuid,
  p_supervisor_name => 'AU748 Admin',
  p_gr_no => 'AU748-G1',
  p_date => '2026-05-01T10:00:00Z'::timestamptz,
  p_customer_id => :'cust1'::uuid,
  p_customer_name => 'AU748 Traders One',
  p_pricing_mode => 'MONTHLY',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_id', 'item_name', 'AU748 Spice', 'packaging', 'Bag', 'qty', 10, 'weight', 25, 'rack', 'AR1')),
  p_idempotency_key => 'au748-g1') AS g1_res \gset
RESET ROLE;
SELECT pg_temp.au748_assert(:'g1_res'::jsonb->>'success' = 'true', 'save_grn AU748-G1 failed: ' || :'g1_res');
SELECT id AS grn1 FROM public.goodsreceived WHERE gr_no = 'AU748-G1' \gset
SELECT id AS grn1_item FROM public.goodsreceived_trl WHERE gr_id = :'grn1'::uuid LIMIT 1 \gset

-- Insert 2 grn_rates rows
SELECT set_config('request.jwt.claims', :'admin_claims', true);
INSERT INTO public.grn_rates(gr_id, item_id, price_type, weight_min, weight_max, unit_price, labour_rate, tax_percent, created_by) VALUES
  (:'grn1'::uuid, :'item_id'::uuid, 'monthly', 0, 50, 12.00, 1.50, 5.00, :'admin_profile'::uuid),
  (:'grn1'::uuid, :'item_id'::uuid, 'monthly', 51, 100, 18.00, 2.00, 5.00, :'admin_profile'::uuid);
SELECT id AS rate1 FROM public.grn_rates WHERE gr_id = :'grn1'::uuid AND weight_min = 0 \gset

SELECT pg_temp.au748_assert(
  (SELECT count(*) FROM public.audit_log a
    WHERE NOT EXISTS (SELECT 1 FROM seen_audit s WHERE s.id = a.id)
      AND a.table_name = 'grn_rates' AND a.action = 'INSERT'
      AND a.user_id = :'admin_auth'::uuid
      AND NOT (a.new_data ?| ARRAY['created_by', 'created_at', 'updated_by', 'updated_at'])) = 2,
  'S12: inserting 2 grn_rates must write 2 INSERT audit rows omitting created_by/created_at/updated_by/updated_at');

-- Update rate1 unit_price 12.00 -> 15.00
INSERT INTO seen_audit SELECT id FROM public.audit_log WHERE NOT EXISTS (SELECT 1 FROM seen_audit s WHERE s.id = audit_log.id);
UPDATE public.grn_rates SET unit_price = 15.00, updated_by = :'admin_profile'::uuid, updated_at = now() WHERE id = :'rate1'::uuid;
SELECT pg_temp.au748_assert(
  (SELECT count(*) FROM public.audit_log a
    WHERE NOT EXISTS (SELECT 1 FROM seen_audit s WHERE s.id = a.id)
      AND a.table_name = 'grn_rates' AND a.action = 'UPDATE'
      AND a.user_id = :'admin_auth'::uuid
      AND (a.old_data->>'unit_price')::numeric = 12.00
      AND (a.new_data->>'unit_price')::numeric = 15.00
      AND NOT (a.new_data ?| ARRAY['created_by', 'created_at'])) = 1,
  'S12: updating grn_rate must write 1 UPDATE row with old=12.00 and new=15.00 omitting created_by/created_at');

-- No-op save (same values, only updated_at changes) -> 0 extra rows
INSERT INTO seen_audit SELECT id FROM public.audit_log WHERE NOT EXISTS (SELECT 1 FROM seen_audit s WHERE s.id = audit_log.id);
UPDATE public.grn_rates SET unit_price = 15.00, updated_at = now() + interval '1 second' WHERE id = :'rate1'::uuid;
SELECT pg_temp.au748_assert(
  (SELECT count(*) FROM public.audit_log a
    WHERE NOT EXISTS (SELECT 1 FROM seen_audit s WHERE s.id = a.id)
      AND a.table_name = 'grn_rates') = 0,
  'S12: re-saving unchanged grn_rate must write 0 extra audit rows');

-- Delete rate1
DELETE FROM public.grn_rates WHERE id = :'rate1'::uuid;
SELECT pg_temp.au748_assert(
  (SELECT count(*) FROM public.audit_log a
    WHERE NOT EXISTS (SELECT 1 FROM seen_audit s WHERE s.id = a.id)
      AND a.table_name = 'grn_rates' AND a.action = 'DELETE'
      AND a.user_id = :'admin_auth'::uuid
      AND a.old_data->>'id' = :'rate1'
      AND (a.old_data->>'unit_price')::numeric = 15.00) = 1,
  'S12: deleting grn_rate must write 1 DELETE audit row with old_data');

-- ===== 3. S13: grn_images & dispatch_images (confirmed logged, pending ignored, cascade GRN delete logged) =====
INSERT INTO seen_audit SELECT id FROM public.audit_log WHERE NOT EXISTS (SELECT 1 FROM seen_audit s WHERE s.id = audit_log.id);
INSERT INTO public.grn_images(grn_id, image_type, storage_path, original_filename, file_size, mime_type, uploaded_by, status) VALUES
  (:'grn1'::uuid, 'header', 'headers/' || :'grn1' || '/confirmed1.jpg', 'gate_photo_1.jpg', 12345, 'image/jpeg', :'admin_profile'::uuid, 'confirmed'),
  (:'grn1'::uuid, 'header', 'headers/' || :'grn1' || '/confirmed2.jpg', 'gate_photo_2.jpg', 23456, 'image/jpeg', :'admin_profile'::uuid, 'confirmed'),
  (:'grn1'::uuid, 'header', 'headers/' || :'grn1' || '/pending1.jpg',   'unfinished.jpg',   11111, 'image/jpeg', :'admin_profile'::uuid, 'pending');

SELECT set_config('request.jwt.claims', :'admin_claims', true);
-- Delete pending -> 0 audit rows
DELETE FROM public.grn_images WHERE grn_id = :'grn1'::uuid AND status = 'pending';
SELECT pg_temp.au748_assert(
  (SELECT count(*) FROM public.audit_log a
    WHERE NOT EXISTS (SELECT 1 FROM seen_audit s WHERE s.id = a.id)
      AND a.table_name = 'grn_images') = 0,
  'S13: deleting pending grn_image must write NO audit row');

-- Delete confirmed1 directly -> 1 audit row with filename, grn_id, actor; omitted metadata columns absent
DELETE FROM public.grn_images WHERE grn_id = :'grn1'::uuid AND original_filename = 'gate_photo_1.jpg';
SELECT pg_temp.au748_assert(
  (SELECT count(*) FROM public.audit_log a
    WHERE NOT EXISTS (SELECT 1 FROM seen_audit s WHERE s.id = a.id)
      AND a.table_name = 'grn_images' AND a.action = 'DELETE'
      AND a.user_id = :'admin_auth'::uuid
      AND a.old_data->>'original_filename' = 'gate_photo_1.jpg'
      AND a.old_data->>'grn_id' = :'grn1'
      AND NOT (a.old_data ?| ARRAY['file_size', 'mime_type', 'display_order', 'updated_at', 'status', 'upload_token'])) = 1,
  'S13: deleting confirmed grn_image must log filename, grn_id, actor and omit heavy/upload metadata');

-- Dispatch photo confirmed vs pending
SET LOCAL ROLE authenticated;
SELECT public.create_dispatch_with_stock_check(
  jsonb_build_object('disp_no', 'AU748-D1', 'disp_date', '2026-05-02', 'customer_id', :'cust1', 'customer_name', 'AU748 Traders One',
    'supervisor_id', :'admin_profile', 'supervisor_name', 'AU748 Admin'),
  ARRAY[jsonb_build_object('gr_trl_id', :'grn1_item', 'disp_qty', 2)],
  0, 'au748-d1') AS d1_res \gset
RESET ROLE;
SELECT pg_temp.au748_assert(:'d1_res'::jsonb->>'success' = 'true', 'dispatch AU748-D1 failed: ' || :'d1_res');
SELECT id AS disp1 FROM public.dispatch WHERE disp_no = 'AU748-D1' \gset

INSERT INTO public.dispatch_images(dispatch_id, storage_path, original_filename, file_size, mime_type, uploaded_by, status) VALUES
  (:'disp1'::uuid, :'disp1' || '/disp_ok.jpg',   'truck_loaded.jpg', 33333, 'image/jpeg', :'admin_profile'::uuid, 'confirmed'),
  (:'disp1'::uuid, :'disp1' || '/disp_pend.jpg', 'truck_pend.jpg',   22222, 'image/jpeg', :'admin_profile'::uuid, 'pending');

INSERT INTO seen_audit SELECT id FROM public.audit_log WHERE NOT EXISTS (SELECT 1 FROM seen_audit s WHERE s.id = audit_log.id);
SELECT set_config('request.jwt.claims', :'admin_claims', true);
DELETE FROM public.dispatch_images WHERE dispatch_id = :'disp1'::uuid AND status = 'pending';
DELETE FROM public.dispatch_images WHERE dispatch_id = :'disp1'::uuid AND status = 'confirmed';
SELECT pg_temp.au748_assert(
  (SELECT count(*) FROM public.audit_log a
    WHERE NOT EXISTS (SELECT 1 FROM seen_audit s WHERE s.id = a.id)
      AND a.table_name = 'dispatch_images' AND a.action = 'DELETE'
      AND a.user_id = :'admin_auth'::uuid
      AND a.old_data->>'original_filename' = 'truck_loaded.jpg'
      AND a.old_data->>'dispatch_id' = :'disp1') = 1
  AND (SELECT count(*) FROM public.audit_log a
        WHERE NOT EXISTS (SELECT 1 FROM seen_audit s WHERE s.id = a.id)
          AND a.table_name = 'dispatch_images' AND a.old_data->>'original_filename' = 'truck_pend.jpg') = 0,
  'S13: dispatch_images must audit confirmed delete only, never pending');

-- Deleting a GRN with confirmed photo (using a clean GRN with no dispatch) logs the photo deletion too
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.save_grn(
  p_sender_name => 'AU748 Sender',
  p_supervisor_id => :'admin_profile'::uuid,
  p_supervisor_name => 'AU748 Admin',
  p_gr_no => 'AU748-G2',
  p_date => '2026-05-03T10:00:00Z'::timestamptz,
  p_customer_id => :'cust1'::uuid,
  p_customer_name => 'AU748 Traders One',
  p_pricing_mode => 'MONTHLY',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_id', 'item_name', 'AU748 Spice', 'packaging', 'Bag', 'qty', 5, 'weight', 25, 'rack', 'AR2')),
  p_idempotency_key => 'au748-g2') AS g2_res \gset
RESET ROLE;
SELECT pg_temp.au748_assert(:'g2_res'::jsonb->>'success' = 'true', 'save_grn AU748-G2 failed: ' || :'g2_res');
SELECT id AS grn2 FROM public.goodsreceived WHERE gr_no = 'AU748-G2' \gset
INSERT INTO public.grn_images(grn_id, image_type, storage_path, original_filename, file_size, mime_type, uploaded_by, status) VALUES
  (:'grn2'::uuid, 'header', 'headers/' || :'grn2' || '/cascade.jpg', 'gate_photo_cascade.jpg', 23456, 'image/jpeg', :'admin_profile'::uuid, 'confirmed');

INSERT INTO seen_audit SELECT id FROM public.audit_log WHERE NOT EXISTS (SELECT 1 FROM seen_audit s WHERE s.id = audit_log.id);
SELECT set_config('request.jwt.claims', :'admin_claims', true);
DELETE FROM public.goodsreceived_trl WHERE gr_id = :'grn2'::uuid;
DELETE FROM public.goodsreceived WHERE id = :'grn2'::uuid;
SELECT pg_temp.au748_assert(
  (SELECT count(*) FROM public.audit_log a
    WHERE NOT EXISTS (SELECT 1 FROM seen_audit s WHERE s.id = a.id)
      AND a.table_name = 'grn_images' AND a.action = 'DELETE'
      AND a.old_data->>'original_filename' = 'gate_photo_cascade.jpg'
      AND a.old_data->>'grn_id' = :'grn2') = 1,
  'S13: deleting a GRN with confirmed photos must audit the deleted photo');

-- ===== 4. S26: settings RPCs store auth.uid() (not user_profiles.id) =====
INSERT INTO seen_audit SELECT id FROM public.audit_log WHERE NOT EXISTS (SELECT 1 FROM seen_audit s WHERE s.id = audit_log.id);
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.set_gst_details('{"registered":true,"gstin":"24AAAAA7480A1Z5","address":"748 Demo Lane, Demo City","legal_name":"AU748 Cold Storage"}'::jsonb) AS gst_res \gset
SELECT public.set_accountant_ledgers('{"storage_taxable":"Rent 748","storage_exempt":"Exempt 748","labour":"Labour 748","cgst":"CGST","sgst":"SGST","igst":"IGST","discount":"Discount","round_off":"Round Off","receipt_cash":"Cash","receipt_upi":"Bank","receipt_bank_transfer":"Bank","receipt_cheque":"Bank","receipt_other":"Bank"}'::jsonb) AS led_res \gset
RESET ROLE;
SELECT warehouse_security.apply_facility_legal('{"legalName":"AU748 Cold Storage Legal","city":"Surat","state":"Gujarat"}'::jsonb, :'admin_profile'::uuid) AS leg_res \gset

SELECT pg_temp.au748_assert(:'gst_res'::jsonb->>'success' = 'true', 'set_gst_details failed: ' || :'gst_res');
SELECT pg_temp.au748_assert(:'led_res'::jsonb->>'success' = 'true', 'set_accountant_ledgers failed: ' || :'led_res');

SELECT pg_temp.au748_assert(
  (SELECT count(*) FROM public.audit_log a
    WHERE NOT EXISTS (SELECT 1 FROM seen_audit s WHERE s.id = a.id)
      AND a.table_name = 'facility_gst' AND a.user_id = :'admin_auth'::uuid) = 1,
  'S26: set_gst_details must store auth.uid() as audit_log.user_id on facility_gst');

SELECT pg_temp.au748_assert(
  (SELECT count(*) FROM public.audit_log a
    WHERE NOT EXISTS (SELECT 1 FROM seen_audit s WHERE s.id = a.id)
      AND a.table_name = 'accountant_export' AND a.user_id = :'admin_auth'::uuid) = 1,
  'S26: set_accountant_ledgers must store auth.uid() as audit_log.user_id');

SELECT pg_temp.au748_assert(
  (SELECT count(*) FROM public.audit_log a
    WHERE NOT EXISTS (SELECT 1 FROM seen_audit s WHERE s.id = a.id)
      AND a.table_name = 'facility_legal' AND a.user_id = :'admin_auth'::uuid) = 1,
  'S26: apply_facility_legal must store auth.uid() as audit_log.user_id');

-- ===== 5. Security: staff and customer roles cannot read public.audit_log =====
SELECT pg_temp.au748_assert(
  (pg_temp.au748_as_err(:'staff_claims'::jsonb, 'SELECT count(*) FROM public.audit_log')->>'state') = '42501',
  'staff role must be denied SELECT on public.audit_log');
SELECT pg_temp.au748_assert(
  (pg_temp.au748_as_err(:'cust_a_claims'::jsonb, 'SELECT count(*) FROM public.audit_log')->>'state') = '42501',
  'customer role must be denied SELECT on public.audit_log');

ROLLBACK;
