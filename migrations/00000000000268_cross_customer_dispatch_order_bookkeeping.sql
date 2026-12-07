-- WH-555: cross-customer direct-dispatch order bookkeeping (topic "cross-customer dispatch order bookkeeping").
--
-- A dispatch made for customer Y may take goods from a GRN of customer X (WH-537, migration 262). When creating a
-- direct dispatch, create_dispatch_with_stock_check_internal already looks up X's OPEN order (by gr.customer_id) and
-- consumes X's order line. However, if X's order line is deleted on full consumption (ON DELETE SET NULL clears
-- dispatch_trl.source_order_item_id) or X's order is no longer OPEN, deleting or editing down Y's dispatch passed Y's
-- customer_id into warehouse_security.restore_to_order, restoring X's lot into Y's OPEN order (or creating an OPEN
-- order for Y) and leaking X's GRN/stock details into Y's cart.
--
-- This migration patches:
--  1. warehouse_security.restore_to_order: enforces a defense-in-depth ownership invariant — a lot can only ever be
--     restored to its own GRN customer's order (v_lot_customer_id := COALESCE(v_cart_line.customer_id, p_customer_id)),
--     requiring o.customer_id = v_lot_customer_id across p_source_order_id, p_source_item_id, fallback OPEN order
--     lookup, new OPEN order creation, and fallback grns_customer_name lookup.
--  2. public.delete_dispatch_with_order_cleanup: selects gr.customer_id AS grn_customer_id for each dispatch line and
--     passes v_cart_line.grn_customer_id to warehouse_security.restore_to_order instead of v_dispatch_record.customer_id.
--
-- update_dispatch_smart is maintained in migrations/definitions/update_dispatch_smart.sql (applied by setup after
-- numbered migrations).
--
-- Patched by text with a marker count; a function that already carries this change (its 'WH-555' comment) is left
-- alone, so a second run changes nothing. CREATE OR REPLACE keeps each function's owner, grants, search_path (including
-- migration 122's pg_temp pin on restore_to_order), and volatility. No role, table, column or grant changes. The helper
-- is dropped at the end (the runner applies every pending file in one session).

DROP FUNCTION IF EXISTS pg_temp.wh555_patch(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.wh555_patch(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-555' IN v_def) > 0 THEN
    RETURN;  -- Already patched.
  END IF;
  IF array_length(p_old, 1) IS DISTINCT FROM array_length(p_new, 1) THEN
    RAISE EXCEPTION '%: the marker list and the replacement list differ in length', p_function;
  END IF;
  FOR i IN 1 .. array_length(p_old, 1) LOOP
    IF position(p_old[i] IN p_new[i]) > 0 THEN
      RAISE EXCEPTION '%: the replacement of marker % contains the marker', p_function, i;
    END IF;
    v_count := (length(v_def) - length(replace(v_def, p_old[i], ''))) / length(p_old[i]);
    IF v_count <> 1 THEN
      RAISE EXCEPTION '%: expected marker % once, found % times', p_function, i, v_count;
    END IF;
    v_def := replace(v_def, p_old[i], p_new[i]);
  END LOOP;
  EXECUTE v_def;
END $$;

-- 1. Defense-in-depth invariant: a lot can only ever be restored to its own GRN customer's order.
SELECT pg_temp.wh555_patch('warehouse_security.restore_to_order(uuid, uuid, uuid, uuid, uuid, integer, uuid)'::regprocedure, ARRAY[
$m$    v_restore_cart_id uuid;
    v_dispatch_customer_name text;
BEGIN$m$,
$m$    IF NOT FOUND THEN
        RETURN NULL;
    END IF;

    SELECT d.customer_name INTO v_dispatch_customer_name FROM dispatch d WHERE d.id = p_dispatch_id;

    v_restore_cart_id := COALESCE(
        p_source_order_id,
        (SELECT oi.order_id FROM order_items oi WHERE oi.id = p_source_item_id),
        (SELECT o.id FROM orders o
         WHERE o.customer_id = p_customer_id AND o.status = 'OPEN' AND o.deleted_at IS NULL
         ORDER BY o.created_at, o.id
         LIMIT 1));$m$,
$m$        FROM customers c
        WHERE c.id = p_customer_id
        ON CONFLICT DO NOTHING$m$,
$m$            v_cart_line.customer_id,
            COALESCE(v_cart_line.customer_name, v_dispatch_customer_name, ''),
            v_cart_line.stock,$m$
], ARRAY[
$m$    v_restore_cart_id uuid;
    v_dispatch_customer_name text;
    v_lot_customer_id uuid;
BEGIN$m$,
$m$    IF NOT FOUND THEN
        RETURN NULL;
    END IF;

    -- WH-555 (migration 268): a lot can only be restored to its own GRN customer's order, never another customer's.
    v_lot_customer_id := COALESCE(v_cart_line.customer_id, p_customer_id);

    SELECT d.customer_name INTO v_dispatch_customer_name FROM dispatch d WHERE d.id = p_dispatch_id;

    v_restore_cart_id := COALESCE(
        (SELECT o.id FROM orders o WHERE o.id = p_source_order_id AND o.customer_id = v_lot_customer_id),
        (SELECT oi.order_id FROM order_items oi JOIN orders o ON o.id = oi.order_id
         WHERE oi.id = p_source_item_id AND o.customer_id = v_lot_customer_id),
        (SELECT o.id FROM orders o
         WHERE o.customer_id = v_lot_customer_id AND o.status = 'OPEN' AND o.deleted_at IS NULL
         ORDER BY o.created_at, o.id
         LIMIT 1));$m$,
$m$        FROM customers c
        WHERE c.id = v_lot_customer_id
        ON CONFLICT DO NOTHING$m$,
$m$            v_cart_line.customer_id,
            COALESCE(v_cart_line.customer_name, (SELECT c.name FROM customers c WHERE c.id = v_lot_customer_id), ''),
            v_cart_line.stock,$m$
]);

-- 2. Dispatch delete restores each lot to its GRN customer's order, not the receiving dispatch customer's.
SELECT pg_temp.wh555_patch('public.delete_dispatch_with_order_cleanup(uuid, uuid)'::regprocedure, ARRAY[
$m$            gt.item_name,
            gt.package_mark,
            gr.gr_no
        FROM dispatch_trl dt
        JOIN goodsreceived_trl gt ON gt.id = dt.gr_trl_id
        JOIN goodsreceived gr ON gr.id = gt.gr_id$m$,
$m$        v_restore_cart_id := warehouse_security.restore_to_order(
            p_dispatch_id, v_dispatch_record.source_order_id, v_cart_line.source_order_item_id,
            v_dispatch_record.customer_id, v_cart_line.gr_trl_id, v_cart_line.give_back, v_user_profile_id);$m$
], ARRAY[
$m$            gt.item_name,
            gt.package_mark,
            gr.gr_no,
            gr.customer_id AS grn_customer_id
        FROM dispatch_trl dt
        JOIN goodsreceived_trl gt ON gt.id = dt.gr_trl_id
        JOIN goodsreceived gr ON gr.id = gt.gr_id$m$,
$m$        -- WH-555 (migration 268): restore each lot to its own GRN customer's order, never another dispatch customer's.
        v_restore_cart_id := warehouse_security.restore_to_order(
            p_dispatch_id, v_dispatch_record.source_order_id, v_cart_line.source_order_item_id,
            v_cart_line.grn_customer_id, v_cart_line.gr_trl_id, v_cart_line.give_back, v_user_profile_id);$m$
]);

DROP FUNCTION IF EXISTS pg_temp.wh555_patch(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
