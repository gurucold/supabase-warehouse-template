-- Migration 309 (topic "order_written_once", WH-750): one save writes the order itself once and leaves one log entry only when the order
-- changed, and the preview of a dispatch that cannot touch an order answers without the save. Faults M18, L6 and L4 of the review.
--
--  1. M18: audit_orders wrote both copies of the whole order for every UPDATE, and each changed order line updates its order's time stamp.
--     The trigger is split like those of goodsreceived and dispatch_trl: a new or deleted order is always logged, an UPDATE only when more
--     than updated_at and updated_by changed. Who changed a line, and what, is in order_revisions, as before.
--  2. M18, L6: the trigger of order_items (update_order_updated_at_on_item_change) writes the order once in a transaction. A function that
--     writes the order itself, with who, names it in the setting warehouse.order_written_by_caller for the time its lines change; the
--     trigger then leaves that order to it. The setting is local to the transaction and is emptied right after the lines.
--       * add_item_to_order: the order number of a customer's first line is written in the same UPDATE as who and when;
--       * update_order_item_quantity, remove_item_from_order, delete_dispatch_with_order_cleanup: one UPDATE of the order at the end;
--       * restore_stock_on_dispatch_delete: no second UPDATE of an order that this save has just written.
--     create_dispatch_with_stock_check_internal does the same and reduces its order lines together (migrations/definitions/).
--     The locks keep their order: lots, order lines, order.
--  3. L4: preview_create_dispatch and preview_update_dispatch ran the whole save under the document lock (71040) and undid it, also when no
--     order could change. warehouse_security.dispatch_may_change_orders tells that beforehand, by an indexed read without a lock. When no
--     order line can change, the preview answers {success, preview, order_effects: []} at once. A refusal the save would give (too little
--     stock, a number in use) is then given by the save itself (Product, 2026-12-22). When an order line can change, all is as before.
--
-- No table, column, index, grant of an API role or signature changes.

DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-750' IN v_def) > 0 THEN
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

-- 1. The log of orders.
DROP TRIGGER IF EXISTS audit_orders ON public.orders;
CREATE TRIGGER audit_orders AFTER INSERT OR DELETE ON public.orders FOR EACH ROW
  EXECUTE FUNCTION public.audit_trigger_func();
DROP TRIGGER IF EXISTS audit_orders_update ON public.orders;
CREATE TRIGGER audit_orders_update AFTER UPDATE ON public.orders FOR EACH ROW
  WHEN ((to_jsonb(OLD.*) - ARRAY['updated_at', 'updated_by']) IS DISTINCT FROM (to_jsonb(NEW.*) - ARRAY['updated_at', 'updated_by']))
  EXECUTE FUNCTION public.audit_trigger_func();

-- 2. The order of a changed line.
CREATE OR REPLACE FUNCTION public.update_order_updated_at_on_item_change() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
DECLARE
  v_order_id uuid;
BEGIN
  IF TG_OP = 'DELETE' THEN
    v_order_id := OLD.order_id;
  ELSE
    v_order_id := NEW.order_id;
  END IF;

  -- WH-750: once in a transaction (updated_at is the transaction's own time), and not when the calling function writes the order itself.
  IF v_order_id::text IS DISTINCT FROM current_setting('warehouse.order_written_by_caller', true) THEN
    UPDATE orders
    SET updated_at = now()
    WHERE id = v_order_id AND updated_at IS DISTINCT FROM now();
  END IF;

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END $$;

SELECT pg_temp.patch_function('public.add_item_to_order(uuid, uuid, integer, uuid)'::regprocedure, ARRAY[
$m$    UPDATE public.orders SET order_no = v_order_no WHERE id = v_order_id;
  END IF;

  INSERT INTO public.order_items ($m$,
$m$  UPDATE public.orders SET updated_at = now(), updated_by = v_user_id WHERE id = v_order_id;
$m$
], ARRAY[
$m$  END IF;

  -- WH-750: the order is written once, below: its number (a first line), who and when.
  PERFORM set_config('warehouse.order_written_by_caller', v_order_id::text, true);
  INSERT INTO public.order_items ($m$,
$m$  PERFORM set_config('warehouse.order_written_by_caller', '', true);
  UPDATE public.orders SET order_no = v_order_no, updated_at = now(), updated_by = v_user_id
  WHERE id = v_order_id
    AND (order_no IS DISTINCT FROM v_order_no OR updated_at IS DISTINCT FROM now() OR updated_by IS DISTINCT FROM v_user_id);
$m$
]);

SELECT pg_temp.patch_function('public.update_order_item_quantity(uuid, integer, timestamp with time zone)'::regprocedure, ARRAY[
$m$  UPDATE public.order_items
  SET requested_quantity = p_new_quantity,
$m$,
$m$  UPDATE public.orders SET updated_at = now(), updated_by = v_user_id WHERE id = v_item.order_id;
$m$
], ARRAY[
$m$  -- WH-750: the order is written once, below, with who.
  PERFORM set_config('warehouse.order_written_by_caller', v_item.order_id::text, true);
  UPDATE public.order_items
  SET requested_quantity = p_new_quantity,
$m$,
$m$  PERFORM set_config('warehouse.order_written_by_caller', '', true);
  UPDATE public.orders SET updated_at = now(), updated_by = v_user_id WHERE id = v_item.order_id;
$m$
]);

SELECT pg_temp.patch_function('public.remove_item_from_order(uuid, timestamp with time zone)'::regprocedure, ARRAY[
$m$  DELETE FROM public.order_items WHERE id = p_order_item_id;
$m$,
$m$  UPDATE public.orders SET updated_at = now(), updated_by = v_user_id WHERE id = v_item.order_id;
$m$
], ARRAY[
$m$  -- WH-750: the order is written once, below, with who.
  PERFORM set_config('warehouse.order_written_by_caller', v_item.order_id::text, true);
  DELETE FROM public.order_items WHERE id = p_order_item_id;
$m$,
$m$  PERFORM set_config('warehouse.order_written_by_caller', '', true);
  UPDATE public.orders SET updated_at = now(), updated_by = v_user_id WHERE id = v_item.order_id;
$m$
]);

-- The other orders a give-back goes to (a lot of another customer's GRN) are written by the trigger, once each.
SELECT pg_temp.patch_function('public.delete_dispatch_with_order_cleanup(uuid, uuid)'::regprocedure, ARRAY[
$m$    FOR v_cart_line IN
$m$,
$m$        -- Update order status to OPEN and clear soft-delete
$m$
], ARRAY[
$m$    -- WH-750: the source order is written once, below, with who.
    PERFORM set_config('warehouse.order_written_by_caller', COALESCE(v_dispatch_record.source_order_id::text, ''), true);
    FOR v_cart_line IN
$m$,
$m$        PERFORM set_config('warehouse.order_written_by_caller', '', true);
        -- Update order status to OPEN and clear soft-delete
$m$
]);

SELECT pg_temp.patch_function('public.restore_stock_on_dispatch_delete()'::regprocedure, ARRAY[
$m$        WHERE id = OLD.source_order_id;
$m$
], ARRAY[
$m$        WHERE id = OLD.source_order_id
          AND (status IS DISTINCT FROM 'OPEN' OR updated_at IS DISTINCT FROM NOW());  -- WH-750: the delete has just written it.
$m$
]);

-- 3. Can this save of a dispatch change an order line? True also for a request that the save refuses before it looks at a lot (no line, a
-- lot, quantity or order that is no id or number): the save then says why. The rules are those of the save:
--   * a dispatch takes from the lines of its source order, a direct one from the lines of OPEN orders;
--   * an edit gives back what a line took from an order and no longer dispatches, whatever the state of that order.
CREATE OR REPLACE FUNCTION warehouse_security.dispatch_may_change_orders(p_items jsonb[], p_source_order text DEFAULT NULL, p_dispatch_id uuid DEFAULT NULL)
    RETURNS boolean
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
BEGIN
  IF COALESCE(cardinality(p_items), 0) = 0
     OR NOT COALESCE(pg_input_is_valid(p_source_order, 'uuid'), true)
     OR EXISTS (SELECT 1 FROM unnest(p_items) AS i(item)
                 WHERE NOT COALESCE(pg_input_is_valid(i.item ->> 'gr_trl_id', 'uuid') AND pg_input_is_valid(i.item ->> 'disp_qty', 'integer'), false)) THEN
    RETURN true;
  END IF;
  RETURN EXISTS (
      SELECT 1
        FROM public.order_items oi
        JOIN public.orders o ON o.id = oi.order_id
       WHERE oi.grn_items_id = ANY (ARRAY(SELECT (i.item ->> 'gr_trl_id')::uuid FROM unnest(p_items) AS i(item)))
         AND ((o.status = 'OPEN' AND o.deleted_at IS NULL) OR o.id = p_source_order::uuid))
    OR EXISTS (
      SELECT 1
        FROM public.dispatch_trl dt
        LEFT JOIN (SELECT (i.item ->> 'gr_trl_id')::uuid AS lot, (i.item ->> 'disp_qty')::integer AS qty FROM unnest(p_items) AS i(item)) AS n
               ON n.lot = dt.gr_trl_id
       WHERE dt.disp_id = p_dispatch_id
         AND COALESCE(dt.cart_quantity_consumed, 0) > COALESCE(n.qty, 0));
END $$;
ALTER FUNCTION warehouse_security.dispatch_may_change_orders(jsonb[], text, uuid) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_security.dispatch_may_change_orders(jsonb[], text, uuid) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION warehouse_security.dispatch_may_change_orders(jsonb[], text, uuid) IS
  'WH-750: whether the save of these dispatch lines (a new dispatch, from p_source_order or direct, or the edit of p_dispatch_id) can change an order line. The dispatch previews run the save only then.';

SELECT pg_temp.patch_function('public.preview_create_dispatch(jsonb, jsonb[])'::regprocedure, ARRAY[
$m$  PERFORM warehouse_security.authorize_rpc('preview_create_dispatch', jsonb_build_object());
$m$
], ARRAY[
$m$  PERFORM warehouse_security.authorize_rpc('preview_create_dispatch', jsonb_build_object());
  -- WH-750: no order line can change: no save is tried, and nobody waits for the document lock.
  IF NOT warehouse_security.dispatch_may_change_orders(p_dispatch_items, p_dispatch_data ->> 'source_order_id') THEN
    RETURN warehouse_security.preview_answer(jsonb_build_object('success', true));
  END IF;
$m$
]);

SELECT pg_temp.patch_function('public.preview_update_dispatch(uuid, jsonb, jsonb[])'::regprocedure, ARRAY[
$m$  PERFORM warehouse_security.authorize_rpc('preview_update_dispatch', jsonb_build_object('p_dispatch_id', p_dispatch_id));
$m$
], ARRAY[
$m$  PERFORM warehouse_security.authorize_rpc('preview_update_dispatch', jsonb_build_object('p_dispatch_id', p_dispatch_id));
  -- WH-750: no order line can change: no save is tried, and nobody waits for the document lock.
  IF NOT warehouse_security.dispatch_may_change_orders(p_dispatch_items, NULL, p_dispatch_id) THEN
    RETURN warehouse_security.preview_answer(jsonb_build_object('success', true));
  END IF;
$m$
]);

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
