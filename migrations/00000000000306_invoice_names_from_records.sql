-- Migration 306 (topic "invoice_names_from_records", WH-749): the name after "Bill to" and the GRN number of an invoice come from the store's
-- records, and the prefix of a financial year is read from one invoice. Faults S19 (security review) and L41 (speed review).
--
--  1. S19: save_invoice and update_invoice stored customer_name and gr_no as the phone sent them, so a request made by hand could print
--     another name beside the customer's GSTIN. Both are now read here, and what the phone sends in these two fields is ignored (never refused,
--     so an older app works):
--       * a new invoice: customers.name of its customer and goodsreceived.gr_no of its GRN; a second GST document copies the first;
--       * an edit that keeps the customer keeps the name saved with the invoice, and one that keeps the GRN keeps the saved GRN number, as it
--         keeps the GSTIN, address and state (docs/INVOICE_RULES.md, "Saved documents keep what they were made with"); another customer or
--         another GRN is read as for a new invoice. An invoice that has no saved name gets the customer's.
--     Invoices that are already saved are not changed.
--  2. L41: invoice_prefix_for_year counted all invoices of the year, 2 to 4 times for each save. All invoices the app made in one financial
--     year carry one prefix (the insert trigger gives it, migration 175), so the invoice with the highest number tells it, found from the end
--     of unique_inv_no_per_year. Should a year hold two prefixes all the same (only a change by hand in the database can do that), the prefix
--     of its highest number goes on; before, it was the one most invoices had. Imported invoices do not count, as before.
--
-- Written against save_invoice_internal of migration 198 and update_invoice as migration 290 left it. No amount, answer, grant or signature
-- changes.

DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-749 (migration 306)' IN v_def) > 0 THEN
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

-- The two inserts (with and without an id from the phone) list the same columns.
SELECT pg_temp.patch_function('public.save_invoice_internal(uuid, jsonb, jsonb[])'::regprocedure, ARRAY[
$m$    v_stock_gr_no text;
$m$,
$m$    IF p_invoice_id IS NOT NULL THEN
        INSERT INTO invoice ($m$,
$m$            p_invoice_id,
            (p_invoice_data->>'inv_fin_year')::integer,
            (p_invoice_data->>'inv_no')::integer,
            v_new_gr_id,
            p_invoice_data->>'gr_no',
            (p_invoice_data->>'customer_id')::uuid,
            p_invoice_data->>'customer_name',
$m$,
$m$        ) VALUES (
            (p_invoice_data->>'inv_fin_year')::integer,
            (p_invoice_data->>'inv_no')::integer,
            v_new_gr_id,
            p_invoice_data->>'gr_no',
            (p_invoice_data->>'customer_id')::uuid,
            p_invoice_data->>'customer_name',
$m$
], ARRAY[
$m$    v_stock_gr_no text;
    v_customer_name text;
$m$,
$m$    -- WH-749 (migration 306): the customer's name and the GRN number are the store's; the two fields the phone sends are not used. A GRN that
    -- does not exist keeps what was sent, only so that the save is refused below with the same words as before.
    v_customer_name := (SELECT c.name FROM customers c WHERE c.id = (p_invoice_data->>'customer_id')::uuid);
    v_stock_gr_no := COALESCE(v_stock_gr_no, p_invoice_data->>'gr_no');

    IF p_invoice_id IS NOT NULL THEN
        INSERT INTO invoice ($m$,
$m$            p_invoice_id,
            (p_invoice_data->>'inv_fin_year')::integer,
            (p_invoice_data->>'inv_no')::integer,
            v_new_gr_id,
            v_stock_gr_no,
            (p_invoice_data->>'customer_id')::uuid,
            v_customer_name,
$m$,
$m$        ) VALUES (
            (p_invoice_data->>'inv_fin_year')::integer,
            (p_invoice_data->>'inv_no')::integer,
            v_new_gr_id,
            v_stock_gr_no,
            (p_invoice_data->>'customer_id')::uuid,
            v_customer_name,
$m$
]);

SELECT pg_temp.patch_function('public.update_invoice(uuid, jsonb, jsonb[])'::regprocedure, ARRAY[
$m$        gr_no = p_invoice_data->>'gr_no',
$m$,
$m$        customer_name = p_invoice_data->>'customer_name',
$m$
], ARRAY[
$m$        -- WH-749 (migration 306): the store's GRN number and customer's name, not the phone's; the saved ones stay while the GRN and the
        -- customer stay. A GRN that does not exist is refused by its foreign key, as before.
        gr_no = CASE WHEN invoice.gr_id = v_new_gr_id THEN invoice.gr_no ELSE COALESCE(v_stock_gr_no, p_invoice_data->>'gr_no') END,
$m$,
$m$        customer_name = CASE WHEN invoice.customer_id = (p_invoice_data->>'customer_id')::uuid AND invoice.customer_name IS NOT NULL
                             THEN invoice.customer_name
                             ELSE (SELECT c.name FROM customers c WHERE c.id = (p_invoice_data->>'customer_id')::uuid) END,
$m$
]);

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

CREATE OR REPLACE FUNCTION warehouse_security.invoice_prefix_for_year(p_fin_year integer) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
  -- WH-749 (migration 306): the year's highest number that the app gave; all of a year carry one prefix. Imported invoices do not count.
  SELECT COALESCE(
    (SELECT i.inv_prefix::text FROM public.invoice i WHERE i.inv_fin_year = p_fin_year AND i.import_batch_id IS NULL
      ORDER BY i.inv_no DESC LIMIT 1),
    (SELECT n.prefix FROM warehouse_security.document_numbering n WHERE n.document_type = 'invoice'),
    '')
$$;

NOTIFY pgrst, 'reload schema';
