-- Migration 320 (topic "customer_lists_by_page", WH-766): faults M21, L14 and L39 of the performance review: three screens that asked for far more
-- than they show, or asked again and again. Server part; an app that does not know it works as before.
--
--  1. M21: public.get_own_dispatch_list gives a customer account one page of its own dispatches, of all its customers together or of the ones it
--     names, searched, filtered and sorted here. Until now the app read the whole history for any of these. The filters mean what they mean in
--     get_dispatch_list_with_items (and in the app's own selection of a customer's history): the search takes at most eight words, each in the
--     dispatch or in one of its lines. The quantity RECEIVED (qty_min, qty_max of the staff list) is not a filter here: a customer account is not
--     told what another customer received, and a filter would answer it by trial.
--  2. The rows come from one place, warehouse_security.customer_dispatch_rows, for the new list and for get_customer_dispatch_list. Which GRNs the
--     caller may open, and whose received quantity is left out (WH-539), is worked out once for each question, not once for each line. The
--     answer of get_customer_dispatch_list does not change.
--  3. L14: get_customer_invoice_summary has a new last parameter, p_with_lines, true when it is left out. With false the invoices come without
--     "line_items", and their amounts are not worked out; item_count and total_quantity stay. The function is dropped and made again, because a
--     parameter is added; there is one function of the name, so an older call finds it.
--  4. L39: public.get_grn_dispatches answers for all lots of a GRN what get_grn_item_dispatches answers for one, by asking it for each.
--
-- Who may call the two new functions stands in migrations/definitions/00_authorize_rpc.sql. A second run changes nothing.

-- ===== the rows of a customer's dispatches =====
-- The dispatches named, in the order given; one that is deleted, or not of p_customer_ids (it was changed at this very moment), is left out.
CREATE OR REPLACE FUNCTION warehouse_security.customer_dispatch_rows(p_dispatch_ids uuid[], p_customer_ids uuid[], p_include_items boolean) RETURNS jsonb
 LANGUAGE plpgsql STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
DECLARE
  v_role text := warehouse_security.active_role();
  v_sees_all boolean := COALESCE(v_role IN ('admin', 'supervisor', 'staff'), false);
  v_is_customer boolean := COALESCE(v_role = 'customer', false);
  v_own uuid[] := warehouse_security.own_customer_ids();
  v_rows jsonb;
BEGIN
  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'id', d.id,
        'disp_no', d.disp_no,
        'imported', d.import_batch_id IS NOT NULL,  -- Migration 191 (WH-180)
        'disp_date', d.disp_date,
        'customer_id', d.customer_id,
        'customer_name', d.customer_name,
        'supervisor_id', d.supervisor_id,
        'supervisor_name', d.supervisor_name,
        'registration', d.registration,
        'note', d.note,
        'total_items', COALESCE(lines.total_items, 0),
        'total_qty', COALESCE(lines.total_qty, 0),
        'total_weight', COALESCE(lines.total_weight, 0),
        'items', CASE WHEN p_include_items THEN COALESCE(lines.items, '[]'::jsonb) ELSE NULL END,
        'created_at', d.created_at,
        'updated_at', d.updated_at
      )
      ORDER BY asked.place
    ),
    '[]'::jsonb
  )
  INTO v_rows
  FROM unnest(p_dispatch_ids) WITH ORDINALITY asked(id, place)
  JOIN public.dispatch d ON d.id = asked.id AND d.deleted_at IS NULL AND d.customer_id = ANY (p_customer_ids)
  LEFT JOIN LATERAL (
    SELECT
      count(*)::integer AS total_items,
      COALESCE(sum(dt.disp_qty), 0)::bigint AS total_qty,
      COALESCE(sum(dt.disp_qty * COALESCE(grt.weight, 0)), 0)::bigint AS total_weight,
      jsonb_agg(
        jsonb_build_object(
          'item_id', grt.item_id,
          'item_name', grt.item_name,
          'disp_qty', dt.disp_qty,
          'weight', grt.weight,
          'track_weight', COALESCE((SELECT i.track_weight FROM public.items i WHERE i.id = grt.item_id), true),
          'gr_no', gr.gr_no,
          -- WH-537 (migration 262): the customer of the GRN (the "Goods of" mark).
          'grn_customer_id', gr.customer_id,
          'grn_customer_name', gr.customer_name,
          'grn_qty', grt.qty,
          'grn_item_id', grt.id,
          -- WH-563: the GRN's id, for the link to it.
          'grn_id', gr.id,
          -- WH-551: whether this caller may open the GRN (the rule of warehouse_security.can_open_grn).
          'can_open_grn', v_sees_all OR COALESCE(gr.deleted_at IS NULL AND gr.customer_id = ANY (v_own), false),
          'package_mark', grt.package_mark,
          'rack', grt.rack
        -- Migration 260 (WH-539): a customer account is not sent what another customer received.
        ) - CASE WHEN v_is_customer AND NOT COALESCE(gr.customer_id = ANY (v_own), false) THEN ARRAY['grn_qty'] ELSE ARRAY[]::text[] END
        ORDER BY grt.item_name, grt.id
      ) AS items
    FROM public.dispatch_trl dt
    JOIN public.goodsreceived_trl grt ON grt.id = dt.gr_trl_id
    JOIN public.goodsreceived gr ON gr.id = grt.gr_id
    WHERE dt.disp_id = d.id
  ) lines ON true;
  RETURN v_rows;
END $$;
ALTER FUNCTION warehouse_security.customer_dispatch_rows(uuid[], uuid[], boolean) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_security.customer_dispatch_rows(uuid[], uuid[], boolean) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION warehouse_security.customer_dispatch_rows(uuid[], uuid[], boolean) IS
  'WH-766 (migration 320): the rows of get_customer_dispatch_list and get_own_dispatch_list, in the order of the ids given. It checks nobody: the two callers choose the ids and the customers.';

CREATE OR REPLACE FUNCTION public.get_customer_dispatch_list(p_customer_id uuid, p_limit integer DEFAULT 10, p_offset integer DEFAULT 0, p_include_items boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'extensions', 'warehouse_security', 'pg_temp'
AS $$
DECLARE
  v_total_count integer;
  v_ids uuid[];
BEGIN
  IF p_customer_id IS NULL THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Customer ID is required',
      'data', NULL
    );
  END IF;

  -- WH-752 (migration 314): no number is the most this list gives, never all of it.
  p_limit := COALESCE(p_limit, 100);
  p_offset := COALESCE(p_offset, 0);
  IF p_limit < 1 OR p_limit > 100 OR p_offset < 0 THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Invalid pagination',
      'data', NULL
    );
  END IF;

  PERFORM warehouse_security.authorize_rpc(
    'get_customer_dispatch_list',
    jsonb_build_object('p_customer_id', p_customer_id)
  );

  SELECT count(*)
  INTO v_total_count
  FROM public.dispatch d
  WHERE d.customer_id = p_customer_id
    AND d.deleted_at IS NULL;

  v_ids := ARRAY(
    SELECT d.id
    FROM public.dispatch d
    WHERE d.customer_id = p_customer_id
      AND d.deleted_at IS NULL
    ORDER BY d.disp_date DESC NULLS LAST, d.created_at DESC, d.id DESC
    LIMIT p_limit OFFSET p_offset
  );

  RETURN warehouse_security.customer_answer(jsonb_build_object(
    'success', true,
    'message', 'Customer dispatches retrieved successfully',
    'data', jsonb_build_object(
      -- WH-766 (migration 320): the rows are built in one place, for this list and get_own_dispatch_list.
      -- WH-551: can_open_grn is set inside customer_dispatch_rows (WH-766, migration 320).
      -- So is what Migration 260 (WH-539), WH-537 (migration 262) and WH-563 (migration 271) added. Those migrations look for these names
      -- in this function and leave it alone when they run again.
      'dispatches', warehouse_security.customer_dispatch_rows(v_ids, ARRAY[p_customer_id], p_include_items),
      'pagination', jsonb_build_object(
        'total_count', v_total_count,
        'limit', p_limit,
        'offset', p_offset,
        'has_more', (p_offset + p_limit) < v_total_count
      )
    )
  ));
END $$;

-- ===== M21: a customer account's own dispatches =====
CREATE OR REPLACE FUNCTION public.get_own_dispatch_list(p_filters jsonb DEFAULT '{}'::jsonb, p_sort_by text DEFAULT 'dispatch_date', p_sort_order text DEFAULT 'desc', p_limit integer DEFAULT 20, p_offset integer DEFAULT 0, p_include_items boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'extensions', 'pg_temp'
AS $$
DECLARE
  v_filters jsonb := CASE WHEN jsonb_typeof(p_filters) = 'object' THEN p_filters ELSE '{}'::jsonb END;
  v_ascending boolean := lower(COALESCE(p_sort_order, 'desc')) = 'asc';
  v_by_number boolean := COALESCE(p_sort_by, '') = 'disp_no';
  v_own uuid[];
  v_customers uuid[];
  v_item_ids uuid[];
  v_number_from text;
  v_number_to text;
  v_date_from timestamptz;
  v_date_to timestamptz;
  v_qty_min numeric;
  v_qty_max numeric;
  v_package text[];
  v_terms text[];
  v_total bigint;
  v_ids uuid[];
BEGIN
  PERFORM warehouse_security.authorize_rpc('get_own_dispatch_list', jsonb_build_object());
  p_limit := LEAST(GREATEST(COALESCE(p_limit, 20), 1), 100);
  p_offset := GREATEST(COALESCE(p_offset, 0), 0);

  BEGIN
    IF jsonb_typeof(v_filters->'customer_ids') = 'array' THEN
      v_customers := ARRAY(SELECT e::uuid FROM jsonb_array_elements_text(v_filters->'customer_ids') e);
    END IF;
    IF jsonb_typeof(v_filters->'item_ids') = 'array' THEN
      v_item_ids := ARRAY(SELECT e::uuid FROM jsonb_array_elements_text(v_filters->'item_ids') e);
    END IF;
    v_number_from := NULLIF(ltrim(btrim(v_filters->>'disp_no_from'), '#'), '');
    v_number_to := NULLIF(ltrim(btrim(v_filters->>'disp_no_to'), '#'), '');
    v_date_from := NULLIF(btrim(v_filters->>'date_from'), '')::timestamptz;
    v_date_to := NULLIF(btrim(v_filters->>'date_to'), '')::timestamptz;
    v_qty_min := NULLIF(btrim(v_filters->>'disp_qty_min'), '')::numeric;
    v_qty_max := NULLIF(btrim(v_filters->>'disp_qty_max'), '')::numeric;
    v_package := warehouse_security.search_terms(v_filters->>'package_mark');
    v_terms := warehouse_security.search_terms(v_filters->>'search');
  EXCEPTION WHEN data_exception THEN
    RETURN jsonb_build_object('success', false, 'message', 'Invalid filter', 'data', NULL);
  END;

  -- The customers of this account, and nobody else's, whoever calls and whatever is asked for. An empty list of customers names none.
  v_own := warehouse_security.own_customer_ids();
  IF COALESCE(cardinality(v_customers), 0) = 0 THEN
    v_customers := v_own;
  END IF;
  IF cardinality(v_customers) = 0 OR (v_customers <@ v_own) IS NOT TRUE THEN
    RAISE EXCEPTION 'Customer access denied' USING ERRCODE = '42501';
  END IF;

  WITH found AS MATERIALIZED (
    SELECT d.id, d.disp_date, (warehouse_security.document_number_sort_key(d.disp_no) COLLATE "C") AS number_key
    FROM public.dispatch d
    WHERE d.customer_id = ANY (v_customers)
      AND d.deleted_at IS NULL
      AND (v_number_from IS NULL OR (warehouse_security.document_number_sort_key(d.disp_no) COLLATE "C") >= (warehouse_security.document_number_sort_key(v_number_from) COLLATE "C"))
      AND (v_number_to IS NULL OR (warehouse_security.document_number_sort_key(d.disp_no) COLLATE "C") <= (warehouse_security.document_number_sort_key(v_number_to) COLLATE "C"))
      AND (v_date_from IS NULL OR d.disp_date >= v_date_from)
      AND (v_date_to IS NULL OR d.disp_date <= v_date_to)
      AND (COALESCE(cardinality(v_item_ids), 0) = 0 OR EXISTS (
        SELECT 1 FROM public.dispatch_trl dt JOIN public.goodsreceived_trl grt ON grt.id = dt.gr_trl_id
        WHERE dt.disp_id = d.id AND grt.item_id = ANY (v_item_ids)))
      -- One line with a quantity between the two.
      AND ((v_qty_min IS NULL AND v_qty_max IS NULL) OR EXISTS (
        SELECT 1 FROM public.dispatch_trl dt JOIN public.goodsreceived_trl grt ON grt.id = dt.gr_trl_id
        WHERE dt.disp_id = d.id AND (v_qty_min IS NULL OR COALESCE(dt.disp_qty, 0) >= v_qty_min)
          AND (v_qty_max IS NULL OR COALESCE(dt.disp_qty, 0) <= v_qty_max)))
      -- Every word in the package mark of one line.
      AND (cardinality(v_package) = 0 OR EXISTS (
        SELECT 1 FROM public.dispatch_trl dt JOIN public.goodsreceived_trl grt ON grt.id = dt.gr_trl_id
        WHERE dt.disp_id = d.id AND grt.package_mark ILIKE ALL (v_package)))
      -- No word that is neither in the dispatch nor in one of its lines.
      AND NOT EXISTS (
        SELECT 1 FROM unnest(v_terms) w(term)
        WHERE (d.disp_no ILIKE w.term OR d.customer_name ILIKE w.term OR d.registration ILIKE w.term OR EXISTS (
          SELECT 1 FROM public.dispatch_trl dt JOIN public.goodsreceived_trl grt ON grt.id = dt.gr_trl_id JOIN public.goodsreceived gr ON gr.id = grt.gr_id
          WHERE dt.disp_id = d.id AND (grt.item_name ILIKE w.term OR grt.package_mark ILIKE w.term OR grt.rack ILIKE w.term OR gr.gr_no ILIKE w.term)
        )) IS NOT TRUE)
  ), page AS (
    -- By date and then by number, or by number alone; the id only so that two pages never share a row.
    SELECT f.id, row_number() OVER (ORDER BY
      CASE WHEN NOT v_by_number AND NOT v_ascending THEN f.disp_date END DESC NULLS LAST,
      CASE WHEN NOT v_by_number AND v_ascending THEN f.disp_date END ASC NULLS LAST,
      CASE WHEN NOT v_ascending THEN f.number_key END COLLATE "C" DESC NULLS LAST,
      CASE WHEN v_ascending THEN f.number_key END COLLATE "C" ASC NULLS LAST,
      f.id) AS place
    FROM found f
    ORDER BY place
    LIMIT p_limit OFFSET p_offset
  )
  SELECT (SELECT count(*) FROM found), COALESCE((SELECT array_agg(p.id ORDER BY p.place) FROM page p), ARRAY[]::uuid[])
  INTO v_total, v_ids;

  RETURN warehouse_security.customer_answer(jsonb_build_object(
    'success', true,
    'message', 'Customer dispatches retrieved successfully',
    'data', jsonb_build_object(
      'dispatches', warehouse_security.customer_dispatch_rows(v_ids, v_customers, p_include_items),
      'pagination', jsonb_build_object(
        'total_count', v_total,
        'limit', p_limit,
        'offset', p_offset,
        'has_more', (p_offset::bigint + p_limit) < v_total
      )
    )
  ));
END $$;
ALTER FUNCTION public.get_own_dispatch_list(jsonb, text, text, integer, integer, boolean) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION public.get_own_dispatch_list(jsonb, text, text, integer, integer, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_own_dispatch_list(jsonb, text, text, integer, integer, boolean) TO authenticated, service_role;
COMMENT ON FUNCTION public.get_own_dispatch_list(jsonb, text, text, integer, integer, boolean) IS
  'WH-766 (migration 320): one page of the dispatches of the caller''s own customers, searched, filtered and sorted. For customer accounts; the rows are those of get_customer_dispatch_list.';

-- ===== L14: a customer's invoices without their lines =====
DO $patch$
DECLARE
  v_old text[] := ARRAY[
$m$p_financial_year integer DEFAULT NULL::integer)
 RETURNS jsonb$m$,
$m$    v_by_customer jsonb;
BEGIN
$m$,
$m$                ) as line_items
$m$,
$m$                SELECT CASE WHEN it.issued_storage_amount IS NOT NULL THEN COALESCE(it.taxable_value, it.issued_storage_amount)
$m$,
$m$                        'balance_amount', balance_amount,
                        'line_items', line_items
                    ) ORDER BY invoice_date DESC, invoice_number DESC$m$
  ];
  v_new text[] := ARRAY[
$m$p_financial_year integer DEFAULT NULL::integer, p_with_lines boolean DEFAULT true)
 RETURNS jsonb$m$,
$m$    v_by_customer jsonb;
    -- WH-766 (migration 320): false leaves line_items out of the invoices and does not work out their amounts.
    v_with_lines boolean := COALESCE(p_with_lines, true);
BEGIN
$m$,
$m$                ) FILTER (WHERE v_with_lines) as line_items
$m$,
$m$                SELECT CASE WHEN NOT v_with_lines THEN NULL
                            WHEN it.issued_storage_amount IS NOT NULL THEN COALESCE(it.taxable_value, it.issued_storage_amount)
$m$,
$m$                        'balance_amount', balance_amount
                    ) || CASE WHEN v_with_lines THEN jsonb_build_object('line_items', line_items) ELSE '{}'::jsonb END
                    ORDER BY invoice_date DESC, invoice_number DESC$m$
  ];
  v_def text;
  v_count integer;
  i integer;
BEGIN
  IF to_regprocedure('public.get_customer_invoice_summary(uuid, date, date, integer, boolean)') IS NOT NULL THEN
    RETURN;  -- Already made.
  END IF;
  v_def := pg_get_functiondef('public.get_customer_invoice_summary(uuid, date, date, integer)'::regprocedure);
  FOR i IN 1 .. array_length(v_old, 1) LOOP
    v_count := (length(v_def) - length(replace(v_def, v_old[i], ''))) / length(v_old[i]);
    IF v_count <> 1 THEN
      RAISE EXCEPTION 'get_customer_invoice_summary: expected marker % once, found % times', i, v_count;
    END IF;
    v_def := replace(v_def, v_old[i], v_new[i]);
  END LOOP;
  DROP FUNCTION public.get_customer_invoice_summary(uuid, date, date, integer);
  EXECUTE v_def;
END $patch$;
ALTER FUNCTION public.get_customer_invoice_summary(uuid, date, date, integer, boolean) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION public.get_customer_invoice_summary(uuid, date, date, integer, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_invoice_summary(uuid, date, date, integer, boolean) TO authenticated, service_role;
COMMENT ON FUNCTION public.get_customer_invoice_summary(uuid, date, date, integer, boolean) IS
  'The invoices of one customer, or the sums for each customer, in a range of days. WH-766 (migration 320): with p_with_lines false the invoices of one customer come without line_items.';

-- ===== L39: the dispatches of all lots of a GRN =====
CREATE OR REPLACE FUNCTION public.get_grn_dispatches(p_grn_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'extensions', 'utils', 'pg_temp'
AS $$
DECLARE
  v_items jsonb;
BEGIN
  IF p_grn_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'GRN ID is required', 'code', 'INVALID_PARAMETERS');
  END IF;

  PERFORM warehouse_security.authorize_rpc('get_grn_dispatches', jsonb_build_object('p_grn_id', p_grn_id));

  IF NOT EXISTS (
    SELECT 1 FROM public.goodsreceived g
    WHERE g.id = p_grn_id AND (g.deleted_at IS NULL OR warehouse_security.active_role() IN ('admin', 'supervisor', 'staff'))
  ) THEN
    RETURN jsonb_build_object('success', false, 'error', 'GRN not found or access denied', 'code', 'ACCESS_DENIED');
  END IF;

  -- Each lot is answered by get_grn_item_dispatches itself, its check included, so the two can never differ. A lot it does not answer
  -- (success false) is left out: data.items never holds an empty entry.
  WITH lots AS MATERIALIZED (
    SELECT t.id, t.item_name, public.get_grn_item_dispatches(t.id) AS answer
    FROM public.goodsreceived_trl t
    WHERE t.gr_id = p_grn_id
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object('grn_item_id', l.id) || (l.answer->'data') ORDER BY l.item_name, l.id), '[]'::jsonb)
  INTO v_items
  FROM lots l
  WHERE l.answer->>'success' = 'true' AND jsonb_typeof(l.answer->'data') = 'object';

  RETURN jsonb_build_object(
    'success', true,
    'data', jsonb_build_object('items', v_items),
    'message', 'GRN dispatches retrieved successfully'
  );
END $$;
ALTER FUNCTION public.get_grn_dispatches(uuid) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION public.get_grn_dispatches(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_grn_dispatches(uuid) TO authenticated, service_role;
COMMENT ON FUNCTION public.get_grn_dispatches(uuid) IS
  'WH-766 (migration 320): the dispatches and the summary of every lot of a GRN in one answer: data.items[] = {grn_item_id, dispatches, summary}, each as get_grn_item_dispatches answers it.';

NOTIFY pgrst, 'reload schema';
