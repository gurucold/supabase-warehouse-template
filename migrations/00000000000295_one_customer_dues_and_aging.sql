-- Migration 295 (topic "one_customer_dues_and_aging", WH-740): the statement, the dues and the stock aging of one customer read only that
-- customer's rows.
-- No figure changes, and "Customer dues", the list of all customers, is worked out by the same plan as before.
--
-- 1. warehouse_security.not_invoiced_grns (migration 211), read by get_customer_statement, get_customer_dues_for and get_customer_dues.
--    It joins without nested loops, because the planner's row guesses are far off and nested loops then take minutes (migration 211). Without
--    them it has no way from one customer's GRNs to their rows: it read every lot, dispatch line, dispatch, invoice line and invoice of the
--    facility for one customer too. Taking the setting off for one customer is not the repair: on a two-year set the biggest customer
--    (3,064 GRNs) went from 0.9 to 3.3 s and one with 259 GRNs from 0.2 to 1.2 s. Now, for one customer, the ids of its GRNs, lots, dispatch
--    lines and their invoices are collected first, and each table is read by such a list, which an index answers without a nested loop.
--    The rules (which goods count, rate, duration, tax, rounding) are not touched.
--    The query is now run with EXECUTE ... USING, so it is planned with the values of each call: with no customer the added conditions are
--    gone, and the plan of the list is the old one. This also ends a failure of the list: a plain SQL function's plan is kept in the
--    connection, and from the sixth call on one connection PostgreSQL used one plan for all values, which took 9.5 s instead of 2 s on that
--    set, over the 8 s limit. SET plan_cache_mode would end it too, but it also makes the small functions called for each row plan again
--    (0.4 s more for the list).
-- 2. warehouse_security.customer_dues_rows (migration 273): for one customer only the payments of its own invoices are added up.
-- 3. public.get_stock_aging_report, one customer: the dispatches are added up for each of its lots, not for every lot of the facility.
--
-- Patched by text with a marker count; a function that already carries this change (its 'WH-740' comment) is left alone, so a second run
-- changes nothing. CREATE OR REPLACE keeps each function's owner, grants, settings and volatility. No role, table, column, index or grant
-- changes. The helper is dropped at the end (the runner applies every pending file in one session).

DROP FUNCTION IF EXISTS pg_temp.wh740_patch(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.wh740_patch(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-740' IN v_def) > 0 THEN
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

-- 1. The goods not invoiced yet.
SELECT pg_temp.wh740_patch('warehouse_security.not_invoiced_grns(uuid, date, boolean)'::regprocedure, ARRAY[
$m$ LANGUAGE sql
$m$,
$m$AS $function$
  WITH ctx AS MATERIALIZED ($m$,
$m$  grns AS MATERIALIZED (
$m$,
$m$       AND (p_customer_id IS NULL OR g.customer_id = p_customer_id)
       AND (EXISTS (SELECT 1 FROM public.goodsreceived_trl t WHERE t.gr_id = g.id AND t.stock > 0)
            OR EXISTS (SELECT 1 FROM public.dispatch_trl dt
                        JOIN public.dispatch d ON d.id = dt.disp_id AND d.deleted_at IS NULL
                       WHERE dt.gr_id = g.id
                         AND NOT EXISTS (SELECT 1 FROM public.invoice_trl it JOIN public.invoice iv ON iv.id = it.invoice_id
                                          WHERE it.disp_trl_id = dt.id AND iv.deleted_at IS NULL AND iv.cancelled_at IS NULL)
                         AND NOT EXISTS (SELECT 1 FROM public.imported_billed_dispatches b JOIN public.invoice bi ON bi.id = b.invoice_id
$m$,
$m$      JOIN public.goodsreceived_trl grt ON grt.gr_id = gr.id
      JOIN public.dispatch_trl dt ON dt.gr_trl_id = grt.id
      JOIN public.dispatch d ON d.id = dt.disp_id AND d.deleted_at IS NULL
     WHERE NOT EXISTS (SELECT 1 FROM public.invoice_trl it JOIN public.invoice iv ON iv.id = it.invoice_id
$m$,
$m$       AND NOT EXISTS (SELECT 1 FROM public.imported_billed_dispatches b JOIN public.invoice bi ON bi.id = b.invoice_id
                        WHERE b.disp_trl_id = dt.id AND bi.deleted_at IS NULL AND bi.cancelled_at IS NULL)
    UNION ALL
    -- Goods in store: every lot with stock, its whole stock as one dispatch on p_today.
    SELECT gr.id, true, grt.id, grt.item_id, grt.item_name, grt.packaging, grt.weight, grt.stock, p_today
      FROM grns gr
      JOIN public.goodsreceived_trl grt ON grt.gr_id = gr.id
$m$,
$m$FILTER (WHERE p.in_store AND p_lots) AS store_lots$m$,
$m$    LEFT JOIN parts ps ON ps.gr_id = gr.id AND ps.in_store
$function$$m$
], ARRAY[
$m$ LANGUAGE plpgsql
$m$,
$m$AS $function$
BEGIN
  -- WH-740: planned with the values of each call ($1 the customer, NULL for all; $2 today; $3 with the lots' detail), so that a condition
  -- "$1 IS NULL OR ..." is gone before planning and no plan made for other values is used again (migration header).
  RETURN QUERY EXECUTE $query$
  WITH ctx AS MATERIALIZED ($m$,
$m$  -- WH-740: one customer's ids, read only when a customer is given. dispatch_trl holds the GRN beside the lot and nothing makes the two
  -- agree, so a line belongs here by either.
  own_grns AS MATERIALIZED (
    SELECT g.id FROM public.goodsreceived g WHERE g.customer_id = $1 AND g.deleted_at IS NULL
  ),
  own_lots AS MATERIALIZED (
    SELECT t.id FROM public.goodsreceived_trl t WHERE t.gr_id = ANY (ARRAY(SELECT o.id FROM own_grns o))
  ),
  own_lines AS MATERIALIZED (
    SELECT dt.id, dt.disp_id FROM public.dispatch_trl dt
     WHERE dt.gr_trl_id = ANY (ARRAY(SELECT o.id FROM own_lots o)) OR dt.gr_id = ANY (ARRAY(SELECT o.id FROM own_grns o))
  ),
  own_invoices AS MATERIALIZED (
    SELECT it.invoice_id AS id FROM public.invoice_trl it WHERE it.disp_trl_id = ANY (ARRAY(SELECT o.id FROM own_lines o))
    UNION
    SELECT b.invoice_id FROM public.imported_billed_dispatches b WHERE b.disp_trl_id = ANY (ARRAY(SELECT o.id FROM own_lines o))
  ),
  -- The tables below, narrowed to those ids; with no customer each is the whole table. They only save reading: the conditions that decide
  -- what counts are in grns and raw.
  lots AS NOT MATERIALIZED (
    SELECT t.* FROM public.goodsreceived_trl t WHERE $1 IS NULL OR t.gr_id = ANY (ARRAY(SELECT o.id FROM own_grns o))
  ),
  dispatch_lines AS NOT MATERIALIZED (
    SELECT dt.* FROM public.dispatch_trl dt WHERE $1 IS NULL OR dt.id = ANY (ARRAY(SELECT o.id FROM own_lines o))
  ),
  dispatches AS NOT MATERIALIZED (
    SELECT d.* FROM public.dispatch d WHERE $1 IS NULL OR d.id = ANY (ARRAY(SELECT o.disp_id FROM own_lines o))
  ),
  invoice_lines AS NOT MATERIALIZED (
    SELECT it.* FROM public.invoice_trl it WHERE $1 IS NULL OR it.disp_trl_id = ANY (ARRAY(SELECT o.id FROM own_lines o))
  ),
  imported_lines AS NOT MATERIALIZED (
    SELECT b.* FROM public.imported_billed_dispatches b WHERE $1 IS NULL OR b.disp_trl_id = ANY (ARRAY(SELECT o.id FROM own_lines o))
  ),
  invoices AS NOT MATERIALIZED (
    SELECT iv.* FROM public.invoice iv WHERE $1 IS NULL OR iv.id = ANY (ARRAY(SELECT o.id FROM own_invoices o))
  ),
  grns AS MATERIALIZED (
$m$,
$m$       AND ($1 IS NULL OR g.customer_id = $1)
       AND (EXISTS (SELECT 1 FROM lots t WHERE t.gr_id = g.id AND t.stock > 0)
            OR EXISTS (SELECT 1 FROM dispatch_lines dt
                        JOIN dispatches d ON d.id = dt.disp_id AND d.deleted_at IS NULL
                       WHERE dt.gr_id = g.id
                         AND NOT EXISTS (SELECT 1 FROM invoice_lines it JOIN invoices iv ON iv.id = it.invoice_id
                                          WHERE it.disp_trl_id = dt.id AND iv.deleted_at IS NULL AND iv.cancelled_at IS NULL)
                         AND NOT EXISTS (SELECT 1 FROM imported_lines b JOIN invoices bi ON bi.id = b.invoice_id
$m$,
$m$      JOIN lots grt ON grt.gr_id = gr.id
      JOIN dispatch_lines dt ON dt.gr_trl_id = grt.id
      JOIN dispatches d ON d.id = dt.disp_id AND d.deleted_at IS NULL
     WHERE NOT EXISTS (SELECT 1 FROM invoice_lines it JOIN invoices iv ON iv.id = it.invoice_id
$m$,
$m$       AND NOT EXISTS (SELECT 1 FROM imported_lines b JOIN invoices bi ON bi.id = b.invoice_id
                        WHERE b.disp_trl_id = dt.id AND bi.deleted_at IS NULL AND bi.cancelled_at IS NULL)
    UNION ALL
    -- Goods in store: every lot with stock, its whole stock as one dispatch on $2, today.
    SELECT gr.id, true, grt.id, grt.item_id, grt.item_name, grt.packaging, grt.weight, grt.stock, $2
      FROM grns gr
      JOIN lots grt ON grt.gr_id = gr.id
$m$,
$m$FILTER (WHERE p.in_store AND $3) AS store_lots$m$,
$m$    LEFT JOIN parts ps ON ps.gr_id = gr.id AND ps.in_store
  $query$ USING p_customer_id, p_today, p_lots;
END $function$$m$
]);

-- 2. The payments of one customer's invoices.
SELECT pg_temp.wh740_patch('warehouse_security.customer_dues_rows(uuid, date, boolean, integer)'::regprocedure, ARRAY[
$m$    SELECT p.invoice_id, sum(p.amount) AS amount FROM public.payments p WHERE p_payments AND p.invoice_id IS NOT NULL GROUP BY p.invoice_id
$m$
], ARRAY[
$m$    -- WH-740: for one customer only the payments of its own invoices.
    SELECT p.invoice_id, sum(p.amount) AS amount FROM public.payments p
     WHERE p_payments AND p.invoice_id IS NOT NULL
       AND (p_customer_id IS NULL OR p.invoice_id = ANY (ARRAY(SELECT o.id FROM public.invoice o WHERE o.customer_id = p_customer_id)))
     GROUP BY p.invoice_id
$m$
]);

-- 3. Stock aging of one customer.
SELECT pg_temp.wh740_patch('public.get_stock_aging_report(uuid, integer[])'::regprocedure, ARRAY[
$m$        dispatch_info AS (
            SELECT
                dt.gr_trl_id,
                SUM(dt.disp_qty) as total_dispatched,
                COUNT(DISTINCT d.id) as dispatch_count,
                MAX(d.disp_date) as last_dispatch_date
            FROM dispatch_trl dt
            JOIN dispatch d ON dt.disp_id = d.id
            WHERE d.deleted_at IS NULL
            GROUP BY dt.gr_trl_id
        ),
$m$,
$m$            LEFT JOIN dispatch_info di ON si.grn_item_id = di.gr_trl_id
$m$
], ARRAY[
'',
$m$            -- WH-740: added up for one lot at a time (LATERAL), so only the dispatches of the customer's lots are read.
            LEFT JOIN LATERAL (
                SELECT
                    SUM(dt.disp_qty) as total_dispatched,
                    COUNT(DISTINCT d.id) as dispatch_count,
                    MAX(d.disp_date) as last_dispatch_date
                FROM dispatch_trl dt
                JOIN dispatch d ON dt.disp_id = d.id
                WHERE d.deleted_at IS NULL AND dt.gr_trl_id = si.grn_item_id
            ) di ON true
$m$
]);

DROP FUNCTION pg_temp.wh740_patch(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
