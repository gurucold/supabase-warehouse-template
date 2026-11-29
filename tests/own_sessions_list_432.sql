-- WH-432, topic "own_sessions_list": every signed-in person can list only their own unexpired sessions (up to 10 newest) and
-- sign out any of their own devices without gaining access to another person's sessions or list_user_sessions.
-- Labels:
--   O1 Staff and customer own sessions (exact keys, device_name populated & null, IPv4 /24 & IPv6 /48 masking, newest first,
--      LIMIT 10 cap when >10 unexpired sessions exist, is_current true only for JWT session_id, never leaks other users)
--   O2 Admin and supervisor own sessions
--   O3 Expired sessions omitted
--   O4 Authz (inactive & soft-deleted accounts, missing sub), pg_proc metadata (0 args, SECURITY DEFINER, owner, search_path,
--      authorize_rpc('list_own_sessions', ...)), and EXECUTE privileges (PUBLIC/anon false, authenticated/service_role true)
--   O5 service_role without sub returns empty sessions array and leaks nothing
--   O6 Own revoke via revoke_session vs other user's session untouched
--   O7 Existing list_user_sessions remains refused (42501) for staff and customer, allowed for admin
-- Fictional data; runs only in migrations.sh's disposable, network-disabled database; every fixture row rolls back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.os_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF NOT COALESCE(ok, false) THEN
    RAISE EXCEPTION 'own sessions list: %', label;
  END IF;
END $$;

-- Calls a statement as target_role with these JWT claims; returns the jsonb answer, or {"raised": message, "state": sqlstate}.
CREATE FUNCTION pg_temp.os_as(claims jsonb, statement text, target_role text DEFAULT 'authenticated') RETURNS jsonb LANGUAGE plpgsql AS $$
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

-- Issues a session via warehouse_security.issue_session and ages its timestamps by `age_minutes`.
CREATE FUNCTION pg_temp.os_in(
  p_user uuid,
  age_minutes integer DEFAULT 0,
  p_ip inet DEFAULT NULL,
  p_ua text DEFAULT NULL,
  p_device_name text DEFAULT NULL
) RETURNS text LANGUAGE plpgsql AS $$
DECLARE refresh text := warehouse_security.issue_session(p_user, NULL, p_ip, p_ua, p_device_name)->>'refresh_token';
BEGIN
  UPDATE warehouse_security.refresh_sessions
     SET created_at = now() - make_interval(mins => age_minutes),
         last_refreshed_at = now() - make_interval(mins => age_minutes)
   WHERE token_hash = encode(extensions.digest(refresh, 'sha256'), 'hex');
  RETURN refresh;
END $$;

CREATE FUNCTION pg_temp.os_row(p_refresh text) RETURNS warehouse_security.refresh_sessions LANGUAGE sql AS $$
  SELECT s FROM warehouse_security.refresh_sessions s
   WHERE s.token_hash = encode(extensions.digest(p_refresh, 'sha256'), 'hex')
$$;

CREATE FUNCTION pg_temp.os_claims(p_refresh text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object(
    'role', 'authenticated',
    'sub', (pg_temp.os_row(p_refresh)).user_id,
    'session_id', (pg_temp.os_row(p_refresh)).id
  )
$$;

CREATE FUNCTION pg_temp.os_has_id(p_id uuid) RETURNS boolean LANGUAGE sql AS $$
  SELECT EXISTS (SELECT 1 FROM warehouse_security.refresh_sessions WHERE id = p_id)
$$;

CREATE FUNCTION pg_temp.os_count(p_user uuid) RETURNS bigint LANGUAGE sql AS $$
  SELECT count(*) FROM warehouse_security.refresh_sessions WHERE user_id = p_user
$$;

INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'),
  ('demo_auth_enabled', 'false'),
  ('refresh_grace_seconds', '60')
  ON CONFLICT (key) DO UPDATE SET value = excluded.value;

SELECT warehouse_security.bootstrap_first_admin('9888886431', 'Own Sessions Admin') AS admin_user \gset
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
  (gen_random_uuid(), '919888886432', 'Own Sessions Supervisor', 'supervisor', true, 'approved'),
  (gen_random_uuid(), '919888886433', 'Own Sessions Staff', 'staff', true, 'approved'),
  (gen_random_uuid(), '919888886434', 'Own Sessions Customer', 'customer', true, 'approved'),
  (gen_random_uuid(), '919888886435', 'Own Sessions Other Staff', 'staff', true, 'approved'),
  (gen_random_uuid(), '919888886436', 'Own Sessions Inactive', 'staff', true, 'approved'),
  (gen_random_uuid(), '919888886437', 'Own Sessions Deleted', 'staff', true, 'approved');

SELECT id AS admin_profile FROM public.user_profiles WHERE auth_user_id = :'admin_user' \gset
SELECT auth_user_id AS sup_user, id AS sup_profile FROM public.user_profiles WHERE mobile = '919888886432' \gset
SELECT auth_user_id AS staff_user, id AS staff_profile FROM public.user_profiles WHERE mobile = '919888886433' \gset
SELECT auth_user_id AS cust_user, id AS cust_profile FROM public.user_profiles WHERE mobile = '919888886434' \gset
SELECT auth_user_id AS other_user, id AS other_profile FROM public.user_profiles WHERE mobile = '919888886435' \gset
SELECT auth_user_id AS inactive_user FROM public.user_profiles WHERE mobile = '919888886436' \gset
SELECT auth_user_id AS deleted_user FROM public.user_profiles WHERE mobile = '919888886437' \gset

DELETE FROM warehouse_security.refresh_sessions;

-- ===== O1. Staff & customer own sessions: shape, device_name, IP masking, order, LIMIT 10, is_current, isolation =====
-- Staff gets 2 sessions via issue_session plus 10 inserted directly so 12 unexpired rows exist in refresh_sessions
-- (testing list_own_sessions()'s own LIMIT 10 rather than issue_session's eviction).
SELECT pg_temp.os_in(:'staff_user'::uuid, 1, '203.0.113.77', 'WarehouseApp/432 (StaffCurrent)', 'Staff Current Phone (A1B2)') AS st_curr \gset
SELECT (pg_temp.os_row(:'st_curr')).id AS st_curr_id \gset
SELECT pg_temp.os_in(:'staff_user'::uuid, 2, '2001:db8:abcd:1234::9', 'WarehouseApp/432 (StaffV6)', NULL) AS st_ipv6 \gset
SELECT (pg_temp.os_row(:'st_ipv6')).id AS st_ipv6_id \gset

-- Insert 10 more unexpired staff sessions (ages 3..12 minutes; two share age 5 to exercise the id tie-breaker).
INSERT INTO warehouse_security.refresh_sessions(user_id, token_hash, expires_at, created_at, last_refreshed_at, created_ip, user_agent, device_name)
SELECT
  :'staff_user'::uuid,
  encode(extensions.gen_random_bytes(32), 'hex'),
  now() + interval '30 days',
  now() - make_interval(mins => v.age),
  now() - make_interval(mins => v.age),
  v.ip::inet,
  v.ua,
  v.dname
FROM (VALUES
  (3,  '198.51.100.42', 'WarehouseApp/432 (Staff03)', 'Staff Older Phone (C3D4)'),
  (4,  '198.51.100.43', 'WarehouseApp/432 (Staff04)', NULL),
  (5,  '198.51.100.44', 'WarehouseApp/432 (Staff05a)', 'Staff Tie A'),
  (5,  '198.51.100.45', 'WarehouseApp/432 (Staff05b)', 'Staff Tie B'),
  (6,  '198.51.100.46', 'WarehouseApp/432 (Staff06)', NULL),
  (7,  '198.51.100.47', 'WarehouseApp/432 (Staff07)', 'Staff Seven'),
  (8,  '198.51.100.48', 'WarehouseApp/432 (Staff08)', NULL),
  (9,  '198.51.100.49', 'WarehouseApp/432 (Staff09)', 'Staff Nine'),
  (11, '198.51.100.50', 'WarehouseApp/432 (StaffOldest11)', 'Oldest Excluded 11'),
  (12, '198.51.100.51', 'WarehouseApp/432 (StaffOldest12)', 'Oldest Excluded 12')
) AS v(age, ip, ua, dname);

SELECT pg_temp.os_assert(pg_temp.os_count(:'staff_user'::uuid) = 12, 'O1 fixture: staff has 12 unexpired sessions in table');

-- Another staff user has a session that is NEWER than all of staff_user's sessions (age 0 vs >=1).
SELECT pg_temp.os_in(:'other_user'::uuid, 0, '192.0.2.200', 'OtherStaffNewerPhone', 'Other Staff Phone (9999)') AS oth_s \gset

-- Customer has 2 sessions (one with device_name + IPv4, one with NULL device_name + IPv6).
SELECT pg_temp.os_in(:'cust_user'::uuid, 1, '192.0.2.88', 'WarehouseApp/432 (CustCurr)', 'Customer Phone (E5F6)') AS cu_curr \gset
SELECT (pg_temp.os_row(:'cu_curr')).id AS cu_curr_id \gset
SELECT pg_temp.os_in(:'cust_user'::uuid, 5, '2001:db8:cafe:9999::5', 'WarehouseApp/432 (CustOther)', NULL) AS cu_other \gset
SELECT (pg_temp.os_row(:'cu_other')).id AS cu_other_id \gset

-- Staff calls list_own_sessions()
SELECT pg_temp.os_as(pg_temp.os_claims(:'st_curr'), 'SELECT public.list_own_sessions()') AS st_list \gset
SELECT pg_temp.os_assert(
  :'st_list'::jsonb->>'success' = 'true'
  AND jsonb_typeof(:'st_list'::jsonb #> '{data,sessions}') = 'array'
  AND jsonb_array_length(:'st_list'::jsonb #> '{data,sessions}') = 10,
  'O1: staff gets success=true and exactly 10 newest sessions when 12 exist: ' || :'st_list'
);
SELECT pg_temp.os_assert(
  (SELECT bool_and(
      s ?& ARRAY['id','user_agent','device_name','created_ip','created_at','last_refreshed_at','expires_at','is_current']
      AND (SELECT count(*) = 8 FROM jsonb_object_keys(s))
      AND (s->>'created_at')::timestamptz IS NOT NULL
      AND (s->>'last_refreshed_at')::timestamptz IS NOT NULL
      AND (s->>'expires_at')::timestamptz > now()
    )
   FROM jsonb_array_elements(:'st_list'::jsonb #> '{data,sessions}') s),
  'O1: every returned session has the exact 8 expected keys and valid timestamps'
);
SELECT pg_temp.os_assert(
  (SELECT array_agg((s->>'id')::uuid ORDER BY ord)
   FROM jsonb_array_elements(:'st_list'::jsonb #> '{data,sessions}') WITH ORDINALITY t(s, ord))
  = (SELECT array_agg(id ORDER BY created_at DESC, id)
     FROM (
       SELECT id, created_at FROM warehouse_security.refresh_sessions
       WHERE user_id = :'staff_user'::uuid AND expires_at > now()
       ORDER BY created_at DESC, id LIMIT 10
     ) top10),
  'O1: staff sessions are ordered newest first (created_at DESC, id) and limited to the top 10'
);
SELECT pg_temp.os_assert(
  NOT :'st_list'::jsonb::text LIKE '%StaffOldest11%'
  AND NOT :'st_list'::jsonb::text LIKE '%StaffOldest12%',
  'O1: oldest 2 sessions beyond LIMIT 10 are excluded'
);
SELECT pg_temp.os_assert(
  EXISTS (SELECT 1 FROM jsonb_array_elements(:'st_list'::jsonb #> '{data,sessions}') s
          WHERE (s->>'id')::uuid = :'st_curr_id'::uuid
            AND s->>'device_name' = 'Staff Current Phone (A1B2)'
            AND s->>'created_ip' = '203.0.113.0/24'
            AND s->>'user_agent' = 'WarehouseApp/432 (StaffCurrent)')
  AND EXISTS (SELECT 1 FROM jsonb_array_elements(:'st_list'::jsonb #> '{data,sessions}') s
              WHERE (s->>'id')::uuid = :'st_ipv6_id'::uuid
                AND s->'device_name' = 'null'::jsonb
                AND s->>'created_ip' = '2001:db8:abcd::/48'
                AND s->>'user_agent' = 'WarehouseApp/432 (StaffV6)')
  AND NOT :'st_list'::jsonb::text LIKE '%203.0.113.77%'
  AND NOT :'st_list'::jsonb::text LIKE '%1234::9%'
  AND NOT :'st_list'::jsonb::text LIKE '%198.51.100.42%',
  'O1: device_name populated & null, IPv4 /24 & IPv6 /48 masked, full IPs never returned'
);
SELECT pg_temp.os_assert(
  (SELECT count(*) FILTER (WHERE s->'is_current' = 'true'::jsonb) = 1
      AND count(*) FILTER (WHERE s->'is_current' = 'false'::jsonb) = 9
      AND bool_and((s->'is_current' = 'true'::jsonb) = ((s->>'id')::uuid = :'st_curr_id'::uuid))
   FROM jsonb_array_elements(:'st_list'::jsonb #> '{data,sessions}') s),
  'O1: is_current is true ONLY on the JWT session_id and false on all others'
);
SELECT pg_temp.os_assert(
  NOT EXISTS (SELECT 1 FROM jsonb_array_elements(:'st_list'::jsonb #> '{data,sessions}') s
              WHERE (s->>'id')::uuid IN (SELECT id FROM warehouse_security.refresh_sessions WHERE user_id <> :'staff_user'::uuid))
  AND NOT :'st_list'::jsonb::text LIKE '%OtherStaffNewerPhone%'
  AND NOT :'st_list'::jsonb::text LIKE '%CustCurr%',
  'O1: staff list never leaks another user''s sessions (even newer ones)'
);

-- Customer calls list_own_sessions()
SELECT pg_temp.os_as(pg_temp.os_claims(:'cu_curr'), 'SELECT public.list_own_sessions()') AS cu_list \gset
SELECT pg_temp.os_assert(
  :'cu_list'::jsonb->>'success' = 'true'
  AND jsonb_array_length(:'cu_list'::jsonb #> '{data,sessions}') = 2
  AND (:'cu_list'::jsonb #>> '{data,sessions,0,id}')::uuid = :'cu_curr_id'::uuid
  AND (:'cu_list'::jsonb #> '{data,sessions,0,is_current}') = 'true'::jsonb
  AND :'cu_list'::jsonb #>> '{data,sessions,0,device_name}' = 'Customer Phone (E5F6)'
  AND :'cu_list'::jsonb #>> '{data,sessions,0,created_ip}' = '192.0.2.0/24'
  AND (:'cu_list'::jsonb #>> '{data,sessions,1,id}')::uuid = :'cu_other_id'::uuid
  AND (:'cu_list'::jsonb #> '{data,sessions,1,is_current}') = 'false'::jsonb
  AND (:'cu_list'::jsonb #> '{data,sessions,1,device_name}') = 'null'::jsonb
  AND :'cu_list'::jsonb #>> '{data,sessions,1,created_ip}' = '2001:db8:cafe::/48'
  AND NOT :'cu_list'::jsonb::text LIKE '%192.0.2.88%'
  AND NOT :'cu_list'::jsonb::text LIKE '%9999::5%'
  AND NOT :'cu_list'::jsonb::text LIKE '%StaffCurrent%'
  AND NOT :'cu_list'::jsonb::text LIKE '%OtherStaffNewerPhone%',
  'O1: customer lists only own sessions with masking, device_name, order and is_current: ' || :'cu_list'
);

-- ===== O2. Admin & supervisor own sessions =====
SELECT pg_temp.os_in(:'admin_user'::uuid, 1, '203.0.113.10', 'WarehouseApp/432 (AdminCurr)', 'Admin Phone (1111)') AS ad_curr \gset
SELECT (pg_temp.os_row(:'ad_curr')).id AS ad_curr_id \gset
SELECT pg_temp.os_in(:'admin_user'::uuid, 3, '203.0.113.11', 'WarehouseApp/432 (AdminOld)', NULL) AS ad_other \gset
SELECT (pg_temp.os_row(:'ad_other')).id AS ad_other_id \gset

SELECT pg_temp.os_in(:'sup_user'::uuid, 1, '198.51.100.10', 'WarehouseApp/432 (SupCurr)', 'Supervisor Phone (2222)') AS sp_curr \gset
SELECT (pg_temp.os_row(:'sp_curr')).id AS sp_curr_id \gset
SELECT pg_temp.os_in(:'sup_user'::uuid, 4, '198.51.100.11', 'WarehouseApp/432 (SupOld)', NULL) AS sp_other \gset
SELECT (pg_temp.os_row(:'sp_other')).id AS sp_other_id \gset

SELECT pg_temp.os_as(pg_temp.os_claims(:'ad_curr'), 'SELECT public.list_own_sessions()') AS ad_list \gset
SELECT pg_temp.os_assert(
  :'ad_list'::jsonb->>'success' = 'true'
  AND jsonb_array_length(:'ad_list'::jsonb #> '{data,sessions}') = 2
  AND (:'ad_list'::jsonb #>> '{data,sessions,0,id}')::uuid = :'ad_curr_id'::uuid
  AND (:'ad_list'::jsonb #> '{data,sessions,0,is_current}') = 'true'::jsonb
  AND (:'ad_list'::jsonb #>> '{data,sessions,1,id}')::uuid = :'ad_other_id'::uuid
  AND (:'ad_list'::jsonb #> '{data,sessions,1,is_current}') = 'false'::jsonb
  AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(:'ad_list'::jsonb #> '{data,sessions}') s
                  WHERE (s->>'id')::uuid NOT IN (:'ad_curr_id'::uuid, :'ad_other_id'::uuid)),
  'O2: admin sees only admin''s own sessions: ' || :'ad_list'
);

SELECT pg_temp.os_as(pg_temp.os_claims(:'sp_curr'), 'SELECT public.list_own_sessions()') AS sp_list \gset
SELECT pg_temp.os_assert(
  :'sp_list'::jsonb->>'success' = 'true'
  AND jsonb_array_length(:'sp_list'::jsonb #> '{data,sessions}') = 2
  AND (:'sp_list'::jsonb #>> '{data,sessions,0,id}')::uuid = :'sp_curr_id'::uuid
  AND (:'sp_list'::jsonb #> '{data,sessions,0,is_current}') = 'true'::jsonb
  AND (:'sp_list'::jsonb #>> '{data,sessions,1,id}')::uuid = :'sp_other_id'::uuid
  AND (:'sp_list'::jsonb #> '{data,sessions,1,is_current}') = 'false'::jsonb
  AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(:'sp_list'::jsonb #> '{data,sessions}') s
                  WHERE (s->>'id')::uuid NOT IN (:'sp_curr_id'::uuid, :'sp_other_id'::uuid)),
  'O2: supervisor sees only supervisor''s own sessions: ' || :'sp_list'
);

-- ===== O3. Expired sessions omitted =====
UPDATE warehouse_security.refresh_sessions
   SET expires_at = now() - interval '1 minute'
 WHERE id = :'cu_other_id'::uuid;

SELECT pg_temp.os_as(pg_temp.os_claims(:'cu_curr'), 'SELECT public.list_own_sessions()') AS cu_after_exp \gset
SELECT pg_temp.os_assert(
  :'cu_after_exp'::jsonb->>'success' = 'true'
  AND jsonb_array_length(:'cu_after_exp'::jsonb #> '{data,sessions}') = 1
  AND (:'cu_after_exp'::jsonb #>> '{data,sessions,0,id}')::uuid = :'cu_curr_id'::uuid
  AND pg_temp.os_has_id(:'cu_other_id'::uuid),
  'O3: expired session is excluded from list_own_sessions() while active session stays: ' || :'cu_after_exp'
);

-- ===== O4. Authz, grants, metadata & signature =====
SELECT pg_temp.os_in(:'inactive_user'::uuid, 0, '203.0.113.60', 'WarehouseApp/432 (Inactive)', 'Inactive Phone') AS inact_s \gset
SELECT pg_temp.os_claims(:'inact_s') AS inact_claims \gset
UPDATE public.user_profiles SET active = false WHERE auth_user_id = :'inactive_user'::uuid;
SELECT pg_temp.os_as(:'inact_claims'::jsonb, 'SELECT public.list_own_sessions()') AS inact_res \gset
SELECT pg_temp.os_assert(
  :'inact_res'::jsonb->>'state' = '42501',
  'O4: inactive user (active=false) is refused with 42501: ' || :'inact_res'
);

SELECT pg_temp.os_in(:'deleted_user'::uuid, 0, '203.0.113.61', 'WarehouseApp/432 (Deleted)', 'Deleted Phone') AS del_s \gset
SELECT pg_temp.os_claims(:'del_s') AS del_claims \gset
UPDATE public.user_profiles
   SET active = false, enrollment_status = 'disabled', deleted_at = now()
 WHERE auth_user_id = :'deleted_user'::uuid;
SELECT pg_temp.os_as(:'del_claims'::jsonb, 'SELECT public.list_own_sessions()') AS del_res \gset
SELECT pg_temp.os_assert(
  :'del_res'::jsonb->>'state' = '42501',
  'O4: soft-deleted user (deleted_at set) is refused with 42501: ' || :'del_res'
);

SELECT pg_temp.os_as('{"role":"authenticated"}'::jsonb, 'SELECT public.list_own_sessions()') AS no_sub_auth \gset
SELECT pg_temp.os_assert(
  :'no_sub_auth'::jsonb->>'state' = '42501',
  'O4: authenticated caller without sub/session is refused with 42501: ' || :'no_sub_auth'
);

-- Metadata & signature checks on pg_proc
SELECT pg_temp.os_assert(
  to_regprocedure('public.list_own_sessions()') IS NOT NULL
  AND to_regprocedure('public.list_own_sessions(uuid)') IS NULL
  AND (SELECT count(*) = 1
          AND bool_and(
            p.pronargs = 0
            AND p.prorettype = 'jsonb'::regtype
            AND p.prosecdef
            AND pg_get_userbyid(p.proowner) = 'supabase_admin'
            AND p.proconfig @> ARRAY['search_path=pg_catalog, public, extensions']
            AND pg_get_functiondef(p.oid) ~ 'PERFORM\s+warehouse_security\.authorize_rpc\(\s*''list_own_sessions''\s*,'
          )
       FROM pg_proc p
       WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'list_own_sessions'),
  'O4: list_own_sessions() metadata (0 args, jsonb, SECURITY DEFINER, supabase_admin, search_path, authorize_rpc)'
);

-- Privilege checks
SELECT pg_temp.os_assert(
  NOT has_function_privilege('public', 'public.list_own_sessions()', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.list_own_sessions()', 'EXECUTE')
  AND has_function_privilege('authenticated', 'public.list_own_sessions()', 'EXECUTE')
  AND has_function_privilege('service_role', 'public.list_own_sessions()', 'EXECUTE'),
  'O4: EXECUTE granted only to authenticated and service_role, never PUBLIC or anon'
);

-- ===== O5. service_role without sub returns empty sessions =====
SELECT pg_temp.os_as('{"role":"service_role"}'::jsonb, 'SELECT public.list_own_sessions()', 'service_role') AS svc_res \gset
SELECT pg_temp.os_assert(
  :'svc_res'::jsonb = '{"success":true,"data":{"sessions":[]}}'::jsonb,
  'O5: service_role without sub returns empty sessions array and leaks nothing: ' || :'svc_res'
);

-- ===== O6. Own revoke vs other user's session =====
-- Staff revokes another one of their own sessions (st_ipv6_id)
SELECT pg_temp.os_as(pg_temp.os_claims(:'st_curr'), format('SELECT public.revoke_session(%L)', :'st_ipv6_id')) AS st_rev_own \gset
SELECT pg_temp.os_assert(
  :'st_rev_own'::jsonb = '{"success":true,"revoked_current":false}'::jsonb
  AND NOT pg_temp.os_has_id(:'st_ipv6_id'::uuid),
  'O6: staff revokes another own session: ' || :'st_rev_own'
);
SELECT pg_temp.os_as(pg_temp.os_claims(:'st_curr'), 'SELECT public.list_own_sessions()') AS st_after_rev \gset
SELECT pg_temp.os_assert(
  NOT EXISTS (SELECT 1 FROM jsonb_array_elements(:'st_after_rev'::jsonb #> '{data,sessions}') s
              WHERE (s->>'id')::uuid = :'st_ipv6_id'::uuid)
  AND jsonb_array_length(:'st_after_rev'::jsonb #> '{data,sessions}') = 10,
  'O6: revoked session no longer appears in staff list_own_sessions()'
);

-- Customer gets a second live session, then revokes it
SELECT pg_temp.os_in(:'cust_user'::uuid, 2, '192.0.2.89', 'WarehouseApp/432 (CustRev)', 'Customer Second Phone') AS cu_rev \gset
SELECT (pg_temp.os_row(:'cu_rev')).id AS cu_rev_id \gset
SELECT pg_temp.os_as(pg_temp.os_claims(:'cu_curr'), format('SELECT public.revoke_session(%L)', :'cu_rev_id')) AS cu_rev_own \gset
SELECT pg_temp.os_assert(
  :'cu_rev_own'::jsonb = '{"success":true,"revoked_current":false}'::jsonb
  AND NOT pg_temp.os_has_id(:'cu_rev_id'::uuid),
  'O6: customer revokes another own session: ' || :'cu_rev_own'
);
SELECT pg_temp.os_as(pg_temp.os_claims(:'cu_curr'), 'SELECT public.list_own_sessions()') AS cu_after_rev \gset
SELECT pg_temp.os_assert(
  jsonb_array_length(:'cu_after_rev'::jsonb #> '{data,sessions}') = 1
  AND (:'cu_after_rev'::jsonb #>> '{data,sessions,0,id}')::uuid = :'cu_curr_id'::uuid,
  'O6: revoked session no longer appears in customer list_own_sessions()'
);

-- Staff cannot revoke customer's session; customer cannot revoke staff's session
SELECT pg_temp.os_as(pg_temp.os_claims(:'st_curr'), format('SELECT public.revoke_session(%L)', :'cu_curr_id')) AS st_rev_cu \gset
SELECT pg_temp.os_assert(
  :'st_rev_cu'::jsonb = '{"success":true,"revoked_current":false}'::jsonb
  AND pg_temp.os_has_id(:'cu_curr_id'::uuid),
  'O6: staff calling revoke_session on customer''s session does not delete it: ' || :'st_rev_cu'
);
SELECT pg_temp.os_as(pg_temp.os_claims(:'cu_curr'), 'SELECT public.list_own_sessions()') AS cu_still_has \gset
SELECT pg_temp.os_assert(
  jsonb_array_length(:'cu_still_has'::jsonb #> '{data,sessions}') = 1
  AND (:'cu_still_has'::jsonb #>> '{data,sessions,0,id}')::uuid = :'cu_curr_id'::uuid,
  'O6: customer still sees own session after staff''s cross-user revoke attempt'
);

SELECT pg_temp.os_as(pg_temp.os_claims(:'cu_curr'), format('SELECT public.revoke_session(%L)', :'st_curr_id')) AS cu_rev_st \gset
SELECT pg_temp.os_assert(
  :'cu_rev_st'::jsonb = '{"success":true,"revoked_current":false}'::jsonb
  AND pg_temp.os_has_id(:'st_curr_id'::uuid),
  'O6: customer calling revoke_session on staff''s session does not delete it: ' || :'cu_rev_st'
);

-- ===== O7. Existing list_user_sessions remains unchanged =====
SELECT pg_temp.os_as(pg_temp.os_claims(:'st_curr'), format('SELECT public.list_user_sessions(%L)', :'staff_profile')) AS lus_st_own \gset
SELECT pg_temp.os_as(pg_temp.os_claims(:'st_curr'), format('SELECT public.list_user_sessions(%L)', :'cust_profile')) AS lus_st_other \gset
SELECT pg_temp.os_as(pg_temp.os_claims(:'cu_curr'), format('SELECT public.list_user_sessions(%L)', :'cust_profile')) AS lus_cu_own \gset
SELECT pg_temp.os_as(pg_temp.os_claims(:'cu_curr'), format('SELECT public.list_user_sessions(%L)', :'staff_profile')) AS lus_cu_other \gset
SELECT pg_temp.os_as(pg_temp.os_claims(:'ad_curr'), format('SELECT public.list_user_sessions(%L)', :'staff_profile')) AS lus_ad_st \gset

SELECT pg_temp.os_assert(
  :'lus_st_own'::jsonb->>'state' = '42501'
  AND :'lus_st_other'::jsonb->>'state' = '42501'
  AND :'lus_cu_own'::jsonb->>'state' = '42501'
  AND :'lus_cu_other'::jsonb->>'state' = '42501',
  'O7: list_user_sessions still refuses staff and customer (own and other) with 42501'
);
SELECT pg_temp.os_assert(
  :'lus_ad_st'::jsonb->>'success' = 'true'
  AND jsonb_array_length(:'lus_ad_st'::jsonb #> '{data,sessions}') = 11,
  'O7: admin still succeeds on list_user_sessions: ' || :'lus_ad_st'
);

\echo 'WH-432 own sessions list (O1 to O7) checks passed.'
ROLLBACK;
