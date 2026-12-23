-- WH-701 step 2 (migration "sealed_sessions"): a session that has sent an encrypted message on the warehouse network is marked
-- (warehouse_security.refresh_sessions.lan_sealed_at), so the LAN signer takes no readable request under its key any more.
--   1. Rights: public.lan_session_key and public.lan_mark_sealed are the service role's only (not PUBLIC, anon or authenticated), SECURITY
--      DEFINER with a fixed search_path, owned by supabase_admin; no app role can read or write the mark itself.
--   2. lan_session_key: {"key", "sealed"} of a live session, the same key as lan_signing_key (which stays as it is); NULL for an unknown,
--      expired or hard-ended session.
--   3. lan_mark_sealed: true and the mark set; only that session is marked; a second call keeps the first time (nothing written); false
--      and nothing set for an ended or unknown session.
--   4. A refresh keeps the row and so the mark; a marked session that ends gives no key any more.
-- Two calls at once (the second waits on the row lock of the first) cannot be shown in one session; the signer's side of it is in
-- tests/lan-signer-sealed.test.mjs. Fictional data. Runs only in migrations.sh's disposable database. Rolled back.
\set ON_ERROR_STOP on
BEGIN;
CREATE FUNCTION pg_temp.ls_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'lan sealed sessions: %', label; END IF; END $$;
-- The SQLSTATE a statement raises as the given role, or 'ok'.
CREATE FUNCTION pg_temp.ls_as(p_role text, p_sql text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE format('SET LOCAL ROLE %I', p_role);
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    RESET ROLE;
    RETURN SQLSTATE;
  END;
  RESET ROLE;
  RETURN 'ok';
END $$;

INSERT INTO warehouse_security.auth_config(key, value) VALUES ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345')
  ON CONFLICT (key) DO UPDATE SET value = excluded.value;
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
  (gen_random_uuid(), '919777770101', 'Sealed Staff One', 'staff', true, 'approved'),
  (gen_random_uuid(), '919777770102', 'Sealed Staff Two', 'staff', true, 'approved');
SELECT auth_user_id AS u1 FROM public.user_profiles WHERE mobile = '919777770101' \gset
SELECT auth_user_id AS u2 FROM public.user_profiles WHERE mobile = '919777770102' \gset
SELECT x->>'lan_key_id' AS k1, x->>'lan_key' AS key1 FROM (SELECT warehouse_security.issue_session(:'u1'::uuid) AS x) q \gset
SELECT x->>'lan_key_id' AS k1b, x->>'lan_key' AS key1b FROM (SELECT warehouse_security.issue_session(:'u1'::uuid) AS x) q \gset
SELECT x->>'lan_key_id' AS k2 FROM (SELECT warehouse_security.issue_session(:'u2'::uuid) AS x) q \gset
SELECT x->>'lan_key_id' AS k3 FROM (SELECT warehouse_security.issue_session(:'u2'::uuid) AS x) q \gset
SELECT pg_temp.ls_assert(:'key1' ~ '^[0-9a-f]{64}$' AND :'k1' <> :'k1b', 'a sign-in gives a session with a network key');

-- ===== 1. Rights =====
SELECT pg_temp.ls_assert(count(*) = 2, 'both functions exist once, with one uuid argument and their return types: ' || count(*))
FROM pg_proc p
WHERE p.pronamespace = 'public'::regnamespace
  AND ((p.proname = 'lan_session_key' AND p.prorettype = 'jsonb'::regtype AND p.provolatile = 's')
    OR (p.proname = 'lan_mark_sealed' AND p.prorettype = 'boolean'::regtype AND p.provolatile = 'v'))
  AND p.pronargs = 1 AND p.proargtypes[0] = 'uuid'::regtype AND p.prosecdef
  AND pg_get_userbyid(p.proowner) = 'supabase_admin'
  AND p.proconfig @> ARRAY['search_path=pg_catalog, public'];
SELECT pg_temp.ls_assert((SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN ('lan_session_key', 'lan_mark_sealed')) = 2,
  'no second overload');
SELECT pg_temp.ls_assert(bool_and(has_function_privilege('service_role', f, 'EXECUTE'))
    AND NOT bool_or(has_function_privilege('anon', f, 'EXECUTE'))
    AND NOT bool_or(has_function_privilege('authenticated', f, 'EXECUTE')),
  'service_role may call both, anon and authenticated neither')
FROM unnest(ARRAY['public.lan_session_key(uuid)', 'public.lan_mark_sealed(uuid)']) f;
SELECT pg_temp.ls_assert(NOT EXISTS (SELECT 1 FROM pg_proc p, aclexplode(p.proacl) a
    WHERE p.pronamespace = 'public'::regnamespace AND p.proname IN ('lan_session_key', 'lan_mark_sealed') AND a.grantee = 0),
  'PUBLIC has no right on either');
SELECT pg_temp.ls_assert(pg_temp.ls_as(r, format('SELECT public.lan_session_key(%L::uuid)', :'k1')) = '42501'
    AND pg_temp.ls_as(r, format('SELECT public.lan_mark_sealed(%L::uuid)', :'k1')) = '42501', r || ' is refused both')
FROM unnest(ARRAY['anon', 'authenticated']) r;
SELECT pg_temp.ls_assert(pg_temp.ls_as('service_role', format('SELECT public.lan_session_key(%L::uuid)', :'k1')) = 'ok',
  'service_role reads a key');
SELECT pg_temp.ls_assert(
  (SELECT data_type = 'timestamp with time zone' AND is_nullable = 'YES' AND column_default IS NULL FROM information_schema.columns
    WHERE table_schema = 'warehouse_security' AND table_name = 'refresh_sessions' AND column_name = 'lan_sealed_at'),
  'the mark is a nullable timestamptz with no default');
SELECT pg_temp.ls_assert(NOT bool_or(has_column_privilege(r, 'warehouse_security.refresh_sessions', 'lan_sealed_at', p)),
  'no app role may read or write the mark')
FROM unnest(ARRAY['anon', 'authenticated', 'service_role']) r, unnest(ARRAY['SELECT', 'UPDATE', 'INSERT']) p;
SELECT pg_temp.ls_assert(pg_temp.ls_as(r, format('UPDATE warehouse_security.refresh_sessions SET lan_sealed_at = NULL WHERE id = %L::uuid', :'k1')) = '42501',
  r || ' cannot clear a mark')
FROM unnest(ARRAY['anon', 'authenticated', 'service_role']) r;

-- ===== 2. The key with the mark =====
SELECT pg_temp.ls_assert(public.lan_session_key(:'k1'::uuid) = jsonb_build_object('key', :'key1', 'sealed', false),
  'a live, unmarked session: its key and sealed false: ' || COALESCE(public.lan_session_key(:'k1'::uuid)::text, 'NULL'));
SELECT pg_temp.ls_assert(public.lan_signing_key(:'k1'::uuid) = :'key1', 'lan_signing_key still gives the key as text');
SELECT pg_temp.ls_assert(public.lan_session_key(gen_random_uuid()) IS NULL, 'an unknown key id: NULL');

-- ===== 3. Setting the mark =====
SELECT pg_temp.ls_assert(public.lan_mark_sealed(:'k1'::uuid) IS TRUE, 'a live session is marked');
SELECT pg_temp.ls_assert((SELECT lan_sealed_at IS NOT NULL FROM warehouse_security.refresh_sessions WHERE id = :'k1'::uuid), 'the mark is stored');
SELECT pg_temp.ls_assert(public.lan_session_key(:'k1'::uuid) = jsonb_build_object('key', :'key1', 'sealed', true), 'the key now says sealed');
SELECT pg_temp.ls_assert(public.lan_signing_key(:'k1'::uuid) = :'key1', 'lan_signing_key is unchanged by the mark');
SELECT pg_temp.ls_assert(public.lan_session_key(:'k1b'::uuid) = jsonb_build_object('key', :'key1b', 'sealed', false)
    AND (SELECT count(*) FROM warehouse_security.refresh_sessions WHERE lan_sealed_at IS NOT NULL AND id IN (:'k1b'::uuid, :'k2'::uuid, :'k3'::uuid)) = 0,
  'only that session is marked, not another of the same person or of another person');
UPDATE warehouse_security.refresh_sessions SET lan_sealed_at = '2026-01-02 03:04:05+00' WHERE id = :'k1'::uuid;
SELECT pg_temp.ls_assert(public.lan_mark_sealed(:'k1'::uuid) IS TRUE
    AND (SELECT lan_sealed_at FROM warehouse_security.refresh_sessions WHERE id = :'k1'::uuid) = '2026-01-02 03:04:05+00',
  'a second call answers true and keeps the first time');
SELECT pg_temp.ls_assert(pg_temp.ls_as('service_role', format('SELECT public.lan_mark_sealed(%L::uuid)', :'k1b')) = 'ok', 'service_role may call lan_mark_sealed');
-- A separate statement: a STABLE function in the same statement would not see the mark just written.
SELECT pg_temp.ls_assert(public.lan_session_key(:'k1b'::uuid) ->> 'sealed' = 'true', 'service_role marks a session');

-- Ended sessions: expired, past a hard end, unknown.
UPDATE warehouse_security.refresh_sessions SET expires_at = now() - interval '1 second' WHERE id = :'k2'::uuid;
UPDATE warehouse_security.refresh_sessions SET hard_expires_at = now() - interval '1 second' WHERE id = :'k3'::uuid;
SELECT pg_temp.ls_assert(public.lan_session_key(k) IS NULL AND public.lan_mark_sealed(k) IS FALSE
    AND (SELECT lan_sealed_at IS NULL FROM warehouse_security.refresh_sessions WHERE id = k),
  'an ended session gives no key and is not marked: ' || k)
FROM unnest(ARRAY[:'k2'::uuid, :'k3'::uuid]) k;
SELECT pg_temp.ls_assert(public.lan_mark_sealed(gen_random_uuid()) IS FALSE, 'an unknown key id is not marked');

-- ===== 4. A refresh keeps the mark; an end takes the key away =====
SELECT warehouse_security.issue_session(:'u1'::uuid, :'k1'::uuid) ? 'refresh_token' AS refreshed \gset
SELECT pg_temp.ls_assert(:'refreshed'::boolean
    AND (SELECT lan_sealed_at FROM warehouse_security.refresh_sessions WHERE id = :'k1'::uuid) = '2026-01-02 03:04:05+00'
    AND public.lan_session_key(:'k1'::uuid) = jsonb_build_object('key', :'key1', 'sealed', true),
  'a refreshed session keeps its key and its mark');
UPDATE warehouse_security.refresh_sessions SET expires_at = now() - interval '1 second' WHERE id = :'k1'::uuid;
SELECT pg_temp.ls_assert(public.lan_session_key(:'k1'::uuid) IS NULL AND public.lan_mark_sealed(:'k1'::uuid) IS FALSE,
  'a marked session that has ended gives no key and answers false');

ROLLBACK;
