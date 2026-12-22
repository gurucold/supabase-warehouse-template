-- Migration 296 (topic "customer_activity_own_payments_and_dispatches", WH-782): the activity of one customer reads only that customer's
-- payments and dispatches.
-- No figure changes, and who sees what stays as it is.
--
-- public.get_customer_activity_detail:
-- * Paid in the period joined all payments to all invoices, because its two cases (a payment of an invoice; a payment that names no invoice)
--   were one condition with OR, which no index answers. They are now two reads, each through an index: the payments of the customer's own
--   invoices, and the customer's own payments without an invoice. No payment is in both: one has an invoice, the other has none.
-- * The dispatch figures of the summary, of each month and of the stock at each month's end each found the customer's dispatch lines anew, the
--   last one once for every month, and for a customer with many GRNs that was the whole table each time. The lines are now found once for the
--   summary and once for the months, by the ids of the customer's GRNs.
-- "Recent dispatches" is not touched: dispatches of the same day have no order of their own there, and another way of reading them could
-- bring other ones of that day into the five.
--
-- Patched by text with a marker count; a function that already carries this change (its 'WH-782' comment) is left alone, so a second run
-- changes nothing. CREATE OR REPLACE keeps owner, grants, settings and volatility. No role, table, column, index or grant changes.

DO $patch$
DECLARE
  v_def text := pg_get_functiondef('public.get_customer_activity_detail(uuid,date,date)'::regprocedure);
  v_old text[] := ARRAY[
-- 1. The summary's dispatches.
$m$        FROM dispatch d
        JOIN dispatch_trl dt ON dt.disp_id = d.id
        -- WH-547 (migration 266): a dispatch line counts for the customer of its GRN, whichever customer the dispatch was made for.
        JOIN goodsreceived og ON og.id = dt.gr_id AND og.customer_id = p_customer_uuid AND og.deleted_at IS NULL
        WHERE d.deleted_at IS NULL
            AND d.disp_date >= warehouse_security.business_day_start(p_from_date) AND d.disp_date < warehouse_security.business_day_start(p_to_date + 1)
    ),
    invoice_data AS (
$m$,
-- 2. The payments.
$m$            COALESCE(SUM(p.amount), 0) as total_paid_amount
        FROM payments p
        LEFT JOIN invoice i ON p.invoice_id = i.id
        WHERE (p.invoice_id IS NOT NULL
            AND i.customer_id = p_customer_uuid
            AND i.deleted_at IS NULL
            AND i.inv_date >= warehouse_security.business_day_start(p_from_date) AND i.inv_date < warehouse_security.business_day_start(p_to_date + 1))
           -- Migration 172: payments of the old accounting link that name no invoice count for their customer, by payment day.
           OR (p.invoice_id IS NULL AND p.customer_id = p_customer_uuid
            AND p.payment_date >= warehouse_security.business_day_start(p_from_date) AND p.payment_date < warehouse_security.business_day_start(p_to_date + 1))
    )
$m$,
-- 3. The months.
$m$    grn_monthly AS (
$m$,
$m$            COALESCE(SUM(dt.disp_qty), 0) as dispatch_quantity
        FROM dispatch d
        JOIN dispatch_trl dt ON dt.disp_id = d.id
        JOIN goodsreceived og ON og.id = dt.gr_id AND og.customer_id = p_customer_uuid AND og.deleted_at IS NULL
        WHERE d.deleted_at IS NULL
            AND d.disp_date >=$m$,
$m$                SELECT COALESCE(SUM(dt.disp_qty), 0)
                FROM dispatch d
                JOIN dispatch_trl dt ON dt.disp_id = d.id
                JOIN goodsreceived og ON og.id = dt.gr_id AND og.customer_id = p_customer_uuid AND og.deleted_at IS NULL
                WHERE d.deleted_at IS NULL
                    AND d.disp_date <$m$
  ];
  v_new text[] := ARRAY[
$m$        -- WH-547 (migration 266): a dispatch line counts for the customer of its GRN, whichever customer the dispatch was made for.
        -- WH-782: found by the ids of the customer's GRNs, so that only their lines and dispatches are read.
        FROM dispatch_trl dt
        JOIN dispatch d ON d.id = dt.disp_id
        WHERE dt.gr_id = ANY (ARRAY(SELECT og.id FROM goodsreceived og WHERE og.customer_id = p_customer_uuid AND og.deleted_at IS NULL))
            AND d.deleted_at IS NULL
            AND d.disp_date >= warehouse_security.business_day_start(p_from_date) AND d.disp_date < warehouse_security.business_day_start(p_to_date + 1)
    ),
    invoice_data AS (
$m$,
$m$            COALESCE(SUM(paid.amount), 0) as total_paid_amount
        -- WH-782: two reads instead of one condition with OR, which read every payment and invoice of the facility.
        FROM (
            SELECT p.amount
            FROM invoice i
            JOIN payments p ON p.invoice_id = i.id
            WHERE i.customer_id = p_customer_uuid
                AND i.deleted_at IS NULL
                AND i.inv_date >= warehouse_security.business_day_start(p_from_date) AND i.inv_date < warehouse_security.business_day_start(p_to_date + 1)
            UNION ALL
            -- Migration 172: payments of the old accounting link that name no invoice count for their customer, by payment day.
            SELECT p.amount
            FROM payments p
            WHERE p.invoice_id IS NULL AND p.customer_id = p_customer_uuid
                AND p.payment_date >= warehouse_security.business_day_start(p_from_date) AND p.payment_date < warehouse_security.business_day_start(p_to_date + 1)
        ) paid
    )
$m$,
$m$    -- WH-782: the dispatch lines of the customer's GRNs, found once for all months.
    own_dispatches AS MATERIALIZED (
        SELECT d.id, d.disp_date, dt.disp_qty
        FROM dispatch_trl dt
        JOIN dispatch d ON d.id = dt.disp_id
        WHERE dt.gr_id = ANY (ARRAY(SELECT og.id FROM goodsreceived og WHERE og.customer_id = p_customer_uuid AND og.deleted_at IS NULL))
            AND d.deleted_at IS NULL
    ),
    grn_monthly AS (
$m$,
$m$            COALESCE(SUM(d.disp_qty), 0) as dispatch_quantity
        FROM own_dispatches d
        WHERE d.disp_date >=$m$,
$m$                SELECT COALESCE(SUM(d.disp_qty), 0)
                FROM own_dispatches d
                WHERE d.disp_date <$m$
  ];
  v_count integer;
  i integer;
BEGIN
  -- Already patched (a second run): nothing to do.
  IF position('WH-782' IN v_def) > 0 THEN
    RETURN;
  END IF;
  FOR i IN 1 .. array_length(v_old, 1) LOOP
    v_count := (length(v_def) - length(replace(v_def, v_old[i], ''))) / length(v_old[i]);
    IF v_count <> 1 THEN
      RAISE EXCEPTION 'get_customer_activity_detail: expected marker % once, found % times', i, v_count;
    END IF;
    v_def := replace(v_def, v_old[i], v_new[i]);
  END LOOP;
  -- pg_get_functiondef gives CREATE OR REPLACE: the same signature, so owner, grants and settings stay as they are.
  EXECUTE v_def;
END $patch$;

NOTIFY pgrst, 'reload schema';
