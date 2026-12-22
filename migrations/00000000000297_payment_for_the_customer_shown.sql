-- Migration 297 (topic "payment_for_the_customer_shown", WH-775): a payment is recorded only for the customer the form showed.
--
-- An unpaid invoice may be moved to a GRN of another customer (update_invoice). record_payment was not told whose invoice the payment
-- form showed: a form that stayed open over such a move put customer A's payment on what was now customer B's invoice, and nobody was told.
--
-- record_payment gets a last parameter, p_expected_customer_id: the invoice's customer as the form showed it.
--   * NULL, the default: no check, as before. An older app does not send it and works as it did.
--   * Another customer than the invoice has now: INVOICE_OTHER_CUSTOMER (WH409) and nothing is recorded. The answer names the invoice and
--     no customer, neither the one before nor the one now.
--   * The same customer: the payment is checked as before, whatever else changed on the invoice (its GRN, number, date, lines or total).
-- Order: the stored answer of a repeated request first, as before, so a repeat after a lost answer gets the first answer wherever the
-- invoice is now; then the setting and the typed values; then, with lock 71040 and the invoice's row lock held, "not found", this check,
-- and only then "cancelled", the day and the amount due: those speak of an invoice that is no longer the one the person means.
-- update_invoice takes the same two locks, and WH-726 (migration 290) refuses to move a paid invoice to another customer: of a move and a
-- payment at the same moment, the second is refused.
--
-- update_payment and delete_payment stay as they are: they name the payment and its version, and an invoice with a payment keeps its
-- customer (WH-726).
--
-- The body is patched, not restated. The old signature is dropped: two overloads with defaults would make the older app's call ambiguous.
-- A second run finds no old signature and changes nothing. No table, role or right changes.

DO $patch$
DECLARE
  v_function regprocedure := to_regprocedure('public.record_payment(uuid,date,numeric,text,text,text)');
  v_def text;
  v_old text[] := ARRAY[
    $m$p_request_id text DEFAULT NULL::text)$m$,
    $m$  IF v_inv.cancelled_at IS NOT NULL THEN$m$
  ];
  v_new text[] := ARRAY[
    $m$p_request_id text DEFAULT NULL::text, p_expected_customer_id uuid DEFAULT NULL::uuid)$m$,
    $m$  -- WH-775: the invoice was moved to another customer after the form was opened. Before every check that speaks of the invoice as it is
  -- now. The answer names no customer.
  IF p_expected_customer_id IS NOT NULL AND v_inv.customer_id IS DISTINCT FROM p_expected_customer_id THEN
    RETURN warehouse_security.refuse('INVOICE_OTHER_CUSTOMER',
      'This invoice now belongs to another customer, so the payment was not recorded. Close this screen and check which invoice the payment is for.',
      jsonb_build_object('invoice_id', p_invoice_id, 'inv_no', v_inv.inv_no, 'inv_fin_year', v_inv.inv_fin_year,
                         'invoice_label', warehouse_security.invoice_label(v_inv.inv_prefix, v_inv.inv_no)));
  END IF;
  IF v_inv.cancelled_at IS NOT NULL THEN$m$
  ];
  v_count integer;
  i integer;
BEGIN
  IF v_function IS NULL THEN RETURN; END IF;
  v_def := pg_get_functiondef(v_function);
  FOR i IN 1 .. array_length(v_old, 1) LOOP
    v_count := (length(v_def) - length(replace(v_def, v_old[i], ''))) / length(v_old[i]);
    IF v_count <> 1 THEN
      RAISE EXCEPTION 'record_payment: expected marker % once, found % times', i, v_count;
    END IF;
    v_def := replace(v_def, v_old[i], v_new[i]);
  END LOOP;
  DROP FUNCTION public.record_payment(uuid, date, numeric, text, text, text);
  EXECUTE v_def;
END $patch$;

ALTER FUNCTION public.record_payment(uuid, date, numeric, text, text, text, uuid) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION public.record_payment(uuid, date, numeric, text, text, text, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_payment(uuid, date, numeric, text, text, text, uuid) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';
