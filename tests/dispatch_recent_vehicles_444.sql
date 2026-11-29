-- WH-444, topic "dispatch recent vehicles": public.get_recent_vehicles(p_customer_id uuid) returns a customer's
-- last five different vehicle registrations from their own live dispatches, most recent first, normalized.
-- Labels:
--   V1 Last 5 different vehicles, most recent first (COALESCE(disp_date, created_at)), whitespace-collapsed uppercase,
--      deduplicated by normalized form taking latest timestamp, 6th oldest omitted
--   V2 Exclusions: soft-deleted dispatches, NULL registrations, whitespace-only registrations, other customers' dispatches
--   V3 Empty & NULL customer: empty -> {success:true, data:[]}; NULL -> {success:false, message:'Customer is required'}
--   V4 Roles & authz: admin, supervisor, staff, service_role succeed; assigned customer -> 42501 ('Staff access required');
--      inactive, soft-deleted, unauthenticated -> 42501
--   V5 Metadata, grants & partial index: STABLE, SECURITY DEFINER, supabase_admin, search_path, authorize_rpc,
--      PUBLIC/anon revoked, authenticated/service_role granted, idx_dispatch_customer_recent_vehicle exists
-- Fictional data; runs only in migrations.sh's disposable, network-disabled database; every row rolls back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.rv_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF NOT COALESCE(ok, false) THEN
    RAISE EXCEPTION 'dispatch recent vehicles 444: %', label;
  END IF;
END $$;

CREATE FUNCTION pg_temp.rv_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE challenge jsonb; login jsonb; claims jsonb;
BEGIN
  challenge := public.operator_prepare_otp(phone);
  PERFORM pg_temp.rv_assert(challenge->>'success' = 'true', 'challenge for ' || phone);
  PERFORM public.operator_finish_otp((challenge#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  login := public.operator_verify_otp(phone, challenge#>>'{data,otp_code}');
  PERFORM pg_temp.rv_assert(login#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', s.id)
    INTO claims
    FROM public.user_profiles p
    JOIN warehouse_security.refresh_sessions s ON s.user_id = p.auth_user_id
   WHERE p.mobile = warehouse_security.normalize_phone(phone)
   ORDER BY s.created_at DESC
   LIMIT 1;
  RETURN claims;
END $$;

CREATE FUNCTION pg_temp.rv_as(claims jsonb, statement text, target_role text DEFAULT 'authenticated') RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  PERFORM set_config('request.jwt.claims', claims::text, true);
  EXECUTE format('SET LOCAL ROLE %I', target_role);
  BEGIN
    EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN
    RESET ROLE;
    RETURN jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE);
  END;
  RESET ROLE;
  RETURN answer;
END $$;

INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'),
  ('demo_auth_enabled', 'false')
  ON CONFLICT (key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config
   SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
       msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST'
 WHERE id = (SELECT id FROM public.sms_config ORDER BY id DESC LIMIT 1);

SELECT warehouse_security.bootstrap_first_admin('9888886461', 'Recent Vehicles Admin') AS admin_user \gset
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
  (gen_random_uuid(), '919888886462', 'Recent Vehicles Supervisor', 'supervisor', true, 'approved'),
  (gen_random_uuid(), '919888886463', 'Recent Vehicles Staff', 'staff', true, 'approved'),
  (gen_random_uuid(), '919888886464', 'Recent Vehicles Customer', 'customer', true, 'approved'),
  (gen_random_uuid(), '919888886465', 'Recent Vehicles Inactive', 'staff', true, 'approved'),
  (gen_random_uuid(), '919888886466', 'Recent Vehicles Deleted', 'staff', true, 'approved');

SELECT id AS cust_profile FROM public.user_profiles WHERE mobile = '919888886464' \gset
SELECT pg_temp.rv_login('9888886461') AS admin_claims \gset
SELECT pg_temp.rv_login('919888886462') AS sup_claims \gset
SELECT pg_temp.rv_login('919888886463') AS staff_claims \gset
SELECT pg_temp.rv_login('919888886464') AS cust_claims \gset
SELECT pg_temp.rv_login('919888886465') AS inact_claims \gset
SELECT pg_temp.rv_login('919888886466') AS del_claims \gset

UPDATE public.user_profiles SET active = false WHERE mobile = '919888886465';
UPDATE public.user_profiles SET active = false, enrollment_status = 'disabled', deleted_at = now() WHERE mobile = '919888886466';

INSERT INTO public.customers(name, mobile, city) VALUES
  ('Rv444 Primary', '9888886471', 'Anand'),
  ('Rv444 Empty', '9888886472', 'Surat'),
  ('Rv444 Other', '9888886473', 'Rajkot');

SELECT id AS c_primary FROM public.customers WHERE name = 'Rv444 Primary' \gset
SELECT id AS c_empty FROM public.customers WHERE name = 'Rv444 Empty' \gset
SELECT id AS c_other FROM public.customers WHERE name = 'Rv444 Other' \gset

-- Assign customer account to c_primary to verify customer role is refused even for own customer.
INSERT INTO public.users_customers_new(user_profile_id, customer_id, active)
VALUES (:'cust_profile'::uuid, :'c_primary'::uuid, true);

-- Seed dispatches directly (triggers off so exact timestamps, NULL disp_date, deleted_at, and unnormalized whitespace stay intact).
SET LOCAL session_replication_role = replica;
INSERT INTO public.dispatch(disp_no, registration, disp_date, created_at, deleted_at, customer_id, customer_name) VALUES
  -- 6th oldest distinct vehicle -> must be omitted by LIMIT 5
  ('RV44401', 'gj01ab0001',     now() - interval '60 days', now() - interval '60 days', NULL,  :'c_primary'::uuid, 'Rv444 Primary'),
  -- 5th most recent
  ('RV44402', 'gj02 cd 0002',   now() - interval '50 days', now() - interval '50 days', NULL,  :'c_primary'::uuid, 'Rv444 Primary'),
  -- Older occurrence of GJ03 AB 03 (mixed case + leading/trailing spaces)
  ('RV44403', '  gj03 ab 03  ', now() - interval '40 days', now() - interval '40 days', NULL,  :'c_primary'::uuid, 'Rv444 Primary'),
  -- 4th most recent
  ('RV44404', 'mh04xy0004',     now() - interval '30 days', now() - interval '30 days', NULL,  :'c_primary'::uuid, 'Rv444 Primary'),
  -- 3rd most recent: disp_date IS NULL -> falls back to created_at (20d ago)
  ('RV44405', 'rj05pq0005',     NULL,                       now() - interval '20 days', NULL,  :'c_primary'::uuid, 'Rv444 Primary'),
  -- 2nd most recent: disp_date (10d ago) governs even though created_at is newer (1d ago)
  ('RV44406', 'dl06rs0006',     now() - interval '10 days', now() - interval '1 day',   NULL,  :'c_primary'::uuid, 'Rv444 Primary'),
  -- 1st most recent: same normalized vehicle as RV44403 (tab + extra spaces), latest disp_date (5d ago) wins even with older created_at
  ('RV44407', E' GJ03\t AB  03', now() - interval '5 days', now() - interval '45 days', NULL,  :'c_primary'::uuid, 'Rv444 Primary'),
  -- Exclusions (all newer than 5d ago, must never appear):
  ('RV44408', 'KA01ZZ9999',     now() - interval '1 minute', now() - interval '1 minute', now(), :'c_primary'::uuid, 'Rv444 Primary'),
  ('RV44409', NULL,             now() - interval '1 minute', now() - interval '1 minute', NULL,  :'c_primary'::uuid, 'Rv444 Primary'),
  ('RV44410', '   ',            now() - interval '1 minute', now() - interval '1 minute', NULL,  :'c_primary'::uuid, 'Rv444 Primary'),
  ('RV44411', E'\t \n',         now() - interval '1 minute', now() - interval '1 minute', NULL,  :'c_primary'::uuid, 'Rv444 Primary'),
  -- Another customer's dispatch (must never leak into c_primary)
  ('RV44412', 'tn09ot9999',     now() - interval '1 minute', now() - interval '1 minute', NULL,  :'c_other'::uuid,   'Rv444 Other');
SET LOCAL session_replication_role = origin;

-- ===== V1 & V2. Last 5 different normalized vehicles, most recent first, with exclusions =====
SELECT pg_temp.rv_as(:'staff_claims'::jsonb, format($$SELECT public.get_recent_vehicles(%L::uuid)$$, :'c_primary')) AS v1_staff \gset
SELECT pg_temp.rv_assert(
  :'v1_staff'::jsonb = '{"success":true,"data":["GJ03 AB 03","DL06RS0006","RJ05PQ0005","MH04XY0004","GJ02 CD 0002"]}'::jsonb,
  'V1/V2: staff gets exact 5 normalized recent distinct vehicles, excluding deleted/null/blank/other customer and 6th oldest: ' || :'v1_staff'
);

SELECT pg_temp.rv_as(:'staff_claims'::jsonb, format($$SELECT public.get_recent_vehicles(%L::uuid)$$, :'c_other')) AS v2_other \gset
SELECT pg_temp.rv_assert(
  :'v2_other'::jsonb = '{"success":true,"data":["TN09OT9999"]}'::jsonb,
  'V2: other customer gets only its own normalized registration: ' || :'v2_other'
);

-- ===== V3. Empty customer & NULL p_customer_id =====
SELECT pg_temp.rv_as(:'staff_claims'::jsonb, format($$SELECT public.get_recent_vehicles(%L::uuid)$$, :'c_empty')) AS v3_empty \gset
SELECT pg_temp.rv_assert(
  :'v3_empty'::jsonb = '{"success":true,"data":[]}'::jsonb,
  'V3: customer with no dispatches returns empty data array: ' || :'v3_empty'
);

SELECT pg_temp.rv_as(:'staff_claims'::jsonb, $$SELECT public.get_recent_vehicles(NULL::uuid)$$) AS v3_null \gset
SELECT pg_temp.rv_assert(
  :'v3_null'::jsonb = '{"success":false,"message":"Customer is required"}'::jsonb,
  'V3: NULL p_customer_id returns Customer is required: ' || :'v3_null'
);

-- ===== V4. Roles & authz =====
SELECT pg_temp.rv_as(:'admin_claims'::jsonb, format($$SELECT public.get_recent_vehicles(%L::uuid)$$, :'c_primary')) AS v4_adm \gset
SELECT pg_temp.rv_as(:'sup_claims'::jsonb, format($$SELECT public.get_recent_vehicles(%L::uuid)$$, :'c_primary')) AS v4_sup \gset
SELECT pg_temp.rv_as('{"role":"service_role"}'::jsonb, format($$SELECT public.get_recent_vehicles(%L::uuid)$$, :'c_primary'), 'service_role') AS v4_svc \gset
SELECT pg_temp.rv_assert(
  :'v4_adm'::jsonb = :'v1_staff'::jsonb
  AND :'v4_sup'::jsonb = :'v1_staff'::jsonb
  AND :'v4_svc'::jsonb = :'v1_staff'::jsonb,
  'V4: admin, supervisor, and service_role receive the same 5 vehicles as staff'
);

SELECT pg_temp.rv_as(:'cust_claims'::jsonb, format($$SELECT public.get_recent_vehicles(%L::uuid)$$, :'c_primary')) AS v4_cust \gset
SELECT pg_temp.rv_assert(
  :'v4_cust'::jsonb->>'state' = '42501'
  AND :'v4_cust'::jsonb->>'raised' = 'Staff access required',
  'V4: customer account (even assigned to customer) is refused with 42501 / Staff access required: ' || :'v4_cust'
);

SELECT pg_temp.rv_as(:'inact_claims'::jsonb, format($$SELECT public.get_recent_vehicles(%L::uuid)$$, :'c_primary')) AS v4_inact \gset
SELECT pg_temp.rv_as(:'del_claims'::jsonb, format($$SELECT public.get_recent_vehicles(%L::uuid)$$, :'c_primary')) AS v4_del \gset
SELECT pg_temp.rv_as('{"role":"authenticated"}'::jsonb, format($$SELECT public.get_recent_vehicles(%L::uuid)$$, :'c_primary')) AS v4_no_sub \gset
SELECT pg_temp.rv_assert(
  :'v4_inact'::jsonb->>'state' = '42501'
  AND :'v4_del'::jsonb->>'state' = '42501'
  AND :'v4_no_sub'::jsonb->>'state' = '42501',
  'V4: inactive, soft-deleted, and unauthenticated callers are refused with 42501'
);

-- ===== V5. Metadata, grants & partial index =====
SELECT pg_temp.rv_assert(
  to_regprocedure('public.get_recent_vehicles(uuid)') IS NOT NULL
  AND (SELECT count(*) = 1
          AND bool_and(
            p.provolatile = 's'
            AND p.prorettype = 'jsonb'::regtype
            AND p.prosecdef
            AND pg_get_userbyid(p.proowner) = 'supabase_admin'
            AND p.proconfig @> ARRAY['search_path=pg_catalog, public, pg_temp']
            AND pg_get_functiondef(p.oid) ~ 'PERFORM\s+warehouse_security\.authorize_rpc\(\s*''get_recent_vehicles''\s*,'
          )
       FROM pg_proc p
       WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'get_recent_vehicles'),
  'V5: get_recent_vehicles(uuid) metadata (single overload, STABLE, jsonb, SECURITY DEFINER, supabase_admin, search_path, authorize_rpc)'
);

SELECT pg_temp.rv_assert(
  NOT has_function_privilege('public', 'public.get_recent_vehicles(uuid)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.get_recent_vehicles(uuid)', 'EXECUTE')
  AND has_function_privilege('authenticated', 'public.get_recent_vehicles(uuid)', 'EXECUTE')
  AND has_function_privilege('service_role', 'public.get_recent_vehicles(uuid)', 'EXECUTE'),
  'V5: EXECUTE granted only to authenticated and service_role, never PUBLIC or anon'
);

SELECT pg_temp.rv_assert(
  EXISTS (
    SELECT 1 FROM pg_indexes
     WHERE schemaname = 'public'
       AND tablename = 'dispatch'
       AND indexname = 'idx_dispatch_customer_recent_vehicle'
       AND indexdef LIKE '%deleted_at IS NULL%'
       AND indexdef LIKE '%registration IS NOT NULL%'
  ),
  'V5: partial index idx_dispatch_customer_recent_vehicle exists on public.dispatch'
);

\echo 'WH-444 dispatch recent vehicles (V1 to V5) checks passed.'
ROLLBACK;
