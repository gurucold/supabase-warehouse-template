-- A dispatch made out to customer Y may take goods from a GRN of customer X (WH-537, owner 2026-12-07): topic "dispatch takes another
-- customer's lots". It is the store's practice (1,013 lines of its history). The lot stays X's: X's stock falls, and X is billed for it
-- up to the dispatch date (WH-536, migration 261).
--
-- The refusals of create_dispatch_with_stock_check_internal and update_dispatch_smart ("Item belongs to another customer", and "Cannot
-- change the dispatch customer: items belong to another customer") are taken out of their definition files
-- (migrations/definitions/), which setup re-applies; the key-share lock on the GRNs stays, so a GRN cannot move to another customer while
-- a dispatch of it is saved, and update_grn still refuses a customer change on a GRN with dispatch lines. This migration changes:
--  1. public.import_history: a dispatch line whose GRN belongs to another customer than the dispatch is imported like any other line,
--     with no error and no note (before, one error per such line, and nothing was saved).
--  2. public.get_dispatch_details: each line's grn_details gains customer_id (the GRN's customer, next to its customer_name), for every
--     caller: the app marks a line of another customer's GRN "Goods of {owner}", also for the receiving customer's own account (card
--     WH-537, 2026-12-07). The owner's id and name are all it adds; what migration 260 hides from a customer account stays hidden.
--  3. public.get_dispatch_list_with_items (items with p_include_items): each item gains grn_customer_id and grn_customer_name (the GRN's
--     customer, as the GRN holds the name). Customer accounts are refused this call (authorize_rpc).
--  4. public.get_customer_dispatch_list (a customer account's dispatch list, with items): the same two fields on each item.
--
-- Patched by text with a marker count; a function that already carries this change (its 'WH-537' comment) is left alone, so a second
-- run changes nothing. CREATE OR REPLACE keeps each function's owner, grants, search_path and volatility. No role, table, column or grant
-- changes. The helper is dropped at the end (the runner applies every pending file in one session).

DROP FUNCTION IF EXISTS pg_temp.wh537_patch(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.wh537_patch(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-537' IN v_def) > 0 THEN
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

-- 1. The history import takes a dispatch line of another customer's GRN.
SELECT pg_temp.wh537_patch('public.import_history(jsonb, boolean)'::regprocedure, ARRAY[
$m$    UNION ALL
    SELECT 'dispatch-lines', l.line, 'GRN number', 'error',
           format('GRN %s of %s belongs to another customer than dispatch %s', l.gr_no, to_char(l.gr_date, 'DD/MM/YYYY'), l.disp_no)
      FROM imp_disp_line l WHERE l.disp_status = 'add' AND l.grn_found AND l.disp_customer IS NOT NULL AND l.grn_customer IS DISTINCT FROM l.disp_customer
$m$
], ARRAY[
$m$    -- WH-537 (migration 262): a dispatch line of a GRN of another customer than the dispatch is imported like any other line.
$m$
]);

-- 2. Dispatch details name the customer of each line's GRN.
SELECT pg_temp.wh537_patch('public.get_dispatch_details(uuid)'::regprocedure, ARRAY[
$m$                                            'registration', gr.registration,
                                            'customer_name', gr.customer_name,$m$
], ARRAY[
$m$                                            'registration', gr.registration,
                                            -- WH-537 (migration 262): the GRN's customer, for every caller (the "Goods of" mark).
                                            'customer_id', gr.customer_id,
                                            'customer_name', gr.customer_name,$m$
]);

-- 3. The dispatch list's items name the customer of their GRN.
SELECT pg_temp.wh537_patch('public.get_dispatch_list_with_items(uuid, jsonb, text, text, integer, integer, boolean)'::regprocedure, ARRAY[
$m$                ''weight'', grt.weight, ''gr_no'', gr.gr_no, ''grn_qty'', grt.qty,$m$
], ARRAY[
$m$                ''weight'', grt.weight, ''gr_no'', gr.gr_no, ''grn_qty'', grt.qty,
                ''grn_customer_id'', gr.customer_id, ''grn_customer_name'', gr.customer_name,  -- WH-537 (migration 262): the customer of the GRN.$m$
]);

-- 4. A customer account's dispatch list names the customer of each item's GRN.
SELECT pg_temp.wh537_patch('public.get_customer_dispatch_list(uuid, integer, integer, boolean)'::regprocedure, ARRAY[
$m$          'gr_no', gr.gr_no,
          'grn_qty', grt.qty,$m$
], ARRAY[
$m$          'gr_no', gr.gr_no,
          -- WH-537 (migration 262): the customer of the GRN (the "Goods of" mark).
          'grn_customer_id', gr.customer_id,
          'grn_customer_name', gr.customer_name,
          'grn_qty', grt.qty,$m$
]);

DROP FUNCTION pg_temp.wh537_patch(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
