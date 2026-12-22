-- Migration 287: GRN number clash notices (WH-693, topic "grn_number_clash_notice"). Spec product/specs/grn-number-offline-clash-draft.md,
-- steps 7 to 12 and 15. It changes the signature that migration 228 left for save_grn.
--
-- What it does:
--  1. public.grn_number_clash_notices: the server's record that a queued new GRN was refused because its number was already used, written
--     by save_grn only for an app that keeps such a GRN as a draft on the phone (p_keeps_draft). It holds the notice's fields only: the
--     request key and digest, the refused number, the GRN that holds the number (id, date, customer), who recorded the refused GRN,
--     its customer, when it was recorded and refused, from which phone, and, once the draft is saved, the GRN it was saved as. Never the
--     refused GRN's lines, photos or other values. A draft refused again for its number gets its own row (its own request key) linked to
--     the first (first_notice_id); the first row's refused_at is the start of the 14 days. Rows are never deleted. No grant to any app role
--     and no policy: read and written only by save_grn and the functions of later WH-693 topics.
--  2. warehouse_security.grn_clash_answer(notice id): the NUMBER_TAKEN answer of a notice, the same the first time and on a repeat. The
--     holder's customer name is in it only when the caller may open that customer (user_accessible_customers).
--  3. save_grn gains the trailing parameters p_keeps_draft boolean DEFAULT false, p_device_name text DEFAULT NULL and
--     p_replaces_request_key text DEFAULT NULL (the old 20-argument function is dropped); none is part of the request digest. The body is
--     the definition file's (migrations/definitions/save_grn.sql). Without p_keeps_draft every answer is today's.
--  4. hold_items: a newGrn item whose request key has a clash notice of the same person is answered
--     {request_key, reason: 'CLASH_KEPT_AS_DRAFT'} and nothing is written for it (the phone keeps it as a draft; the holding list never
--     gets a second copy). The key of another person's notice is answered REQUEST_KEY_REUSED, as a held key of another person is.
--     Patched with migration 191's pg_temp.patch_function, dropped right after.
--  5. public.get_grn_number_clashes(p_limit, p_offset): the notices for administrators and supervisors (one row per draft, first
--     refused less than 14 days ago), read only.
--  6. warehouse_sync.settings_rows: staff receive the GRN numbering rule (not dispatch or invoice), and one feed entry brings the changed
--     'numbering' row to copies that exist (feed format stays 8).
-- No role is created, altered or dropped.

-- ===== 1. the table =====
CREATE TABLE public.grn_number_clash_notices (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  request_key          text NOT NULL UNIQUE,
  request_digest       text NOT NULL,
  first_notice_id      uuid REFERENCES public.grn_number_clash_notices(id),
  refused_number       text NOT NULL,
  holder_grn_id        uuid REFERENCES public.goodsreceived(id) ON DELETE SET NULL,
  holder_grn_date      timestamptz,
  holder_customer_id   uuid REFERENCES public.customers(id) ON DELETE SET NULL,
  holder_customer_name text,
  recorded_by          uuid NOT NULL REFERENCES public.user_profiles(id),
  customer_id          uuid REFERENCES public.customers(id) ON DELETE SET NULL,
  customer_name        text,
  recorded_at          timestamptz,
  refused_at           timestamptz NOT NULL DEFAULT now(),
  device_name          text CHECK (char_length(device_name) <= 100),
  saved_grn_id         uuid REFERENCES public.goodsreceived(id) ON DELETE SET NULL,
  saved_grn_number     text,
  saved_at             timestamptz,
  CHECK (first_notice_id IS DISTINCT FROM id)
);
ALTER TABLE public.grn_number_clash_notices OWNER TO supabase_admin;
ALTER TABLE public.grn_number_clash_notices ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.grn_number_clash_notices FROM PUBLIC, anon, authenticated, service_role;
CREATE INDEX grn_number_clash_notices_first ON public.grn_number_clash_notices (first_notice_id) WHERE first_notice_id IS NOT NULL;
CREATE INDEX grn_number_clash_notices_refused ON public.grn_number_clash_notices (refused_at, id) WHERE first_notice_id IS NULL;
CREATE INDEX grn_number_clash_notices_recorder ON public.grn_number_clash_notices (recorded_by);
CREATE INDEX grn_number_clash_notices_holder ON public.grn_number_clash_notices (holder_grn_id) WHERE holder_grn_id IS NOT NULL;
CREATE INDEX grn_number_clash_notices_saved ON public.grn_number_clash_notices (saved_grn_id) WHERE saved_grn_id IS NOT NULL;
CREATE INDEX grn_number_clash_notices_customer ON public.grn_number_clash_notices (customer_id) WHERE customer_id IS NOT NULL;
CREATE INDEX grn_number_clash_notices_holder_customer ON public.grn_number_clash_notices (holder_customer_id) WHERE holder_customer_id IS NOT NULL;
COMMENT ON TABLE public.grn_number_clash_notices IS
  'WH-693: a queued new GRN refused because its number was used, kept as a draft on the recorder''s phone. Notice fields only, never the GRN''s lines or photos. Rows are never deleted; first_notice_id links a draft''s later refusals to its first. No app role reads it directly.';

-- ===== 2. the answer of a notice =====
CREATE FUNCTION warehouse_security.grn_clash_answer(p_notice uuid) RETURNS jsonb
  LANGUAGE plpgsql STABLE SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $$
DECLARE
  v_n record;
  v_first timestamptz;
BEGIN
  SELECT n.* INTO v_n FROM public.grn_number_clash_notices n WHERE n.id = p_notice;
  IF NOT FOUND THEN
    RETURN NULL;
  END IF;
  SELECT f.refused_at INTO v_first FROM public.grn_number_clash_notices f WHERE f.id = COALESCE(v_n.first_notice_id, v_n.id);
  RETURN warehouse_security.refuse('NUMBER_TAKEN', 'GRN number already exists: ' || v_n.refused_number,
    jsonb_build_object(
      'number', v_n.refused_number,
      'draft', true,
      'notice_id', v_n.id,
      'first_notice_id', COALESCE(v_n.first_notice_id, v_n.id),
      'refused_at', v_n.refused_at,
      'first_refused_at', v_first,
      'holder', jsonb_build_object(
        'grn_id', v_n.holder_grn_id,
        'gr_no', v_n.refused_number,
        'date', v_n.holder_grn_date,
        -- WH-693 Q7: the other GRN's customer only for a caller who may open that customer.
        'customer_name', CASE WHEN v_n.holder_customer_id = ANY (public.user_accessible_customers()) THEN v_n.holder_customer_name END)));
END $$;
ALTER FUNCTION warehouse_security.grn_clash_answer(uuid) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_security.grn_clash_answer(uuid) FROM PUBLIC, anon, authenticated, service_role;

-- ===== 3. save_grn: the trailing p_keeps_draft, p_device_name, p_replaces_request_key =====
DROP FUNCTION public.save_grn(character varying, timestamp with time zone, uuid, character varying, uuid, character varying, uuid, character varying, character varying, character varying, boolean, character varying, jsonb, jsonb, text, character varying, jsonb, boolean, boolean, timestamp with time zone);

-- The new signature. The body is the definition file's (migrations/definitions/save_grn.sql, applied after the numbered files, as for every
-- function that has one, with its grants); this one only exists so that the signature does.
CREATE FUNCTION public.save_grn(p_gr_no character varying, p_date timestamp with time zone, p_customer_id uuid, p_customer_name character varying, p_sender_id uuid DEFAULT NULL::uuid, p_sender_name character varying DEFAULT NULL::character varying, p_supervisor_id uuid DEFAULT NULL::uuid, p_supervisor_name character varying DEFAULT NULL::character varying, p_registration character varying DEFAULT NULL::character varying, p_note character varying DEFAULT NULL::character varying, p_leon boolean DEFAULT false, p_pricing_mode character varying DEFAULT NULL::character varying, p_items jsonb DEFAULT '[]'::jsonb, p_images jsonb DEFAULT '[]'::jsonb, p_idempotency_key text DEFAULT NULL::text, p_duration_mode character varying DEFAULT 'legacy'::character varying, p_rates jsonb DEFAULT NULL::jsonb, p_warn_duplicate boolean DEFAULT false, p_issue_number boolean DEFAULT false, p_recorded_at timestamp with time zone DEFAULT NULL::timestamp with time zone, p_keeps_draft boolean DEFAULT false, p_device_name text DEFAULT NULL::text, p_replaces_request_key text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'extensions', 'utils', 'pg_temp'
 SET jit TO 'off'
AS $function$
BEGIN
  RAISE EXCEPTION 'save_grn: the definition of migrations/definitions/save_grn.sql has not been applied';
END
$function$;

REVOKE ALL ON FUNCTION public.save_grn(character varying, timestamp with time zone, uuid, character varying, uuid, character varying, uuid, character varying, character varying, character varying, boolean, character varying, jsonb, jsonb, text, character varying, jsonb, boolean, boolean, timestamp with time zone, boolean, text, text) FROM PUBLIC, anon, authenticated, service_role;

-- ===== 4. hold_items: a GRN refused for its number is kept as a draft, not held =====
-- Migration 191's helper: every marker must match once, and no replacement may contain its own marker.
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF array_length(p_old, 1) IS DISTINCT FROM array_length(p_new, 1) THEN
    RAISE EXCEPTION '%: the marker list and the replacement list differ in length', p_function;
  END IF;
  FOR i IN 1 .. array_length(p_old, 1) LOOP
    IF position(p_old[i] IN p_new[i]) > 0 THEN
      RAISE EXCEPTION '%: the replacement of marker % contains the marker', p_function, i;
    END IF;
    v_count := (length(v_def) - length(replace(v_def, p_old[i], ''))) / length(p_old[i]);
    IF v_count <> 1 THEN
      RAISE EXCEPTION '%: expected marker % once, found % times', p_function, i, v_count;
    END IF;
    v_def := replace(v_def, p_old[i], p_new[i]);
  END LOOP;
  EXECUTE v_def;
END $$;

-- After the repeated-key answer (an item already held keeps its first answer), before anything of the item is written.
SELECT pg_temp.patch_function('public.hold_items(jsonb, uuid, text)'::regprocedure, ARRAY[
$m$      CONTINUE;
    END IF;

    v_parent := NULL;$m$
], ARRAY[
$m$      CONTINUE;
    END IF;

    -- WH-693: a new GRN refused for its number with a clash notice is kept as a draft on the recorder's phone, so it is never held
    -- as well: answered CLASH_KEPT_AS_DRAFT, nothing written. The key of another person's notice is refused as a reused key.
    IF v_kind = 'newGrn' AND EXISTS (SELECT 1 FROM public.grn_number_clash_notices n WHERE n.request_key = v_key) THEN
      v_answers[v_ord] := jsonb_build_object('request_key', v_key, 'reason',
        CASE WHEN EXISTS (SELECT 1 FROM public.grn_number_clash_notices n WHERE n.request_key = v_key AND n.recorded_by = v_recorder)
             THEN 'CLASH_KEPT_AS_DRAFT' ELSE 'REQUEST_KEY_REUSED' END);
      CONTINUE;
    END IF;
    v_parent := NULL;$m$
]);

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

-- ===== 5. the administrator's read: get_grn_number_clashes =====
-- Administrators and supervisors (authorize_rpc admits them; staff and customer accounts are refused by its final ELSE, and the body
-- checks the role again). One row per draft: its first notice, refused less than 14 days ago, newest first, with the latest refusal's
-- number, holder, phone and customer, and the GRN the draft was saved as (save_grn marks the first notice). {success, rows, total}.
CREATE FUNCTION public.get_grn_number_clashes(p_limit integer DEFAULT 50, p_offset integer DEFAULT 0)
    RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_limit integer := LEAST(GREATEST(COALESCE(p_limit, 50), 1), 200);
  v_offset integer := GREATEST(COALESCE(p_offset, 0), 0);
  v_since timestamptz := now() - interval '14 days';
  v_rows jsonb;
  v_total bigint;
BEGIN
  PERFORM warehouse_security.authorize_rpc('get_grn_number_clashes', jsonb_build_object('p_limit', p_limit, 'p_offset', p_offset));
  IF COALESCE(warehouse_security.active_role(), '') NOT IN ('admin', 'supervisor') THEN
    RAISE EXCEPTION 'Administrator or supervisor required' USING ERRCODE = '42501';
  END IF;
  SELECT count(*) INTO v_total
    FROM public.grn_number_clash_notices f WHERE f.first_notice_id IS NULL AND f.refused_at > v_since;
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', pg.id,
           'number', l.refused_number,
           'first_refused_at', pg.refused_at,
           'refused_at', l.refused_at,
           'holder', jsonb_build_object('grn_id', l.holder_grn_id, 'gr_no', l.refused_number, 'date', l.holder_grn_date,
                                        'customer_name', l.holder_customer_name),
           'recorded_by', jsonb_build_object('id', pg.recorded_by, 'name', p.name),
           'customer_id', l.customer_id,
           'customer_name', l.customer_name,
           'recorded_at', l.recorded_at,
           'device_name', l.device_name,
           'saved', CASE WHEN pg.saved_at IS NOT NULL THEN
                      jsonb_build_object('grn_id', pg.saved_grn_id, 'gr_no', pg.saved_grn_number, 'at', pg.saved_at) END)
         ORDER BY pg.refused_at DESC, pg.id), '[]'::jsonb)
    INTO v_rows
    FROM (SELECT f.* FROM public.grn_number_clash_notices f
           WHERE f.first_notice_id IS NULL AND f.refused_at > v_since
           ORDER BY f.refused_at DESC, f.id LIMIT v_limit OFFSET v_offset) pg
    CROSS JOIN LATERAL (
      SELECT n.* FROM public.grn_number_clash_notices n
       WHERE n.id = pg.id OR n.first_notice_id = pg.id
       ORDER BY n.refused_at DESC, (n.first_notice_id IS NOT NULL) DESC, n.id DESC LIMIT 1) l
    LEFT JOIN public.user_profiles p ON p.id = pg.recorded_by;
  RETURN jsonb_build_object('success', true, 'rows', v_rows, 'total', v_total);
END $$;
ALTER FUNCTION public.get_grn_number_clashes(integer, integer) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION public.get_grn_number_clashes(integer, integer) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_grn_number_clashes(integer, integer) TO authenticated, service_role;
COMMENT ON FUNCTION public.get_grn_number_clashes(integer, integer) IS
  'WH-693: GRN number clash notices (administrators and supervisors, read only): one row per draft refused for its number less than 14 days ago, newest first, with the latest refused number, holder and saved GRN; {success, rows, total}.';

-- ===== 6. staff phones receive the GRN numbering rule =====
-- The 'numbering' settings row of the sync feed (migrations 209 and 220 left this text). For staff the GRN entry is now the rule
-- document_number_suggestion reads (scheme, prefix, width, start, first_letter, per_letter, check) with fy_reset and server_issues, so a
-- staff phone with no connection can show the next GRN number (Product, Q1 of WH-693; replaces "Product, Q2" of migration 209 for the
-- GRN rule only). Staff still receive of the dispatch and invoice numbering only server_issues, and never updated_at or updated_by.
-- Nothing changes what any role may set: set_document_numbering stays as it was. Administrators and supervisors receive what they did.
CREATE OR REPLACE FUNCTION warehouse_sync.settings_rows(p_role text) RETURNS TABLE(id text, body jsonb)
 LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp
AS $$
  SELECT 'charging_rule', warehouse_security.charging_rule_json(r)
           || jsonb_build_object('invoice_as_goods_leave', r.invoice_as_goods_leave, 'updated_at', r.updated_at, 'updated_by', r.updated_by)
    FROM warehouse_security.charging_rule r WHERE r.id AND p_role = 'admin'
  UNION ALL
  SELECT 'numbering', jsonb_object_agg(n.document_type, CASE WHEN p_role IN ('admin', 'supervisor')
           THEN warehouse_security.document_rule_json(n) || jsonb_build_object('fy_reset', n.fy_reset, 'server_issues', n.scheme <> 'free',
                  'updated_at', n.updated_at, 'updated_by', n.updated_by)
           WHEN n.document_type = 'grn'
           THEN warehouse_security.document_rule_json(n) || jsonb_build_object('fy_reset', n.fy_reset, 'server_issues', n.scheme <> 'free')
           ELSE jsonb_build_object('server_issues', n.scheme <> 'free') END)
    FROM warehouse_security.document_numbering n WHERE p_role IN ('admin', 'supervisor', 'staff') HAVING count(*) > 0
  UNION ALL
  SELECT 'rack_presets', warehouse_security.rack_presets_json() WHERE p_role IN ('admin', 'supervisor', 'staff')
  UNION ALL
  SELECT 'gst_details', jsonb_build_object('data', warehouse_security.gst_settings()
           || jsonb_build_object('saved_by_name', (SELECT p.name FROM public.user_profiles p
                                                    WHERE p.id::text = warehouse_security.gst_settings()->>'saved_by'),
                                 'states', (SELECT jsonb_agg(jsonb_build_object('code', s.code, 'name', s.name) ORDER BY s.name)
                                              FROM warehouse_security.gst_state_list() s)))
    WHERE p_role = 'admin'
  UNION ALL
  SELECT 'bills_allowed', jsonb_build_object('allowed', warehouse_security.bills_allowed()) WHERE p_role IN ('admin', 'supervisor', 'staff')
$$;
ALTER FUNCTION warehouse_sync.settings_rows(text) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_sync.settings_rows(text) FROM PUBLIC, anon, authenticated, service_role;

-- Copies that exist receive the changed row: one change of the 'numbering' setting in the feed, as a change of a rule logs it
-- (log_change, document_numbering). The payload only gains keys for staff, so the feed format stays 8 and no phone reloads everything.
SELECT warehouse_sync.log_entry('settings', 'numbering', 'U', NULL, NULL, NULL, NULL);

NOTIFY pgrst, 'reload schema';
