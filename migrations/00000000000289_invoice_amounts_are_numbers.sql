-- Migration 289: an invoice amount is always a number (topic "invoice_amounts_are_numbers", WH-727).
--
-- PostgreSQL's numeric type accepts the special value NaN ("not a number"). save_invoice refused it as a discount (validate_invoice_input:
-- NaN sorts above every number, so it fails the upper bound), update_invoice did not: a request written by hand stored it, the total became
-- NaN, every sum that holds that invoice (dues, reports) became NaN, and record_payment took any amount, because no amount is more than NaN.
--
--  1. update_invoice checks the discount with the same function as the first save (validate_invoice_input), before anything is read or
--     written, and answers the same: {success:false, error:'Invalid invoice data', validation_errors:[...]}. A discount sent as an empty
--     text stays "no discount", as before. So an edit now also keeps the range of the first save (-99999999 to 99999999).
--  2. The table refuses NaN in its four amounts, whoever writes (invoice_amounts_are_numbers). numeric(12,2) already refuses infinity.
--     chk_invoice_total_nonneg does not: NaN >= 0 is true.
--  3. Looked at and left alone, because they refuse NaN already: a line's charge, labour rate and tax (recalculate_invoice_header, upper
--     bound; the save is rolled back), the quantity (dispatch_trl.disp_qty, an integer), months and days (worked out by the server), the
--     expected total (compared only when it is a JSON number, and JSON has no NaN), a payment's amount (more than what is due, now that the
--     due is always a number).
--
-- The guard refuses, changing nothing, while an invoice already holds such a value, and names it: nobody but the facility knows the right
-- discount. The rehearsal of the upgrade (scripts/upgrade-rehearse.sh) shows only the ERROR line, so everything is in that line, and it
-- reads the newest verified backup, so the message asks for a new one. Editing such an invoice in the app repairs it, on the old release too.
--
-- Locks: ACCESS EXCLUSIVE on invoice for one scan of the table. No role, grant, column or signature changes.

-- GUARD-BEGIN
DO $guard$
DECLARE
  v_found text;
  v_count bigint;
BEGIN
  SELECT count(*), string_agg(format('%s of financial year %s%s', warehouse_security.invoice_label(b.inv_prefix, b.inv_no), b.inv_fin_year,
                                     CASE WHEN b.deleted_at IS NOT NULL THEN ' (deleted)' WHEN b.cancelled_at IS NOT NULL THEN ' (cancelled)' ELSE '' END),
                              ', ' ORDER BY b.inv_fin_year, b.inv_no) FILTER (WHERE b.n <= 20)
    INTO v_count, v_found
    FROM (SELECT i.*, row_number() OVER (ORDER BY i.inv_fin_year, i.inv_no) AS n
            FROM public.invoice i
           WHERE 'NaN'::numeric IN (i.discount, i.total, i.tax_amount, i.labour)) b;
  IF v_count > 0 THEN
    RAISE EXCEPTION '% invoice(s) hold an amount that is not a number (NaN): %. Nothing was changed. Open each invoice in the app, enter the right discount and save it (delete a cancelled one), then make and verify a new backup and run the upgrade again.',
      v_count, v_found || CASE WHEN v_count > 20 THEN ' and more' ELSE '' END;
  END IF;
END
$guard$;
-- GUARD-END

ALTER TABLE public.invoice ADD CONSTRAINT invoice_amounts_are_numbers
  CHECK (discount <> 'NaN'::numeric AND total <> 'NaN'::numeric AND tax_amount <> 'NaN'::numeric AND labour <> 'NaN'::numeric);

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

SELECT pg_temp.patch_function('public.update_invoice(uuid, jsonb, jsonb[])'::regprocedure, ARRAY[
$m$    v_discount NUMERIC(12,2);
    v_items_count INTEGER;$m$,
$m$    SELECT id INTO v_user_id FROM user_profiles WHERE auth_user_id = auth.uid();
    v_discount := COALESCE($m$
], ARRAY[
$m$    v_discount NUMERIC(12,2);
    v_validation_result jsonb;
    v_items_count INTEGER;$m$,
$m$    SELECT id INTO v_user_id FROM user_profiles WHERE auth_user_id = auth.uid();
    -- WH-727: the header is checked as the first save checks it (the discount is a number in its range), before anything is written.
    -- An empty text stays "no discount".
    v_validation_result := public.validate_invoice_input(
        p_invoice_data || jsonb_build_object('discount', NULLIF(p_invoice_data->>'discount', '')));
    IF NOT (v_validation_result->>'valid')::boolean THEN
        RETURN jsonb_build_object('success', false, 'error', 'Invalid invoice data',
                                  'validation_errors', v_validation_result->'errors');
    END IF;
    v_discount := COALESCE($m$
]);

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
