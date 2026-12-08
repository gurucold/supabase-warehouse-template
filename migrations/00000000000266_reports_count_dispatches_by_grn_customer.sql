-- Stock follows the goods in the customer reports (WH-547, Product 2026-12-07): topic "reports count dispatches by GRN customer". A
-- dispatch made for customer Y may take goods from a GRN of customer X (WH-537, migration 262). The lot stays X's, so a dispatch line
-- lowers X's stock, whichever customer the dispatch was made for, and every figure of these reports follows the goods: X's report counts
-- the line, Y's report does not count it at all. Before, the customer activity report added receipts by the GRN's customer but took
-- dispatches away by the dispatch's customer, so X's month-end stock stayed too high for good and Y's fell, even below zero.
--
--  1. public.get_customer_activity_detail: summary.total_dispatches and total_dispatch_quantity, monthly_trends[].dispatch_count,
--     dispatch_quantity and stock_level_end, and recent_dispatches[] (its total_qty and packaging) count only the dispatch lines of the
--     customer's own GRNs (not deleted), on dispatches that are not deleted. A dispatch counts once for each customer whose goods it
--     carries; a dispatch made for the customer that carries none of its goods is left out.
--  2. public.get_all_customer_activity_summary (the list of the same report): total_dispatches and the last dispatch activity by the
--     same rule.
--  3. public.get_customer_stock_summary: last_dispatch_date and last_dispatch_no name the latest dispatch that took the customer's
--     goods.
-- A customer account is still sent nothing of another customer's stock or money (WH-539): every figure it gets is of its own goods; the
-- number and date of a dispatch made for another customer that took its goods it could already read (get_grn_item_dispatches).
-- get_customer_stock_analysis_v2, get_stock_aging_report and get_customer_grn_activity already count by the lot (dispatch_trl.gr_trl_id)
-- and are not changed; get_customer_dispatch_activity, get_all_dispatch_activity and get_customer_dispatch_list list the dispatches made
-- for a customer and are not changed.
--
-- Patched by text with a marker count; a function that already carries this change (its 'WH-547' comment) is left alone, so a second
-- run changes nothing. CREATE OR REPLACE keeps each function's owner, grants, search_path and volatility. No role, table, column or grant
-- changes. The helper is dropped at the end (the runner applies every pending file in one session).

DROP FUNCTION IF EXISTS pg_temp.wh547_patch(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.wh547_patch(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-547' IN v_def) > 0 THEN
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

-- 1. Customer activity detail.
SELECT pg_temp.wh547_patch('public.get_customer_activity_detail(uuid, date, date)'::regprocedure, ARRAY[
$m$        FROM dispatch d
        JOIN dispatch_trl dt ON dt.disp_id = d.id
        WHERE d.customer_id = p_customer_uuid
            AND d.deleted_at IS NULL
            AND d.disp_date >= warehouse_security.business_day_start(p_from_date) AND d.disp_date < warehouse_security.business_day_start(p_to_date + 1)
    ),$m$,
$m$        FROM dispatch d
        JOIN dispatch_trl dt ON dt.disp_id = d.id
        WHERE d.customer_id = p_customer_uuid
            AND d.deleted_at IS NULL
            AND d.disp_date >= warehouse_security.business_day_start(p_from_date) AND d.disp_date < warehouse_security.business_day_start(p_to_date + 1)
        GROUP BY$m$,
$m$                FROM dispatch d
                JOIN dispatch_trl dt ON dt.disp_id = d.id
                WHERE d.customer_id = p_customer_uuid
                    AND d.deleted_at IS NULL$m$,
$m$        FROM dispatch d
        LEFT JOIN dispatch_trl dt ON dt.disp_id = d.id
        LEFT JOIN goodsreceived_trl gt ON gt.id = dt.gr_trl_id
        WHERE d.customer_id = p_customer_uuid
            AND d.deleted_at IS NULL$m$
], ARRAY[
$m$        FROM dispatch d
        JOIN dispatch_trl dt ON dt.disp_id = d.id
        -- WH-547 (migration 266): a dispatch line counts for the customer of its GRN, whichever customer the dispatch was made for.
        JOIN goodsreceived og ON og.id = dt.gr_id AND og.customer_id = p_customer_uuid AND og.deleted_at IS NULL
        WHERE d.deleted_at IS NULL
            AND d.disp_date >= warehouse_security.business_day_start(p_from_date) AND d.disp_date < warehouse_security.business_day_start(p_to_date + 1)
    ),$m$,
$m$        FROM dispatch d
        JOIN dispatch_trl dt ON dt.disp_id = d.id
        JOIN goodsreceived og ON og.id = dt.gr_id AND og.customer_id = p_customer_uuid AND og.deleted_at IS NULL
        WHERE d.deleted_at IS NULL
            AND d.disp_date >= warehouse_security.business_day_start(p_from_date) AND d.disp_date < warehouse_security.business_day_start(p_to_date + 1)
        GROUP BY$m$,
$m$                FROM dispatch d
                JOIN dispatch_trl dt ON dt.disp_id = d.id
                JOIN goodsreceived og ON og.id = dt.gr_id AND og.customer_id = p_customer_uuid AND og.deleted_at IS NULL
                WHERE d.deleted_at IS NULL$m$,
$m$        FROM dispatch d
        JOIN dispatch_trl dt ON dt.disp_id = d.id
        JOIN goodsreceived og ON og.id = dt.gr_id AND og.customer_id = p_customer_uuid AND og.deleted_at IS NULL
        LEFT JOIN goodsreceived_trl gt ON gt.id = dt.gr_trl_id
        WHERE d.deleted_at IS NULL$m$
]);

-- 2. The list of the customer activity report.
SELECT pg_temp.wh547_patch('public.get_all_customer_activity_summary(date, date)'::regprocedure, ARRAY[
$m$        SELECT
            customer_id,
            COUNT(*) as total_dispatches
        FROM dispatch
        WHERE deleted_at IS NULL
            AND disp_date >= warehouse_security.business_day_start(p_from_date) AND disp_date < warehouse_security.business_day_start(p_to_date + 1)
        GROUP BY customer_id$m$,
$m$            SELECT customer_id, disp_date as activity_date, 'dispatch' as activity_type
            FROM dispatch
            WHERE deleted_at IS NULL AND disp_date >= warehouse_security.business_day_start(p_from_date) AND disp_date < warehouse_security.business_day_start(p_to_date + 1)$m$
], ARRAY[
$m$        -- WH-547 (migration 266): a dispatch counts for the customer of each GRN it took goods from.
        SELECT
            og.customer_id,
            COUNT(DISTINCT d.id) as total_dispatches
        FROM dispatch d
        JOIN dispatch_trl dt ON dt.disp_id = d.id
        JOIN goodsreceived og ON og.id = dt.gr_id AND og.deleted_at IS NULL
        WHERE d.deleted_at IS NULL
            AND d.disp_date >= warehouse_security.business_day_start(p_from_date) AND d.disp_date < warehouse_security.business_day_start(p_to_date + 1)
        GROUP BY og.customer_id$m$,
$m$            SELECT DISTINCT og.customer_id, d.disp_date as activity_date, 'dispatch' as activity_type
            FROM dispatch d
            JOIN dispatch_trl dt ON dt.disp_id = d.id
            JOIN goodsreceived og ON og.id = dt.gr_id AND og.deleted_at IS NULL
            WHERE d.deleted_at IS NULL AND d.disp_date >= warehouse_security.business_day_start(p_from_date) AND d.disp_date < warehouse_security.business_day_start(p_to_date + 1)$m$
]);

-- 3. Customer stock summary: the last dispatch that took the customer's goods.
SELECT pg_temp.wh547_patch('public.get_customer_stock_summary(uuid)'::regprocedure, ARRAY[
$m$                    SELECT warehouse_security.business_date(MAX(d.disp_date))
                    FROM dispatch d
                    WHERE d.customer_id = p_customer_uuid
                      AND d.deleted_at IS NULL$m$,
$m$                    SELECT d.disp_no
                    FROM dispatch d
                    WHERE d.customer_id = p_customer_uuid
                      AND d.deleted_at IS NULL$m$
], ARRAY[
$m$                    -- WH-547 (migration 266): the latest dispatch that took the customer's goods, whichever customer it was made for.
                    SELECT warehouse_security.business_date(MAX(d.disp_date))
                    FROM dispatch d
                    WHERE d.deleted_at IS NULL
                      AND EXISTS (SELECT 1 FROM dispatch_trl dt JOIN goodsreceived og ON og.id = dt.gr_id
                                  WHERE dt.disp_id = d.id AND og.customer_id = p_customer_uuid AND og.deleted_at IS NULL)$m$,
$m$                    SELECT d.disp_no
                    FROM dispatch d
                    WHERE d.deleted_at IS NULL
                      AND EXISTS (SELECT 1 FROM dispatch_trl dt JOIN goodsreceived og ON og.id = dt.gr_id
                                  WHERE dt.disp_id = d.id AND og.customer_id = p_customer_uuid AND og.deleted_at IS NULL)$m$
]);

DROP FUNCTION pg_temp.wh547_patch(regprocedure, text[], text[]);
