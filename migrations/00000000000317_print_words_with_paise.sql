-- Migration 317 (topic "print_words_with_paise", WH-756): the amount in words on the pre-printed invoice names the paise. Fault S35 of the
-- security review.
--
-- get_invoice_range_for_print turned the total into a whole number first, which also rounds: 9,884.50 was written "Nine Thousand Eight
-- Hundred Eighty Five only", more than the figure beside it. warehouse_security.amount_in_words writes rupees and paise:
-- "Nine Thousand Eight Hundred Eighty Four and Fifty Paise only", "... and One Paisa only", and "Zero and Fifty Paise only" below a rupee.
-- An amount without paise reads as before (convert_number_to_words). GRN and dispatch forms print whole quantities in words, no amounts, and
-- do not change.
--
-- The line for a discount or surcharge on the form is in the print program (functions/print-invoice-preprinted); the answer has had
-- "discount" all along. Keys, order and grants of the answer do not change. A second run changes nothing; the helper is dropped at the end.

CREATE OR REPLACE FUNCTION warehouse_security.amount_in_words(p_amount numeric) RETURNS text
 LANGUAGE plpgsql STABLE
 SET search_path TO 'pg_catalog', 'public', 'pg_temp'  -- convert_number_to_words calls its helpers in public without the schema.
AS $$
DECLARE
  v_amount numeric := round(COALESCE(p_amount, 0), 2);
  v_paise integer := ((v_amount - trunc(v_amount)) * 100)::integer;
  v_words text := public.convert_number_to_words(trunc(v_amount)::integer);
BEGIN
  IF v_paise <= 0 THEN
    RETURN v_words;
  END IF;
  RETURN regexp_replace(v_words, ' only$', '') || ' and '
    || regexp_replace(public.convert_number_to_words(v_paise), ' only$', '')
    || CASE WHEN v_paise = 1 THEN ' Paisa' ELSE ' Paise' END || ' only';
END $$;
COMMENT ON FUNCTION warehouse_security.amount_in_words(numeric) IS
  'WH-756: an amount in words with its paise, for the pre-printed invoice; without paise the words of convert_number_to_words.';
REVOKE ALL ON FUNCTION warehouse_security.amount_in_words(numeric) FROM PUBLIC, anon, authenticated;

DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-756' IN v_def) > 0 THEN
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

SELECT pg_temp.patch_function('public.get_invoice_range_for_print(text, text, integer, integer)'::regprocedure, ARRAY[
$a$'inwords', convert_number_to_words(COALESCE(iwi.total, 0)::integer),$a$], ARRAY[
$b$'inwords', warehouse_security.amount_in_words(iwi.total::numeric),  -- WH-756: with the paise.$b$]);

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
