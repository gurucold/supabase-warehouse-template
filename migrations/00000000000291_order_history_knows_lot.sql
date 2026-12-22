-- Migration 291: the order history knows the lot (topic "order_history_knows_lot", WH-729).
--
-- 1. record_order_revision, remove_item_from_order and clear_reused_order_lines write the lot of each line (grn_item_id, the name the
--    entries of a dispatch already use) into the entry. delete_grn_safe does the same in migrations/definitions/delete_grn_safe.sql.
-- 2. get_order_change_log, same arguments, answer and grants:
--    * it reads only the revisions of the orders that are asked for (it worked through every order of the facility and kept one customer
--      at the end), and reads the figures of the shown page only;
--    * a line's quantity before a change is the quantity of the same lot. Two lots of one GRN with the same item and mark were taken for
--      one line, so every save of the order added two entries nobody made ("25 -> 10" and "10 -> 25");
--    * an entry written before this migration names no lot. It is shown when it is certain which lot it was, else left out: the stored
--      entry stays as it is. A deleted dispatch is shown always, because it did happen: when its lot is not certain (several lots fit, or a
--      GRN of another customer with the same number does), only what the entry itself says is shown, rack and weight are blank;
--    * the received quantity, rack, weight and packaging are read by the lot, and only from a GRN of the order's own customer (they were
--      looked up by the GRN's number, which imported GRNs of two customers can share).
-- Stored entries are not changed. No role, table, column, index or grant changes. A second run changes nothing.

CREATE OR REPLACE FUNCTION warehouse_security.record_order_revision(p_order_id uuid, p_user_id uuid, p_action text DEFAULT 'UPDATE'::text, p_extra_changes jsonb DEFAULT '{}'::jsonb, p_extra_items jsonb DEFAULT '[]'::jsonb)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE v_order record; v_cart_items jsonb; v_at timestamptz := clock_timestamp(); v_id bigint;
BEGIN
  SELECT note, priority, requested_dispatch_date INTO v_order FROM public.orders WHERE id = p_order_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Order % not found', p_order_id; END IF;
  -- grn_item_id: the lot (WH-729). Two lots of one GRN can have the same item and mark; get_order_change_log tells them apart by it.
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'grn_item_id', grn_items_id,
      'item_id', grn_items_item_id,
      'item_name', grn_items_item_name,
      'quantity', requested_quantity,
      'grn_no', grns_gr_no,
      'package_mark', grn_items_package_mark
    ) ORDER BY sort_order, created_at), '[]'::jsonb)
  INTO v_cart_items FROM public.order_items WHERE order_id = p_order_id;
  INSERT INTO public.order_revisions (order_id, changed_at, changed_by, action, entry)
  VALUES (p_order_id, v_at, p_user_id, p_action, jsonb_build_object(
    'at', v_at,
    'by', p_user_id,
    'action', p_action,
    'cart_items', v_cart_items || COALESCE(p_extra_items, '[]'::jsonb),
    'changes', jsonb_build_object(
        'note', v_order.note,
        'priority', v_order.priority,
        'requested_dispatch_date', v_order.requested_dispatch_date
      ) || COALESCE(p_extra_changes, '{}'::jsonb)))
  RETURNING id INTO v_id;
  RETURN v_id;
END $function$;

-- The lines a caller adds at quantity 0 (removed from the order) name their lot too.
DO $patch$
DECLARE
  v_function regprocedure;
  v_def text;
  v_old text;
  v_new text;
  v_count integer;
BEGIN
  FOR v_function, v_old, v_new IN VALUES
    ('public.remove_item_from_order(uuid, timestamp with time zone)'::regprocedure,
     $m$    jsonb_build_array(jsonb_build_object(
      'item_id', v_item.grn_items_item_id,$m$,
     $m$    jsonb_build_array(jsonb_build_object(
      'grn_item_id', v_item.grn_items_id,
      'item_id', v_item.grn_items_item_id,$m$),
    ('warehouse_security.clear_reused_order_lines(uuid, uuid)'::regprocedure,
     $m$'item_name', oi.grn_items_item_name, 'quantity', 0,$m$,
     $m$'item_name', oi.grn_items_item_name, 'grn_item_id', oi.grn_items_id, 'quantity', 0,$m$)
  LOOP
    v_def := pg_get_functiondef(v_function);
    CONTINUE WHEN position('''grn_item_id''' IN v_def) > 0;  -- Already patched.
    v_count := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
    IF v_count <> 1 THEN
      RAISE EXCEPTION '%: expected the marker once, found it % times', v_function, v_count;
    END IF;
    EXECUTE replace(v_def, v_old, v_new);
  END LOOP;
END $patch$;

CREATE OR REPLACE FUNCTION public.get_order_change_log(p_order_id uuid DEFAULT NULL::uuid, p_customer_id uuid DEFAULT NULL::uuid, p_date_from timestamp with time zone DEFAULT NULL::timestamp with time zone, p_date_to timestamp with time zone DEFAULT NULL::timestamp with time zone, p_user_id uuid DEFAULT NULL::uuid, p_change_type text DEFAULT NULL::text, p_limit integer DEFAULT 50, p_offset integer DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'extensions', 'utils', 'pg_temp'
 SET jit TO 'off'
 SET plan_cache_mode TO 'force_custom_plan'
AS $function$
DECLARE
  c_count CONSTANT text := '^[0-9]{1,9}$';
  v_user_role text;
  v_all_customers boolean;
  v_accessible_customers uuid[];
  v_orders uuid[];
  v_result jsonb;
BEGIN
  PERFORM warehouse_security.authorize_rpc('get_order_change_log', jsonb_build_object('p_order_id', p_order_id, 'p_customer_id', p_customer_id));

  SELECT role INTO v_user_role FROM public.user_profiles WHERE auth_user_id = auth.uid();
  v_all_customers := COALESCE(v_user_role IN ('admin', 'supervisor', 'staff'), false);

  IF NOT public.is_admin_or_supervisor() THEN
    v_accessible_customers := public.user_accessible_customers();
    IF v_accessible_customers IS NULL OR array_length(v_accessible_customers, 1) IS NULL THEN
      RETURN jsonb_build_object('success', false, 'message', 'Access denied: No accessible customers', 'data', null);
    END IF;
  END IF;

  -- The orders that are asked for. Only their revisions are read (order_revisions_order_changed_at_idx), never those of other customers.
  v_orders := ARRAY(
    SELECT o.id FROM public.orders o
    WHERE (p_order_id IS NULL OR o.id = p_order_id)
      AND (p_customer_id IS NULL OR o.customer_id = p_customer_id)
      AND (v_all_customers OR o.customer_id = ANY (v_accessible_customers)));

  WITH
  revs AS MATERIALIZED (
    SELECT r.id AS rev_id, r.order_id, r.action, r.entry,
           CASE WHEN pg_input_is_valid(r.entry->>'by', 'uuid') THEN (r.entry->>'by')::uuid END AS changed_by,
           CASE WHEN r.action <> 'UPDATE' THEN r.entry->>'dispatch_id' END AS dispatch_ref,
           CASE WHEN r.action <> 'UPDATE' THEN r.entry->>'dispatch_no' END AS dispatch_no,
           CASE WHEN r.action <> 'dispatch_deleted' THEN (r.entry->>'at')::timestamptz END AS at,
           CASE WHEN r.action <> 'dispatch_deleted' AND jsonb_typeof(r.entry->'cart_items') = 'array' THEN r.entry->'cart_items' ELSE '[]'::jsonb END AS cart_items
    FROM public.order_revisions r
    WHERE r.order_id = ANY (v_orders) AND r.action IN ('UPDATE', 'auto_quantity_reduction', 'dispatch_deleted', 'grn_deleted')
  ),

  -- ===== What the entries say =====
  -- The cart as a save left it, one row per line (and the old form of a dispatch's reduction, which carried cart_items too).
  -- The lines a deleted GRN took out of the order are read too: not shown (as before), but the line is 0 from there on.
  -- lot: the lot of the line; an entry older than this migration has none. item_key: what such an entry says about the line.
  cart_lines AS MATERIALIZED (
    SELECT x.*, concat_ws(chr(31), COALESCE(x.grn_no, ''), x.package_mark_key, COALESCE(x.item_name, ''), COALESCE(x.item_id::text, '')) AS item_key
    FROM (
      SELECT r.order_id, r.rev_id, ci.n AS line_no, r.at AS ts,
             CASE r.action WHEN 'UPDATE' THEN 'save' WHEN 'grn_deleted' THEN 'grn_deleted' ELSE 'take' END AS kind,
             CASE WHEN pg_input_is_valid(ci.value->>'grn_item_id', 'uuid') THEN (ci.value->>'grn_item_id')::uuid END AS lot,
             ci.value->>'grn_no' AS grn_no,
             ci.value->>'item_name' AS item_name,
             ci.value->>'package_mark' AS package_mark,
             COALESCE(ci.value->>'package_mark', '') AS package_mark_key,
             i.id AS item_id,
             CASE WHEN r.action = 'auto_quantity_reduction' THEN (r.entry->>'new_quantity')::int ELSE (ci.value->>'quantity')::int END AS qty,
             r.changed_by, CASE WHEN pg_input_is_valid(r.dispatch_ref, 'uuid') THEN r.dispatch_ref::uuid END AS dispatch_id, r.dispatch_no
      FROM revs r
      CROSS JOIN LATERAL jsonb_array_elements(r.cart_items) WITH ORDINALITY AS ci(value, n)
      LEFT JOIN public.items i ON i.id = CASE WHEN pg_input_is_valid(ci.value->>'item_id', 'uuid') THEN (ci.value->>'item_id')::uuid END
      WHERE r.action <> 'grn_deleted' OR ci.value->>'quantity' = '0'
    ) x
  ),
  saves AS (
    SELECT rev_id, row_number() OVER (PARTITION BY order_id ORDER BY at, rev_id) AS save_no FROM revs WHERE action = 'UPDATE'
  ),
  -- What a dispatch took from a line: the entry names the lot, and since migration 121 the quantity before. The lot's names and the
  -- dispatch's supervisor are read further down, for the rows that are shown.
  reductions AS MATERIALIZED (
    SELECT r.order_id, r.rev_id,
           COALESCE((r.entry->>'timestamp')::timestamptz, r.at) AS ts,
           CASE WHEN pg_input_is_valid(r.entry->>'grn_item_id', 'uuid') THEN (r.entry->>'grn_item_id')::uuid END AS lot,
           (r.entry->>'new_quantity')::int AS qty,
           CASE WHEN r.entry->>'previous_quantity' ~ c_count THEN (r.entry->>'previous_quantity')::int END AS stored_prev_qty,
           r.dispatch_ref, r.dispatch_no
    FROM revs r
    WHERE r.action = 'auto_quantity_reduction' AND NOT (r.entry ? 'cart_items') AND r.entry ? 'grn_item_id'
  ),
  -- What a deleted dispatch gave back, one row per line; the lot is in the entry since migration 179.
  give_backs AS MATERIALIZED (
    SELECT x.*, concat_ws(chr(31), COALESCE(x.grn_no, ''), COALESCE(x.package_mark, ''), COALESCE(x.item_name, ''), '') AS item_key
    FROM (
      SELECT r.order_id, r.rev_id, min(ri.n) AS line_no,
             warehouse_security.try_timestamptz(r.entry->>'timestamp') AS shown_ts,
             COALESCE(warehouse_security.try_timestamptz(r.entry->>'timestamp'), warehouse_security.try_timestamptz(r.entry->>'at')) AS ts,
             CASE WHEN pg_input_is_valid(v.lot, 'uuid') THEN v.lot::uuid END AS lot, v.grn_no, v.item_name, v.package_mark, v.restored_text,
             CASE WHEN v.restored_text ~ c_count THEN v.restored_text::int END AS restored_qty,
             count(*) AS times, r.changed_by, r.dispatch_ref, r.dispatch_no
      FROM revs r
      CROSS JOIN LATERAL jsonb_array_elements(
             CASE WHEN jsonb_typeof(r.entry->'restored_items') = 'array' THEN r.entry->'restored_items' ELSE '[]'::jsonb END) WITH ORDINALITY AS ri(value, n)
      CROSS JOIN LATERAL (SELECT ri.value->>'grn_item_id' AS lot, ri.value->>'grn_no' AS grn_no, ri.value->>'item_name' AS item_name,
                                 ri.value->>'package_mark' AS package_mark, ri.value->>'quantity_restored' AS restored_text) v
      WHERE r.action = 'dispatch_deleted'
      GROUP BY r.order_id, r.rev_id, r.entry, r.changed_by, r.dispatch_ref, r.dispatch_no, v.lot, v.grn_no, v.item_name, v.package_mark, v.restored_text
    ) x
  ),

  -- ===== Which lot an entry without a lot was about =====
  -- The descriptions in such entries, with the most times one entry holds the same one (two times: two lots that look alike).
  old_names AS (
    SELECT s.order_id, s.item_key, s.grn_no, s.package_mark_key, s.item_name, s.item_id, max(s.times) AS most
    FROM (
      SELECT order_id, item_key, grn_no, package_mark_key, item_name, item_id, rev_id, count(*) AS times
      FROM cart_lines WHERE lot IS NULL GROUP BY 1, 2, 3, 4, 5, 6, 7
      UNION ALL
      SELECT order_id, item_key, grn_no, COALESCE(package_mark, ''), item_name, NULL::uuid, rev_id, sum(times)
      FROM give_backs WHERE lot IS NULL GROUP BY 1, 2, 3, 4, 5, 6, 7
    ) s
    GROUP BY 1, 2, 3, 4, 5, 6
  ),
  -- The lots a description fits: lots of the order's own customer (never of another one whose GRN has the same number), and lots a
  -- newer entry of the order names with the same description (such a lot may be gone by now).
  old_name_lots AS (
    SELECT n.order_id, n.item_key, t.id AS lot
    FROM old_names n
    JOIN public.orders o ON o.id = n.order_id
    JOIN public.goodsreceived g ON g.customer_id = o.customer_id AND g.gr_no = n.grn_no
    JOIN public.goodsreceived_trl t ON t.gr_id = g.id AND t.item_name = n.item_name
     AND COALESCE(t.package_mark, '') = n.package_mark_key AND (n.item_id IS NULL OR t.item_id = n.item_id)
    UNION
    SELECT n.order_id, n.item_key, c.lot
    FROM old_names n
    JOIN cart_lines c ON c.order_id = n.order_id AND c.grn_no = n.grn_no AND c.item_name = n.item_name
     AND c.package_mark_key = n.package_mark_key AND (n.item_id IS NULL OR c.item_id IS NULL OR c.item_id = n.item_id)
    WHERE c.lot IS NOT NULL
  ),
  names AS MATERIALIZED (
    SELECT n.order_id, n.item_key, n.grn_no, n.item_name, n.package_mark_key, n.most, COALESCE(l.lots, '{}'::uuid[]) AS lots, COALESCE(cardinality(l.lots), 0) AS fits
    FROM old_names n
    LEFT JOIN (SELECT order_id, item_key, array_agg(lot) AS lots FROM old_name_lots GROUP BY 1, 2) l USING (order_id, item_key)
  ),
  -- A give-back without a lot is told by its dispatch's own reductions, which name the lots, before its description is asked.
  -- took: what the dispatch had taken from the lot. NULL when a reduction older than migration 121 does not say it (GREATEST would make it 0).
  give_back_lots AS MATERIALIZED (
    SELECT b.rev_id, b.line_no, q.lot, q.took, count(*) OVER (PARTITION BY b.rev_id, b.line_no) AS fits
    FROM give_backs b
    JOIN (SELECT order_id, dispatch_ref, lot,
                 CASE WHEN bool_and(stored_prev_qty IS NOT NULL AND qty IS NOT NULL) THEN sum(GREATEST(0, stored_prev_qty - qty))::int END AS took
          FROM reductions WHERE lot IS NOT NULL GROUP BY 1, 2, 3) q
      ON q.order_id = b.order_id AND q.dispatch_ref = b.dispatch_ref
    WHERE q.lot = b.lot
       OR (b.lot IS NULL AND EXISTS (
            SELECT 1 FROM public.goodsreceived_trl t JOIN public.goodsreceived g ON g.id = t.gr_id
            WHERE t.id = q.lot AND g.gr_no = b.grn_no AND t.item_name = b.item_name AND COALESCE(t.package_mark, '') = COALESCE(b.package_mark, '')))
  ),

  -- A description that fits several lots (two weights or racks of one item and mark in one GRN) can still be told when only one of them
  -- was in the order: from the moment the line came in until it left, every entry was about the same lot, and one of them, a dispatch
  -- that took from the line or a newer save, names it. stretch: the entries between two moments at which a line came or left.
  alike AS MATERIALIZED (
    SELECT n.order_id, n.item_key, f.lot FROM names n CROSS JOIN LATERAL unnest(n.lots) AS f(lot) WHERE n.fits > 1
  ),
  alike_events AS (
    SELECT c.order_id, c.item_key, c.ts, c.rev_id, s.save_no, count(*) AS lines, min(c.qty) AS least, NULL::uuid AS lot, false AS gave_back
    FROM cart_lines c
    JOIN names n ON n.order_id = c.order_id AND n.item_key = c.item_key AND n.fits > 1
    LEFT JOIN saves s ON s.rev_id = c.rev_id
    WHERE c.lot IS NULL GROUP BY 1, 2, 3, 4, 5
    UNION ALL
    SELECT a.order_id, a.item_key, c.ts, c.rev_id, s.save_no, count(*), min(c.qty), CASE WHEN count(*) = 1 THEN (array_agg(c.lot))[1] END, false
    FROM alike a
    JOIN cart_lines c ON c.order_id = a.order_id AND c.lot = a.lot
    LEFT JOIN saves s ON s.rev_id = c.rev_id
    GROUP BY 1, 2, 3, 4, 5
    UNION ALL
    SELECT a.order_id, a.item_key, q.ts, q.rev_id, NULL, 1, q.qty, q.lot, false
    FROM alike a JOIN reductions q ON q.order_id = a.order_id AND q.lot = a.lot
    UNION ALL
    -- A give-back can bring a line in. When it does not say which lot (2 lines), nothing is told from it until a line has left.
    SELECT n.order_id, n.item_key, b.ts, b.rev_id, NULL, CASE WHEN COALESCE(b.lot, g.lot) IS NULL THEN 2 ELSE 1 END, NULL, COALESCE(b.lot, g.lot), true
    FROM give_backs b
    LEFT JOIN give_back_lots g ON g.rev_id = b.rev_id AND g.line_no = b.line_no AND g.fits = 1
    JOIN names n ON n.order_id = b.order_id AND n.grn_no = b.grn_no AND n.item_name = b.item_name AND n.package_mark_key = COALESCE(b.package_mark, '')
    WHERE n.fits > 1
  ),
  alike_lots AS MATERIALIZED (
    SELECT z.order_id, z.item_key, z.rev_id, CASE WHEN z.lines = 1 AND z.lot = z.other_lot THEN z.lot::uuid END AS lot
    FROM (
      SELECT y.order_id, y.item_key, y.rev_id, max(y.lines) OVER s AS lines, min(y.lot::text) OVER s AS lot, max(y.lot::text) OVER s AS other_lot
      FROM (
        SELECT x.*, count(*) FILTER (WHERE x.starts) OVER (PARTITION BY x.order_id, x.item_key ORDER BY x.ts, x.rev_id) AS stretch
        FROM (
          SELECT e.*, e.gave_back OR COALESCE(lag(e.least) OVER w = 0, false)
                      OR COALESCE(e.save_no > 1 + max(e.save_no) OVER (w ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), false) AS starts
          FROM alike_events e
          WINDOW w AS (PARTITION BY e.order_id, e.item_key ORDER BY e.ts, e.rev_id)
        ) x
      ) y
      WINDOW s AS (PARTITION BY y.order_id, y.item_key, y.stretch)
    ) z
  ),
  -- Each line of an entry without a lot, with the lot or lots it may be about.
  -- unsure: it cannot be told which (or one entry holds the description twice). Such an entry is not shown.
  old_lines AS (
    SELECT c.*, CASE WHEN a.lot IS NOT NULL THEN ARRAY[a.lot] ELSE n.lots END AS lots,
           CASE WHEN n.fits > 1 THEN a.lot IS NULL ELSE n.most > 1 END AS unsure
    FROM cart_lines c
    JOIN names n ON n.order_id = c.order_id AND n.item_key = c.item_key
    LEFT JOIN (SELECT DISTINCT order_id, item_key, rev_id, lot FROM alike_lots) a
      ON a.order_id = c.order_id AND a.item_key = c.item_key AND a.rev_id = c.rev_id
    WHERE c.lot IS NULL
  ),

  -- ===== The quantity of each lot, event by event =====
  -- unsure: something happened to this lot or to one that looks like it, and the entry does not say which, or a deleted dispatch gave
  -- back a number that no entry holds; its quantity is not known from there on, until the next entry that says how many the lot has. That
  -- entry is not shown as a change, because the quantity before it would be invented.
  events AS (
    SELECT c.order_id, c.rev_id, c.line_no, c.ts, c.kind, c.lot::text AS line_key, c.lot,
           c.grn_no, c.item_name, c.package_mark, c.qty, NULL::int AS stored_prev_qty, NULL::int AS restored_qty, false AS unsure,
           c.changed_by, c.dispatch_id, c.dispatch_no, false AS names_lot_only
    FROM cart_lines c WHERE c.lot IS NOT NULL
    UNION ALL
    SELECT c.order_id, c.rev_id, c.line_no, c.ts, c.kind, COALESCE(f.lot::text, c.item_key), f.lot,
           c.grn_no, c.item_name, c.package_mark, CASE WHEN NOT c.unsure THEN c.qty END, NULL, NULL, c.unsure,
           c.changed_by, c.dispatch_id, c.dispatch_no, false
    FROM old_lines c
    LEFT JOIN LATERAL unnest(c.lots) AS f(lot) ON true
    UNION ALL
    SELECT q.order_id, q.rev_id, 0, q.ts, 'take', q.lot::text, q.lot, NULL, NULL, NULL, q.qty, q.stored_prev_qty, NULL, false,
           NULL, CASE WHEN pg_input_is_valid(q.dispatch_ref, 'uuid') THEN q.dispatch_ref::uuid END, q.dispatch_no, true
    FROM reductions q
    UNION ALL
    SELECT b.order_id, b.rev_id, b.line_no, b.ts, 'give_back', g.lot::text, g.lot, b.grn_no, b.item_name, b.package_mark, NULL, NULL,
           CASE WHEN g.took IS NOT NULL THEN LEAST(b.restored_qty, g.took) END, g.fits > 1 OR g.took IS NULL, NULL, NULL, NULL, false
    FROM give_backs b JOIN give_back_lots g USING (rev_id, line_no)
    WHERE b.restored_qty IS NOT NULL
  ),
  events_with_prev AS (
    SELECT y.*,
           COALESCE(y.stored_prev_qty, lag(y.qty_after) OVER w) AS prev_qty,
           y.stored_prev_qty IS NULL AND COALESCE(lag(y.unsure_after) OVER w, false) AS prev_unsure
    FROM (
      -- A give-back counts from the last known quantity of the lot (0 when there is none).
      SELECT x.*,
             CASE WHEN x.kind = 'give_back' AND NOT x.unsure
                  THEN COALESCE(first_value(x.qty) OVER g, 0) + sum(x.restored_qty) OVER g ELSE x.qty END AS qty_after,
             CASE WHEN x.kind = 'give_back' AND NOT x.unsure THEN first_value(x.unsure) OVER g ELSE x.unsure END AS unsure_after
      FROM (
        -- grp: a give-back belongs to the last event before it that says how many the lot has.
        SELECT e.*, count(*) FILTER (WHERE e.unsure OR e.qty IS NOT NULL) OVER (PARTITION BY e.order_id, e.line_key ORDER BY e.ts, e.rev_id) AS grp
        FROM events e
      ) x
      WINDOW g AS (PARTITION BY x.order_id, x.line_key, x.grp ORDER BY x.ts, x.rev_id)
    ) y
    WINDOW w AS (PARTITION BY y.order_id, y.line_key ORDER BY y.ts, y.rev_id)
  ),

  -- ===== All changes, light: what a row shows is read for the asked page only =====
  all_changes AS MATERIALIZED (
    SELECT 'quantity'::text AS source, e.kind, e.order_id, o.order_no, o.customer_id, o.customer_name, NULL::uuid AS order_item_id,
           e.item_name, e.grn_no, e.package_mark, e.lot, e.qty, e.prev_qty, e.dispatch_id, NULL::text AS dispatch_ref, e.dispatch_no,
           NULL::text AS restored_text, NULL::jsonb AS details, NULL::text AS change_type, e.names_lot_only,
           e.ts AS change_timestamp, e.changed_by AS changed_by_id, CASE WHEN e.kind = 'take' THEN 2 ELSE 1 END AS sort_priority, e.rev_id, e.line_no
    FROM events_with_prev e
    JOIN public.orders o ON o.id = e.order_id
    WHERE e.kind IN ('save', 'take') AND NOT e.unsure AND NOT e.prev_unsure
      AND (e.prev_qty IS NULL OR e.prev_qty IS DISTINCT FROM e.qty)
      AND (p_user_id IS NULL OR p_user_id = CASE WHEN e.names_lot_only THEN (SELECT d.supervisor_id FROM public.dispatch d WHERE d.id = e.dispatch_id)
                                                 ELSE e.changed_by END)
      AND (p_date_from IS NULL OR e.ts >= p_date_from)
      AND (p_date_to IS NULL OR e.ts <= p_date_to)
      AND (p_change_type IS NULL OR (p_change_type = 'quantity_changed' AND e.kind = 'save')
           OR (p_change_type = 'quantity_reduced_by_dispatch' AND e.kind = 'take'))

    UNION ALL

    -- A deleted dispatch: one entry for each line given back. An entry without a lot is shown too, because the dispatch really was deleted;
    -- it gets a lot, and with it rack and weight, only when nothing else fits its description, not even a GRN of another customer.
    SELECT 'dispatch_deleted', NULL, b.order_id, o.order_no, o.customer_id, o.customer_name, NULL,
           b.item_name, b.grn_no, b.package_mark,
           CASE WHEN COALESCE(b.lot, g.lot) IS NOT NULL THEN COALESCE(b.lot, g.lot)
                WHEN n.fits = 1 AND n.most = 1 AND NOT EXISTS (
                       SELECT 1 FROM public.goodsreceived og JOIN public.goodsreceived_trl ot ON ot.gr_id = og.id
                       WHERE og.gr_no = b.grn_no AND og.customer_id <> o.customer_id AND ot.item_name = b.item_name
                         AND COALESCE(ot.package_mark, '') = COALESCE(b.package_mark, '')) THEN n.lots[1] END, b.restored_qty, NULL, NULL, b.dispatch_ref, b.dispatch_no,
           b.restored_text, NULL, NULL, false, b.shown_ts, b.changed_by, 4, b.rev_id, b.line_no
    FROM give_backs b
    JOIN public.orders o ON o.id = b.order_id
    LEFT JOIN give_back_lots g ON g.rev_id = b.rev_id AND g.line_no = b.line_no AND g.fits = 1
    LEFT JOIN names n ON b.lot IS NULL AND g.lot IS NULL AND n.order_id = b.order_id AND n.item_key = b.item_key
    WHERE (p_user_id IS NULL OR b.changed_by = p_user_id)
      AND (p_date_from IS NULL OR b.shown_ts >= p_date_from)
      AND (p_date_to IS NULL OR b.shown_ts <= p_date_to)
      AND (p_change_type IS NULL OR p_change_type = 'dispatch_deleted')

    UNION ALL

    -- The revisions kept on an order line itself (nothing writes them any more).
    SELECT 'line', NULL, oi.order_id, oi.order_no, o.customer_id, o.customer_name, oi.id,
           oi.grn_items_item_name, oi.grns_gr_no, oi.grn_items_package_mark, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
           jsonb_build_object(
             'action', r.value->>'action',
             'item_details', jsonb_build_object(
               'item_name', oi.grn_items_item_name, 'grn_no', oi.grns_gr_no, 'package_mark', oi.grn_items_package_mark,
               'rack', oi.grn_items_rack, 'weight', oi.grn_items_weight, 'packaging', oi.grn_items_packaging,
               'grn_qty', COALESCE(lot.qty, 0), 'grn_quantity', COALESCE(lot.qty, 0),
               'original_quantity', COALESCE(lot.qty, 0), 'qty', COALESCE(lot.qty, 0)),
             'quantity_change', CASE
               WHEN r.value ? 'previous_qty' AND r.value ? 'new_qty' THEN jsonb_build_object(
                 'previous_quantity', r.value->'previous_qty', 'new_quantity', r.value->'new_qty',
                 'change_amount', (r.value->>'new_qty')::integer - (r.value->>'previous_qty')::integer)
               WHEN r.value ? 'requested_quantity' THEN jsonb_build_object('quantity', r.value->'requested_quantity') END,
             'stock_info', CASE WHEN r.value ? 'available_stock' THEN jsonb_build_object(
                 'available_stock', r.value->'available_stock', 'stock_at_time', r.value->'available_stock') END,
             'reason', r.value->>'reason',
             'additional_details', r.value->'details'),
           COALESCE(r.value->>'action', 'unknown'), false,
           (r.value->>'timestamp')::timestamptz, CASE WHEN pg_input_is_valid(r.value->>'changed_by', 'uuid') THEN (r.value->>'changed_by')::uuid END, 2, NULL, r.n
    FROM public.order_items oi
    JOIN public.orders o ON o.id = oi.order_id
    CROSS JOIN LATERAL jsonb_array_elements(oi.revisions) WITH ORDINALITY AS r(value, n)
    LEFT JOIN LATERAL (SELECT t.qty FROM public.goodsreceived_trl t JOIN public.goodsreceived g ON g.id = t.gr_id
                       WHERE t.id = oi.grn_items_id AND g.customer_id = o.customer_id) lot ON true
    WHERE oi.order_id = ANY (v_orders)
      AND (p_user_id IS NULL OR CASE WHEN pg_input_is_valid(r.value->>'changed_by', 'uuid') THEN (r.value->>'changed_by')::uuid END = p_user_id)
      AND (p_date_from IS NULL OR (r.value->>'timestamp')::timestamptz >= p_date_from)
      AND (p_date_to IS NULL OR (r.value->>'timestamp')::timestamptz <= p_date_to)
      AND (p_change_type IS NULL OR p_change_type = 'item_level' OR p_change_type = r.value->>'action')

    UNION ALL

    -- The dispatches made from the order.
    SELECT 'dispatch_created', NULL, d.source_order_id, d.source_order_no, d.customer_id, d.customer_name, NULL,
           NULL, NULL, NULL, NULL, NULL, NULL, d.id, NULL, d.disp_no, NULL, NULL, NULL, false,
           d.created_at, d.supervisor_id, 3, NULL, NULL
    FROM public.dispatch d
    WHERE d.source_order_id IS NOT NULL
      AND (p_order_id IS NULL OR d.source_order_id = p_order_id)
      AND (p_customer_id IS NULL OR d.customer_id = p_customer_id)
      AND (p_user_id IS NULL OR d.supervisor_id = p_user_id)
      AND (p_date_from IS NULL OR d.created_at >= p_date_from)
      AND (p_date_to IS NULL OR d.created_at <= p_date_to)
      AND (p_change_type IS NULL OR p_change_type = 'dispatch_level')
      AND (v_all_customers OR d.customer_id = ANY (v_accessible_customers))
  ),
  -- The last three keys settle entries of the same moment, so that two pages never overlap or miss one.
  page AS (
    SELECT c.source, c.kind, c.order_id, c.order_no, c.customer_id, c.customer_name, c.order_item_id, c.lot, c.qty, c.prev_qty, c.dispatch_id,
           c.dispatch_ref, c.dispatch_no, c.restored_text, c.details, c.change_type, c.change_timestamp, c.position,
           CASE WHEN c.names_lot_only THEN g.gr_no ELSE c.grn_no END AS grn_no,
           CASE WHEN c.names_lot_only THEN t.item_name ELSE c.item_name END AS item_name,
           CASE WHEN c.names_lot_only THEN t.package_mark ELSE c.package_mark END AS package_mark,
           CASE WHEN c.names_lot_only THEN d.supervisor_id ELSE c.changed_by_id END AS changed_by_id,
           -- The figures of the entry's own lot, and only while its GRN is the order's customer's.
           CASE WHEN g.customer_id = c.customer_id THEN t.qty END AS grn_qty,
           CASE WHEN g.customer_id = c.customer_id THEN t.rack END AS rack,
           CASE WHEN g.customer_id = c.customer_id THEN t.weight END AS weight,
           CASE WHEN g.customer_id = c.customer_id THEN t.packaging END AS packaging
    FROM (
    SELECT c.*, row_number() OVER (ORDER BY c.change_timestamp DESC, c.sort_priority, c.rev_id DESC, c.line_no, c.dispatch_id, c.order_item_id) AS position
    FROM all_changes c
    ORDER BY position
    LIMIT p_limit OFFSET p_offset
    ) c
    LEFT JOIN public.goodsreceived_trl t ON t.id = c.lot
    LEFT JOIN public.goodsreceived g ON g.id = t.gr_id
    LEFT JOIN public.dispatch d ON c.names_lot_only AND d.id = c.dispatch_id
  ),
  shown AS (
    SELECT p.position, jsonb_build_object(
      'change_category', CASE p.source WHEN 'line' THEN 'item_level' WHEN 'dispatch_created' THEN 'dispatch_level' ELSE 'order_level' END,
      'change_type', CASE WHEN p.source = 'line' THEN p.change_type WHEN p.source <> 'quantity' THEN p.source
                          WHEN p.kind = 'save' THEN 'quantity_changed' ELSE 'quantity_reduced_by_dispatch' END,
      'order_id', p.order_id,
      'order_no', p.order_no,
      'customer_id', p.customer_id,
      'customer_name', p.customer_name,
      'order_item_id', p.order_item_id,
      'item_name', CASE
        WHEN p.source = 'quantity' AND p.kind = 'save' THEN 'Quantity changed: ' || p.item_name
        WHEN p.source = 'quantity' THEN 'Dispatch reduced quantity: ' || p.item_name
        WHEN p.source = 'dispatch_deleted' THEN 'Dispatch deleted: ' || p.item_name || ' from ' || p.grn_no || ' (restored ' || p.restored_text || ' units)'
        WHEN p.source = 'dispatch_created' THEN 'Dispatch created: ' || p.dispatch_no
        ELSE p.item_name END,
      'grn_no', p.grn_no,
      'package_mark', p.package_mark,
      'change_details', CASE p.source
        WHEN 'line' THEN p.details
        WHEN 'quantity' THEN jsonb_build_object(
          'action', CASE WHEN p.kind = 'save' THEN 'quantity_changed' ELSE 'quantity_reduced_by_dispatch' END,
          'grn_details', lot.details,
          'quantity_change', jsonb_build_object(
            'change_type', CASE
              WHEN p.prev_qty IS NULL OR (p.prev_qty = 0 AND p.qty > 0) THEN 'added'
              WHEN p.qty = 0 THEN 'removed'
              WHEN p.qty > p.prev_qty THEN 'increased'
              WHEN p.qty < p.prev_qty THEN 'decreased'
              ELSE 'changed' END,
            'previous_quantity', COALESCE(p.prev_qty, 0),
            'new_quantity', p.qty,
            'change_amount', p.qty - COALESCE(p.prev_qty, 0)),
          'dispatch_id', p.dispatch_id,
          'dispatch_no', p.dispatch_no,
          'dispatch_impact', CASE WHEN p.kind = 'take' THEN jsonb_build_object(
            'previous_quantity', COALESCE(p.prev_qty, 0), 'new_quantity', p.qty, 'dispatched_quantity', COALESCE(p.prev_qty, 0) - p.qty) END)
        WHEN 'dispatch_deleted' THEN jsonb_build_object(
          'action', 'dispatch_deleted',
          'dispatch_id', p.dispatch_ref,
          'dispatch_no', p.dispatch_no,
          'grn_details', lot.details,
          'total_quantity_restored', p.qty,
          'restoration_details', jsonb_build_object('quantity_restored', p.qty, 'dispatch_deleted', p.dispatch_no))
        ELSE made.details END,
      'change_timestamp', p.change_timestamp,
      'changed_by_id', p.changed_by_id,
      'changed_by_name', up.name,
      'changed_by_display_name', up.display_name,
      'formatted_timestamp', to_char(p.change_timestamp, 'DD-MM-YYYY HH24:MI:SS'),
      'relative_time', CASE
        WHEN p.change_timestamp > now() - interval '1 minute' THEN 'Just now'
        WHEN p.change_timestamp > now() - interval '1 hour' THEN extract(epoch FROM (now() - p.change_timestamp))::integer / 60 || ' minutes ago'
        WHEN p.change_timestamp > now() - interval '1 day' THEN extract(hour FROM (now() - p.change_timestamp))::integer || ' hours ago'
        WHEN p.change_timestamp > now() - interval '7 days' THEN extract(day FROM (now() - p.change_timestamp))::integer || ' days ago'
        ELSE to_char(p.change_timestamp, 'DD Mon YYYY') END) AS change
    FROM page p
    LEFT JOIN public.user_profiles up ON up.id = p.changed_by_id
    CROSS JOIN LATERAL (SELECT jsonb_build_object(
        'grn_no', p.grn_no, 'grn_qty', COALESCE(p.grn_qty, 0), 'grn_quantity', COALESCE(p.grn_qty, 0),
        'grn_item_name', p.item_name, 'grn_item_rack', COALESCE(p.rack, ''), 'grn_item_weight', COALESCE(p.weight, 0),
        'grn_item_packaging', COALESCE(p.packaging, ''), 'grn_item_package_mark', p.package_mark) AS details) lot
    LEFT JOIN LATERAL (
      SELECT jsonb_build_object(
        'action', 'dispatch_created',
        'dispatch_details', jsonb_build_object(
          'dispatch_id', d.id, 'dispatch_no', d.disp_no, 'registration', d.registration, 'supervisor_name', d.supervisor_name,
          'grn_items', (
            SELECT jsonb_agg(jsonb_build_object(
                'grn_no', gr.gr_no, 'grn_qty', gt.qty, 'grn_quantity', gt.qty, 'grn_item_name', gt.item_name,
                'grn_item_package_mark', gt.package_mark, 'grn_item_rack', gt.rack, 'grn_item_weight', gt.weight,
                'grn_item_packaging', gt.packaging, 'dispatch_qty', dt.disp_qty
              -- Migration 260 (WH-539): a customer account is not sent what another customer received.
              ) - CASE WHEN COALESCE(warehouse_security.active_role() = 'customer', false) AND NOT warehouse_security.owns_customer(gr.customer_id)
                       THEN ARRAY['grn_qty', 'grn_quantity'] ELSE ARRAY[]::text[] END ORDER BY gt.item_name)
            FROM public.dispatch_trl dt
            JOIN public.goodsreceived_trl gt ON gt.id = dt.gr_trl_id
            JOIN public.goodsreceived gr ON gr.id = gt.gr_id
            WHERE dt.disp_id = d.id)),
        'dispatch_summary', (SELECT jsonb_build_object('total_items', count(*), 'total_quantity', COALESCE(sum(dt.disp_qty), 0))
                             FROM public.dispatch_trl dt WHERE dt.disp_id = d.id)) AS details
      FROM public.dispatch d WHERE d.id = p.dispatch_id
    ) made ON p.source = 'dispatch_created'
  ),
  total AS (SELECT count(*) AS n FROM all_changes)
  SELECT jsonb_build_object(
    'success', true,
    'data', jsonb_build_object(
      'changes', COALESCE((SELECT jsonb_agg(s.change ORDER BY s.position) FROM shown s), '[]'::jsonb),
      'total_count', t.n,
      'has_more', (p_offset + p_limit) < t.n),
    'message', 'Order change log retrieved successfully')
  INTO v_result
  FROM total t;

  RETURN v_result;
EXCEPTION
  WHEN OTHERS THEN
    RETURN jsonb_build_object('success', false, 'data', null, 'message', 'Error retrieving order change log: ' || SQLERRM);
END;
$function$;
