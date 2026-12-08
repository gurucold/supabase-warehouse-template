-- GRN customer sees vehicle and note of dispatch to another customer (WH-544, owner 2026-12-07): topic "GRN customer sees vehicle and
-- note of dispatch to another customer". A dispatch made for customer Y may carry goods from a GRN of customer X (WH-537).
--
-- public.get_grn_item_dispatches: undoes the one part of migration 260 that left registration and note of such a dispatch out of the
-- answer to X's customer account. Every caller who may read the lot now gets that dispatch's own registration and note, as staff did;
-- who may read it is unchanged (authorize_rpc: a customer account only for a GRN of its own customer). dispatch_customer_name
-- (migration 263) stays. Everything else migration 260 hides, in get_dispatch_details, get_customer_dispatch_list,
-- get_customer_dispatch_activity and get_order_change_log, stays hidden, and row-level security is not touched.
--
-- Patched by text with a marker count; a function that already carries this change (its 'WH-544' comment) is left alone, so a second
-- run changes nothing. CREATE OR REPLACE keeps the function's owner, grants, search_path and volatility. No role, table, column or grant
-- changes.

DO $patch$
DECLARE
  v_def text := pg_get_functiondef('public.get_grn_item_dispatches(uuid)'::regprocedure);
  v_before text := $m$    -- Migration 260 (WH-539): a customer account is not sent the vehicle and note of another customer's dispatch.
    ) - CASE WHEN COALESCE(warehouse_security.active_role() = 'customer', false) AND NOT warehouse_security.owns_customer(d.customer_id)
             THEN ARRAY['registration', 'note'] ELSE ARRAY[]::text[] END
$m$;
  v_after text := $m$    -- WH-544 (migration 264): the dispatch's own vehicle and note go to every caller who may read the lot.
    )
$m$;
  v_count integer;
BEGIN
  IF position('WH-544' IN v_def) > 0 THEN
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
