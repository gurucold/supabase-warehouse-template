-- A customer account is not offered a link to a GRN or dispatch it may not open (WH-551, migration 270): topic "customer answers say can open grn and
-- dispatch" (twin of WH-545, migration 265). A dispatch made for customer Y may take goods from a GRN of customer X (WH-537, migration
-- 262): X's customer activity report names Y's dispatch (WH-547, migration 266), where get_dispatch_details refuses X's account; Y's
-- dispatch views name X's GRN, where get_grn_details refuses Y's account. The answers now say whether the caller may open each target
-- document, so the app shows unopenable numbers as plain text instead of a link.
--
-- 1. warehouse_security.can_open_grn(p_grn_id uuid): true exactly when the caller may open that GRN with get_grn_details (authorize_rpc
--    and the deleted-GRN filter of migration 137): administrators, supervisors and staff any GRN; a customer account a GRN that is not
--    deleted and whose customer it holds (warehouse_security.owns_customer), so an account holding X and Y may open both. False for an
--    unknown or missing id. Only the functions below call it; no app role may.
-- 2. public.get_customer_activity_detail(uuid, date, date): each recent_dispatches[] entry gains can_open (warehouse_security.can_open_dispatch).
-- 3. public.get_dispatch_details(uuid): each items[].grn_details object gains can_open (warehouse_security.can_open_grn), kept through
--    migration 260's key subtraction.
-- 4. public.get_customer_dispatch_list(uuid, integer, integer, boolean): each dispatches[].items[] entry gains can_open_grn
--    (warehouse_security.can_open_grn), kept through migration 260's key subtraction.
-- 5. public.get_customer_dispatch_activity(uuid, date, date): each dispatches[].items[] entry gains can_open_grn
--    (warehouse_security.can_open_grn), kept through migration 260's key subtraction.
--
-- Fields are only added; signatures, grants and who may call each function are unchanged. Patched by text with a marker count; a function
-- that already carries this change (its 'WH-551' comment) is left alone, so a second run changes nothing. No role, table or column
-- changes. The helper is dropped at the end (the runner applies every pending file in one session).

CREATE OR REPLACE FUNCTION warehouse_security.can_open_grn(p_grn_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog'
    AS $$
  SELECT COALESCE((
    SELECT me.role IN ('admin', 'supervisor', 'staff')
           OR (g.deleted_at IS NULL AND warehouse_security.owns_customer(g.customer_id))
    FROM public.goodsreceived g CROSS JOIN (SELECT warehouse_security.active_role() AS role) me
    WHERE g.id = p_grn_id
  ), false);
$$;
REVOKE ALL ON FUNCTION warehouse_security.can_open_grn(uuid) FROM PUBLIC, anon, authenticated, service_role;

DROP FUNCTION IF EXISTS pg_temp.wh551_patch(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.wh551_patch(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-551' IN v_def) > 0 THEN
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

-- 1. Customer activity detail: recent_dispatches[].can_open.
SELECT pg_temp.wh551_patch('public.get_customer_activity_detail(uuid, date, date)'::regprocedure, ARRAY[
$m$            'supervisor_name', supervisor_name,
            'packaging', packaging
        ) ORDER BY dispatch_date DESC$m$
], ARRAY[
$m$            'supervisor_name', supervisor_name,
            'packaging', packaging,
            -- WH-551: whether this caller may open the dispatch.
            'can_open', warehouse_security.can_open_dispatch(dispatch_id)
        ) ORDER BY dispatch_date DESC$m$
]);

-- 2. Dispatch details: items[].grn_details.can_open (inside jsonb_build_object before migration 260's key subtraction).
SELECT pg_temp.wh551_patch('public.get_dispatch_details(uuid)'::regprocedure, ARRAY[
$m$                                    'grn_details', CASE
                                        WHEN gr.id IS NOT NULL THEN jsonb_build_object(
                                            'id', gr.id,
                                            'gr_no', gr.gr_no,$m$
], ARRAY[
$m$                                    'grn_details', CASE
                                        WHEN gr.id IS NOT NULL THEN jsonb_build_object(
                                            'id', gr.id,
                                            -- WH-551: whether this caller may open the GRN.
                                            'can_open', warehouse_security.can_open_grn(gr.id),
                                            'gr_no', gr.gr_no,$m$
]);

-- 3. Customer dispatch list: dispatches[].items[].can_open_grn (inside jsonb_build_object before migration 260's key subtraction).
SELECT pg_temp.wh551_patch('public.get_customer_dispatch_list(uuid, integer, integer, boolean)'::regprocedure, ARRAY[
$m$          'grn_item_id', grt.id,
          'package_mark', grt.package_mark,$m$
], ARRAY[
$m$          'grn_item_id', grt.id,
          -- WH-551: whether this caller may open the GRN.
          'can_open_grn', warehouse_security.can_open_grn(gr.id),
          'package_mark', grt.package_mark,$m$
]);

-- 4. Customer dispatch activity: dispatches[].items[].can_open_grn (inside jsonb_build_object before migration 260's key subtraction).
SELECT pg_temp.wh551_patch('public.get_customer_dispatch_activity(uuid, date, date)'::regprocedure, ARRAY[
$m$                                'source_grn_id', g.id,
                                'orig_qty', gt.qty,$m$
], ARRAY[
$m$                                'source_grn_id', g.id,
                                -- WH-551: whether this caller may open the GRN.
                                'can_open_grn', warehouse_security.can_open_grn(g.id),
                                'orig_qty', gt.qty,$m$
]);

DROP FUNCTION IF EXISTS pg_temp.wh551_patch(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
