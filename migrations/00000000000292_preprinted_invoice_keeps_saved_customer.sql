-- Migration 292 (topic "preprinted_invoice_keeps_saved_customer", WH-733): an invoice printed again on the pre-printed form
-- shows the customer's GSTIN and address it was made with. get_invoice_range_for_print read both from the customer's record of today, so
-- after a change of the customer the paper differed from the first print, the PDF and the accountant pack (docs/INVOICE_RULES.md, "Saved
-- documents keep what they were made with").
--  * A document made with the GST details saved (doc_type bill, bill_of_supply, tax_invoice, invoice_cum_bos) answers gst_customer_gstin and
--    gst_customer_address (migration 173), also when they are empty: the customer had none then. The saved address is
--    "address, city, PIN code" in one text, so city is NULL for these; the form has never printed the PIN code, so it is left out (Product).
--    The saved GSTIN is empty when the customer's was not a valid one: the form then prints none, like the PDF.
--  * An invoice made before the GST details (doc_type invoice) saved neither: it answers the customer's record, as before.
--  * The mobile number stays the customer's of today (it is not saved with a document). Keys, order, amounts and grants do not change.
-- Run twice, the patch fails on its count check. The pg_temp helper is dropped at the end.

DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[]);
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

SELECT pg_temp.patch_function('public.get_invoice_range_for_print(text, text, integer, integer)'::regprocedure, ARRAY[
$m$i.sgst_amount, i.gst_supplier_state,  -- Migration 173$m$,
$m$        SELECT id.*, c.address, c.city, c.mobile, c.gst as gstin
$m$,
$m$iwc.sgst_amount, iwc.gst_supplier_state$m$
], ARRAY[
$m$i.sgst_amount, i.gst_supplier_state, i.gst_customer_gstin, i.gst_customer_address,  -- Migration 173$m$,
$m$        -- WH-733: a document made with the GST details prints the customer's GSTIN and address saved with it (one text with the city; without
        -- its PIN code, which the form does not print); an older invoice saved neither and prints the customer's record.
        SELECT id.*,
            CASE WHEN id.doc_type = 'invoice' THEN c.address
                 ELSE NULLIF(regexp_replace(id.gst_customer_address, '(^|, )[0-9]{3} ?[0-9]{3}$', ''), '') END as address,
            CASE WHEN id.doc_type = 'invoice' THEN c.city END as city,
            c.mobile,
            CASE WHEN id.doc_type = 'invoice' THEN c.gst ELSE id.gst_customer_gstin END as gstin
$m$,
$m$iwc.sgst_amount, iwc.gst_customer_gstin, iwc.gst_customer_address, iwc.gst_supplier_state$m$
]);

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
