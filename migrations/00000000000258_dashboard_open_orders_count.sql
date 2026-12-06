-- Operations dashboard: count open orders the same way the Orders tab does (WH-502): topic "dashboard open orders count".
-- Named by topic; its number is taken when the work is assembled for main.
--
-- Why the dashboard disagreed with the Orders tab (e.g. 15 vs 1 on Temp1):
--   * get_operations_dashboard counted orders with deleted_at IS NULL AND status = 'OPEN' AND is_ignored = false.
--   * Because each customer keeps one orders row (one_cart_per_customer) and empty orders are kept for their order number and
--     history (migration 128), an order whose lines were all removed, dispatched or deleted with their GRN stays in orders with
--     status = 'OPEN' and zero order_items (and create_dispatch_with_stock_check_internal also resets the source order's status
--     to 'OPEN' even after taking its last line). get_or_create_cart also creates/opens a row before any line is added.
--   * The Orders tab calls get_orders_list(..., p_has_items => true), which since migration 128/135 lists only non-deleted orders
--     whose customer is not soft-deleted (customers.deleted_at IS NULL) and that have at least one pending line
--     (order_items.item_status = 'pending'), without filtering on orders.status or orders.is_ignored.
--
-- Patch get_operations_dashboard(date, date) by text with a marker count (the migration 257 pattern) so pending_orders counts the
-- exact same set of open orders that get_orders_list(..., p_has_items => true) shows to administrators and supervisors.
-- Safe to run again; preserves signature, OWNER TO supabase_admin, SECURITY DEFINER, search_path and REVOKE/GRANT unchanged.
-- No role is created, altered or dropped. No pg_temp helper is created.

DO $patch$
DECLARE
  v_def text := pg_get_functiondef('public.get_operations_dashboard(date, date)'::regprocedure);
  v_old constant text := $m$            'pending_orders', (
                SELECT COUNT(*)
                FROM orders
                WHERE deleted_at IS NULL
                  AND status = 'OPEN'
                  AND is_ignored = false
            ),$m$;
  v_new constant text := $m$            -- WH-502: count the same open orders that the Orders tab shows (get_orders_list with p_has_items = true).
            'pending_orders', (
                SELECT COUNT(*)
                FROM public.orders o
                JOIN public.customers c ON c.id = o.customer_id AND c.deleted_at IS NULL
                WHERE o.deleted_at IS NULL
                  AND EXISTS (
                      SELECT 1
                      FROM public.order_items oi
                      WHERE oi.order_id = o.id
                        AND oi.item_status = 'pending'
                  )
            ),$m$;
  v_count integer;
BEGIN
  IF position('WH-502' IN v_def) > 0 THEN
    RETURN;
  END IF;
  v_count := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
  IF v_count <> 1 THEN
    RAISE EXCEPTION 'get_operations_dashboard: expected pending_orders marker once, found % times', v_count;
  END IF;
  EXECUTE replace(v_def, v_old, v_new);
END $patch$;
