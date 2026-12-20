-- Migration 284: nothing is worked out from a searched text before the caller and its length are checked (topic
-- "similar_names_limit_first", WH-652). No answer changes.
--
-- 1. public.search_similar_customers (migration 283) prepared the searched text in DECLARE, so before authorize_rpc and before the
--    search limits. It now prepares it after both. Same signature, attributes, guard and grants.
-- 2. utils.similar_name_over_limit: the tests now run in a fixed order (CASE), so a text over 120 characters is answered by its length
--    alone and nothing else reads it. Same signature, attributes and answers.

CREATE OR REPLACE FUNCTION utils.similar_name_over_limit(p_search text) RETURNS boolean
    LANGUAGE sql IMMUTABLE PARALLEL SAFE
    SET search_path TO ''
    AS $$
    SELECT CASE
        WHEN pg_catalog.char_length(COALESCE(p_search, '')) > 120 THEN true
        WHEN COALESCE(pg_catalog.array_length(pg_catalog.regexp_split_to_array(pg_catalog.btrim(COALESCE(p_search, '')), '\s+'), 1), 0) > 8 THEN true
        ELSE COALESCE(pg_catalog.array_length(pg_catalog.string_to_array(utils.similar_name_form(p_search), ' '), 1), 0) > 8
    END;
$$;

CREATE OR REPLACE FUNCTION public.search_similar_customers(p_search_query text, p_limit integer DEFAULT 5, p_include_inactive boolean DEFAULT false) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'utils', 'pg_temp'
    AS $$
DECLARE
    v_result jsonb;
    v_form text;
    v_first text;
    v_query text[];
    v_limit integer := LEAST(GREATEST(COALESCE(p_limit, 5), 0), 5);
    -- As search_customers: deactivated customers only for administrators, supervisors and staff; soft-deleted never.
    v_inactive boolean := COALESCE(p_include_inactive, false)
                          AND warehouse_security.active_role() IN ('admin', 'supervisor', 'staff');
BEGIN
  PERFORM warehouse_security.authorize_rpc('search_similar_customers',jsonb_build_object());
    -- Migration 283: a text over the search limits gets no similar name, before any work.
    IF utils.similar_name_over_limit(p_search_query) THEN
        RETURN utils.success_response('[]'::jsonb);
    END IF;
    -- Migration 284: the searched text is prepared only for an allowed caller and a text within the limits.
    v_form := utils.similar_name_form(p_search_query);
    v_query := utils.similar_name_query(p_search_query);
    -- At least 3 letters or digits, and at least one letter: a number never gets similar names.
    IF v_limit = 0 OR char_length(replace(v_form, ' ', '')) < 3 OR v_form !~ '[^0-9 ]' THEN
        RETURN utils.success_response('[]'::jsonb);
    END IF;
    -- Only when the exact search answers nothing for this caller.
    IF jsonb_array_length(COALESCE(public.search_customers(p_search_query, 1, p_include_inactive)->'data', '[]'::jsonb)) > 0 THEN
        RETURN utils.success_response('[]'::jsonb);
    END IF;
    v_first := utils.similar_name_sound(split_part(v_form, ' ', 1));

    SELECT COALESCE(
        jsonb_agg(sub.customer_row ORDER BY sub.differences, sub.starts, sub.name, sub.id),
        '[]'::jsonb
    ) INTO v_result
    FROM (
        SELECT jsonb_build_object(
            'id', c.id,
            'name', c.name,
            'mobile', c.mobile,
            'city', c.city,
            'email', c.email,
            'address', c.address,
            'active', c.active,
            'deleted', c.deleted_at IS NOT NULL
        ) AS customer_row,
        c.name, c.id, s.differences,
        CASE WHEN starts_with(utils.similar_name_sound(utils.similar_name_form(c.name)), v_first) THEN 0 ELSE 1 END AS starts
        FROM customers c,
        LATERAL (SELECT utils.similar_name_match(v_query, c.name) AS differences) s
        WHERE (CASE WHEN v_inactive THEN c.deleted_at IS NULL
                    ELSE c.active = true AND c.deleted_at IS NULL AND c.id = ANY(user_accessible_customers()) END)
          AND s.differences IS NOT NULL
        ORDER BY s.differences, starts, c.name, c.id
        LIMIT v_limit
    ) sub;

    RETURN utils.success_response(v_result);
END;
$$;

ALTER FUNCTION utils.similar_name_over_limit(text) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION utils.similar_name_over_limit(text) FROM PUBLIC, anon, authenticated;
ALTER FUNCTION public.search_similar_customers(text, integer, boolean) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION public.search_similar_customers(text, integer, boolean) FROM PUBLIC, anon, authenticated;
GRANT ALL ON FUNCTION public.search_similar_customers(text, integer, boolean) TO service_role;
GRANT ALL ON FUNCTION public.search_similar_customers(text, integer, boolean) TO authenticated;
