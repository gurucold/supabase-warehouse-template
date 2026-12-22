-- Migration 318 (topic "ipv6_line_counts_as_one", WH-767): the sign-in limits for each internet address hold for the newer kind of address
-- (IPv6) too. Fault S21 of the security review. One IPv6 line has very many addresses, all with the same first 64 bits, and a phone changes
-- its own by itself. So a stranger could take a new address for every request, and a phone in the store was not known as "in the store".
--
--  1. warehouse_security.address_line(inet) is the one place that says which addresses count as one: an IPv6 address is its line (the first
--     64 bits, written 2001:db8:1:2::/64), an IPv4 address is itself, as before. (An IPv4 address written as IPv6, ::ffff:203.0.113.5, stays
--     itself too: all of those have the same first 64 bits.)
--  2. Every limit that looks at the address compares the line: the sends and the failed codes of one source (ip_rate_limits), the networks a
--     phone signed in from (otp_trusted_sources), who asked for a code and who tries it (otp_verifications), new access requests
--     (enrollment_log), emergency codes and pairing codes (pairing_attempts). operator_prepare_otp is in migrations/definitions. An operator who
--     lists one IPv6 address of the facility (otp_trusted_source_list) has listed its line. The gateway does the same for its own limits
--     (docker/nginx/api-http.conf).
--  3. What is kept as history keeps the full address: the sessions, the audit log, the codes, the log of sends and of access requests, and
--     where an emergency code was used.
--  4. The counts of today go on. The rows of several addresses of one line become one row with the highest count that is still running, never
--     the sum: a line that had reached a limit stays there until its hour ends, and one whose addresses were each below it is not shut out.
--
-- Patched by text with a marker count; a function that already carries this change (its 'WH-767' comment) is left alone, so a second run
-- changes nothing. No signature or grant of an existing function changes. The helper is dropped at the end.

CREATE OR REPLACE FUNCTION warehouse_security.address_line(p_ip inet) RETURNS inet
 LANGUAGE sql IMMUTABLE PARALLEL SAFE
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
  SELECT CASE WHEN family(p_ip) = 6 AND NOT p_ip <<= '::ffff:0:0/96'::inet THEN network(set_masklen(p_ip, 64))::inet ELSE p_ip END
$$;
ALTER FUNCTION warehouse_security.address_line(inet) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_security.address_line(inet) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION warehouse_security.address_line(inet) IS
  'WH-767 (migration 318): what counts as one source in every limit that looks at the address: the first 64 bits of an IPv6 address (one line), an IPv4 address as it is.';

-- The same for the pairing codes, whose address is a text (and the word "unknown" without one).
CREATE OR REPLACE FUNCTION warehouse_security.address_line_text(p_ip text) RETURNS text
 LANGUAGE plpgsql STABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
DECLARE v_address inet;
BEGIN
  IF p_ip IS NULL OR NOT pg_input_is_valid(p_ip, 'inet') THEN
    RETURN p_ip;
  END IF;
  v_address := p_ip::inet;
  -- An IPv4 address keeps the text it came with (as an inet it would be written with /32).
  RETURN CASE WHEN warehouse_security.address_line(v_address) = v_address THEN p_ip ELSE warehouse_security.address_line(v_address)::text END;
END $$;
ALTER FUNCTION warehouse_security.address_line_text(text) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_security.address_line_text(text) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION warehouse_security.address_line_text(text) IS
  'WH-767 (migration 318): address_line for an address kept as text; anything that is not an IPv6 address stays as it is.';

DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-767' IN v_def) > 0 THEN
    RETURN;  -- Already patched.
  END IF;
  IF array_length(p_old, 1) IS DISTINCT FROM array_length(p_new, 1) THEN
    RAISE EXCEPTION '%: the marker list and the replacement list differ in length', p_function;
  END IF;
  FOR i IN 1 .. array_length(p_old, 1) LOOP
    v_count := (length(v_def) - length(replace(v_def, p_old[i], ''))) / length(p_old[i]);
    IF v_count <> 1 THEN
      RAISE EXCEPTION '%: expected marker % once, found % times', p_function, i, v_count;
    END IF;
    v_def := replace(v_def, p_old[i], p_new[i]);
  END LOOP;
  EXECUTE v_def;
END $$;

-- ===== the functions =====
-- A range in the list is compared with the full address, as before; one single IPv6 address in it stands for its line.
SELECT pg_temp.patch_function('warehouse_security.address_in_list(inet, text)'::regprocedure, ARRAY[
$m$    IF p_ip IS NOT NULL AND p_ip <<= listed THEN found := true; END IF;$m$
], ARRAY[
$m$    -- WH-767 (migration 318): an IPv6 address, or a range smaller than a line, stands for its line.
    IF p_ip IS NOT NULL AND (p_ip <<= listed OR (family(listed) = 6 AND masklen(listed) > 64
        AND warehouse_security.address_line(p_ip) = warehouse_security.address_line(listed))) THEN found := true; END IF;$m$
]);
COMMENT ON FUNCTION warehouse_security.address_in_list(inet, text) IS
  'Migration 126: true when the address lies inside one of the comma separated addresses or CIDR ranges of the list (at most 100 entries; an entry that is not an address is ignored; a range wider than /8 for IPv4 or /32 for IPv6 raises an error, whatever the address). WH-767 (migration 318): one IPv6 address in the list stands for its line, the first 64 bits.';

SELECT pg_temp.patch_function('warehouse_security.enrollment_allowed(inet)'::regprocedure, ARRAY[
$m$ AND ip_address = p_ip_address) < 3);$m$
], ARRAY[
$m$
        -- WH-767 (migration 318): all addresses of one IPv6 line are one source.
        AND warehouse_security.address_line(ip_address) = warehouse_security.address_line(p_ip_address)) < 3);$m$
]);

SELECT pg_temp.patch_function('public.operator_verify_otp(text, text, text, text, inet, text, text)'::regprocedure, ARRAY[
$m$  glass jsonb; glass_id uuid; glass_used boolean := false;
BEGIN
$m$,
$m$i.ip_address=p_ip_address
      AND i.verify_failures$m$,
$m$      AND (v.ip_address IS NOT DISTINCT FROM p_ip_address OR v.attempts < 2);$m$,
$m$      source_attempts=v.source_attempts+CASE WHEN v.ip_address IS NOT DISTINCT FROM p_ip_address THEN 1 ELSE 0 END,
      attempts=v.attempts+CASE WHEN v.ip_address IS NOT DISTINCT FROM p_ip_address THEN 0 ELSE 1 END$m$,
$m$i(ip_address,verify_failures,verify_window) VALUES (p_ip_address,1,now())$m$,
$m$otp_trusted_sources(phone_number,ip_address) VALUES (phone,p_ip_address)$m$
], ARRAY[
$m$  glass jsonb; glass_id uuid; glass_used boolean := false;
  -- WH-767 (migration 318): every limit below counts all addresses of one IPv6 line as one source; the session keeps the full address.
  v_source inet := warehouse_security.address_line(p_ip_address);
BEGIN
$m$,
$m$i.ip_address=v_source
      AND i.verify_failures$m$,
$m$      AND (warehouse_security.address_line(v.ip_address) IS NOT DISTINCT FROM v_source OR v.attempts < 2);$m$,
$m$      source_attempts=v.source_attempts+CASE WHEN warehouse_security.address_line(v.ip_address) IS NOT DISTINCT FROM v_source THEN 1 ELSE 0 END,
      attempts=v.attempts+CASE WHEN warehouse_security.address_line(v.ip_address) IS NOT DISTINCT FROM v_source THEN 0 ELSE 1 END$m$,
$m$i(ip_address,verify_failures,verify_window) VALUES (v_source,1,now())$m$,
$m$otp_trusted_sources(phone_number,ip_address) VALUES (phone,v_source)$m$
]);

SELECT pg_temp.patch_function('public.operator_break_glass_sign_in(text, text, inet, text, text)'::regprocedure, ARRAY[
$m$DECLARE phone text; profile public.user_profiles; glass jsonb; outcome text; session_data jsonb; refusal text;
$m$,
$m$i.ip_address=p_ip_address
      AND i.verify_failures$m$,
$m$i(ip_address,verify_failures,verify_window) VALUES (p_ip_address,1,now())$m$
], ARRAY[
$m$DECLARE phone text; profile public.user_profiles; glass jsonb; outcome text; session_data jsonb; refusal text;
  -- WH-767 (migration 318): all addresses of one IPv6 line are one source; the session and the records keep the full address.
  v_source inet := warehouse_security.address_line(p_ip_address);
$m$,
$m$i.ip_address=v_source
      AND i.verify_failures$m$,
$m$i(ip_address,verify_failures,verify_window) VALUES (v_source,1,now())$m$
]);

SELECT pg_temp.patch_function('public.redeem_pairing_code(text, text, text, text)'::regprocedure, ARRAY[
$m$ v_session jsonb; v_auth uuid;
BEGIN
$m$,
$m$ WHERE ip = v_ip AND at > now() - interval '10 minutes'$m$,
$m$ warehouse_security.pairing_attempts (ip) VALUES (v_ip);$m$
], ARRAY[
$m$ v_session jsonb; v_auth uuid;
  -- WH-767 (migration 318): all addresses of one IPv6 line share the tries; the session and the audit log keep the full address.
  v_source text := warehouse_security.address_line_text(v_ip);
BEGIN
$m$,
$m$ WHERE ip = v_source AND at > now() - interval '10 minutes'$m$,
$m$ warehouse_security.pairing_attempts (ip) VALUES (v_source);$m$
]);

-- ===== the counts of today =====
-- A second run finds nothing: the rows that are left are lines.
WITH gone AS (
  DELETE FROM public.ip_rate_limits WHERE ip_address <> warehouse_security.address_line(ip_address)
  RETURNING warehouse_security.address_line(ip_address) AS line, created_at, updated_at,
    CASE WHEN last_reset_hour >= now() - interval '1 hour' THEN COALESCE(hourly_count, 0) ELSE 0 END AS sends, COALESCE(last_reset_hour, now()) AS sends_from,
    CASE WHEN verify_window >= now() - interval '1 hour' THEN verify_failures ELSE 0 END AS failures, verify_window AS failures_from
)
INSERT INTO public.ip_rate_limits(ip_address, hourly_count, last_reset_hour, created_at, updated_at, verify_failures, verify_window)
SELECT line, max(sends), (array_agg(sends_from ORDER BY sends DESC, sends_from DESC))[1], min(created_at), max(updated_at),
  max(failures), (array_agg(failures_from ORDER BY failures DESC, failures_from DESC))[1]
FROM gone GROUP BY line;

WITH gone AS (
  DELETE FROM warehouse_security.otp_trusted_sources WHERE ip_address <> warehouse_security.address_line(ip_address)
  RETURNING phone_number, warehouse_security.address_line(ip_address) AS line, last_verified
)
INSERT INTO warehouse_security.otp_trusted_sources(phone_number, ip_address, last_verified)
SELECT phone_number, line, max(last_verified) FROM gone GROUP BY phone_number, line;

UPDATE warehouse_security.pairing_attempts SET ip = warehouse_security.address_line_text(ip) WHERE ip <> warehouse_security.address_line_text(ip);

COMMENT ON COLUMN public.ip_rate_limits.ip_address IS 'The source: warehouse_security.address_line of the caller''s address (WH-767).';
COMMENT ON COLUMN warehouse_security.otp_trusted_sources.ip_address IS 'The source: warehouse_security.address_line of the caller''s address (WH-767).';
COMMENT ON COLUMN warehouse_security.pairing_attempts.ip IS 'The source: warehouse_security.address_line_text of the caller''s address (WH-767).';

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
