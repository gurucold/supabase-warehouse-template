-- Migration 293 (topic "grn_items_page_first", WH-730): get_all_grn_items (the app's GRN list) finds the page first and reads only the
-- lines of that page.
--
-- Before: every matching GRN line of the facility was joined, given its sort key and its item's track_weight, numbered, written
-- wide to a temporary file and read twice, to keep twenty GRNs. Migration 274 repaired the same in get_grn_list. The search
-- wrapped the columns of both tables in COALESCE inside one NOT EXISTS, so it could not use the trigram indexes (migration 125
-- repaired the same in get_dispatch_list_with_items).
--
-- Now:
--   1. matched: the ids and the three summed numbers of the matching lines, nothing else. With no filter it is not stored but
--      read where it is needed; with a filter the filter is worked out once.
--   2. page: the GRNs (p_filters.page_by = 'receipt') or the lines of the page, in the order of the list. The indexes of
--      migration 274 (idx_goodsreceived_list_no_desc, _no_asc, _date_desc) serve the number and the date order.
--   3. The columns, track_weight and the invoice state are read for the page only; the totals are one sum over matched
--      (idx_goodsreceived_trl_gr_totals when there is no filter).
--   4. Search: a word with three letters or digits in a row is looked up in the trigram indexes, one branch per table. A shorter
--      word has no trigram, and a customer or GRN filter leaves few lines: there the word is tested on the lines that are left.
--   5. idx_goodsreceived_names_trgm: the customer name and the vehicle number of a GRN (its number has an index already).
--
-- Signature, answer, filters, order, totals, role and customer rules, SECURITY DEFINER, search_path, owner and grants are
-- unchanged (CREATE OR REPLACE keeps the owner and the grants).

SET LOCAL maintenance_work_mem = '256MB';

CREATE INDEX IF NOT EXISTS idx_goodsreceived_names_trgm
    ON public.goodsreceived USING gin (customer_name public.gin_trgm_ops, registration public.gin_trgm_ops);

CREATE OR REPLACE FUNCTION public.get_all_grn_items(p_date_from timestamp with time zone DEFAULT NULL::timestamp with time zone, p_date_to timestamp with time zone DEFAULT NULL::timestamp with time zone, p_filters jsonb DEFAULT '{}'::jsonb, p_sort_by text DEFAULT 'date'::text, p_sort_order text DEFAULT 'desc'::text, p_limit integer DEFAULT 20, p_offset integer DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'extensions', 'utils', 'pg_temp'
 SET jit TO 'off'
AS $function$
DECLARE
    v_result jsonb;
    v_user_role text;
    v_user_customer_ids uuid[];
    v_sort_column text;
    v_order_direction text;
    v_filter_customer_ids uuid[];
    v_filter_item_ids uuid[];
    v_filter_grn_ids uuid[];
    v_stock_status text;
    v_weight_min integer;
    v_weight_max integer;
    v_package_mark text;
    v_grn_no_from text;
    v_grn_no_to text;
    v_grn_conditions text[] := '{}';   -- on the GRN (gr), or on both tables
    v_line_conditions text[] := '{}';  -- on the line (grt) alone
    v_filtered boolean;
    v_term text;
    v_order_by text;
    v_page_grns text := 'goodsreceived gr';
    v_page_order text;
    v_skip integer;
    v_take integer;
    v_sql text;
    v_receipt boolean := COALESCE(p_filters->>'page_by', '') = 'receipt';
BEGIN
  PERFORM warehouse_security.authorize_rpc('get_all_grn_items',jsonb_build_object());
    -- Security: Get user role and accessible customers
    SELECT role INTO v_user_role FROM user_profiles
    WHERE auth_user_id = auth.uid();

    -- If user is not admin/supervisor, get their assigned customers
    IF v_user_role NOT IN ('admin', 'supervisor', 'staff') THEN
        v_user_customer_ids := user_accessible_customers();

        IF v_user_customer_ids IS NULL OR array_length(v_user_customer_ids, 1) IS NULL THEN
            RETURN jsonb_build_object(
                'success', false,
                'data', null,
                'message', 'Access denied: No accessible customers found'
            );
        END IF;
    END IF;

    -- Extract filters (snake_case only)
    IF p_filters ? 'customer_ids' AND jsonb_array_length(p_filters->'customer_ids') > 0 THEN
        SELECT array_agg(elem::text::uuid)
        INTO v_filter_customer_ids
        FROM jsonb_array_elements_text(p_filters->'customer_ids') elem;
    END IF;

    IF p_filters ? 'item_ids' AND jsonb_array_length(p_filters->'item_ids') > 0 THEN
        SELECT array_agg(elem::text::uuid)
        INTO v_filter_item_ids
        FROM jsonb_array_elements_text(p_filters->'item_ids') elem;
    END IF;

    IF p_filters ? 'grn_ids' AND jsonb_array_length(p_filters->'grn_ids') > 0 THEN
        SELECT array_agg(elem::text::uuid)
        INTO v_filter_grn_ids
        FROM jsonb_array_elements_text(p_filters->'grn_ids') elem;
    END IF;

    -- Extract stock_status filter
    IF p_filters ? 'stock_status' THEN
        v_stock_status := p_filters->>'stock_status';
    END IF;

    -- Extract weight filters (snake_case)
    IF p_filters ? 'weight_min' THEN
        v_weight_min := (p_filters->>'weight_min')::integer;
    END IF;

    IF p_filters ? 'weight_max' THEN
        v_weight_max := (p_filters->>'weight_max')::integer;
    END IF;

    -- Extract package mark filter (snake_case)
    IF p_filters ? 'package_mark' THEN
        v_package_mark := TRIM(p_filters->>'package_mark');
    END IF;

    -- Extract GRN number range filters (snake_case)
    IF p_filters ? 'gr_no_from' THEN
        v_grn_no_from := TRIM(p_filters->>'gr_no_from');
    END IF;

    IF p_filters ? 'gr_no_to' THEN
        v_grn_no_to := TRIM(p_filters->>'gr_no_to');
    END IF;

    -- Receipt paging accepts receipt-level sorts only
    IF v_receipt AND p_sort_by IS NOT NULL AND p_sort_by NOT IN ('date', 'gr_no', 'customer_name') THEN
        RETURN jsonb_build_object('success', false, 'message', 'Invalid list parameters', 'data', NULL);
    END IF;

    -- Validate and set sort parameters
    v_sort_column := CASE
        WHEN p_sort_by = 'date' THEN 'gr.date'
        WHEN p_sort_by = 'gr_no' THEN '(warehouse_security.document_number_sort_key(gr.gr_no) COLLATE "C")'
        WHEN p_sort_by = 'customer_name' THEN 'gr.customer_name'
        WHEN p_sort_by = 'item_name' THEN 'grt.item_name'
        WHEN p_sort_by = 'qty' THEN 'grt.qty'
        WHEN p_sort_by = 'stock' THEN 'grt.stock'
        WHEN p_sort_by = 'weight' THEN 'grt.weight'
        WHEN p_sort_by = 'package_mark' THEN 'grt.package_mark'
        ELSE 'gr.date'
    END;

    v_order_direction := CASE
        WHEN UPPER(p_sort_order) = 'ASC' THEN 'ASC'
        ELSE 'DESC'
    END;

    -- Date filters
    IF p_date_from IS NOT NULL THEN
        v_grn_conditions := array_append(v_grn_conditions,
            format('gr.date >= %L', p_date_from));
    END IF;

    IF p_date_to IS NOT NULL THEN
        v_grn_conditions := array_append(v_grn_conditions,
            format('gr.date <= %L', p_date_to));
    END IF;

    -- Role-based customer access
    IF v_user_role NOT IN ('admin', 'supervisor', 'staff') THEN
        v_grn_conditions := array_append(v_grn_conditions,
            format('gr.customer_id = ANY(%L::uuid[])', v_user_customer_ids));
    END IF;

    -- Customer filter
    IF v_filter_customer_ids IS NOT NULL THEN
        v_grn_conditions := array_append(v_grn_conditions,
            format('gr.customer_id = ANY(%L::uuid[])', v_filter_customer_ids));
    END IF;

    -- Item filter
    IF v_filter_item_ids IS NOT NULL THEN
        v_line_conditions := array_append(v_line_conditions,
            format('grt.item_id = ANY(%L::uuid[])', v_filter_item_ids));
    END IF;

    -- GRN filter
    IF v_filter_grn_ids IS NOT NULL THEN
        v_grn_conditions := array_append(v_grn_conditions,
            format('gr.id = ANY(%L::uuid[])', v_filter_grn_ids));
    END IF;

    -- Stock status filter
    IF v_stock_status = 'out_of_stock' THEN
        v_line_conditions := array_append(v_line_conditions, 'grt.stock = 0');
    ELSIF v_stock_status = 'in_stock' THEN
        v_line_conditions := array_append(v_line_conditions, 'grt.stock > 0');
    ELSIF v_stock_status = 'low_stock' THEN
        v_line_conditions := array_append(v_line_conditions, 'grt.stock > 0 AND grt.stock < 0.2 * grt.qty');
    END IF;

    -- Invoiced filter (migration 202, WH-138): the same meaning as get_grn_list.
    IF p_filters ? 'invoiced' THEN
        v_grn_conditions := array_append(v_grn_conditions, CASE
            -- Migration 207 (WH-198): the states come from one set (warehouse_security.invoiced_grn_states: every GRN with a live
            -- invoice, worked out once per read), not from grn_invoice_state once per row. The same GRNs as migrations 160, 165 and 202.
            WHEN p_filters->>'invoiced' = 'partly_invoiced'
              THEN 'EXISTS (SELECT 1 FROM warehouse_security.invoiced_grn_states() li WHERE li.gr_id = gr.id AND li.invoice_state = ''partly_invoiced'')'
            WHEN (p_filters->>'invoiced')::boolean
              THEN 'EXISTS (SELECT 1 FROM warehouse_security.invoiced_grn_states() li WHERE li.gr_id = gr.id AND li.invoice_state = ''invoiced'')'
            -- A JSON null: with the setting on it read as not_invoiced; with it off, "(a live invoice exists) = NULL" matched no GRN.
            WHEN (p_filters->>'invoiced')::boolean IS NULL AND NOT warehouse_security.invoice_as_goods_leave()
              THEN 'false'
            ELSE 'NOT EXISTS (SELECT 1 FROM warehouse_security.invoiced_grn_states() li WHERE li.gr_id = gr.id)'
            END
        );
    END IF;

    -- Weight filters (min and max)
    IF v_weight_min IS NOT NULL AND v_weight_max IS NOT NULL THEN
        v_line_conditions := array_append(v_line_conditions,
            format('grt.weight BETWEEN %s AND %s', v_weight_min, v_weight_max));
    ELSIF v_weight_min IS NOT NULL THEN
        v_line_conditions := array_append(v_line_conditions,
            format('grt.weight >= %s', v_weight_min));
    ELSIF v_weight_max IS NOT NULL THEN
        v_line_conditions := array_append(v_line_conditions,
            format('grt.weight <= %s', v_weight_max));
    END IF;

    -- Package mark filter
    IF v_package_mark IS NOT NULL AND LENGTH(v_package_mark) > 0 THEN
        v_line_conditions := array_append(v_line_conditions,
            format('LOWER(COALESCE(grt.package_mark, '''')) LIKE LOWER(%L)', '%' || warehouse_security.like_literal(v_package_mark) || '%'));
    END IF;

    -- GRN number range filters
    IF v_grn_no_from IS NOT NULL AND LENGTH(v_grn_no_from) > 0 AND
       v_grn_no_to IS NOT NULL AND LENGTH(v_grn_no_to) > 0 THEN
        v_grn_conditions := array_append(v_grn_conditions,
            format('(warehouse_security.document_number_sort_key(gr.gr_no) COLLATE "C") BETWEEN (warehouse_security.document_number_sort_key(%L) COLLATE "C") AND (warehouse_security.document_number_sort_key(%L) COLLATE "C")', v_grn_no_from, v_grn_no_to));
    ELSIF v_grn_no_from IS NOT NULL AND LENGTH(v_grn_no_from) > 0 THEN
        v_grn_conditions := array_append(v_grn_conditions,
            format('(warehouse_security.document_number_sort_key(gr.gr_no) COLLATE "C") >= (warehouse_security.document_number_sort_key(%L) COLLATE "C")', v_grn_no_from));
    ELSIF v_grn_no_to IS NOT NULL AND LENGTH(v_grn_no_to) > 0 THEN
        v_grn_conditions := array_append(v_grn_conditions,
            format('(warehouse_security.document_number_sort_key(gr.gr_no) COLLATE "C") <= (warehouse_security.document_number_sort_key(%L) COLLATE "C")', v_grn_no_to));
    END IF;

    -- Quick search: every word must match some column of the receipt line (one condition per word)
    IF btrim(COALESCE(p_filters->>'search', '')) <> '' THEN
        FOREACH v_term IN ARRAY warehouse_security.search_terms(p_filters->>'search') LOOP
            IF v_user_customer_ids IS NOT NULL OR v_filter_customer_ids IS NOT NULL OR v_filter_grn_ids IS NOT NULL
               OR v_term !~ '[[:alnum:]]{3}' THEN
                -- Few rows left by the customer or GRN filter, or no trigram in the word: tested per line.
                v_grn_conditions := array_append(v_grn_conditions, format(
                    '(gr.gr_no ILIKE %1$L OR gr.customer_name ILIKE %1$L OR gr.registration ILIKE %1$L OR grt.item_name ILIKE %1$L OR grt.package_mark ILIKE %1$L OR grt.rack ILIKE %1$L)',
                    v_term));
            ELSE
                -- One branch per table, so each ILIKE can use its trigram index.
                v_line_conditions := array_append(v_line_conditions, format(
                    'grt.id IN (SELECT l.id FROM goodsreceived_trl l WHERE l.item_name ILIKE %1$L OR l.package_mark ILIKE %1$L OR l.rack ILIKE %1$L UNION ALL SELECT l.id FROM goodsreceived g JOIN goodsreceived_trl l ON l.gr_id = g.id WHERE g.gr_no ILIKE %1$L OR g.customer_name ILIKE %1$L OR g.registration ILIKE %1$L)',
                    v_term));
            END IF;
        END LOOP;
    END IF;

    v_filtered := cardinality(v_grn_conditions) + cardinality(v_line_conditions) > 0;

    -- The order of the list. The last column makes it complete, so no page repeats or skips a row.
    v_order_by := format('%s %s, gr.gr_no, %s', v_sort_column, v_order_direction, CASE WHEN v_receipt THEN 'gr.id' ELSE 'grt.id' END);

    -- With a filter every matching GRN is put in order before the page is cut. Working out the number's sort key for each of them
    -- took longer than the rest of the read, so the place of each GRN is taken from its index (migration 274) in one walk.
    v_page_order := v_order_by;
    IF v_filtered AND p_sort_by = 'gr_no' THEN
        v_page_grns := format('(SELECT g.id, DENSE_RANK() OVER (ORDER BY (warehouse_security.document_number_sort_key(g.gr_no) COLLATE "C") %s, g.gr_no) AS place FROM goodsreceived g) gr', v_order_direction);
        v_page_order := CASE WHEN v_receipt THEN 'gr.place, gr.id' ELSE 'gr.place, grt.id' END;
    END IF;

    -- The page is rows p_offset + 1 to p_offset + p_limit of that order (nothing before row 1).
    v_skip := GREATEST(p_offset, 0);
    v_take := GREATEST(p_offset + p_limit - v_skip, 0);

    v_sql := format('
        WITH matched AS %s (
            SELECT grt.id, grt.gr_id, grt.qty, grt.stock, grt.weight%s
            FROM goodsreceived_trl grt%s
            %s
        ),
        page AS MATERIALIZED (
            %s
            ORDER BY %s
            LIMIT %s OFFSET %s
        ),
        aggregates AS (
            SELECT
                %s as total_count,
                COALESCE(SUM(qty), 0) as total_qty,
                COALESCE(SUM(stock), 0) as total_stock,
                COALESCE(SUM(weight), 0) as total_weight
            FROM matched
        )
        SELECT jsonb_build_object(
            ''success'', true,
            ''data'', COALESCE(
                (SELECT jsonb_agg(
                    jsonb_build_object(
                        ''id'', gr.id,
                        ''gr_no'', gr.gr_no,
                        ''date'', gr.date,
                        ''customer_name'', gr.customer_name,
                        ''supervisor_name'', gr.supervisor_name,
                        ''registration'', gr.registration,
                        ''out_of_stock'', gr.out_of_stock,
                        ''invoiced'', gr.invoiced,
                        ''imported'', gr.import_batch_id IS NOT NULL,
                        ''invoice_state'', warehouse_security.grn_invoice_state(gr.id),
                        ''note'', gr.note,
                        ''grn_item_id'', grt.id,
                        ''item_name'', grt.item_name,
                        ''packaging'', grt.packaging,
                        ''qty'', grt.qty,
                        ''stock'', grt.stock,
                        ''weight'', grt.weight,
                        ''track_weight'', COALESCE((SELECT i.track_weight FROM public.items i WHERE i.id = grt.item_id), true),
                        ''rack'', grt.rack,
                        ''package_mark'', grt.package_mark,
                        ''trl_img_url'', grt.trl_img_url
                    )
                ORDER BY %s, grt.id
                )
                FROM %s
                JOIN goodsreceived gr ON gr.id = grt.gr_id),
                ''[]''::jsonb
            ),
            ''pagination'', jsonb_build_object(
                ''total_count'', (SELECT total_count FROM aggregates),
                ''limit'', %s,
                ''offset'', %s,
                ''unit'', %L::text
            ),
            ''aggregates'', jsonb_build_object(
                ''total_qty'', (SELECT total_qty FROM aggregates),
                ''total_stock'', (SELECT total_stock FROM aggregates),
                ''total_weight'', (SELECT total_weight FROM aggregates)
            )
        ) as result
    ',
    CASE WHEN v_filtered THEN 'MATERIALIZED' ELSE 'NOT MATERIALIZED' END,
    CASE v_sort_column WHEN 'grt.item_name' THEN ', grt.item_name' WHEN 'grt.package_mark' THEN ', grt.package_mark' ELSE '' END,
    CASE WHEN cardinality(v_grn_conditions) > 0 THEN ' JOIN goodsreceived gr ON gr.id = grt.gr_id' ELSE '' END,
    CASE WHEN v_filtered THEN 'WHERE ' || array_to_string(v_grn_conditions || v_line_conditions, ' AND ') ELSE '' END,
    CASE WHEN v_receipt
      THEN 'SELECT gr.id FROM ' || v_page_grns || ' WHERE EXISTS (SELECT 1 FROM matched m WHERE m.gr_id = gr.id)'
      ELSE 'SELECT grt.id FROM matched grt JOIN ' || v_page_grns || ' ON gr.id = grt.gr_id' END,
    v_page_order,
    v_take,
    v_skip,
    CASE WHEN v_receipt THEN 'COUNT(DISTINCT gr_id)' ELSE 'COUNT(*)' END,
    v_order_by,
    CASE WHEN v_receipt
      THEN 'page JOIN matched m ON m.gr_id = page.id JOIN goodsreceived_trl grt ON grt.id = m.id'
      ELSE 'page JOIN goodsreceived_trl grt ON grt.id = page.id' END,
    p_limit,
    p_offset,
    CASE WHEN v_receipt THEN 'receipt' ELSE 'line' END
    );

    -- Execute the query
    EXECUTE v_sql INTO v_result;

    RETURN v_result;
END;
$function$;

NOTIFY pgrst, 'reload schema';
