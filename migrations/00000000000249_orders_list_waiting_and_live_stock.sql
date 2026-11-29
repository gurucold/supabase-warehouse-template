-- Orders list: how long an order has waited and how many items are short (WH-440): topic "orders list waiting and live stock". Named by
-- topic; its number is taken when the work is assembled for main. Product's three rulings (2026-11-29):
--
--  1. get_orders_list returns, per order, waiting_since = the time the oldest line still pending was first added (order_items.created_at,
--     which no function rewrites: a quantity change is an UPDATE of requested_quantity only, so it never restarts the wait).
--  2. It returns short_items = the number of pending lines whose requested_quantity is more than the stock on hand NOW, read as the opened
--     order reads it (get_order_with_items: COALESCE(goodsreceived_trl.stock, order_items.current_stock) through order_items.grn_items_id).
--  3. Administrator, supervisor and staff get the longest-waiting order first; a customer account keeps today's order (latest change first).
--     Ties fall back to today's order and last to the order id, so offset pages stay stable.
--
-- waiting_since and short_items are null for a customer account (the stock figure is not for customers) and for an order with nothing
-- pending (reachable with p_has_items = false). One set-based pass: waiting_since joins the existing per-order aggregate of the candidate
-- set; the stock join runs only for the orders of the returned page, by goodsreceived_trl's primary key. No index is added: the
-- unique key (order_id, grn_items_id) on order_items already serves the per-order lookups. Same signature, owner, grants and search_path
-- (the function is replaced from its own definition, the migration 130 / 216 pattern); the existing return fields are untouched.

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
    v_count := (length(v_def) - length(replace(v_def, p_old[i], ''))) / length(p_old[i]);
    IF v_count <> 1 THEN
      RAISE EXCEPTION '%: expected marker % once, found % times', p_function, i, v_count;
    END IF;
    v_def := replace(v_def, p_old[i], p_new[i]);
  END LOOP;
  EXECUTE v_def;
END $$;

SELECT pg_temp.patch_function('public.get_orders_list(uuid, text, boolean, uuid, integer, integer, text)'::regprocedure, ARRAY[
$m$    v_has_more BOOLEAN;$m$,
$m$    v_offset := GREATEST(COALESCE(p_offset, 0), 0);$m$,
$m$CASE WHEN l.pending THEN o.updated_at ELSE ld.created_at END AS sort_key$m$,
$m$COALESCE(bool_or(oi.item_status = 'pending'), false) AS pending$m$,
$m$row_number() OVER (ORDER BY cand.sort_key DESC NULLS LAST, cand.created_at DESC, cand.order_id) AS rn$m$,
$m$ORDER BY cand.sort_key DESC NULLS LAST, cand.created_at DESC, cand.order_id
        LIMIT v_limit OFFSET v_offset$m$,
$m$SELECT cand.order_id, row_number()$m$,
$m$AS total_items,$m$,
$m$FROM public.order_items oi WHERE oi.order_id = o.id
    ) li$m$,
$m$'dispatch_created_at', ld.created_at$m$
], ARRAY[
$m$    v_has_more BOOLEAN;
    v_oldest_first BOOLEAN;$m$,
$m$    v_offset := GREATEST(COALESCE(p_offset, 0), 0);
    -- WH-440: the warehouse roles (everyone but a customer account) get the longest-waiting order first.
    v_oldest_first := v_user_profile.role::text IS DISTINCT FROM 'customer';$m$,
$m$CASE WHEN l.pending THEN o.updated_at ELSE ld.created_at END AS sort_key, l.waiting_since$m$,
$m$COALESCE(bool_or(oi.item_status = 'pending'), false) AS pending,
                   min(oi.created_at) FILTER (WHERE oi.item_status = 'pending') AS waiting_since$m$,
$m$row_number() OVER (ORDER BY CASE WHEN v_oldest_first THEN cand.waiting_since END ASC NULLS LAST, cand.sort_key DESC NULLS LAST, cand.created_at DESC, cand.order_id) AS rn$m$,
$m$ORDER BY CASE WHEN v_oldest_first THEN cand.waiting_since END ASC NULLS LAST, cand.sort_key DESC NULLS LAST, cand.created_at DESC, cand.order_id
        LIMIT v_limit OFFSET v_offset$m$,
$m$SELECT cand.order_id, cand.waiting_since, row_number()$m$,
$m$AS total_items,
               (count(*) FILTER (WHERE oi.item_status = 'pending' AND oi.requested_quantity > COALESCE(grt.stock, oi.current_stock)))::integer AS short_items,$m$,
$m$FROM public.order_items oi
        LEFT JOIN public.goodsreceived_trl grt ON grt.id = oi.grn_items_id
        WHERE oi.order_id = o.id
    ) li$m$,
$m$'dispatch_created_at', ld.created_at,
                'waiting_since', CASE WHEN v_oldest_first THEN page.waiting_since END,
                'short_items', CASE WHEN v_oldest_first AND li.total_items > 0 THEN li.short_items END$m$
]);

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
