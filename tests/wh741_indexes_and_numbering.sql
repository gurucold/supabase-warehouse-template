-- WH-741 (migration 303 + 1a50faa): indexes for everyday reads, uuid_or_null, dispatch numbering suggestion, submission result, and recent reads.
--   1. Index inventory: idx_sensor_readings_device_time KEPT; all 6 new indexes EXIST; all 9 dropped needless indexes ABSENT;
--      replacement unique constraints (dispatch_trl_gr_trl_id_disp_id_key, one_cart_per_customer, user_profiles_auth_user_id_key) KEPT.
--   2. warehouse_security.uuid_or_null: valid lowercase UUID -> uuid; garbage / empty / uppercase / NULL -> NULL (never throws).
--   3. Dispatch document_number_suggestion across free, sequence (with gaps, deleted, imported, digit-ending prefix), year, and letters rules.
--   4. get_submission_result: exact saved answer returned; non-UUID id in stored response and unknown keys return found=false cleanly (never throws).
--   5. get_recent_dispatched_orders & get_operations_dashboard return accurate top-10 newest active rows (deleted rows excluded).
-- Fictional data. Runs only in migrations.sh's disposable database with free GRN/dispatch numbering. Rolled back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.ix741_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF NOT COALESCE(ok, false) THEN
    RAISE EXCEPTION 'wh741_indexes_and_numbering: %', label;
  END IF;
END $$;

CREATE FUNCTION pg_temp.ix741_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.ix741_assert(c->>'success' = 'true', 'challenge prepared for ' || phone || ': ' || COALESCE(c::text, 'NULL'));
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.ix741_assert(l#>>'{data,action}' = 'login', 'login for ' || phone || ': ' || COALESCE(l::text, 'NULL'));
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p
    JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
   WHERE p.mobile = warehouse_security.normalize_phone(phone)
   ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
END $$;

-- ===== 1. Index inventory (pg_indexes) & preserved unique constraints =====
SELECT pg_temp.ix741_assert(
  EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname = 'public' AND indexname = 'idx_sensor_readings_device_time'),
  'idx_sensor_readings_device_time MUST STILL EXIST (used by sensor alerts)');

SELECT pg_temp.ix741_assert(
  (SELECT count(*) FROM pg_indexes
    WHERE (schemaname, indexname) IN (
      ('public', 'idx_dispatch_disp_no_series'),
      ('public', 'idx_goodsreceived_created_active'),
      ('public', 'idx_dispatch_created_active'),
      ('public', 'idx_dispatch_of_order_created'),
      ('warehouse_security', 'consumed_refresh_tokens_session'),
      ('public', 'held_item_photos_path')
    )) = 6,
  'all 6 new indexes must exist; found: ' || COALESCE((
    SELECT string_agg(schemaname || '.' || indexname, ', ' ORDER BY schemaname, indexname)
      FROM pg_indexes
     WHERE (schemaname, indexname) IN (
       ('public', 'idx_dispatch_disp_no_series'),
       ('public', 'idx_goodsreceived_created_active'),
       ('public', 'idx_dispatch_created_active'),
       ('public', 'idx_dispatch_of_order_created'),
       ('warehouse_security', 'consumed_refresh_tokens_session'),
       ('public', 'held_item_photos_path'))), 'none'));

SELECT pg_temp.ix741_assert(
  NOT EXISTS (SELECT 1 FROM pg_indexes
               WHERE schemaname = 'public'
                 AND indexname = ANY (ARRAY[
                   'idx_dispatch_source_order_id',
                   'idx_dispatch_disp_no_num',
                   'idx_dispatch_trl_source_type',
                   'unique_dispatch_grn_item',
                   'idx_order_items_sort_order',
                   'idx_orders_customer_id',
                   'idx_user_profiles_auth_uid_role',
                   'idx_user_profiles_rls_check',
                   'idx_user_profiles_rls_composite'
                 ])),
  'all 9 dropped needless indexes must be absent; still present: ' || COALESCE((
    SELECT string_agg(indexname, ', ' ORDER BY indexname)
      FROM pg_indexes
     WHERE schemaname = 'public'
       AND indexname = ANY (ARRAY[
         'idx_dispatch_source_order_id',
         'idx_dispatch_disp_no_num',
         'idx_dispatch_trl_source_type',
         'unique_dispatch_grn_item',
         'idx_order_items_sort_order',
         'idx_orders_customer_id',
         'idx_user_profiles_auth_uid_role',
         'idx_user_profiles_rls_check',
         'idx_user_profiles_rls_composite'])), 'none'));

SELECT pg_temp.ix741_assert(
  EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname = 'public' AND indexname = 'dispatch_trl_gr_trl_id_disp_id_key')
  AND EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname = 'public' AND indexname = 'one_cart_per_customer')
  AND EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname = 'public' AND indexname = 'user_profiles_auth_user_id_key'),
  'replacement unique constraints/indexes must remain intact');

-- ===== 2. warehouse_security.uuid_or_null =====
SELECT pg_temp.ix741_assert(
  warehouse_security.uuid_or_null('12345678-1234-4234-8234-1234567890ab') = '12345678-1234-4234-8234-1234567890ab'::uuid,
  'uuid_or_null valid lowercase UUID');
SELECT pg_temp.ix741_assert(
  warehouse_security.uuid_or_null('not-a-uuid') IS NULL
  AND warehouse_security.uuid_or_null('') IS NULL
  AND warehouse_security.uuid_or_null('   ') IS NULL
  AND warehouse_security.uuid_or_null(NULL) IS NULL
  AND warehouse_security.uuid_or_null('12345678-1234-4234-8234-1234567890AB') IS NULL
  AND warehouse_security.uuid_or_null('123456781234423482341234567890ab') IS NULL,
  'uuid_or_null must return NULL for garbage, empty, uppercase, compact, or NULL without throwing');

-- ===== Fixture auth & master data =====
INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'), ('demo_auth_enabled', 'false')
  ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
  msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST';

SELECT warehouse_security.bootstrap_first_admin('9874100001', 'IX741 Admin') AS admin_auth \gset
SELECT id AS admin_profile FROM public.user_profiles WHERE auth_user_id = :'admin_auth'::uuid \gset
SELECT pg_temp.ix741_login('9874100001') AS admin_claims \gset

INSERT INTO public.customers(name, mobile) VALUES ('IX741 Customer', '9874100011') RETURNING id AS cust_id \gset
INSERT INTO public.items(name, packaging) VALUES ('IX741 Item', 'Bag') RETURNING id AS item_id \gset
INSERT INTO warehouse_security.import_batches(applied_at) VALUES (now()) RETURNING id AS batch_id \gset

-- ===== 3. Dispatch document_number_suggestion across rules (free, sequence, year, letters) =====
-- free rule
SELECT warehouse_security.apply_document_numbering('dispatch', '{"scheme":"free"}'::jsonb, NULL) AS _ \gset
SELECT pg_temp.ix741_assert(
  warehouse_security.document_number_suggestion('dispatch', '2026-05-01'::date)->>'number' IS NULL
  AND warehouse_security.document_number_suggestion('dispatch', '2026-05-01'::date)->>'scheme' = 'free',
  'free dispatch rule suggests no number: ' || warehouse_security.document_number_suggestion('dispatch', '2026-05-01'::date)::text);

-- sequence rule (prefix 'DQ', width 4, start 1) with gap, deleted dispatch, and imported dispatch
SELECT warehouse_security.apply_document_numbering('dispatch', '{"scheme":"sequence","prefix":"DQ","width":4,"start":1}'::jsonb, NULL) AS _ \gset
SELECT pg_temp.ix741_assert(
  warehouse_security.document_number_suggestion('dispatch', '2026-05-01'::date)->>'number' = 'DQ0001',
  'empty sequence dispatch starts at DQ0001: ' || warehouse_security.document_number_suggestion('dispatch', '2026-05-01'::date)::text);
INSERT INTO public.dispatch(disp_no, customer_id) VALUES ('DQ0001', :'cust_id'::uuid);
INSERT INTO public.dispatch(disp_no, customer_id, deleted_at) VALUES ('DQ0004', :'cust_id'::uuid, now());
SET LOCAL session_replication_role = replica;
INSERT INTO public.dispatch(disp_no, customer_id, disp_date, import_batch_id) VALUES ('DQ0006', :'cust_id'::uuid, '2025-06-01'::date, :'batch_id'::uuid);
SET LOCAL session_replication_role = origin;
-- Gaps (2, 3, 5) ignored; deleted (4) and imported (6) counted -> next is DQ0007
SELECT pg_temp.ix741_assert(
  warehouse_security.document_number_suggestion('dispatch', '2026-05-01'::date)->>'number' = 'DQ0007',
  'sequence rule counts deleted & imported and skips gaps -> DQ0007: ' || warehouse_security.document_number_suggestion('dispatch', '2026-05-01'::date)::text);

-- sequence rule with digit-ending prefix (uses fallback path in WH-741)
SELECT warehouse_security.apply_document_numbering('dispatch', '{"scheme":"sequence","prefix":"D2","width":3,"start":1}'::jsonb, NULL) AS _ \gset
INSERT INTO public.dispatch(disp_no, customer_id) VALUES ('D2009', :'cust_id'::uuid), ('D2012', :'cust_id'::uuid);
SELECT pg_temp.ix741_assert(
  warehouse_security.document_number_suggestion('dispatch', '2026-05-01'::date)->>'number' = 'D2013',
  'digit-ending prefix fallback -> D2013: ' || warehouse_security.document_number_suggestion('dispatch', '2026-05-01'::date)::text);

-- year rule (prefix 'Y/', width 3, start 1)
SELECT warehouse_security.apply_document_numbering('dispatch', '{"scheme":"year","prefix":"Y/","width":3,"start":1}'::jsonb, NULL) AS _ \gset
SELECT pg_temp.ix741_assert(
  warehouse_security.document_number_suggestion('dispatch', '2026-05-01'::date)->>'number' = 'Y/26-27/001',
  'year rule empty FY 2026-27 -> Y/26-27/001: ' || warehouse_security.document_number_suggestion('dispatch', '2026-05-01'::date)::text);
INSERT INTO public.dispatch(disp_no, customer_id) VALUES ('Y/26-27/005', :'cust_id'::uuid);
SELECT pg_temp.ix741_assert(
  warehouse_security.document_number_suggestion('dispatch', '2026-05-01'::date)->>'number' = 'Y/26-27/006',
  'year rule after Y/26-27/005 -> Y/26-27/006: ' || warehouse_security.document_number_suggestion('dispatch', '2026-05-01'::date)::text);

-- letters rule (uses new idx_dispatch_disp_no_series)
SET LOCAL session_replication_role = replica;
DELETE FROM public.dispatch WHERE customer_id = :'cust_id'::uuid;
SET LOCAL session_replication_role = origin;
SELECT warehouse_security.apply_document_numbering('dispatch', '{"scheme":"letters","first_letter":"A","width":4,"per_letter":1000}'::jsonb, NULL) AS _ \gset
INSERT INTO public.dispatch(disp_no, customer_id) VALUES ('A0999', :'cust_id'::uuid), ('A1000', :'cust_id'::uuid);
SELECT pg_temp.ix741_assert(
  warehouse_security.document_number_suggestion('dispatch', '2026-05-01'::date)->>'number' = 'B0001',
  'letters rule rollover A1000 -> B0001: ' || warehouse_security.document_number_suggestion('dispatch', '2026-05-01'::date)::text);
INSERT INTO public.dispatch(disp_no, customer_id, deleted_at) VALUES ('B0004', :'cust_id'::uuid, now());
SELECT pg_temp.ix741_assert(
  warehouse_security.document_number_suggestion('dispatch', '2026-05-01'::date)->>'number' = 'B0005',
  'letters rule counts deleted B0004 -> B0005: ' || warehouse_security.document_number_suggestion('dispatch', '2026-05-01'::date)::text);

-- Restore free rule for the fixture writes below
SELECT warehouse_security.apply_document_numbering('dispatch', '{"scheme":"free"}'::jsonb, NULL) AS _ \gset

-- ===== 4. get_submission_result (exact saved answer, non-UUID & unknown key safe) =====
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.save_grn(
  p_sender_name => 'IX741 Sender',
  p_supervisor_id => :'admin_profile'::uuid,
  p_supervisor_name => 'IX741 Admin',
  p_gr_no => 'IX741-G1',
  p_date => '2026-05-01T10:00:00Z'::timestamptz,
  p_customer_id => :'cust_id'::uuid,
  p_customer_name => 'IX741 Customer',
  p_pricing_mode => 'MONTHLY',
  p_items => jsonb_build_array(
    jsonb_build_object('item_id', :'item_id', 'item_name', 'IX741 Item', 'packaging', 'Bag', 'qty', 50, 'weight', 20, 'rack', 'IXR1')),
  p_idempotency_key => 'ix741-grn-key-1') AS saved_grn \gset
SELECT public.get_submission_result('ix741-grn-key-1') AS sub_found \gset
SELECT public.get_submission_result('ix741-unknown-key-999') AS sub_miss \gset
RESET ROLE;

SELECT pg_temp.ix741_assert(
  :'saved_grn'::jsonb->>'success' = 'true'
  AND (:'sub_found'::jsonb->>'found')::boolean = true
  AND :'sub_found'::jsonb->'response' = :'saved_grn'::jsonb,
  'get_submission_result must return exact saved response: ' || :'sub_found');

SELECT pg_temp.ix741_assert(
  (:'sub_miss'::jsonb->>'found')::boolean = false,
  'get_submission_result unknown key must return found=false: ' || :'sub_miss');

-- Non-UUID stored id in idempotency_keys.response must return found=false cleanly (never throw 22P02)
INSERT INTO public.idempotency_keys(idempotency_key, rpc_function, created_by, response, expires_at)
VALUES ('ix741-bad-uuid-key', 'create_dispatch_with_stock_check', :'admin_profile'::uuid,
        '{"success":true,"dispatch_id":"not-a-valid-uuid"}'::jsonb, now() + interval '1 day');
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_submission_result('ix741-bad-uuid-key') AS sub_bad_uuid \gset
RESET ROLE;
SELECT pg_temp.ix741_assert(
  (:'sub_bad_uuid'::jsonb->>'found')::boolean = false,
  'get_submission_result with non-UUID stored id must return found=false cleanly: ' || :'sub_bad_uuid');

-- ===== 5. get_recent_dispatched_orders & get_operations_dashboard (top-10 newest active) =====
INSERT INTO public.orders(customer_id, customer_name, order_no, status, priority, order_date, requested_dispatch_date, created_by)
VALUES (:'cust_id'::uuid, 'IX741 Customer', 'ORD-IX741', 'OPEN', 'normal', now(), now() + interval '1 day', :'admin_profile'::uuid)
RETURNING id AS ord_id \gset

-- Seed 12 active order-linked dispatches with distinct created_at + 1 newer deleted dispatch
SET LOCAL session_replication_role = replica;
INSERT INTO public.dispatch(disp_no, disp_date, customer_id, customer_name, source_order_id, source_order_no, created_at)
SELECT 'IXORD-' || lpad(i::text, 2, '0'), '2026-05-05'::timestamptz, :'cust_id'::uuid, 'IX741 Customer',
       :'ord_id'::uuid, 'ORD-IX741', '2026-05-05T10:00:00Z'::timestamptz + make_interval(mins => i)
  FROM generate_series(1, 12) AS g(i);
INSERT INTO public.dispatch(disp_no, disp_date, customer_id, customer_name, source_order_id, source_order_no, created_at, deleted_at)
VALUES ('IXORD-DEL', '2026-05-05'::timestamptz, :'cust_id'::uuid, 'IX741 Customer',
        :'ord_id'::uuid, 'ORD-IX741', '2026-05-05T12:00:00Z'::timestamptz, now());

-- Seed 12 active GRNs with distinct created_at (newest: IXGRN-12)
INSERT INTO public.goodsreceived(gr_no, date, customer_id, customer_name, created_at)
SELECT 'IXGRN-' || lpad(i::text, 2, '0'), '2026-05-05'::timestamptz, :'cust_id'::uuid, 'IX741 Customer',
       '2026-05-05T10:00:00Z'::timestamptz + make_interval(mins => i)
  FROM generate_series(1, 12) AS g(i);
INSERT INTO public.goodsreceived(gr_no, date, customer_id, customer_name, created_at, deleted_at)
VALUES ('IXGRN-DEL', '2026-05-05'::timestamptz, :'cust_id'::uuid, 'IX741 Customer',
        '2026-05-05T12:00:00Z'::timestamptz, now());
SET LOCAL session_replication_role = origin;

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_recent_dispatched_orders(10, 0) AS recent_ord \gset
SELECT public.get_operations_dashboard('2026-05-01'::date, '2026-05-31'::date) AS ops_dash \gset
RESET ROLE;

SELECT pg_temp.ix741_assert(
  :'recent_ord'::jsonb->>'success' = 'true'
  AND jsonb_array_length(:'recent_ord'::jsonb#>'{data,dispatches}') = 10
  AND :'recent_ord'::jsonb#>>'{data,dispatches,0,disp_no}' = 'IXORD-12'
  AND :'recent_ord'::jsonb#>>'{data,dispatches,9,disp_no}' = 'IXORD-03'
  AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(:'recent_ord'::jsonb#>'{data,dispatches}') d WHERE d->>'disp_no' = 'IXORD-DEL'),
  'get_recent_dispatched_orders top-10 newest active mismatch: ' || left(:'recent_ord', 600));

SELECT pg_temp.ix741_assert(
  (SELECT count(*) FROM jsonb_array_elements(:'ops_dash'::jsonb->'recent_activity') a WHERE a->>'type' = 'grn') = 10
  AND (SELECT count(*) FROM jsonb_array_elements(:'ops_dash'::jsonb->'recent_activity') a WHERE a->>'type' = 'dispatch') = 10
  AND EXISTS (SELECT 1 FROM jsonb_array_elements(:'ops_dash'::jsonb->'recent_activity') a WHERE a->>'type' = 'grn' AND a->>'ref' = 'IXGRN-12')
  AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(:'ops_dash'::jsonb->'recent_activity') a WHERE a->>'ref' IN ('IXGRN-DEL', 'IXORD-DEL')),
  'get_operations_dashboard recent_activity top-10 active mismatch: ' || left(:'ops_dash', 600));

ROLLBACK;
