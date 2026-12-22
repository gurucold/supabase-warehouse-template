-- Migration 294 (topic "customer_grn_activity_own_grns_only", WH-731): GRN activity of one customer reads only that customer's GRNs. No
-- figure changes.
--
-- public.get_customer_grn_activity, one customer: the lots, invoices, dispatches and photos were each grouped for every GRN of the facility
-- and joined to the customer's GRNs afterwards: 5 to 8 s on a two-year set, also for a customer with 23 GRNs, and the limit is 8 s. Now each
-- part is worked out for one GRN at a time (LATERAL), through the indexes on the GRN and the lot. The all-customers branch is not touched.
--
-- Not done with "IN (SELECT grn_id FROM grn_data)" in each part: PostgreSQL keeps one plan for all customers from the sixth call on one
-- connection, and with that form the plan then took over 20 s for the biggest customer. LATERAL leaves it no such choice.
--
-- The lines inside a GRN came in item name order only because the old plan read an index of that order; the order is now written down
-- (item name, then id).
--
-- Patched by text with a marker count; a function that already carries this change (its 'WH-731' comment) is left alone, so a second run
-- changes nothing. CREATE OR REPLACE keeps owner, grants, settings and volatility. No role, table, column, index or grant changes.

DO $patch$
DECLARE
  v_def text := pg_get_functiondef('public.get_customer_grn_activity(uuid,date,date)'::regprocedure);
  v_old text[] := ARRAY[
$m$        grn_items AS (
            SELECT
                grt.gr_id,
                jsonb_agg(
                    jsonb_build_object(
                        'item_name', grt.item_name,
                        'packaging', grt.packaging,
                        'quantity', grt.qty,
                        'current_stock', grt.stock,
                        'dispatched_qty', grt.qty - grt.stock,
                        'weight', grt.weight,
                        'rack', grt.rack,
                        'package_mark', grt.package_mark
                    )
                ) as items,
                COUNT(*) as item_count,
                SUM(grt.qty) as total_qty,
                COALESCE(SUM(grt.weight::numeric * grt.qty), 0) as total_weight
            FROM goodsreceived_trl grt
            GROUP BY grt.gr_id
        ),
        invoice_status AS (
            SELECT DISTINCT ON (i.gr_id)
                i.gr_id,
                jsonb_build_object(
                    'is_invoiced', true,
                    'invoice_id', i.id,
                    'invoice_number', i.inv_fin_year::text || '-' || i.inv_no::text,
                    'invoice_label', warehouse_security.invoice_label(i.inv_prefix, i.inv_no),
                    'inv_prefix', i.inv_prefix,
                    'invoice_count', COUNT(*) OVER (PARTITION BY i.gr_id),
                    'invoiced_amount', SUM(i.total) OVER (PARTITION BY i.gr_id),
                    'invoice_state', warehouse_security.grn_invoice_state(i.gr_id)
                ) as status
            FROM invoice i
            WHERE i.deleted_at IS NULL AND i.cancelled_at IS NULL
            ORDER BY i.gr_id, i.inv_date DESC, i.inv_fin_year DESC, i.inv_no DESC, i.id DESC
        ),
        dispatch_summary AS (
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
        grn_dispatch_summary AS (
            SELECT
                grt.gr_id,
                COALESCE(SUM(ds.total_dispatched), 0) as total_dispatched,
                SUM(grt.stock) as current_stock,
                MAX(COALESCE(ds.dispatch_count, 0)) as dispatch_count,
                MAX(ds.last_dispatch_date) as last_dispatch_date,
                CASE WHEN SUM(grt.stock) = 0 THEN true ELSE false END as is_fully_dispatched
            FROM goodsreceived_trl grt
            LEFT JOIN dispatch_summary ds ON grt.id = ds.gr_trl_id
            GROUP BY grt.gr_id
        ),
        image_counts AS (
            SELECT
                grn_id,
                COUNT(*) as image_count
            FROM grn_images
            WHERE warehouse_security.grn_image_visible(grn_images.status, grn_images.uploaded_by)
            GROUP BY grn_id
        ),
$m$,
$m$            LEFT JOIN grn_items gi ON gd.grn_id = gi.gr_id
            LEFT JOIN invoice_status inv ON gd.grn_id = inv.gr_id
            LEFT JOIN grn_dispatch_summary gds ON gd.grn_id = gds.gr_id
            LEFT JOIN image_counts ic ON gd.grn_id = ic.grn_id
$m$
  ];
  v_new text[] := ARRAY[
'',
$m$            -- WH-731: each part is worked out for one GRN at a time (LATERAL), so it reads only the rows of the GRNs asked for, through
            -- their indexes. Grouped parts joined afterwards read every GRN of the facility.
            LEFT JOIN LATERAL (
                SELECT
                    jsonb_agg(
                        jsonb_build_object(
                            'item_name', grt.item_name,
                            'packaging', grt.packaging,
                            'quantity', grt.qty,
                            'current_stock', grt.stock,
                            'dispatched_qty', grt.qty - grt.stock,
                            'weight', grt.weight,
                            'rack', grt.rack,
                            'package_mark', grt.package_mark
                        ) ORDER BY grt.item_name, grt.id
                    ) as items,
                    COUNT(*) as item_count,
                    SUM(grt.qty) as total_qty,
                    COALESCE(SUM(grt.weight::numeric * grt.qty), 0) as total_weight
                FROM goodsreceived_trl grt
                WHERE grt.gr_id = gd.grn_id
            ) gi ON true
            LEFT JOIN LATERAL (
                SELECT DISTINCT ON (i.gr_id)
                    jsonb_build_object(
                        'is_invoiced', true,
                        'invoice_id', i.id,
                        'invoice_number', i.inv_fin_year::text || '-' || i.inv_no::text,
                        'invoice_label', warehouse_security.invoice_label(i.inv_prefix, i.inv_no),
                        'inv_prefix', i.inv_prefix,
                        'invoice_count', COUNT(*) OVER (PARTITION BY i.gr_id),
                        'invoiced_amount', SUM(i.total) OVER (PARTITION BY i.gr_id),
                        'invoice_state', warehouse_security.grn_invoice_state(i.gr_id)
                    ) as status
                FROM invoice i
                WHERE i.deleted_at IS NULL AND i.cancelled_at IS NULL AND i.gr_id = gd.grn_id
                ORDER BY i.gr_id, i.inv_date DESC, i.inv_fin_year DESC, i.inv_no DESC, i.id DESC
            ) inv ON true
            LEFT JOIN LATERAL (
                SELECT
                    COALESCE(SUM(ds.total_dispatched), 0) as total_dispatched,
                    SUM(grt.stock) as current_stock,
                    MAX(COALESCE(ds.dispatch_count, 0)) as dispatch_count,
                    MAX(ds.last_dispatch_date) as last_dispatch_date,
                    CASE WHEN SUM(grt.stock) = 0 THEN true ELSE false END as is_fully_dispatched
                FROM goodsreceived_trl grt
                LEFT JOIN LATERAL (
                    SELECT
                        SUM(dt.disp_qty) as total_dispatched,
                        COUNT(DISTINCT d.id) as dispatch_count,
                        MAX(d.disp_date) as last_dispatch_date
                    FROM dispatch_trl dt
                    JOIN dispatch d ON dt.disp_id = d.id
                    WHERE d.deleted_at IS NULL AND dt.gr_trl_id = grt.id
                ) ds ON true
                WHERE grt.gr_id = gd.grn_id
            ) gds ON true
            LEFT JOIN LATERAL (
                SELECT COUNT(*) as image_count
                FROM grn_images
                WHERE grn_images.grn_id = gd.grn_id
                    AND warehouse_security.grn_image_visible(grn_images.status, grn_images.uploaded_by)
            ) ic ON true
$m$
  ];
  v_count integer;
  i integer;
BEGIN
  -- Already patched (a second run): nothing to do.
  IF position('WH-731' IN v_def) > 0 THEN
    RETURN;
  END IF;
  FOR i IN 1 .. array_length(v_old, 1) LOOP
    v_count := (length(v_def) - length(replace(v_def, v_old[i], ''))) / length(v_old[i]);
    IF v_count <> 1 THEN
      RAISE EXCEPTION 'get_customer_grn_activity: expected marker % once, found % times', i, v_count;
    END IF;
    v_def := replace(v_def, v_old[i], v_new[i]);
  END LOOP;
  -- pg_get_functiondef gives CREATE OR REPLACE: the same signature, so owner, grants and settings stay as they are.
  EXECUTE v_def;
END $patch$;

NOTIFY pgrst, 'reload schema';
