-- Migration 324 (topic "register_number_letter", WH-809): a facility whose paper register prints one letter more than the app's GRN number has
-- (AA283 on the paper, A0283 in the app) says once which letter that is. A page read from a photo (WH-706) then gets the app's own number.
--
--  1. warehouse_security.document_numbering.paper_letter: that letter, one capital letter or NULL (none, as every facility starts). Only the
--     GRN row can hold one. It has a meaning with the scheme `letters` only, but is kept whatever the scheme is, so it is there again when
--     that format is chosen again.
--  2. The rule carries it as `paper_letter`, only while there is one: with none every answer, the history and the phones' copies are as before.
--     A change of it alone is a change: it is saved, stands in the history and reaches the phones as every change of a rule does.
--  3. apply_document_numbering takes `paper_letter` in a `letters` rule for GRNs: a capital letter, or null or '' for none. Left out it stays
--     as it is stored, also when the scheme changes: an app or a setup.sh that does not know it never empties it.
--  4. warehouse_security.grn_number_from_paper(p_read): the number to fill in for what was read, and whether the person should look at it.
--  5. register_photo_check(p_gr_no) answers that as `fill`, with whether a GRN has the number to fill in. No signature changes, and what it
--     answered before stays, about the number as it was sent. So the order of the restarts in an upgrade does not matter: a read-grn-page from
--     before this migration passes over `fill`, and the new one fills in the number as read while there is no `fill`.
--
-- Nothing else reads the letter: a number typed by hand, the number offered next and the numbers of saved GRNs are as before.
--
-- apply_document_numbering is patched by text with a marker count (migrations 162, 175 and 190 patched it too). One that already carries this
-- change (its 'WH-809' comment) is left alone, so a second run changes nothing. The helper is dropped at the end.

-- ===== 1. the letter =====
ALTER TABLE warehouse_security.document_numbering ADD COLUMN IF NOT EXISTS paper_letter text;
ALTER TABLE warehouse_security.document_numbering DROP CONSTRAINT IF EXISTS document_numbering_paper_letter_check;
ALTER TABLE warehouse_security.document_numbering ADD CONSTRAINT document_numbering_paper_letter_check
  CHECK (paper_letter IS NULL OR (document_type = 'grn' AND paper_letter ~ '^[A-Z]$'));
COMMENT ON COLUMN warehouse_security.document_numbering.paper_letter IS
  'Migration 324 (WH-809): the letter the paper GRN register prints before the app''s own number (A: AA283 is A0283); NULL for none. GRN row only; used only with the scheme letters, kept with every scheme.';

-- ===== 2. the rule, and its history =====
CREATE OR REPLACE FUNCTION warehouse_security.document_rule_json(r warehouse_security.document_numbering) RETURNS jsonb
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'pg_catalog'
    AS $$
  SELECT jsonb_build_object('scheme', r.scheme, 'prefix', r.prefix, 'width', r.width, 'start', r.start,
                            'first_letter', r.first_letter, 'per_letter', r.per_letter, 'check', r."check")
         -- WH-809: only while there is one.
         || jsonb_strip_nulls(jsonb_build_object('paper_letter', r.paper_letter))
$$;

CREATE OR REPLACE TRIGGER log_document_numbering AFTER UPDATE ON warehouse_security.document_numbering FOR EACH ROW
  WHEN (ROW(OLD.scheme, OLD.prefix, OLD.width, OLD.start, OLD.first_letter, OLD.per_letter, OLD."check", OLD.paper_letter)
        IS DISTINCT FROM ROW(NEW.scheme, NEW.prefix, NEW.width, NEW.start, NEW.first_letter, NEW.per_letter, NEW."check", NEW.paper_letter))
  EXECUTE FUNCTION warehouse_security.log_document_numbering();

-- ===== 3. setting it =====
DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-809' IN v_def) > 0 THEN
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

SELECT pg_temp.patch_function('warehouse_security.apply_document_numbering(text, jsonb, uuid)'::regprocedure, ARRAY[
$m$    v_allowed := ARRAY['scheme', 'first_letter', 'width', 'per_letter', 'check'];$m$,
$m$    r_new.per_letter := (p_rule->>'per_letter')::integer;
  END IF;$m$,
$m$"check" = r_new."check", updated_by = p_by$m$,
$m$     AND ROW(scheme, prefix, width, start, first_letter, per_letter, "check")
         IS DISTINCT FROM ROW(r_new.scheme, r_new.prefix, r_new.width, r_new.start, r_new.first_letter, r_new.per_letter, r_new."check");$m$
], ARRAY[
$m$    v_allowed := ARRAY['scheme', 'first_letter', 'width', 'per_letter', 'check']
      || CASE WHEN p_type = 'grn' THEN ARRAY['paper_letter'] ELSE ARRAY[]::text[] END;$m$,
$m$    r_new.per_letter := (p_rule->>'per_letter')::integer;
  END IF;
  -- WH-809 (migration 324): the letter the paper prints before the app's GRN number. Left out it stays as stored, whatever the scheme.
  IF p_rule ? 'paper_letter' THEN
    IF jsonb_typeof(p_rule->'paper_letter') NOT IN ('string', 'null') OR (p_rule->>'paper_letter') !~ '^[A-Z]?$' THEN
      RAISE EXCEPTION 'The extra letter on the paper must be one capital letter, or empty.' USING ERRCODE = '22023';
    END IF;
    r_new.paper_letter := NULLIF(p_rule->>'paper_letter', '');
  END IF;$m$,
$m$"check" = r_new."check", paper_letter = r_new.paper_letter, updated_by = p_by$m$,
$m$     AND ROW(scheme, prefix, width, start, first_letter, per_letter, "check", paper_letter)
         IS DISTINCT FROM ROW(r_new.scheme, r_new.prefix, r_new.width, r_new.start, r_new.first_letter, r_new.per_letter, r_new."check", r_new.paper_letter);$m$
]);

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

-- ===== 4. from the paper's number to the app's =====
-- p_read is what stands on the page: the printed prefix and the written number joined, in capitals, without spaces. NULL when the letter has no
-- effect (none stored, another scheme) or nothing was read; otherwise {number, mark}. A hyphen is left out for the rule. Examples: letter A,
-- 4 digits, 1000 numbers per letter.
--   AA283  the extra letter, the app's own letter and the number                                          A0283
--   AB283  the same, but B is not the letter in use, nor the next one after a full one                    B0283, mark
--   AA4283 the same, but no letter has such a number (0, or above the numbers per letter)                 A4283, mark
--   A283   the extra letter is missing                                                                    A0283, mark
--   283    anything else                                                                                  as read, mark
-- The letters that fit are the one of the number offered next (document_number_suggestion: the letter in use, or the one after it when it is full,
-- or the rule's first letter with no number in use) and the letter in use itself, full or not (letter_series).
CREATE OR REPLACE FUNCTION warehouse_security.grn_number_from_paper(p_read text) RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO 'pg_catalog', 'public'
    AS $$
DECLARE
  r warehouse_security.document_numbering;
  v_text text := replace(p_read, '-', '');
  v_extra boolean;
  v_letter text;
  v_n integer;
  v_mark boolean;
BEGIN
  SELECT * INTO r FROM warehouse_security.document_numbering WHERE document_type = 'grn';
  IF p_read IS NULL OR r.paper_letter IS NULL OR r.scheme <> 'letters' THEN RETURN NULL; END IF;
  v_extra := v_text ~ ('^' || r.paper_letter || '[A-Z][0-9]{1,7}$');
  IF v_extra THEN v_text := substr(v_text, 2); END IF;
  IF v_text !~ '^[A-Z][0-9]{1,7}$' THEN RETURN jsonb_build_object('number', p_read, 'mark', true); END IF;
  v_letter := left(v_text, 1);
  v_n := substr(v_text, 2)::integer;
  v_mark := NOT v_extra OR v_n NOT BETWEEN 1 AND r.per_letter;
  IF NOT v_mark THEN
    v_mark := v_letter IS DISTINCT FROM left(warehouse_security.document_number_suggestion('grn', NULL, NULL)->>'number', 1)
          AND v_letter IS DISTINCT FROM warehouse_security.letter_series('grn', r.first_letter)->>'letter';
  END IF;
  RETURN jsonb_build_object('number', v_letter || warehouse_security.pad_digits(v_n, r.width), 'mark', v_mark);
END $$;
ALTER FUNCTION warehouse_security.grn_number_from_paper(text) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_security.grn_number_from_paper(text) FROM PUBLIC, anon, authenticated, service_role;

-- ===== 5. the check of a page's number =====
CREATE OR REPLACE FUNCTION public.register_photo_check(p_gr_no text DEFAULT NULL) RETURNS jsonb
 LANGUAGE plpgsql STABLE
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE
  v_limit integer;
  v_used integer;
  v_fill jsonb;
BEGIN
  PERFORM warehouse_security.authorize_rpc('register_photo_check', jsonb_build_object());
  v_limit := warehouse_security.register_photo_limit();
  v_used := COALESCE((SELECT r.reads FROM warehouse_security.register_photo_reads r
                       WHERE r.user_id = auth.uid() AND r.day = warehouse_security.business_date(now())), 0);
  -- WH-809: the facility's own number for what was read; NULL where its paper has no extra letter.
  v_fill := warehouse_security.grn_number_from_paper(p_gr_no);
  v_fill := v_fill || jsonb_build_object('number_used', EXISTS (SELECT 1 FROM public.goodsreceived g WHERE g.gr_no = v_fill->>'number'));
  RETURN jsonb_build_object('success', true, 'data', jsonb_build_object(
    'limit', v_limit, 'used', v_used, 'reached', v_used >= v_limit,
    'number_used', CASE WHEN p_gr_no IS NOT NULL THEN EXISTS (SELECT 1 FROM public.goodsreceived g WHERE g.gr_no = p_gr_no) END)
    || jsonb_strip_nulls(jsonb_build_object('fill', v_fill)));
END $function$;
COMMENT ON FUNCTION public.register_photo_check(text) IS
  'WH-706 (migration 288): whether the caller may read a register page and has reached the day''s limit; with a number, whether a GRN has it, deleted ones included (the rule of save_grn). WH-809 (migration 324): where the facility''s paper prints an extra letter, fill has the app''s own number for it, whether to mark it and whether a GRN has it. Writes nothing.';

NOTIFY pgrst, 'reload schema';
