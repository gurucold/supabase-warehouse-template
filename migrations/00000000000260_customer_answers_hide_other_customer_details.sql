-- A customer account is never sent another customer's money or stock (WH-539): topic "customer answers hide the other customer's
-- details". A dispatch made for customer Y may carry goods from a GRN of customer X (706 such dispatches in imported history; WH-537
-- lets staff make more). Only for a caller whose active role is customer, and only for a line whose GRN (or a dispatch whose customer)
-- belongs to a customer the account does not hold (warehouse_security.owns_customer); administrators, supervisors and staff are
-- answered as before, and so is an account that holds both customers.
--
-- 1. get_dispatch_details, Y's account, a line from X's GRN: grn_details loses registration (X's vehicle), sender_name, invoiced and
--    out_of_stock; grn_item_details loses qty (what X received), stock (what X has left) and pricing_mode; invoice_details is null
--    (X's invoice number, date, charge, rate and total). statistics (invoiced items, invoice amount, average duration and days) and
--    invoices_summary (count, total, numbers, labels) leave out that line's invoice. X's name and X's GRN number and date stay
--    (grn_details.customer_name, gr_no, date; grns_summary), as do item, packing, mark, rack, weight and the quantity dispatched.
-- 2. get_grn_item_dispatches, X's account, a dispatch made for Y: the dispatch loses registration (Y's vehicle) and note. Y's name, the
--    dispatch number, date and quantity stay.
-- 3. The same rule in the other customer answers that carry such a line: get_customer_dispatch_list (items[].grn_qty) and
--    get_customer_dispatch_activity (items[].orig_qty) on Y's dispatches, and get_order_change_log (dispatch_created
--    grn_items[].grn_qty and grn_quantity) on a dispatch made from Y's order, leave out what X received.
-- The keys are left out of the answer, not sent as null. Patched by text with a marker count; a function that already carries this
-- change (its 'Migration 260 (WH-539)' comment, or 'WH-544' on get_grn_item_dispatches) is left alone, so a second run changes nothing.
-- No role, table, column, grant, owner, search_path or volatility changes.

DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('Migration 260 (WH-539)' IN v_def) > 0
     OR (p_function = 'public.get_grn_item_dispatches(uuid)'::regprocedure
         AND position('WH-544' IN v_def) > 0) THEN
    RETURN;  -- Already patched (or superseded by migration 264 on get_grn_item_dispatches).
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

-- ===== 1. get_dispatch_details =====
-- v_other_lot: the caller is a customer account and the line's GRN belongs to a customer it does not hold.
SELECT pg_temp.patch_function('public.get_dispatch_details(uuid)'::regprocedure, ARRAY[
$m$        v_result jsonb;
BEGIN$m$,
$m$                                            'pricing_mode', gr.pricing_mode,
                                            'trl_img_url', grt.trl_img_url
                                        )
                                        ELSE null$m$,
$m$                                            'out_of_stock', gr.out_of_stock
                                        )
                                        ELSE null$m$,
$m$                                    'invoice_details', CASE
                                        WHEN it.id IS NOT NULL THEN jsonb_build_object($m$,
$m$                        LEFT JOIN invoice_trl it ON dt.id = it.disp_trl_id
                                              AND EXISTS (SELECT 1 FROM invoice di WHERE di.id = it.invoice_id AND di.deleted_at IS NULL AND di.cancelled_at IS NULL)$m$,
$m$FILTER (WHERE it.id IS NULL AND EXISTS ($m$,
$m$                            JOIN invoice_trl it ON dt.id = it.disp_trl_id
                            WHERE dt.disp_id = d.id$m$,
$m$                            JOIN public.imported_billed_dispatches b ON b.disp_trl_id = dt.id
                            WHERE dt.disp_id = d.id$m$
], ARRAY[
$m$        v_result jsonb;
        -- Migration 260 (WH-539): a customer account is not sent another customer's money or stock.
        v_customer boolean := COALESCE(warehouse_security.active_role() = 'customer', false);
BEGIN$m$,
$m$                                            'pricing_mode', gr.pricing_mode,
                                            'trl_img_url', grt.trl_img_url
                                        ) - CASE WHEN v_customer AND EXISTS (SELECT 1 FROM goodsreceived og WHERE og.id = dt.gr_id AND NOT warehouse_security.owns_customer(og.customer_id))
                                                 THEN ARRAY['qty', 'stock', 'pricing_mode'] ELSE ARRAY[]::text[] END
                                        ELSE null$m$,
$m$                                            'out_of_stock', gr.out_of_stock
                                        ) - CASE WHEN v_customer AND NOT warehouse_security.owns_customer(gr.customer_id)
                                                 THEN ARRAY['registration', 'sender_name', 'invoiced', 'out_of_stock'] ELSE ARRAY[]::text[] END
                                        ELSE null$m$,
$m$                                    'invoice_details', CASE
                                        WHEN v_customer AND EXISTS (SELECT 1 FROM goodsreceived og WHERE og.id = dt.gr_id AND NOT warehouse_security.owns_customer(og.customer_id))
                                        THEN null
                                        WHEN it.id IS NOT NULL THEN jsonb_build_object($m$,
$m$                        LEFT JOIN invoice_trl it ON dt.id = it.disp_trl_id
                                              AND EXISTS (SELECT 1 FROM invoice di WHERE di.id = it.invoice_id AND di.deleted_at IS NULL AND di.cancelled_at IS NULL)
                                              AND NOT (v_customer AND EXISTS (SELECT 1 FROM goodsreceived og WHERE og.id = dt.gr_id AND NOT warehouse_security.owns_customer(og.customer_id)))$m$,
$m$FILTER (WHERE it.id IS NULL
                                   AND NOT (v_customer AND EXISTS (SELECT 1 FROM goodsreceived og WHERE og.id = dt.gr_id AND NOT warehouse_security.owns_customer(og.customer_id)))
                                   AND EXISTS ($m$,
$m$                            JOIN invoice_trl it ON dt.id = it.disp_trl_id
                            WHERE dt.disp_id = d.id
                              AND NOT (v_customer AND EXISTS (SELECT 1 FROM goodsreceived og WHERE og.id = dt.gr_id AND NOT warehouse_security.owns_customer(og.customer_id)))$m$,
$m$                            JOIN public.imported_billed_dispatches b ON b.disp_trl_id = dt.id
                            WHERE dt.disp_id = d.id
                              AND NOT (v_customer AND EXISTS (SELECT 1 FROM goodsreceived og WHERE og.id = dt.gr_id AND NOT warehouse_security.owns_customer(og.customer_id)))$m$
]);

-- ===== 2. get_grn_item_dispatches =====
SELECT pg_temp.patch_function('public.get_grn_item_dispatches(uuid)'::regprocedure, ARRAY[
$m$      'supervisor_name', d.supervisor_name,
      'note', d.note
    ) ORDER BY$m$
], ARRAY[
$m$      'supervisor_name', d.supervisor_name,
      'note', d.note
    -- Migration 260 (WH-539): a customer account is not sent the vehicle and note of another customer's dispatch.
    ) - CASE WHEN COALESCE(warehouse_security.active_role() = 'customer', false) AND NOT warehouse_security.owns_customer(d.customer_id)
             THEN ARRAY['registration', 'note'] ELSE ARRAY[]::text[] END ORDER BY$m$
]);

-- ===== 3. the other customer answers that carry such a line =====
SELECT pg_temp.patch_function('public.get_customer_dispatch_list(uuid,integer,integer,boolean)'::regprocedure, ARRAY[
$m$          'package_mark', grt.package_mark,
          'rack', grt.rack
        )
        ORDER BY grt.item_name, grt.id$m$
], ARRAY[
$m$          'package_mark', grt.package_mark,
          'rack', grt.rack
        -- Migration 260 (WH-539): a customer account is not sent what another customer received.
        ) - CASE WHEN COALESCE(warehouse_security.active_role() = 'customer', false) AND NOT warehouse_security.owns_customer(gr.customer_id)
                 THEN ARRAY['grn_qty'] ELSE ARRAY[]::text[] END
        ORDER BY grt.item_name, grt.id$m$
]);

SELECT pg_temp.patch_function('public.get_customer_dispatch_activity(uuid,date,date)'::regprocedure, ARRAY[
$m$                                'packaging', gt.packaging
                            ) ORDER BY gt.item_name$m$
], ARRAY[
$m$                                'packaging', gt.packaging
                            -- Migration 260 (WH-539): a customer account is not sent what another customer received.
                            ) - CASE WHEN COALESCE(warehouse_security.active_role() = 'customer', false) AND NOT warehouse_security.owns_customer(g.customer_id)
                                     THEN ARRAY['orig_qty'] ELSE ARRAY[]::text[] END ORDER BY gt.item_name$m$
]);

SELECT pg_temp.patch_function('public.get_order_change_log(uuid,uuid,timestamp with time zone,timestamp with time zone,uuid,text,integer,integer)'::regprocedure, ARRAY[
$m$                                      'dispatch_qty', dt.disp_qty
                                  ) ORDER BY gt.item_name$m$
], ARRAY[
$m$                                      'dispatch_qty', dt.disp_qty
                                  -- Migration 260 (WH-539): a customer account is not sent what another customer received.
                                  ) - CASE WHEN COALESCE(warehouse_security.active_role() = 'customer', false) AND NOT warehouse_security.owns_customer(gr.customer_id)
                                           THEN ARRAY['grn_qty', 'grn_quantity'] ELSE ARRAY[]::text[] END ORDER BY gt.item_name$m$
]);

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);
