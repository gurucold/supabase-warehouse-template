-- Migration 277 (WH-595 rework 1): slim read-only facility admin contact.
--  1. Clean removal & privacy: no 'facility_contact' key in system_settings, no 'set_facility_contact' function,
--     get_public_config never returns a 'contact' key or any admin name/phone, warehouse_security.facility_admin_contact()
--     is revoked from PUBLIC/anon/authenticated/service_role, and public.get_facility_admin_contact() is service_role-only.
--  2. Selection & fallback: prefers oldest active, approved, non-deleted, non-service admin; prefers name over display_name;
--     skips is_service_account, inactive, non-approved, deleted_at IS NOT NULL, and malformed mobile; falls back to oldest
--     eligible supervisor (never staff or customer); returns {"name":"","phone":""} when none exists.
--  3. OTP-verified operator_enrollment_status(p_token): returns data.contact for pending/rejected/disabled, omits contact for
--     approved, refuses invalid/expired tokens without contact, and preserves migration 154's auth_mode <> 'operator' guard.
-- Fictional data; runs after all migrations in migrations.sh's disposable, network-disabled database; rolls back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.fac_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'facility admin contact: %', label; END IF; END $$;

CREATE FUNCTION pg_temp.fac_call(statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer text;
BEGIN
  BEGIN EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN RETURN jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE); END;
  RETURN jsonb_build_object('answer', answer);
END $$;

INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'),
  ('demo_auth_enabled', 'false')
ON CONFLICT (key) DO UPDATE SET value = excluded.value;

-- Control fixture user_profiles deterministically inside the rolled-back transaction without breaking any FK references.
UPDATE public.user_profiles SET active = false;

-- ===== 1. Clean removal & privacy =====
SELECT pg_temp.fac_assert(
  NOT EXISTS (SELECT 1 FROM public.system_settings WHERE key = 'facility_contact'),
  'system_settings has no facility_contact row');
SELECT pg_temp.fac_assert(
  NOT EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'set_facility_contact'),
  'pg_proc has no set_facility_contact function');

SELECT pg_temp.fac_assert((
  SELECT count(*) = 1 AND bool_and(p.prosecdef AND p.provolatile = 's' AND p.proconfig::text LIKE '%search_path=%')
  FROM pg_proc p
  WHERE p.pronamespace = 'warehouse_security'::regnamespace AND p.proname = 'facility_admin_contact'
), 'warehouse_security.facility_admin_contact() exists, is SECURITY DEFINER STABLE with search_path');

SELECT pg_temp.fac_assert(
  NOT has_function_privilege('anon', 'warehouse_security.facility_admin_contact()', 'EXECUTE')
  AND NOT has_function_privilege('authenticated', 'warehouse_security.facility_admin_contact()', 'EXECUTE')
  AND NOT has_function_privilege('service_role', 'warehouse_security.facility_admin_contact()', 'EXECUTE')
  AND (SELECT NOT EXISTS (SELECT 1 FROM aclexplode(proacl) a WHERE a.grantee = 0)
       FROM pg_proc WHERE oid = 'warehouse_security.facility_admin_contact()'::regprocedure),
  'warehouse_security.facility_admin_contact() is revoked from PUBLIC, anon, authenticated, and service_role');

SELECT pg_temp.fac_assert((
  SELECT count(*) = 1 AND bool_and(p.prosecdef AND p.provolatile = 's' AND p.proconfig::text LIKE '%search_path=%')
  FROM pg_proc p
  WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'get_facility_admin_contact'
), 'public.get_facility_admin_contact() exists, is SECURITY DEFINER STABLE with search_path');

SELECT pg_temp.fac_assert(
  has_function_privilege('service_role', 'public.get_facility_admin_contact()', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.get_facility_admin_contact()', 'EXECUTE')
  AND NOT has_function_privilege('authenticated', 'public.get_facility_admin_contact()', 'EXECUTE')
  AND (SELECT NOT EXISTS (SELECT 1 FROM aclexplode(proacl) a WHERE a.grantee = 0)
       FROM pg_proc WHERE oid = 'public.get_facility_admin_contact()'::regprocedure),
  'public.get_facility_admin_contact() is executable by service_role only');

SELECT pg_temp.fac_assert(
  has_function_privilege('service_role', 'public.operator_enrollment_status(text)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.operator_enrollment_status(text)', 'EXECUTE')
  AND NOT has_function_privilege('authenticated', 'public.operator_enrollment_status(text)', 'EXECUTE')
  AND (SELECT NOT EXISTS (SELECT 1 FROM aclexplode(proacl) a WHERE a.grantee = 0)
       FROM pg_proc WHERE oid = 'public.operator_enrollment_status(text)'::regprocedure),
  'public.operator_enrollment_status(text) remains executable by service_role only');

-- Direct SQL call refusal checks (42501) for anon, authenticated, and service_role where revoked.
SET LOCAL ROLE anon;
SELECT pg_temp.fac_assert(
  pg_temp.fac_call('SELECT public.get_facility_admin_contact()::text')->>'state' = '42501',
  'anon is refused public.get_facility_admin_contact() with 42501');
SELECT pg_temp.fac_assert(
  pg_temp.fac_call('SELECT warehouse_security.facility_admin_contact()::text')->>'state' = '42501',
  'anon is refused warehouse_security.facility_admin_contact() with 42501');
RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT pg_temp.fac_assert(
  pg_temp.fac_call('SELECT public.get_facility_admin_contact()::text')->>'state' = '42501',
  'authenticated is refused public.get_facility_admin_contact() with 42501');
SELECT pg_temp.fac_assert(
  pg_temp.fac_call('SELECT warehouse_security.facility_admin_contact()::text')->>'state' = '42501',
  'authenticated is refused warehouse_security.facility_admin_contact() with 42501');
RESET ROLE;

SET LOCAL ROLE service_role;
SELECT pg_temp.fac_assert(
  pg_temp.fac_call('SELECT warehouse_security.facility_admin_contact()::text')->>'state' = '42501',
  'service_role is refused direct warehouse_security.facility_admin_contact() with 42501');
RESET ROLE;

-- Public config privacy check: even with an active approved admin present, anon get_public_config returns no contact/phone/name.
INSERT INTO public.user_profiles(auth_user_id, mobile, name, display_name, role, active, enrollment_status, is_service_account, created_at)
VALUES (gen_random_uuid(), '919876500001', 'Private Admin Name', 'Private Disp', 'admin', true, 'approved', false, now() - interval '1 day');
INSERT INTO public.api_configurations(environment, app_version, maintenance_mode, is_active)
VALUES ('fac_test', '9.8.7', false, true)
ON CONFLICT DO NOTHING;

SET LOCAL ROLE anon;
SELECT public.get_public_config('fac_test')::jsonb AS pub_cfg \gset
RESET ROLE;
SELECT pg_temp.fac_assert(
  :'pub_cfg'::jsonb IS NOT NULL
  AND NOT (:'pub_cfg'::jsonb ? 'contact')
  AND :'pub_cfg'::text NOT LIKE '%Private Admin Name%'
  AND :'pub_cfg'::text NOT LIKE '%9876500001%',
  'anon get_public_config(fac_test) returns no contact key and no admin name or phone: ' || :'pub_cfg');

-- ===== 2. First-admin & fallback selection =====
UPDATE public.user_profiles SET active = false;

-- 2a. Service account admin (older) is skipped; picks oldest eligible human admin; prefers name over legacy display_name.
INSERT INTO public.user_profiles(auth_user_id, mobile, name, display_name, role, active, enrollment_status, is_service_account, created_at) VALUES
  (gen_random_uuid(), '919876500010', 'Import Service', 'Import Service', 'admin', true, 'approved', true, now() - interval '30 days'),
  (gen_random_uuid(), '919876543210', 'Abhinav Guru', 'User_2919', 'admin', true, 'approved', false, now() - interval '10 days'),
  (gen_random_uuid(), '919876500012', 'Newer Admin', 'Newer Disp', 'admin', true, 'approved', false, now() - interval '5 days'),
  (gen_random_uuid(), '919876500013', 'Older Supervisor', 'Old Sup', 'supervisor', true, 'approved', false, now() - interval '20 days');

SET LOCAL ROLE service_role;
SELECT public.get_facility_admin_contact() AS c_primary \gset
RESET ROLE;
SELECT pg_temp.fac_assert(
  :'c_primary'::jsonb = '{"name":"Abhinav Guru","phone":"+919876543210"}'::jsonb,
  'skips older service account admin, picks oldest eligible admin, prefers name over display_name: ' || :'c_primary');

-- 2b. Blank/whitespace name falls back to btrim(display_name); both blank resolves name = '' with valid phone.
-- Legacy pre-315 rows: WH-764 migration 315's check_changed_name trigger blocks setting blank/null names via normal UPDATE.
SET LOCAL session_replication_role = replica;
UPDATE public.user_profiles SET name = '   ', display_name = '  Fallback Name  ' WHERE mobile = '919876543210';
SET LOCAL session_replication_role = origin;
SET LOCAL ROLE service_role;
SELECT public.get_facility_admin_contact() AS c_disp \gset
RESET ROLE;
SELECT pg_temp.fac_assert(
  :'c_disp'::jsonb = '{"name":"Fallback Name","phone":"+919876543210"}'::jsonb,
  'blank/whitespace name falls back to trimmed display_name: ' || :'c_disp');

SET LOCAL session_replication_role = replica;
UPDATE public.user_profiles SET name = NULL, display_name = '   ' WHERE mobile = '919876543210';
SET LOCAL session_replication_role = origin;
SET LOCAL ROLE service_role;
SELECT public.get_facility_admin_contact() AS c_blank \gset
RESET ROLE;
SELECT pg_temp.fac_assert(
  :'c_blank'::jsonb = '{"name":"","phone":"+919876543210"}'::jsonb,
  'both name and display_name blank resolves empty name with valid phone: ' || :'c_blank');

-- 2c. Inactive, pending, rejected, disabled, soft-deleted (DEL... or valid mobile with deleted_at), and malformed mobile admins are skipped -> picks next oldest eligible admin.
UPDATE public.user_profiles SET active = false WHERE mobile = '919876543210';
INSERT INTO public.user_profiles(auth_user_id, mobile, name, display_name, role, active, enrollment_status, is_service_account, deleted_at, created_at) VALUES
  (gen_random_uuid(), '919876500021', 'Inactive Admin', 'Inactive', 'admin', false, 'approved', false, NULL, now() - interval '25 days'),
  (gen_random_uuid(), '919876500022', 'Pending Admin', 'Pending', 'admin', true, 'pending', false, NULL, now() - interval '25 days'),
  (gen_random_uuid(), '919876500023', 'Rejected Admin', 'Rejected', 'admin', true, 'rejected', false, NULL, now() - interval '25 days'),
  (gen_random_uuid(), '919876500024', 'Disabled Admin', 'Disabled', 'admin', true, 'disabled', false, NULL, now() - interval '25 days'),
  (gen_random_uuid(), 'DEL0123456789ab', 'Deleted Del Admin', 'Deleted', 'admin', true, 'approved', false, now() - interval '1 day', now() - interval '25 days'),
  (gen_random_uuid(), '919876500025', 'Deleted Flag Admin', 'Deleted2', 'admin', true, 'approved', false, now() - interval '1 day', now() - interval '25 days'),
  (gen_random_uuid(), '12345', 'Short Mobile Admin', 'Short', 'admin', true, 'approved', false, NULL, now() - interval '25 days'),
  (gen_random_uuid(), '929876500026', 'Non91 Mobile Admin', 'Non91', 'admin', true, 'approved', false, NULL, now() - interval '25 days');

SET LOCAL ROLE service_role;
SELECT public.get_facility_admin_contact() AS c_next_admin \gset
RESET ROLE;
SELECT pg_temp.fac_assert(
  :'c_next_admin'::jsonb = '{"name":"Newer Admin","phone":"+919876500012"}'::jsonb,
  'skips inactive, pending, rejected, disabled, soft-deleted, and malformed mobile admins: ' || :'c_next_admin');

-- 2d. When no eligible admin exists, falls back to oldest eligible supervisor (never staff or customer, skips service-account supervisor).
UPDATE public.user_profiles SET active = false WHERE mobile = '919876500012';
INSERT INTO public.user_profiles(auth_user_id, mobile, name, display_name, role, active, enrollment_status, is_service_account, created_at) VALUES
  (gen_random_uuid(), '919876500031', 'Older Staff', 'Staff', 'staff', true, 'approved', false, now() - interval '40 days'),
  (gen_random_uuid(), '919876500032', 'Older Customer', 'Customer', 'customer', true, 'approved', false, now() - interval '35 days'),
  (gen_random_uuid(), '919876500033', 'Service Supervisor', 'Svc Sup', 'supervisor', true, 'approved', true, now() - interval '30 days'),
  (gen_random_uuid(), '919876500014', 'Newer Supervisor', 'New Sup', 'supervisor', true, 'approved', false, now() - interval '2 days');

SET LOCAL ROLE service_role;
SELECT public.get_facility_admin_contact() AS c_sup \gset
RESET ROLE;
SELECT pg_temp.fac_assert(
  :'c_sup'::jsonb = '{"name":"Older Supervisor","phone":"+919876500013"}'::jsonb,
  'falls back to oldest eligible supervisor, skipping staff/customer/service supervisor: ' || :'c_sup');

-- 2e. When no eligible admin or supervisor exists, returns {"name":"","phone":""}.
UPDATE public.user_profiles SET active = false WHERE mobile IN ('919876500013', '919876500014');
SET LOCAL ROLE service_role;
SELECT public.get_facility_admin_contact() AS c_empty \gset
RESET ROLE;
SELECT pg_temp.fac_assert(
  :'c_empty'::jsonb = '{"name":"","phone":""}'::jsonb,
  'returns empty name and phone when no eligible admin or supervisor exists: ' || :'c_empty');

-- ===== 3. OTP-verified operator_enrollment_status(p_token text) =====
-- WH-764 migration 315's check_changed_name trigger validates updated display_name; use a valid clean name here.
UPDATE public.user_profiles
SET active = true, name = 'Abhinav Guru', display_name = 'Abhinav Disp'
WHERE mobile = '919876543210';

SELECT gen_random_uuid() AS enrollee_uid \gset
INSERT INTO public.user_profiles(auth_user_id, mobile, name, display_name, role, active, enrollment_status)
VALUES (:'enrollee_uid'::uuid, '919876500050', 'Enrollee Person', 'Enrollee Person', 'customer', false, 'pending');

SELECT repeat('a', 64) AS enroll_token \gset
INSERT INTO warehouse_security.enrollment_tokens(token_hash, user_id, expires_at)
VALUES (encode(extensions.digest(:'enroll_token', 'sha256'), 'hex'), :'enrollee_uid'::uuid, now() + interval '1 hour');

-- Pending -> includes contact
SET LOCAL ROLE service_role;
SELECT public.operator_enrollment_status(:'enroll_token') AS st_pending \gset
RESET ROLE;
SELECT pg_temp.fac_assert(
  :'st_pending'::jsonb = '{"success":true,"data":{"status":"pending","contact":{"name":"Abhinav Guru","phone":"+919876543210"}}}'::jsonb,
  'pending enrollment_status returns contact: ' || :'st_pending');

-- Rejected -> includes contact
UPDATE public.user_profiles SET enrollment_status = 'rejected' WHERE auth_user_id = :'enrollee_uid'::uuid;
SET LOCAL ROLE service_role;
SELECT public.operator_enrollment_status(:'enroll_token') AS st_rejected \gset
RESET ROLE;
SELECT pg_temp.fac_assert(
  :'st_rejected'::jsonb = '{"success":true,"data":{"status":"rejected","contact":{"name":"Abhinav Guru","phone":"+919876543210"}}}'::jsonb,
  'rejected enrollment_status returns contact: ' || :'st_rejected');

-- Disabled -> includes contact
UPDATE public.user_profiles SET enrollment_status = 'disabled' WHERE auth_user_id = :'enrollee_uid'::uuid;
SET LOCAL ROLE service_role;
SELECT public.operator_enrollment_status(:'enroll_token') AS st_disabled \gset
RESET ROLE;
SELECT pg_temp.fac_assert(
  :'st_disabled'::jsonb = '{"success":true,"data":{"status":"disabled","contact":{"name":"Abhinav Guru","phone":"+919876543210"}}}'::jsonb,
  'disabled enrollment_status returns contact: ' || :'st_disabled');

-- Approved -> omits data.contact
UPDATE public.user_profiles SET active = true, enrollment_status = 'approved' WHERE auth_user_id = :'enrollee_uid'::uuid;
SET LOCAL ROLE service_role;
SELECT public.operator_enrollment_status(:'enroll_token') AS st_approved \gset
RESET ROLE;
SELECT pg_temp.fac_assert(
  (:'st_approved'::jsonb->>'success')::boolean
  AND :'st_approved'::jsonb#>>'{data,status}' = 'approved'
  AND NOT ((:'st_approved'::jsonb->'data') ? 'contact'),
  'approved enrollment_status omits data.contact: ' || :'st_approved');

-- Invalid / unknown / malformed / NULL / expired tokens -> invalid_token, no contact
UPDATE public.user_profiles SET active = false, enrollment_status = 'pending' WHERE auth_user_id = :'enrollee_uid'::uuid;
SET LOCAL ROLE service_role;
SELECT public.operator_enrollment_status(repeat('b', 64)) AS st_unknown,
       public.operator_enrollment_status('bad-token') AS st_bad,
       public.operator_enrollment_status(NULL) AS st_null \gset
RESET ROLE;
SELECT pg_temp.fac_assert(
  :'st_unknown'::jsonb = '{"success":false,"code":"invalid_token"}'::jsonb
  AND :'st_bad'::jsonb = '{"success":false,"code":"invalid_token"}'::jsonb
  AND :'st_null'::jsonb = '{"success":false,"code":"invalid_token"}'::jsonb,
  'invalid/unknown/null token returns invalid_token without contact');

UPDATE warehouse_security.enrollment_tokens SET expires_at = now() - interval '1 minute' WHERE user_id = :'enrollee_uid'::uuid;
SET LOCAL ROLE service_role;
SELECT public.operator_enrollment_status(:'enroll_token') AS st_expired \gset
RESET ROLE;
SELECT pg_temp.fac_assert(
  :'st_expired'::jsonb = '{"success":false,"code":"invalid_token"}'::jsonb,
  'expired token returns invalid_token without contact: ' || :'st_expired');

-- Migration 154 auth_mode <> 'operator' guard preserved.
UPDATE warehouse_security.enrollment_tokens SET expires_at = now() + interval '1 hour' WHERE user_id = :'enrollee_uid'::uuid;
UPDATE warehouse_security.auth_config SET value = 'demo' WHERE key = 'auth_mode';
SET LOCAL ROLE service_role;
SELECT public.operator_enrollment_status(:'enroll_token') AS st_non_op \gset
RESET ROLE;
SELECT pg_temp.fac_assert(
  :'st_non_op'::jsonb = '{"success":false,"code":"unavailable"}'::jsonb,
  'auth_mode <> operator refuses without returning contact: ' || :'st_non_op');
SELECT pg_temp.fac_assert(
  position('auth_mode' IN pg_get_functiondef('public.operator_enrollment_status(text)'::regprocedure)) > 0,
  'operator_enrollment_status definition preserves auth_mode check');

ROLLBACK;
\echo 'Facility admin contact (migration 277) checks passed.'
