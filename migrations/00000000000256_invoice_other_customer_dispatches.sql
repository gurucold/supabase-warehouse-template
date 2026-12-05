-- An invoice made from a GRN takes only the dispatch lines whose dispatch is for the GRN's customer (WH-511): topic "invoice other
-- customer dispatches". Named by topic; its number is taken when the work is assembled for main.
--
-- The save has always refused such a line: warehouse_security.assert_invoice_lines (since the baseline) rolls back a save or an edit
-- holding a line of another GRN, of a deleted dispatch, or of a dispatch for another customer ('Invoice contains a missing, duplicate
-- or unrelated dispatch line'). The invoice form and "Select GRN" still offered them, so the person could only meet that refusal.
-- Today's backend makes no such dispatch (migration 39, dispatch lot ownership); they come from data entered before that. No amount, rate or billing
-- rule changes: what the form offers now matches what the save takes.
--
--  1. public.build_invoice_form_lines (the invoice form, the review step's preview and the rate check read it): a dispatch line whose
--     dispatch is for another customer than the GRN's is not offered, except a line already on the invoice being edited
--     (warehouse.form_invoice_id), so an edit never drops a saved line. The answer gains other_customer_dispatches (integer): how many
--     dispatches of the GRN have a line left out by this rule (a line the form would otherwise offer). The statement's estimate branch
--     (warehouse.form_in_store_date, no dispatch) is unchanged.
--  2. public.generate_invoice_data_for_grn (and so generate_invoice_data_for_grn_with_pricing, which the app calls) answers
--     other_customer_dispatches next to items.
--  3. warehouse_security.grn_invoiceable (get_invoiceable_grns, "Select GRN", and get_grn_details' can_create_invoice, migration 174):
--     the GRN also needs a dispatch line on no live invoice, not taken as billed by a live imported invoice, whose dispatch (not deleted)
--     is for the GRN's customer. A GRN whose only open lines went to another customer is not listed. With Invoice as goods leave off,
--     the out-of-stock and not-invoiced test stays and this one is added. warehouse_security.grn_has_free_dispatch_line (the GRN's
--     invoice state, Customer dues and the statement) is not changed.
--  4. warehouse_security.claim_invoice_lines (the check save_invoice_internal and update_invoice make before writing): a line that
--     exists but is of another GRN, of a deleted dispatch, or of a dispatch for another customer than the GRN's, and is not already on
--     the invoice being edited, is refused by name before anything is written: raised as 'rate_fail' (WH409), which both callers answer
--     from the detail, as migration 165 does for DISPATCH_LINE_INVOICED:
--     {success:false, error_code:'WH409', reason:'DISPATCH_LINE_CHANGED', error, message, dispatch_no, disp_trl_id} (the first such line
--     in the order sent). The existing refusals of claim_invoice_lines come first. A line that does not exist, a duplicate and a GRN
--     that is not found keep today's answer (assert_invoice_lines after the write).
--  5. An invoice that already holds a line of a dispatch for another customer keeps it, and its edits save (Product, WH-511: those bills
--     were made on the live system and given to customers). update_invoice notes the lines the invoice holds before it rewrites them and
--     passes them to warehouse_security.assert_invoice_lines(invoice, GRN, customer, expected, kept lines), a new overload; only the
--     customer test is waived, and only for those lines. Every other guard stays: another GRN, a deleted dispatch, a missing or duplicate
--     line, a line on another invoice, the rate, total and date checks. The four-argument assert_invoice_lines (save_invoice_internal:
--     a new invoice holds no line yet) calls it with no kept lines, so it answers as before.
--
-- Patched by text with a marker count; a function that already carries this change (its 'WH-511' comment) is left alone, so a second
-- run changes nothing. CREATE OR REPLACE keeps each function's owner, grants, search_path and volatility. One new function (the
-- overload), owned by supabase_admin and revoked from PUBLIC, anon and authenticated like the four-argument one; no role, table, column
-- or other grant changes. The helper is dropped at the end (the runner applies every pending file in one session).

DROP FUNCTION IF EXISTS pg_temp.wh511_patch(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.wh511_patch(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-511' IN v_def) > 0 THEN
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

-- 1. The invoice form.
SELECT pg_temp.wh511_patch('public.build_invoice_form_lines(uuid, text)'::regprocedure, ARRAY[
$m$    WITH raw AS (
        SELECT grt.id AS grn_items_id,$m$,
$m$        WHERE grt.gr_id = p_gr_id AND v_in_store IS NOT NULL AND grt.stock > 0
    ),
    pairs AS MATERIALIZED ($m$,
$m$        'items', s.items,
        'charging', warehouse_security.charging_rule_json(v_charging),$m$
], ARRAY[
$m$    WITH offered AS (
        SELECT grt.id AS grn_items_id,$m$,
$m$        WHERE grt.gr_id = p_gr_id AND v_in_store IS NOT NULL AND grt.stock > 0
    ),
    -- WH-511: a dispatch line is offered only when its dispatch is for the GRN's customer, as the save takes only those
    -- (warehouse_security.assert_invoice_lines). A line already on the invoice being edited stays, so an edit never drops a saved line.
    -- The statement's estimate (no dispatch) is unchanged.
    raw AS MATERIALIZED (
        SELECT o.* FROM offered o
        WHERE o.d_id IS NULL
           OR EXISTS (SELECT 1 FROM dispatch od WHERE od.id = o.d_id AND od.customer_id = v_grn_customer_id)
           OR EXISTS (SELECT 1 FROM invoice_trl oit
                       WHERE oit.disp_trl_id = o.dt_id
                         AND oit.invoice_id::text = NULLIF(current_setting('warehouse.form_invoice_id', true), ''))
    ),
    pairs AS MATERIALIZED ($m$,
$m$        'items', s.items,
        -- WH-511: the dispatches of this GRN with a line left out above because the dispatch went to another customer.
        'other_customer_dispatches', (SELECT count(DISTINCT o.d_id) FROM offered o
                                       WHERE o.d_id IS NOT NULL
                                         AND NOT EXISTS (SELECT 1 FROM raw r WHERE r.dt_id = o.dt_id))::integer,
        'charging', warehouse_security.charging_rule_json(v_charging),$m$
]);

-- 2. The form's answer.
SELECT pg_temp.wh511_patch('public.generate_invoice_data_for_grn(uuid, text)'::regprocedure, ARRAY[
$m$        'charging', v_recalculation->'charging',
        'message', 'Invoice data generated successfully'$m$
], ARRAY[
$m$        'charging', v_recalculation->'charging',
        -- WH-511: how many of the GRN's dispatches went to another customer and are not on the form.
        'other_customer_dispatches', v_recalculation->'other_customer_dispatches',
        'message', 'Invoice data generated successfully'$m$
]);

-- 3. "Select GRN" and can_create_invoice.
CREATE OR REPLACE FUNCTION warehouse_security.grn_invoiceable(p_gr_id uuid, p_out_of_stock boolean, p_invoiced boolean) RETURNS boolean
    LANGUAGE sql STABLE
    SET search_path TO 'pg_catalog'
    AS $$
  SELECT (warehouse_security.invoice_as_goods_leave() OR (p_out_of_stock IS TRUE AND p_invoiced IS FALSE))
     -- WH-511: a line that can be billed for the GRN's own customer: dispatch not deleted and for that customer, on no live invoice,
     -- not taken as billed by a live imported invoice (grn_has_free_dispatch_line's test, with the customer).
     AND EXISTS (
       SELECT 1 FROM public.goodsreceived g
       JOIN public.dispatch_trl dt ON dt.gr_id = g.id
       JOIN public.dispatch d ON d.id = dt.disp_id AND d.deleted_at IS NULL AND d.customer_id = g.customer_id
       WHERE g.id = p_gr_id
         AND NOT EXISTS (SELECT 1 FROM public.invoice_trl it JOIN public.invoice iv ON iv.id = it.invoice_id
                         WHERE it.disp_trl_id = dt.id AND iv.deleted_at IS NULL AND iv.cancelled_at IS NULL)
         AND NOT EXISTS (SELECT 1 FROM public.imported_billed_dispatches b JOIN public.invoice bi ON bi.id = b.invoice_id
                         WHERE b.disp_trl_id = dt.id AND bi.deleted_at IS NULL AND bi.cancelled_at IS NULL))
$$;
COMMENT ON FUNCTION warehouse_security.grn_invoiceable(uuid, boolean, boolean) IS 'Migration 174: the rule get_invoiceable_grns lists a GRN by (deleted GRNs aside); get_grn_details answers it as can_create_invoice. WH-511: only with a free dispatch line for the GRN''s own customer.';

-- 4. The save and the edit name the line.
SELECT pg_temp.wh511_patch('warehouse_security.claim_invoice_lines(uuid, uuid, uuid[])'::regprocedure, ARRAY[
$m$DECLARE receipt_invoiced boolean; own_receipt uuid;$m$,
$m$      'A dispatch line is already on another invoice')::text;
  END IF;
$m$
], ARRAY[
$m$DECLARE receipt_invoiced boolean; own_receipt uuid; changed_line uuid; changed_dispatch text;$m$,
$m$      'A dispatch line is already on another invoice')::text;
  END IF;
  -- WH-511: a line assert_invoice_lines would refuse as unrelated (another GRN, a deleted dispatch, a dispatch for another customer
  -- than the GRN's) is named before anything is written, unless the invoice being edited already holds it. Raised as 'rate_fail',
  -- which both callers answer with the detail.
  SELECT dt.id, d.disp_no::text INTO changed_line, changed_dispatch
    FROM unnest(p_lines) WITH ORDINALITY AS l(id, ord)
    JOIN public.dispatch_trl dt ON dt.id = l.id
    JOIN public.dispatch d ON d.id = dt.disp_id
    JOIN public.goodsreceived g ON g.id = p_gr_id AND g.deleted_at IS NULL
   WHERE (dt.gr_id IS DISTINCT FROM p_gr_id OR d.deleted_at IS NOT NULL OR d.customer_id IS DISTINCT FROM g.customer_id)
     AND NOT EXISTS (SELECT 1 FROM public.invoice_trl mine WHERE mine.invoice_id = p_invoice_id AND mine.disp_trl_id = dt.id)
   ORDER BY l.ord
   LIMIT 1;
  IF changed_line IS NOT NULL THEN
    RAISE EXCEPTION 'rate_fail' USING ERRCODE = 'WH409', DETAIL = warehouse_security.refuse('DISPATCH_LINE_CHANGED',
      format('Dispatch %s changed after this invoice was started. Close the invoice and start it again.', changed_dispatch),
      jsonb_build_object('dispatch_no', changed_dispatch, 'disp_trl_id', changed_line))::text;
  END IF;
$m$
]);

-- 5. An edit keeps the lines the invoice already holds.
CREATE OR REPLACE FUNCTION warehouse_security.assert_invoice_lines(p_invoice_id uuid, p_gr_id uuid, p_customer_id uuid, p_expected integer,
                                                                   p_kept_lines uuid[]) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
DECLARE saved integer; distinct_lines integer; unrelated integer;
BEGIN
  IF COALESCE(p_expected,0) < 1 THEN RAISE EXCEPTION 'Invoice requires at least one dispatch line'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.goodsreceived g WHERE g.id=p_gr_id AND g.customer_id=p_customer_id AND g.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Invoice customer and GRN must match';
  END IF;
  -- WH-511: a line the invoice held before this edit (p_kept_lines) may be of a dispatch for another customer; every other test holds.
  SELECT count(*), count(DISTINCT it.disp_trl_id),
    count(*) FILTER (WHERE dt.gr_id IS DISTINCT FROM p_gr_id OR d.deleted_at IS NOT NULL
                        OR (d.customer_id IS DISTINCT FROM p_customer_id AND NOT (it.disp_trl_id = ANY(COALESCE(p_kept_lines, '{}'::uuid[])))))
    INTO saved, distinct_lines, unrelated
  FROM public.invoice_trl it
  JOIN public.dispatch_trl dt ON dt.id=it.disp_trl_id
  JOIN public.dispatch d ON d.id=dt.disp_id
  WHERE it.invoice_id=p_invoice_id;
  IF saved <> p_expected OR distinct_lines <> saved OR unrelated > 0 THEN
    RAISE EXCEPTION 'Invoice contains a missing, duplicate or unrelated dispatch line';
  END IF;
END $$;
ALTER FUNCTION warehouse_security.assert_invoice_lines(uuid, uuid, uuid, integer, uuid[]) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_security.assert_invoice_lines(uuid, uuid, uuid, integer, uuid[]) FROM PUBLIC, anon, authenticated;

-- The four-argument form (a new invoice: no kept lines) answers as before, through the one rule above.
CREATE OR REPLACE FUNCTION warehouse_security.assert_invoice_lines(p_invoice_id uuid, p_gr_id uuid, p_customer_id uuid, p_expected integer) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
BEGIN
  -- WH-511: the rule is in the five-argument form; no line is kept.
  PERFORM warehouse_security.assert_invoice_lines(p_invoice_id, p_gr_id, p_customer_id, p_expected, '{}'::uuid[]);
END $$;

SELECT pg_temp.wh511_patch('public.update_invoice(uuid, jsonb, jsonb[])'::regprocedure, ARRAY[
$m$    v_detail text;
$m$,
$m$    DELETE FROM invoice_trl WHERE invoice_id = p_invoice_id;
$m$,
$m$    PERFORM warehouse_security.assert_invoice_lines(p_invoice_id, v_new_gr_id,
        (p_invoice_data->>'customer_id')::uuid, COALESCE(array_length(p_invoice_items, 1), 0));$m$
], ARRAY[
$m$    v_detail text;
    v_kept_lines uuid[];  -- WH-511: the lines this invoice held before the edit.
$m$,
$m$    v_kept_lines := ARRAY(SELECT kt.disp_trl_id FROM invoice_trl kt WHERE kt.invoice_id = p_invoice_id);
    DELETE FROM invoice_trl WHERE invoice_id = p_invoice_id;
$m$,
$m$    -- WH-511: a line this invoice already held stays, even when its dispatch is for another customer.
    PERFORM warehouse_security.assert_invoice_lines(p_invoice_id, v_new_gr_id,
        (p_invoice_data->>'customer_id')::uuid, COALESCE(array_length(p_invoice_items, 1), 0), v_kept_lines);$m$
]);

DROP FUNCTION pg_temp.wh511_patch(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
