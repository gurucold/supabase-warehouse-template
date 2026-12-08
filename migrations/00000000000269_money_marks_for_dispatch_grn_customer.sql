-- Money marks for the GRN's customer on cross-customer dispatch changes (WH-548, Product 2026-12-07): topic
-- "money marks for dispatch GRN customer".
--
-- When a dispatch made for customer Y carries a lot from customer X's GRN (WH-537, migration 262), X's rent not yet billed runs to that
-- dispatch's disp_date and depends on its deleted_at state. Previously warehouse_sync.log_change() emitted 'money' stale marks on
-- dispatch and dispatch_trl changes only for the dispatch's customer_id (Y), leaving X's phone and administrators' kept row for X with
-- stale rent-not-yet-billed figures until X's own lot changed.
--
-- Patch warehouse_sync.log_change() in the Money marks CASE block:
--  1. WHEN 'goodsreceived' keeps mk := ARRAY[(o->>'customer_id')::uuid, (n->>'customer_id')::uuid];
--  2. WHEN 'dispatch' adds the customer_id of every line's GRN (dt.disp_id = (r->>'id')::uuid, where r := COALESCE(n, o) handles
--     INSERT, UPDATE and DELETE) to the dispatch's old/new customer_id;
--  3. WHEN 'dispatch_trl' adds old/new goodsreceived.customer_id (by o->>'gr_id' and n->>'gr_id') to old/new dispatch.customer_id.
-- The existing FOREACH over ARRAY(SELECT DISTINCT x FROM unnest(mk) x WHERE x IS NOT NULL) deduplicates and skips NULLs automatically.
-- Feed format stays 8 (money marks already exist at format 8; customer accounts and admins already receive 'money' marks for their
-- customers).
--
-- Patched by text with a marker count and an idempotency guard checking for 'WH-548', so a second run changes nothing.
-- CREATE OR REPLACE keeps warehouse_sync.log_change()'s owner, grants, search_path and SECURITY DEFINER. No role, table, column or grant
-- changes. The pg_temp helper is dropped at the end (the runner applies every pending file in one session).

DROP FUNCTION IF EXISTS pg_temp.wh548_patch(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.wh548_patch(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-548' IN v_def) > 0 THEN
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

SELECT pg_temp.wh548_patch('warehouse_sync.log_change()'::regprocedure, ARRAY[
$m$    WHEN 'goodsreceived', 'dispatch' THEN
      mk := ARRAY[(o->>'customer_id')::uuid, (n->>'customer_id')::uuid];
    WHEN 'goodsreceived_trl', 'grn_rates' THEN
      mk := ARRAY[(SELECT x.customer_id FROM public.goodsreceived x WHERE x.id = (o->>'gr_id')::uuid),
                  (SELECT x.customer_id FROM public.goodsreceived x WHERE x.id = (n->>'gr_id')::uuid)];
    WHEN 'dispatch_trl' THEN
      mk := ARRAY[(SELECT x.customer_id FROM public.dispatch x WHERE x.id = (o->>'disp_id')::uuid),
                  (SELECT x.customer_id FROM public.dispatch x WHERE x.id = (n->>'disp_id')::uuid)];$m$
], ARRAY[
$m$    WHEN 'goodsreceived' THEN
      mk := ARRAY[(o->>'customer_id')::uuid, (n->>'customer_id')::uuid];
    WHEN 'dispatch' THEN
      -- WH-548 (migration 269): a dispatch change also marks the customer of each line's GRN.
      mk := ARRAY[(o->>'customer_id')::uuid, (n->>'customer_id')::uuid]
            || ARRAY(SELECT gr.customer_id
                       FROM public.dispatch_trl dt
                       JOIN public.goodsreceived gr ON gr.id = dt.gr_id
                      WHERE dt.disp_id = (r->>'id')::uuid);
    WHEN 'goodsreceived_trl', 'grn_rates' THEN
      mk := ARRAY[(SELECT x.customer_id FROM public.goodsreceived x WHERE x.id = (o->>'gr_id')::uuid),
                  (SELECT x.customer_id FROM public.goodsreceived x WHERE x.id = (n->>'gr_id')::uuid)];
    WHEN 'dispatch_trl' THEN
      mk := ARRAY[(SELECT x.customer_id FROM public.dispatch x WHERE x.id = (o->>'disp_id')::uuid),
                  (SELECT x.customer_id FROM public.dispatch x WHERE x.id = (n->>'disp_id')::uuid),
                  (SELECT x.customer_id FROM public.goodsreceived x WHERE x.id = (o->>'gr_id')::uuid),
                  (SELECT x.customer_id FROM public.goodsreceived x WHERE x.id = (n->>'gr_id')::uuid)];$m$
]);

DROP FUNCTION IF EXISTS pg_temp.wh548_patch(regprocedure, text[], text[]);
