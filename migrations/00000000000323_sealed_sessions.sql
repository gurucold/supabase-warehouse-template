-- Migration 323 (topic "sealed_sessions", WH-701): a session that has sent an encrypted message on the warehouse network is marked, so that the
-- LAN signer takes no readable request under its key any more (docs/API_CONTRACT.md, "Encryption on the LAN path"). The encryption is still
-- switched off in the signer (docker/lan-signer): until it is on nothing calls these functions and no session is marked.
--
--  * warehouse_security.refresh_sessions.lan_sealed_at: when the session's first encrypted message was accepted; NULL: never. It is never cleared.
--    A refresh keeps the row and so the mark; sign-out, revocation, expiry, the newest-10 rule, rotate-keys.sh and restore.sh delete the row.
--    No app role has a grant on the table.
--  * public.lan_session_key(p_key_id): {"key": <64 hex>, "sealed": <boolean>} of a live session, or NULL. public.lan_signing_key stays as it is
--    (get-config calls it, and the signer while the encryption is off) and still says alone what a live session is.
--  * public.lan_mark_sealed(p_key_id): sets the mark and answers true; also when it was set before, and then nothing is written. False: the
--    session has ended. Two calls at once: the second waits for the first and finds the mark.
--
-- Both functions have the rights of lan_signing_key: the service role only. They are not RPCs of the app, so they do not go through authorize_rpc.

-- ===== 1. The mark =====
ALTER TABLE warehouse_security.refresh_sessions ADD COLUMN IF NOT EXISTS lan_sealed_at timestamptz;
COMMENT ON COLUMN warehouse_security.refresh_sessions.lan_sealed_at IS 'Migration 323: when the first encrypted message of this session on the warehouse network was accepted; from then on the LAN signer refuses readable (signed) requests under its key. NULL: none yet. Never cleared; deleted with the session.';

-- ===== 2. The key and the mark, for the LAN signer =====
CREATE OR REPLACE FUNCTION public.lan_session_key(p_key_id uuid) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
  SELECT jsonb_build_object('key', k.hex, 'sealed', s.lan_sealed_at IS NOT NULL)
  FROM public.lan_signing_key(p_key_id) AS k(hex)
  JOIN warehouse_security.refresh_sessions s ON s.id = p_key_id
  WHERE k.hex IS NOT NULL;
$$;
ALTER FUNCTION public.lan_session_key(uuid) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION public.lan_session_key(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.lan_session_key(uuid) TO service_role;
COMMENT ON FUNCTION public.lan_session_key(uuid) IS 'Migration 323: the warehouse network key (hex) of a live session and whether it has sent an encrypted message, or NULL. Service role only (docker/lan-signer, once the encryption is on).';

-- ===== 3. Setting it =====
CREATE OR REPLACE FUNCTION public.lan_mark_sealed(p_key_id uuid) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
BEGIN
  UPDATE warehouse_security.refresh_sessions s SET lan_sealed_at = now()
  WHERE s.id = p_key_id AND s.lan_sealed_at IS NULL AND public.lan_signing_key(p_key_id) IS NOT NULL;
  RETURN COALESCE((public.lan_session_key(p_key_id) ->> 'sealed')::boolean, false);
END $$;
ALTER FUNCTION public.lan_mark_sealed(uuid) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION public.lan_mark_sealed(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.lan_mark_sealed(uuid) TO service_role;
COMMENT ON FUNCTION public.lan_mark_sealed(uuid) IS 'Migration 323: marks a live session as one that sends encrypted messages; true when it is marked now, false when the session has ended. Service role only (docker/lan-signer, once the encryption is on).';

NOTIFY pgrst, 'reload schema';
