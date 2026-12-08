-- GRN details names who received another customer's dispatch (WH-541, owner 2026-12-07): topic "GRN details names who received another
-- customer's dispatch". A dispatch made for customer Y may carry goods from a GRN of customer X (WH-537).
--
-- public.get_grn_item_dispatches (the rows of the app's GRN details "Dispatches" tab, one call per lot, for every role): a dispatch
-- entry whose customer is not the GRN's customer (ids compared, never names) gains dispatch_customer_name, the name as the dispatch holds
-- it. A dispatch of the GRN's own customer does not have the key, nor does one whose stored name is blank. Every caller who may read the
-- lot gets it; who may read it is unchanged (authorize_rpc: a customer account only for a GRN of its own customer). Nothing else of the
-- other customer is added, and what migration 260 leaves out for a customer account (registration, note) stays out.
--
-- Patched by text with a marker count; a function that already carries this change (its 'WH-541' comment) is left alone, so a second
-- run changes nothing. CREATE OR REPLACE keeps the function's owner, grants, search_path and volatility. No role, table, column or grant
-- changes.

DO $patch$
DECLARE
  v_def text := pg_get_functiondef('public.get_grn_item_dispatches(uuid)'::regprocedure);
  v_before text := $m$             THEN ARRAY['registration', 'note'] ELSE ARRAY[]::text[] END ORDER BY$m$;
  v_after text := $m$             THEN ARRAY['registration', 'note'] ELSE ARRAY[]::text[] END
    -- WH-541 (migration 263): the receiving customer's name, only on a dispatch of a customer other than the GRN's.
    || CASE WHEN d.customer_id IS DISTINCT FROM (SELECT g.customer_id FROM public.goodsreceived_trl t JOIN public.goodsreceived g ON g.id = t.gr_id WHERE t.id = p_grn_item_id)
                 AND NULLIF(btrim(d.customer_name), '') IS NOT NULL
            THEN jsonb_build_object('dispatch_customer_name', d.customer_name) ELSE '{}'::jsonb END ORDER BY$m$;
  v_count integer;
BEGIN
  IF position('WH-541' IN v_def) > 0 THEN
    RETURN;  -- Already patched.
  END IF;
  v_count := (length(v_def) - length(replace(v_def, v_before, ''))) / length(v_before);
  IF v_count <> 1 THEN
    RAISE EXCEPTION 'get_grn_item_dispatches: expected the marker once, found % times', v_count;
  END IF;
  EXECUTE replace(v_def, v_before, v_after);
END
$patch$;

NOTIFY pgrst, 'reload schema';
