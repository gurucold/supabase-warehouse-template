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
-- No role is created, altered or dropped. No pg_temp helper is used.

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

NOTIFY pgrst, 'reload schema';
