-- Migration 286: the two name searches read the customers an account may see once per call, not once per customer row (topic
-- "accessible_customers_once", WH-675). No answer changes.
--
-- public.search_similar_customers (migration 284) and public.search_grn_names (migrations 283 and 285) called
-- user_accessible_customers() inside a WHERE, so under a generic plan it ran again for every customer row read. Each now keeps its
-- answer in v_accessible, read once, after authorize_rpc and the search limits and only where it limits the answer: in
-- search_similar_customers when deactivated customers are not included (the CASE's ELSE), in search_grn_names for a customer account.
-- c.id = ANY(v_accessible) answers as before, also for an empty array (no row) and NULL (no row). Signatures, attributes,
-- search_path, owner, grants and comments are unchanged; search_grn_names keeps its one (6-argument) signature.
--
-- 1. search_similar_customers is restated from migration 284 with only that change.
-- 2. search_grn_names is patched, not restated (as migration 285 did). A second run finds v_accessible already there and changes
--    nothing.

CREATE OR REPLACE FUNCTION public.search_similar_customers(p_search_query text, p_limit integer DEFAULT 5, p_include_inactive boolean DEFAULT false) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'utils', 'pg_temp'
    AS $$
DECLARE
    v_result jsonb;
    v_form text;
    v_first text;
    v_query text[];
    v_accessible uuid[];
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
    -- Migration 286: the customers this account may see, read once, only when they limit the answer (the CASE's ELSE below).
    IF v_inactive IS NOT TRUE THEN
        v_accessible := user_accessible_customers();
    END IF;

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
                    ELSE c.active = true AND c.deleted_at IS NULL AND c.id = ANY(v_accessible) END)
          AND s.differences IS NOT NULL
        ORDER BY s.differences, starts, c.name, c.id
        LIMIT v_limit
    ) sub;

    RETURN utils.success_response(v_result);
END;
$$;

ALTER FUNCTION public.search_similar_customers(text, integer, boolean) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION public.search_similar_customers(text, integer, boolean) FROM PUBLIC, anon, authenticated;
GRANT ALL ON FUNCTION public.search_similar_customers(text, integer, boolean) TO service_role;
GRANT ALL ON FUNCTION public.search_similar_customers(text, integer, boolean) TO authenticated;

DO $patch$
DECLARE
  v_function regprocedure := to_regprocedure('public.search_grn_names(text,text,integer,uuid[],uuid[],text)');
  v_def text;
  v_old text[] := ARRAY[
    $m$    v_w integer;
BEGIN
$m$,
    $m$        v_scope := ARRAY(SELECT c.id FROM customers c
                         WHERE c.id = ANY(user_accessible_customers()) AND c.active AND c.deleted_at IS NULL);$m$
  ];
  v_new text[] := ARRAY[
    $m$    v_w integer;
    v_accessible uuid[];
BEGIN
$m$,
    $m$        -- Migration 286: the customers this account may see, read once.
        v_accessible := user_accessible_customers();
        v_scope := ARRAY(SELECT c.id FROM customers c
                         WHERE c.id = ANY(v_accessible) AND c.active AND c.deleted_at IS NULL);$m$
  ];
  v_count integer;
  i integer;
BEGIN
  IF v_function IS NULL THEN
    RAISE EXCEPTION 'search_grn_names(text,text,integer,uuid[],uuid[],text) is missing: migration 285 must come first';
  END IF;
  v_def := pg_get_functiondef(v_function);
  -- Already patched (a second run): nothing to do.
  IF position('v_accessible' IN v_def) > 0 THEN
    RETURN;
  END IF;
  FOR i IN 1 .. array_length(v_old, 1) LOOP
    v_count := (length(v_def) - length(replace(v_def, v_old[i], ''))) / length(v_old[i]);
    IF v_count <> 1 THEN
      RAISE EXCEPTION 'search_grn_names: expected marker % once, found % times', i, v_count;
    END IF;
    v_def := replace(v_def, v_old[i], v_new[i]);
  END LOOP;
  -- pg_get_functiondef gives CREATE OR REPLACE: the same signature, so owner, grants and comment stay as they are.
  EXECUTE v_def;
END $patch$;

NOTIFY pgrst, 'reload schema';
