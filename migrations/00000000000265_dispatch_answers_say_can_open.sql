-- A customer account is not offered a link to a dispatch it may not open (WH-545): topic "dispatch answers say can open". A dispatch made
-- for customer Y may carry goods from a GRN of customer X (WH-537): X's GRN dispatches and X's invoice name it, and get_dispatch_details
-- refuses X's account. The answers now say it, so the app can show the number as plain text instead of a link.
--
-- 1. warehouse_security.can_open_dispatch(dispatch id): true exactly when the caller may open that dispatch with get_dispatch_details
--    (authorize_rpc and the function's own filter): administrators, supervisors and staff any dispatch; a customer account a dispatch that
--    is not deleted and whose customer it holds (warehouse_security.owns_customer), so an account holding X and Y may open Y's. False for
--    an unknown or missing id. Only the functions below call it; no app role may.
-- 2. get_grn_item_dispatches: each data.dispatches[] entry gains can_open.
-- 3. get_invoice_items_detailed: each item's dispatch object gains can_open.
--    get_invoice_data gains the same key in its definition file (migrations/definitions/get_invoice_data.sql), applied after this file.
--
-- Fields are only added; signatures, grants and who may call each function are unchanged. Patched by text with a marker count; a function
-- that already carries this change (its 'WH-545' comment) is left alone, so a second run changes nothing. No role, table or column changes.

CREATE OR REPLACE FUNCTION warehouse_security.can_open_dispatch(p_dispatch_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog'
    AS $$
  SELECT COALESCE((
    SELECT me.role IN ('admin', 'supervisor', 'staff') OR (d.deleted_at IS NULL AND warehouse_security.owns_customer(d.customer_id))
    FROM public.dispatch d CROSS JOIN (SELECT warehouse_security.active_role() AS role) me
    WHERE d.id = p_dispatch_id
  ), false);
$$;
REVOKE ALL ON FUNCTION warehouse_security.can_open_dispatch(uuid) FROM PUBLIC, anon, authenticated, service_role;

DO $patch$
DECLARE
  v_def text := pg_get_functiondef('public.get_grn_item_dispatches(uuid)'::regprocedure);
  v_before text := $m$      'note', d.note
    -- WH-544 (migration 264)$m$;
  v_after text := $m$      'note', d.note,
      -- WH-545 (migration 265): whether this caller may open the dispatch.
      'can_open', warehouse_security.can_open_dispatch(d.id)
    -- WH-544 (migration 264)$m$;
  v_count integer;
BEGIN
  IF position('WH-545' IN v_def) > 0 THEN
    RETURN;  -- Already patched.
  END IF;
  v_count := (length(v_def) - length(replace(v_def, v_before, ''))) / length(v_before);
  IF v_count <> 1 THEN
    RAISE EXCEPTION 'get_grn_item_dispatches: expected the marker once, found % times', v_count;
  END IF;
  EXECUTE replace(v_def, v_before, v_after);
END
$patch$;

DO $patch$
DECLARE
  v_def text := pg_get_functiondef('public.get_invoice_items_detailed(uuid)'::regprocedure);
  v_before text := $m$          'disp_id', line.dispatch_id,
$m$;
  v_after text := $m$          'disp_id', line.dispatch_id,
          -- WH-545 (migration 265): whether this caller may open the dispatch.
          'can_open', warehouse_security.can_open_dispatch(line.dispatch_id),
$m$;
  v_count integer;
BEGIN
  IF position('WH-545' IN v_def) > 0 THEN
    RETURN;  -- Already patched.
  END IF;
  v_count := (length(v_def) - length(replace(v_def, v_before, ''))) / length(v_before);
  IF v_count <> 1 THEN
    RAISE EXCEPTION 'get_invoice_items_detailed: expected the marker once, found % times', v_count;
  END IF;
  EXECUTE replace(v_def, v_before, v_after);
END
$patch$;

NOTIFY pgrst, 'reload schema';
