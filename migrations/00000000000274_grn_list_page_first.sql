-- WH-17: rewrite public.get_grn_list to paginate first before joining goodsreceived_trl
-- aggregates or calling warehouse_security.grn_invoice_state per row.
--
-- Before: filtered_grns -> grn_aggregates (GROUP BY 9 columns across all matching GRNs and
-- goodsreceived_trl lines) -> sort all groups -> LIMIT/OFFSET, plus 3 separate COUNT(*) scans
-- of filtered_grns and 4 separate SUM(...) scans of grn_aggregates. On 5-year data (60k GRNs),
-- every call built and sorted 60k wide grouped rows before cutting the page.
--
-- Now:
--   1. Header sorts ('date', 'gr_no', 'customer') paginate GRNs first (using goodsreceived indexes
--      when unfiltered, or a single MATERIALIZED filtered_grns CTE when filtered) and compute
--      per-row goodsreceived_trl aggregates + grn_invoice_state only for the page rows.
--      Summary totals come from one single-pass aggregate over goodsreceived / goodsreceived_trl
--      without per-GRN grouping.
--   2. Aggregate sorts ('qty', 'stock', 'weight') group only (id, gr_no) first, cut the page,
--      then join goodsreceived and call grn_invoice_state only for the page rows, reading all 5
--      summary/pagination totals in one pass over per_grn.
--   3. Supporting indexes serve default date-DESC / gr_no sorts and narrow index-only scans on
--      goodsreceived_trl (gr_id) INCLUDE (qty, stock, weight).
--
-- Signature, return shape, JSON keys, filters, totals, role/customer scoping, sort order,
-- SECURITY DEFINER, search_path, owner, and grants are unchanged.

SET LOCAL maintenance_work_mem = '256MB';

CREATE INDEX IF NOT EXISTS idx_goodsreceived_list_date_desc
    ON public.goodsreceived (date DESC, gr_no ASC, id ASC);

CREATE INDEX IF NOT EXISTS idx_goodsreceived_list_no_desc
    ON public.goodsreceived ((warehouse_security.document_number_sort_key(gr_no) COLLATE "C") DESC, gr_no ASC, id ASC);

CREATE INDEX IF NOT EXISTS idx_goodsreceived_list_no_asc
    ON public.goodsreceived ((warehouse_security.document_number_sort_key(gr_no) COLLATE "C") ASC, gr_no ASC, id ASC);

CREATE INDEX IF NOT EXISTS idx_goodsreceived_trl_gr_totals
    ON public.goodsreceived_trl (gr_id) INCLUDE (qty, stock, weight);

ANALYZE public.goodsreceived;
ANALYZE public.goodsreceived_trl;

CREATE OR REPLACE FUNCTION public.get_grn_list(
    p_date_from date DEFAULT NULL::date,
    p_date_to date DEFAULT NULL::date,
    p_sort_by text DEFAULT 'date'::text,
    p_sort_order text DEFAULT 'desc'::text,
    p_limit integer DEFAULT 50,
    p_offset integer DEFAULT 0,
    p_filters jsonb DEFAULT '{}'::jsonb
) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'utils', 'pg_temp'
    SET jit TO 'off'
    AS $$

DECLARE
    v_user_role text;
    v_user_customer_ids uuid[];
    v_order_direction text;
    v_result jsonb;
    v_where_clauses text[] := ARRAY[]::text[];
    v_where_sql text;
    v_sql text;
    v_order_clause text;
    v_grn_search text;
    v_has_filters boolean;
BEGIN
  PERFORM warehouse_security.authorize_rpc('get_grn_list',jsonb_build_object());
    -- Validate and normalize p_limit
    IF p_limit IS NULL OR p_limit < 1 THEN
        p_limit := 50;
    ELSIF p_limit > 200 THEN
        p_limit := 200;
    END IF;

    -- Validate and normalize p_offset
    IF p_offset IS NULL OR p_offset < 0 THEN
        p_offset := 0;
    END IF;

    -- Normalize NULL sort defaults (NULL NOT IN (...) evaluates to NULL in SQL)
    p_sort_by := COALESCE(p_sort_by, 'date');
    p_sort_order := COALESCE(p_sort_order, 'desc');

    -- Validate sort_by
    IF p_sort_by NOT IN ('date', 'gr_no', 'customer', 'qty', 'stock', 'weight') THEN
        RETURN jsonb_build_object(
            'success', false,
            'message', 'Invalid sort field',
            'data', null,
            'error', jsonb_build_object(
                'code', 'INVALID_SORT_FIELD',
                'details', 'Sort field must be one of: date, gr_no, customer, qty, stock, weight'
            )
        );
    END IF;

    -- Validate sort_order
    IF p_sort_order NOT IN ('asc', 'desc') THEN
        RETURN jsonb_build_object(
            'success', false,
            'message', 'Invalid sort order',
            'data', null,
            'error', jsonb_build_object(
                'code', 'INVALID_SORT_ORDER',
                'details', 'Sort order must be asc or desc'
            )
        );
    END IF;

    -- Validate date range
    IF p_date_from IS NOT NULL AND p_date_to IS NOT NULL AND p_date_from > p_date_to THEN
        RETURN jsonb_build_object(
            'success', false,
            'message', 'Date range invalid',
            'data', null,
            'error', jsonb_build_object(
                'code', 'INVALID_DATE_RANGE',
                'details', 'Date from must be before or equal to date to'
            )
        );
    END IF;

    -- Get user role and accessible customers for security
    SELECT role INTO v_user_role FROM user_profiles
    WHERE auth_user_id = auth.uid();

    -- If user is not admin/supervisor, get their assigned customers
    IF v_user_role NOT IN ('admin', 'supervisor', 'staff') THEN
        v_user_customer_ids := user_accessible_customers();

        IF v_user_customer_ids IS NULL OR array_length(v_user_customer_ids, 1) IS NULL THEN
            RETURN jsonb_build_object(
                'success', false,
                'message', 'Access denied: No accessible customers found',
                'data', null
            );
        END IF;
    END IF;

    -- Build WHERE clauses for filters
    -- Date filters
    IF p_date_from IS NOT NULL THEN
        v_where_clauses := array_append(v_where_clauses, format('gr.date >= %L', warehouse_security.business_day_start(p_date_from)));
    END IF;

    IF p_date_to IS NOT NULL THEN
        v_where_clauses := array_append(v_where_clauses, format('gr.date < %L', warehouse_security.business_day_start(p_date_to + 1)));
    END IF;

    -- Security filter
    IF v_user_role NOT IN ('admin', 'supervisor', 'staff') THEN
        v_where_clauses := array_append(v_where_clauses,
            format('gr.customer_id = ANY(ARRAY[%s]::uuid[])',
                (SELECT string_agg(quote_literal(id::text), ',') FROM unnest(v_user_customer_ids) id)
            )
        );
    END IF;

    -- GRN number PREFIX search - Accept both 'gr_no' (documented) and 'search_grn_no' (legacy)
    v_grn_search := COALESCE(
        trim(p_filters->>'gr_no'),
        trim(p_filters->>'search_grn_no')
    );

    IF v_grn_search IS NOT NULL AND v_grn_search != '' THEN
        v_where_clauses := array_append(v_where_clauses,
            format('gr.gr_no ILIKE %L', v_grn_search || '%')
        );
    END IF;

    -- Customer name search filter
    IF p_filters ? 'search_customer' AND (p_filters->>'search_customer') IS NOT NULL AND trim(p_filters->>'search_customer') != '' THEN
        v_where_clauses := array_append(v_where_clauses,
            format('gr.customer_name ILIKE %L', '%' || trim(p_filters->>'search_customer') || '%')
        );
    END IF;

    -- Customer IDs filter
    IF p_filters ? 'customer_ids' AND jsonb_array_length(p_filters->'customer_ids') > 0 THEN
        v_where_clauses := array_append(v_where_clauses,
            format('gr.customer_id = ANY(ARRAY[%s]::uuid[])',
                (SELECT string_agg(quote_literal(value::text), ',')
                 FROM jsonb_array_elements_text(p_filters->'customer_ids') value)
            )
        );
    END IF;

    -- GRN IDs filter
    IF p_filters ? 'grn_ids' AND jsonb_array_length(p_filters->'grn_ids') > 0 THEN
        v_where_clauses := array_append(v_where_clauses,
            format('gr.id = ANY(ARRAY[%s]::uuid[])',
                (SELECT string_agg(quote_literal(value::text), ',')
                 FROM jsonb_array_elements_text(p_filters->'grn_ids') value)
            )
        );
    END IF;

    -- Invoiced filter (migration 165 / 207)
    IF p_filters ? 'invoiced' THEN
        v_where_clauses := array_append(v_where_clauses, CASE
            WHEN p_filters->>'invoiced' = 'partly_invoiced'
              THEN 'EXISTS (SELECT 1 FROM warehouse_security.invoiced_grn_states() li WHERE li.gr_id = gr.id AND li.invoice_state = ''partly_invoiced'')'
            WHEN (p_filters->>'invoiced')::boolean
              THEN 'EXISTS (SELECT 1 FROM warehouse_security.invoiced_grn_states() li WHERE li.gr_id = gr.id AND li.invoice_state = ''invoiced'')'
            WHEN (p_filters->>'invoiced')::boolean IS NULL AND NOT warehouse_security.invoice_as_goods_leave()
              THEN 'false'
            ELSE 'NOT EXISTS (SELECT 1 FROM warehouse_security.invoiced_grn_states() li WHERE li.gr_id = gr.id)'
            END
        );
    END IF;

    -- Out of stock filter
    IF p_filters ? 'out_of_stock' THEN
        IF (p_filters->>'out_of_stock')::boolean THEN
            v_where_clauses := array_append(v_where_clauses,
                'NOT EXISTS (SELECT 1 FROM goodsreceived_trl WHERE gr_id = gr.id AND stock > 0)'
            );
        END IF;
    END IF;

    -- Supervisor IDs filter
    IF p_filters ? 'supervisor_ids' AND jsonb_array_length(p_filters->'supervisor_ids') > 0 THEN
        v_where_clauses := array_append(v_where_clauses,
            format('gr.supervisor_id = ANY(ARRAY[%s]::uuid[])',
                (SELECT string_agg(quote_literal(value::text), ',')
                 FROM jsonb_array_elements_text(p_filters->'supervisor_ids') value)
            )
        );
    END IF;

    -- Build ORDER BY clause
    v_order_direction := UPPER(p_sort_order);

    v_order_clause := CASE p_sort_by
        WHEN 'date' THEN format('ga.date %s', v_order_direction)
        WHEN 'gr_no' THEN format(
            '(warehouse_security.document_number_sort_key(ga.gr_no) COLLATE "C") %s',
            v_order_direction)
        WHEN 'customer' THEN format('ga.customer_name %s', v_order_direction)
        WHEN 'qty' THEN format('ga.total_qty %s', v_order_direction)
        WHEN 'stock' THEN format('ga.total_stock %s', v_order_direction)
        WHEN 'weight' THEN format('ga.total_weight %s', v_order_direction)
        ELSE format('ga.date %s', v_order_direction)
    END;

    v_has_filters := COALESCE(array_length(v_where_clauses, 1), 0) > 0;
    v_where_sql := CASE
        WHEN v_has_filters THEN 'WHERE ' || array_to_string(v_where_clauses, ' AND ')
        ELSE ''
    END;

    IF p_sort_by IN ('date', 'gr_no', 'customer') AND NOT v_has_filters THEN
        -- Fast unfiltered header-sort path: index-scan only the requested page rows first.
        v_sql := format($query$
            WITH paged AS MATERIALIZED (
                SELECT
                    s.id,
                    s.gr_no,
                    s.date,
                    s.customer_name,
                    s.customer_id,
                    s.supervisor_name,
                    s.supervisor_id,
                    s.invoiced,
                    s.import_batch_id,
                    row_number() OVER () AS rn
                FROM (
                    SELECT
                        ga.id,
                        ga.gr_no,
                        ga.date,
                        ga.customer_name,
                        ga.customer_id,
                        ga.supervisor_name,
                        ga.supervisor_id,
                        ga.invoiced,
                        ga.import_batch_id
                    FROM goodsreceived ga
                    ORDER BY %s, ga.gr_no, ga.id
                    LIMIT %s OFFSET %s
                ) s
            ),
            grn_total AS MATERIALIZED (
                SELECT COUNT(*) AS n
                FROM goodsreceived
            ),
            item_totals AS MATERIALIZED (
                SELECT
                    COUNT(*) AS total_items,
                    COALESCE(SUM(trl.qty), 0) AS total_qty,
                    COALESCE(SUM(trl.stock), 0) AS total_stock,
                    COALESCE(SUM(trl.weight::numeric * trl.stock), 0) AS total_weight
                FROM goodsreceived_trl trl
            )
            SELECT
                jsonb_build_object(
                    'grns', (
                        SELECT COALESCE(jsonb_agg(
                            jsonb_build_object(
                                'id', ga.id,
                                'gr_no', ga.gr_no,
                                'date', ga.date,
                                'customer_name', ga.customer_name,
                                'customer_id', ga.customer_id,
                                'supervisor_name', ga.supervisor_name,
                                'supervisor_id', ga.supervisor_id,
                                'invoiced', ga.invoiced,
                                'imported', ga.import_batch_id IS NOT NULL,
                                'invoice_state', warehouse_security.grn_invoice_state(ga.id),
                                'items_count', agg.items_count,
                                'total_qty', agg.total_qty,
                                'total_stock', agg.total_stock,
                                'total_weight', agg.total_weight
                            ) ORDER BY ga.rn
                        ), '[]'::jsonb)
                        FROM paged ga
                        LEFT JOIN LATERAL (
                            SELECT
                                COALESCE(SUM(trl.qty), 0) AS total_qty,
                                COALESCE(SUM(trl.stock), 0) AS total_stock,
                                COALESCE(SUM(trl.weight::numeric * trl.stock), 0) AS total_weight,
                                COUNT(trl.id) AS items_count
                            FROM goodsreceived_trl trl
                            WHERE trl.gr_id = ga.id
                        ) agg ON true
                    ),
                    'pagination', jsonb_build_object(
                        'total_count', (SELECT n FROM grn_total),
                        'limit', %s,
                        'offset', %s,
                        'has_more', (SELECT n FROM grn_total) > (%s::bigint + %s::bigint)
                    ),
                    'summary', jsonb_build_object(
                        'total_grns', (SELECT n FROM grn_total),
                        'total_items', (SELECT total_items FROM item_totals),
                        'total_qty', (SELECT total_qty FROM item_totals),
                        'total_stock', (SELECT total_stock FROM item_totals),
                        'total_weight', (SELECT total_weight FROM item_totals)
                    ),
                    'filters_applied', %L
                ) AS result
        $query$,
            v_order_clause,
            p_limit,
            p_offset,
            p_limit,
            p_offset,
            p_offset,
            p_limit,
            p_filters::text
        );
    ELSIF p_sort_by IN ('date', 'gr_no', 'customer') THEN
        -- Filtered header-sort path: materialize matching GRNs once, cut page before joining goodsreceived_trl.
        v_sql := format($query$
            WITH filtered_grns AS MATERIALIZED (
                SELECT
                    gr.id,
                    gr.gr_no,
                    gr.date,
                    gr.customer_name,
                    gr.customer_id,
                    gr.supervisor_name,
                    gr.supervisor_id,
                    gr.invoiced,
                    gr.import_batch_id
                FROM goodsreceived gr
                %s
            ),
            paged AS MATERIALIZED (
                SELECT
                    s.id,
                    s.gr_no,
                    s.date,
                    s.customer_name,
                    s.customer_id,
                    s.supervisor_name,
                    s.supervisor_id,
                    s.invoiced,
                    s.import_batch_id,
                    row_number() OVER () AS rn
                FROM (
                    SELECT
                        ga.id,
                        ga.gr_no,
                        ga.date,
                        ga.customer_name,
                        ga.customer_id,
                        ga.supervisor_name,
                        ga.supervisor_id,
                        ga.invoiced,
                        ga.import_batch_id
                    FROM filtered_grns ga
                    ORDER BY %s, ga.gr_no, ga.id
                    LIMIT %s OFFSET %s
                ) s
            ),
            grn_total AS MATERIALIZED (
                SELECT COUNT(*) AS n
                FROM filtered_grns
            ),
            item_totals AS MATERIALIZED (
                SELECT
                    COUNT(*) AS total_items,
                    COALESCE(SUM(trl.qty), 0) AS total_qty,
                    COALESCE(SUM(trl.stock), 0) AS total_stock,
                    COALESCE(SUM(trl.weight::numeric * trl.stock), 0) AS total_weight
                FROM filtered_grns fg
                JOIN goodsreceived_trl trl ON trl.gr_id = fg.id
            )
            SELECT
                jsonb_build_object(
                    'grns', (
                        SELECT COALESCE(jsonb_agg(
                            jsonb_build_object(
                                'id', ga.id,
                                'gr_no', ga.gr_no,
                                'date', ga.date,
                                'customer_name', ga.customer_name,
                                'customer_id', ga.customer_id,
                                'supervisor_name', ga.supervisor_name,
                                'supervisor_id', ga.supervisor_id,
                                'invoiced', ga.invoiced,
                                'imported', ga.import_batch_id IS NOT NULL,
                                'invoice_state', warehouse_security.grn_invoice_state(ga.id),
                                'items_count', agg.items_count,
                                'total_qty', agg.total_qty,
                                'total_stock', agg.total_stock,
                                'total_weight', agg.total_weight
                            ) ORDER BY ga.rn
                        ), '[]'::jsonb)
                        FROM paged ga
                        LEFT JOIN LATERAL (
                            SELECT
                                COALESCE(SUM(trl.qty), 0) AS total_qty,
                                COALESCE(SUM(trl.stock), 0) AS total_stock,
                                COALESCE(SUM(trl.weight::numeric * trl.stock), 0) AS total_weight,
                                COUNT(trl.id) AS items_count
                            FROM goodsreceived_trl trl
                            WHERE trl.gr_id = ga.id
                        ) agg ON true
                    ),
                    'pagination', jsonb_build_object(
                        'total_count', (SELECT n FROM grn_total),
                        'limit', %s,
                        'offset', %s,
                        'has_more', (SELECT n FROM grn_total) > (%s::bigint + %s::bigint)
                    ),
                    'summary', jsonb_build_object(
                        'total_grns', (SELECT n FROM grn_total),
                        'total_items', (SELECT total_items FROM item_totals),
                        'total_qty', (SELECT total_qty FROM item_totals),
                        'total_stock', (SELECT total_stock FROM item_totals),
                        'total_weight', (SELECT total_weight FROM item_totals)
                    ),
                    'filters_applied', %L
                ) AS result
        $query$,
            v_where_sql,
            v_order_clause,
            p_limit,
            p_offset,
            p_limit,
            p_offset,
            p_offset,
            p_limit,
            p_filters::text
        );
    ELSE
        -- Aggregate-sort path ('qty', 'stock', 'weight'): group narrow (id, gr_no) first, cut page,
        -- then join goodsreceived and call grn_invoice_state only for the page rows.
        v_sql := format($query$
            WITH filtered_grns AS (
                SELECT
                    gr.id,
                    gr.gr_no
                FROM goodsreceived gr
                %s
            ),
            per_grn AS MATERIALIZED (
                SELECT
                    fg.id,
                    fg.gr_no,
                    COALESCE(SUM(trl.qty), 0) AS total_qty,
                    COALESCE(SUM(trl.stock), 0) AS total_stock,
                    COALESCE(SUM(trl.weight::numeric * trl.stock), 0) AS total_weight,
                    COUNT(trl.id) AS items_count
                FROM filtered_grns fg
                LEFT JOIN goodsreceived_trl trl ON trl.gr_id = fg.id
                GROUP BY fg.id, fg.gr_no
            ),
            paged AS MATERIALIZED (
                SELECT
                    gr.id,
                    gr.gr_no,
                    gr.date,
                    gr.customer_name,
                    gr.customer_id,
                    gr.supervisor_name,
                    gr.supervisor_id,
                    gr.invoiced,
                    gr.import_batch_id,
                    s.items_count,
                    s.total_qty,
                    s.total_stock,
                    s.total_weight,
                    s.rn
                FROM (
                    SELECT
                        ga.id,
                        ga.items_count,
                        ga.total_qty,
                        ga.total_stock,
                        ga.total_weight,
                        row_number() OVER () AS rn
                    FROM (
                        SELECT
                            ga.id,
                            ga.items_count,
                            ga.total_qty,
                            ga.total_stock,
                            ga.total_weight
                        FROM per_grn ga
                        ORDER BY %s, ga.gr_no, ga.id
                        LIMIT %s OFFSET %s
                    ) ga
                ) s
                JOIN goodsreceived gr ON gr.id = s.id
            ),
            totals AS MATERIALIZED (
                SELECT
                    COUNT(*) AS total_grns,
                    COALESCE(SUM(items_count), 0) AS total_items,
                    COALESCE(SUM(total_qty), 0) AS total_qty,
                    COALESCE(SUM(total_stock), 0) AS total_stock,
                    COALESCE(SUM(total_weight), 0) AS total_weight
                FROM per_grn
            )
            SELECT
                jsonb_build_object(
                    'grns', (
                        SELECT COALESCE(jsonb_agg(
                            jsonb_build_object(
                                'id', ga.id,
                                'gr_no', ga.gr_no,
                                'date', ga.date,
                                'customer_name', ga.customer_name,
                                'customer_id', ga.customer_id,
                                'supervisor_name', ga.supervisor_name,
                                'supervisor_id', ga.supervisor_id,
                                'invoiced', ga.invoiced,
                                'imported', ga.import_batch_id IS NOT NULL,
                                'invoice_state', warehouse_security.grn_invoice_state(ga.id),
                                'items_count', ga.items_count,
                                'total_qty', ga.total_qty,
                                'total_stock', ga.total_stock,
                                'total_weight', ga.total_weight
                            ) ORDER BY ga.rn
                        ), '[]'::jsonb)
                        FROM paged ga
                    ),
                    'pagination', jsonb_build_object(
                        'total_count', (SELECT total_grns FROM totals),
                        'limit', %s,
                        'offset', %s,
                        'has_more', (SELECT total_grns FROM totals) > (%s::bigint + %s::bigint)
                    ),
                    'summary', jsonb_build_object(
                        'total_grns', (SELECT total_grns FROM totals),
                        'total_items', (SELECT total_items FROM totals),
                        'total_qty', (SELECT total_qty FROM totals),
                        'total_stock', (SELECT total_stock FROM totals),
                        'total_weight', (SELECT total_weight FROM totals)
                    ),
                    'filters_applied', %L
                ) AS result
        $query$,
            v_where_sql,
            v_order_clause,
            p_limit,
            p_offset,
            p_limit,
            p_offset,
            p_offset,
            p_limit,
            p_filters::text
        );
    END IF;

    -- Execute dynamic query
    EXECUTE v_sql INTO v_result;

    -- Return success response
    RETURN jsonb_build_object(
        'success', true,
        'message', 'GRN list retrieved successfully',
        'data', v_result
    );

EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object(
        'success', false,
        'message', 'Failed to retrieve GRN list',
        'data', null,
        'error', jsonb_build_object(
            'code', 'DATABASE_ERROR',
            'details', SQLERRM
        )
    );
END;

$$;

NOTIFY pgrst, 'reload schema';
