-- WH-572: expose data.grn.customer_locked on public.get_grn_details(uuid) with exact parity
-- against update_grn's customer-lock predicate (dispatch_trl, any invoice including cancelled/deleted,
-- or non-deleted order items).
--
-- Topic migration; its number is taken when assembled for main.
-- Patched by text with marker counts; no role, table, column, grant, owner, search_path or
-- volatility changes.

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

SELECT pg_temp.patch_function('public.get_grn_details(uuid)'::regprocedure, ARRAY[
$m$                    'invoiced', COALESCE(gr.invoiced, false),
                    'imported', gr.import_batch_id IS NOT NULL,  -- Migration 191 (WH-180)
                    'leon', COALESCE(gr.leon, false),$m$
], ARRAY[
$m$                    'invoiced', COALESCE(gr.invoiced, false),
                    'imported', gr.import_batch_id IS NOT NULL,  -- Migration 191 (WH-180)
                    -- WH-572: exact parity with update_grn's customer-lock predicate.
                    'customer_locked', (
                        EXISTS (SELECT 1 FROM public.dispatch_trl dt WHERE dt.gr_id = gr.id)
                        OR EXISTS (SELECT 1 FROM public.invoice inv WHERE inv.gr_id = gr.id)
                        OR EXISTS (
                            SELECT 1 FROM public.order_items oi
                            JOIN public.orders o ON o.id = oi.order_id
                            JOIN public.goodsreceived_trl gt ON gt.id = oi.grn_items_id
                            WHERE gt.gr_id = gr.id AND o.deleted_at IS NULL
                        )
                    ),
                    'leon', COALESCE(gr.leon, false),$m$
]);

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
