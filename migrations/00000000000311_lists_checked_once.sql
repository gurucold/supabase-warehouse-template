-- Migration 311 (topic "lists_checked_once", WH-743): three lists no longer do the work of the whole facility one row at a time to show a page.
-- Faults M2, L15 and L7 of the review, and the part of L40 that loses no hit.
--
--  1. get_invoiceable_grns (the GRN picker of a new invoice) asked warehouse_security.grn_invoiceable for every live GRN, once for the page
--     and once for the total. Now the setting "invoice as goods leave" is read once, the GRNs with a free dispatch line are found once as a
--     set (the way of invoiced_grn_states, migration 207), and page and total come from it. The rule is the one of grn_invoiceable and
--     grn_has_free_dispatch_line, which get_grn_details keeps using: change them together. GRNs of the same date keep one fixed order (the
--     id); before, it was left to chance.
--  2. get_invoices_list with p_payment_status asked warehouse_security.invoice_payment_state for every invoice. Now the payments are added up
--     once, only when the filter is set, and compared by the same rule. Without the filter nothing changes.
--  3. get_dispatch_list_with_items, a search sorted by dispatch number: with more than 2,000 hits the page is read along the list's own index
--     (idx_dispatch_list_no_asc / _desc), so the sort value is not worked out for every hit. With fewer hits it is as before.
--  4. The same search with a short word (one or two letters, which the word indexes cannot find) beside a longer one: the longer word is looked
--     for through its index and the short one only in what that found. Every hit stays. A search of short words alone is as before.
--
-- No signature, answer, message, grant or role changes. Functions 2 and 3 are patched by text with a marker count; a function that already
-- carries this change (its 'WH-743' comment) is left alone, so a second run changes nothing. The helper is dropped at the end.

DROP FUNCTION IF EXISTS pg_temp.wh743_patch(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.wh743_patch(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-743' IN v_def) > 0 THEN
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

-- 1. The GRN picker of a new invoice.
CREATE OR REPLACE FUNCTION public.get_invoiceable_grns(p_limit integer DEFAULT 100, p_offset integer DEFAULT 0, p_search_grn_no text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'extensions', 'utils', 'pg_temp'
AS $function$
DECLARE
    v_grns jsonb;
    v_total_count bigint;
    v_goods_leave boolean;
BEGIN
  PERFORM warehouse_security.authorize_rpc('get_invoiceable_grns',jsonb_build_object());
    v_goods_leave := warehouse_security.invoice_as_goods_leave();
    -- WH-743 (migration 311): the rule of warehouse_security.grn_invoiceable for all GRNs at once, for the page and for the total.
    WITH candidates AS MATERIALIZED (
        SELECT gr.id, gr.date
        FROM goodsreceived gr
        WHERE gr.deleted_at IS NULL
          AND (v_goods_leave OR (gr.out_of_stock IS TRUE AND gr.invoiced IS FALSE))
          AND (p_search_grn_no IS NULL OR gr.gr_no ILIKE '%' || p_search_grn_no || '%')
    ), free AS MATERIALIZED (
        -- Setting on only: warehouse_security.grn_has_free_dispatch_line as a set: a dispatch line (dispatch not deleted) on no live
        -- invoice and not taken as billed by a live imported invoice.
        SELECT DISTINCT dt.gr_id
        FROM dispatch_trl dt
        JOIN dispatch d ON d.id = dt.disp_id AND d.deleted_at IS NULL
        WHERE v_goods_leave
          AND dt.gr_id IN (SELECT c.id FROM candidates c)
          AND NOT EXISTS (SELECT 1 FROM invoice_trl it JOIN invoice iv ON iv.id = it.invoice_id
                          WHERE it.disp_trl_id = dt.id AND iv.deleted_at IS NULL AND iv.cancelled_at IS NULL)
          AND NOT EXISTS (SELECT 1 FROM imported_billed_dispatches b JOIN invoice bi ON bi.id = b.invoice_id
                          WHERE b.disp_trl_id = dt.id AND bi.deleted_at IS NULL AND bi.cancelled_at IS NULL)
    ), invoiceable AS MATERIALIZED (
        SELECT c.id, c.date FROM candidates c
        WHERE NOT v_goods_leave OR c.id IN (SELECT f.gr_id FROM free f)
    ), page AS MATERIALIZED (
        SELECT i.id, i.date FROM invoiceable i
        ORDER BY i.date DESC, i.id
        LIMIT p_limit OFFSET p_offset
    )
    SELECT (SELECT COUNT(*) FROM invoiceable),
           COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
            'grn_id', gr.id,
            'gr_no', gr.gr_no,
            'gr_date', gr.date,
            'customer_id', gr.customer_id,
            'customer_name', gr.customer_name,
            'supervisor_id', gr.supervisor_id,
            'supervisor_name', gr.supervisor_name,
            'sender_id', gr.sender_id,
            'sender_name', gr.sender_name,
            'registration', gr.registration,
            'note', gr.note,
            'leon', gr.leon,
            'gr_image_url', (SELECT storage_path FROM grn_images WHERE grn_id = gr.id AND image_type = 'header' AND warehouse_security.grn_image_visible(grn_images.status, grn_images.uploaded_by) LIMIT 1),
            'created_by', gr.created_by,
            'updated_by', gr.updated_by,
            'created_at', gr.created_at,
            'updated_at', gr.updated_at
        ) ORDER BY p.date DESC, p.id)
        FROM page p
        JOIN goodsreceived gr ON gr.id = p.id
    ), '[]'::jsonb)
    INTO v_total_count, v_grns;

    RETURN utils.success_response_paginated(v_grns, v_total_count, p_limit, p_offset);
EXCEPTION
    WHEN OTHERS THEN
        RETURN utils.database_error_response('Failed to get invoiceable GRNs', SQLERRM, SQLSTATE);
END;
$function$;

-- 2. The invoice list's payment filter.
SELECT pg_temp.wh743_patch((SELECT p.oid FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
                             WHERE n.nspname = 'public' AND p.proname = 'get_invoices_list')::regprocedure, ARRAY[
$m$    EXECUTE $tmpl$WITH f AS MATERIALIZED (
$m$,
$m$        JOIN public.goodsreceived gr ON gr.id = i.gr_id
        WHERE i.deleted_at IS NULL
$m$,
$m$            AND ($17 IS NULL OR warehouse_security.invoice_payment_state(i.id)->>'payment_status' = $17)
$m$
], ARRAY[
$m$    EXECUTE $tmpl$WITH pay AS MATERIALIZED (
        -- WH-743 (migration 311): the payments of each invoice, added up once and only for the payment filter.
        SELECT p.invoice_id, sum(p.amount) AS paid
        FROM public.payments p
        WHERE $17 IS NOT NULL AND p.invoice_id IS NOT NULL
        GROUP BY p.invoice_id
    ), f AS MATERIALIZED (
$m$,
$m$        JOIN public.goodsreceived gr ON gr.id = i.gr_id
        LEFT JOIN pay ON pay.invoice_id = i.id
        WHERE i.deleted_at IS NULL
$m$,
$m$            -- The rule of warehouse_security.invoice_payment_state (a cancelled invoice has no payment status): change them together.
            AND ($17 IS NULL OR (i.cancelled_at IS NULL AND $17 =
                CASE WHEN COALESCE(i.total, 0)::numeric(12,2) - COALESCE(pay.paid, 0)::numeric(14,2) <= 0 THEN 'paid'
                     WHEN COALESCE(pay.paid, 0)::numeric(14,2) > 0 THEN 'part_paid'
                     ELSE 'due' END))
$m$
]);

-- 3. and 4. The dispatch search: the order by number, and a short word beside a longer one.
SELECT pg_temp.wh743_patch('public.get_dispatch_list_with_items(uuid, jsonb, text, text, integer, integer, boolean)'::regprocedure, ARRAY[
$m$    v_ctes text;
BEGIN
$m$,
$m$        FOREACH v_term IN ARRAY warehouse_security.search_terms(p_filters->>'search') LOOP
            IF v_customer_filter <> '' THEN
$m$,
$m$            page_ids AS (SELECT pre.id FROM (SELECT * FROM f%s) pre ORDER BY %s LIMIT %s OFFSET %s),
$m$,
$m$            v_where, v_cut, v_order_by, p_limit, v_offset);
    ELSE
$m$,
$m$        v_ctes := format($c$f AS MATERIALIZED (SELECT d.id, d.disp_no, d.disp_date, d.customer_name FROM dispatch d WHERE 1=1 %s),
$m$
], ARRAY[
$m$    v_ctes text;
    v_page_ids text;
    v_long_word boolean;
BEGIN
$m$,
$m$        -- WH-743 (migration 311): a word of one or two letters cannot use a trigram index. Beside a longer word it is tested only on the
        -- dispatches that the longer word finds; the hits are the same. A pattern is the word between two % signs.
        v_long_word := EXISTS (SELECT 1 FROM unnest(warehouse_security.search_terms(p_filters->>'search')) AS t WHERE length(t) >= 5);
        FOREACH v_term IN ARRAY warehouse_security.search_terms(p_filters->>'search') LOOP
            IF v_customer_filter <> '' OR (v_long_word AND length(v_term) < 5) THEN
$m$,
$m$            page_ids AS (%s),
$m$,
$m$            v_where, v_page_ids);
    ELSE
$m$,
$m$        v_page_ids := format('SELECT pre.id FROM (SELECT * FROM f%s) pre ORDER BY %s LIMIT %s OFFSET %s', v_cut, v_order_by, p_limit, v_offset);
        IF v_cut = '' THEN
            -- WH-743 (migration 311): sorted by number, the sort value of every hit is costly. With many hits the page is read along the index
            -- of that value instead (the hits are only looked up on the way); only one of the two halves runs.
            v_page_ids := format($p$SELECT few.id FROM (SELECT pre.id FROM f pre WHERE (SELECT n FROM total) <= 2000 ORDER BY %1$s LIMIT %2$s OFFSET %3$s) few
                UNION ALL
                SELECT many.id FROM (SELECT d.id FROM dispatch d WHERE (SELECT n FROM total) > 2000 AND (d.id IN (SELECT f.id FROM f)) IS TRUE ORDER BY %1$s LIMIT %2$s OFFSET %3$s) many$p$,
                v_order_by, p_limit, v_offset);
        END IF;
        v_ctes := format($c$f AS MATERIALIZED (SELECT d.id, d.disp_no, d.disp_date, d.customer_name FROM dispatch d WHERE 1=1 %s),
$m$
]);

DROP FUNCTION pg_temp.wh743_patch(regprocedure, text[], text[]);
