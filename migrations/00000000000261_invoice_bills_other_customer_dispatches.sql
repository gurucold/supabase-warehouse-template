-- An invoice made from a GRN bills every dispatch line of the GRN, also a line whose dispatch went to another customer, to the GRN's
-- customer (WH-536, owner 2026-12-07): topic "invoice bills other customer dispatches". It undoes the exclusion of WH-511 (migration 256).
--
-- Such a line is priced like any other line of the GRN: the GRN's own rate, else the GRN customer's item rate (find_storage_price with
-- the GRN's customer), from the GRN date to that dispatch's date, with the item's tax treatment. The dispatch's customer plays no part in
-- the price, and it never did; WH-511 used it only to leave the line out. Customer dues, the statement and rent not yet billed already
-- count these lines as the GRN customer's goods that have left (warehouse_security.not_invoiced_grns); they do not change.
--
--  1. public.build_invoice_form_lines (the invoice form, the review step's preview and the rate check): every unbilled line is offered
--     again, whichever customer its dispatch is for. The answer keeps other_customer_dispatches, always 0, so an app that reads it still
--     works; it can be dropped once no app reads it.
--  2. warehouse_security.grn_invoiceable ("Select GRN" and get_grn_details' can_create_invoice): back to migration 174's rule. Invoicing
--     goods as they leave on: a dispatch line on no live invoice (grn_has_free_dispatch_line); off: out of stock and not invoiced.
--  3. warehouse_security.claim_invoice_lines (save_invoice and update_invoice, before anything is written): DISPATCH_LINE_CHANGED is
--     raised for a line of another GRN or of a deleted dispatch only, no longer for a dispatch of another customer.
--  4. warehouse_security.assert_invoice_lines (after the write, since the baseline): a line of another customer's dispatch is no longer
--     "unrelated". "Invoice customer and GRN must match", another GRN, a deleted dispatch, a missing and a duplicate line still refuse.
--     The five-argument form keeps its signature (the four-argument form and update_invoice call it); p_kept_lines is no longer used.
--
-- Patched by text with a marker count; a function that already carries this change (its 'WH-536' comment) is left alone, so a second
-- run changes nothing. CREATE OR REPLACE keeps each function's owner, grants, search_path and volatility. No role, table, column or grant
-- changes. The helper is dropped at the end (the runner applies every pending file in one session).

DROP FUNCTION IF EXISTS pg_temp.wh536_patch(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.wh536_patch(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-536' IN v_def) > 0 THEN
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

-- 1. The invoice form offers every line of the GRN.
SELECT pg_temp.wh536_patch('public.build_invoice_form_lines(uuid, text)'::regprocedure, ARRAY[
$m$    -- WH-511: a dispatch line is offered only when its dispatch is for the GRN's customer, as the save takes only those
    -- (warehouse_security.assert_invoice_lines). A line already on the invoice being edited stays, so an edit never drops a saved line.
    -- The statement's estimate (no dispatch) is unchanged.
    raw AS MATERIALIZED (
        SELECT o.* FROM offered o
        WHERE o.d_id IS NULL
           OR EXISTS (SELECT 1 FROM dispatch od WHERE od.id = o.d_id AND od.customer_id = v_grn_customer_id)
           OR EXISTS (SELECT 1 FROM invoice_trl oit
                       WHERE oit.disp_trl_id = o.dt_id
                         AND oit.invoice_id::text = NULLIF(current_setting('warehouse.form_invoice_id', true), ''))
    ),$m$,
$m$        -- WH-511: the dispatches of this GRN with a line left out above because the dispatch went to another customer.
        'other_customer_dispatches', (SELECT count(DISTINCT o.d_id) FROM offered o
                                       WHERE o.d_id IS NOT NULL
                                         AND NOT EXISTS (SELECT 1 FROM raw r WHERE r.dt_id = o.dt_id))::integer,$m$
], ARRAY[
$m$    -- WH-536 (migration 261): every offered line is a form line, whichever customer its dispatch is for; it is billed to the GRN's
    -- customer at that customer's rate (owner, 2026-12-07).
    raw AS MATERIALIZED (
        SELECT o.* FROM offered o
    ),$m$,
$m$        -- WH-536 (migration 261): no line is left out any more; kept as 0 for the apps that read it (WH-511).
        'other_customer_dispatches', 0,$m$
]);

-- 2. "Select GRN" and can_create_invoice: migration 174's rule.
CREATE OR REPLACE FUNCTION warehouse_security.grn_invoiceable(p_gr_id uuid, p_out_of_stock boolean, p_invoiced boolean) RETURNS boolean
    LANGUAGE sql STABLE
    SET search_path TO 'pg_catalog'
    AS $$
  -- WH-536 (migration 261): any free line of the GRN counts, whichever customer its dispatch is for (migration 174's rule again).
  SELECT CASE WHEN warehouse_security.invoice_as_goods_leave() THEN warehouse_security.grn_has_free_dispatch_line(p_gr_id)
              ELSE p_out_of_stock IS TRUE AND p_invoiced IS FALSE END
$$;
COMMENT ON FUNCTION warehouse_security.grn_invoiceable(uuid, boolean, boolean) IS 'Migration 174: the rule get_invoiceable_grns lists a GRN by (deleted GRNs aside); get_grn_details answers it as can_create_invoice. WH-536 (migration 261): a free line counts whichever customer its dispatch is for.';

-- 3. The save and the edit name a line of another GRN or of a deleted dispatch.
SELECT pg_temp.wh536_patch('warehouse_security.claim_invoice_lines(uuid, uuid, uuid[])'::regprocedure, ARRAY[
$m$  -- WH-511: a line assert_invoice_lines would refuse as unrelated (another GRN, a deleted dispatch, a dispatch for another customer
  -- than the GRN's) is named before anything is written, unless the invoice being edited already holds it. Raised as 'rate_fail',
  -- which both callers answer with the detail.$m$,
$m$   WHERE (dt.gr_id IS DISTINCT FROM p_gr_id OR d.deleted_at IS NOT NULL OR d.customer_id IS DISTINCT FROM g.customer_id)$m$
], ARRAY[
$m$  -- WH-511: a line assert_invoice_lines would refuse as unrelated is named before anything is written, unless the invoice being
  -- edited already holds it. Raised as 'rate_fail', which both callers answer with the detail. WH-536 (migration 261): a line of
  -- another GRN or of a deleted dispatch; a dispatch for another customer than the GRN's is billed like any other line.$m$,
$m$   WHERE (dt.gr_id IS DISTINCT FROM p_gr_id OR d.deleted_at IS NOT NULL)$m$
]);

-- 4. After the write: a line of another customer's dispatch is not unrelated.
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
  -- WH-536 (migration 261): a line of a dispatch for another customer than the GRN's is billed like any other line, so the dispatch's
  -- customer is no longer tested and p_kept_lines (WH-511) is not needed; the signature stays for its callers.
  SELECT count(*), count(DISTINCT it.disp_trl_id),
    count(*) FILTER (WHERE dt.gr_id IS DISTINCT FROM p_gr_id OR d.deleted_at IS NOT NULL)
    INTO saved, distinct_lines, unrelated
  FROM public.invoice_trl it
  JOIN public.dispatch_trl dt ON dt.id=it.disp_trl_id
  JOIN public.dispatch d ON d.id=dt.disp_id
  WHERE it.invoice_id=p_invoice_id;
  IF saved <> p_expected OR distinct_lines <> saved OR unrelated > 0 THEN
    RAISE EXCEPTION 'Invoice contains a missing, duplicate or unrelated dispatch line';
  END IF;
END $$;

DROP FUNCTION pg_temp.wh536_patch(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
