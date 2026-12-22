-- Migration 321 (topic "item_search_keeps_limit", WH-765, fault L21 of the backend review): the item search keeps its limit when it is asked to, and
-- finds typed words across name and packing.
--
--  1. public.search_items_autocomplete sent every item it found, whatever p_limit said: the limit stood on the one row that holds the whole
--     list. A new last parameter, p_keep_limit, true for an app that says when there are more: "items" holds at most p_limit of the best hits, and
--     "total_count" the number of all. Without it (every app so far, which sends p_limit 20 and shows what comes) all of them are sent, as before.
--  2. An item is its name together with its packing, so typing both must find it: the typed text is split at spaces, and an item is also found
--     when each word occurs in its name or in its packing, in any order ("trey egg" finds "Egg", packed in "Trey"). What the whole typed text finds
--     in name, packing or description stays, and stays first.
--  3. The order: the name begins with the typed text, the name contains it, the rest of what the whole text finds; then the items found by their
--     words, first those whose name, a space and packing begin with the typed text (no packing counts as an empty one). Within each group by
--     name and then by id, so that the same question always has the same order. The app's own copy gives the same rows in the same order.
--
-- "%" and "_" in the typed text stay wildcards, as before. The function is dropped and made again because a parameter is added; there is one
-- function of the name, so an older call finds it. Who may call it does not change. A second run changes nothing.

DROP FUNCTION IF EXISTS public.search_items_autocomplete(text, boolean, integer);
CREATE OR REPLACE FUNCTION public.search_items_autocomplete(p_search_query text DEFAULT ''::text, p_active_only boolean DEFAULT true, p_limit integer DEFAULT 50, p_keep_limit boolean DEFAULT false) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'utils', 'pg_temp'
    AS $$
DECLARE
  v_keep_limit boolean := COALESCE(p_keep_limit, false);
  v_words text[];
  v_answer jsonb;
BEGIN
  PERFORM warehouse_security.authorize_rpc('search_items_autocomplete',jsonb_build_object());
  -- WH-752 (migration 314): at most 5,000 rows, whatever is asked for (NULL is no limit in SQL, and LEAST passes over it).
  p_limit := LEAST(p_limit, 5000);
  -- WH-765 (migration 321): the typed words, each as a pattern; none when nothing or only spaces were typed.
  v_words := ARRAY(SELECT '%' || w.word || '%' FROM unnest(string_to_array(p_search_query, ' ')) w(word) WHERE w.word <> '');

  WITH found AS (
    SELECT i.id, i.name, i.packaging, i.description, i.active, i.track_weight,
      CASE
        WHEN i.name ILIKE p_search_query || '%' THEN 1
        WHEN i.name ILIKE '%' || p_search_query || '%' THEN 2
        WHEN p_search_query IS NULL
          OR i.packaging ILIKE '%' || p_search_query || '%'
          OR i.description ILIKE '%' || p_search_query || '%' THEN 3
        WHEN i.name || ' ' || COALESCE(i.packaging, '') ILIKE p_search_query || '%' THEN 4
        ELSE 5
      END AS rank
    FROM public.items i
    WHERE (p_active_only = false OR i.active = true)
      AND (
        p_search_query IS NULL
        OR p_search_query = ''
        OR i.name ILIKE '%' || p_search_query || '%'
        OR i.packaging ILIKE '%' || p_search_query || '%'
        OR i.description ILIKE '%' || p_search_query || '%'
        -- No typed word that is neither in the name nor in the packing.
        OR (cardinality(v_words) > 0 AND NOT EXISTS (
          SELECT 1 FROM unnest(v_words) w(word)
          WHERE (i.name ILIKE w.word OR COALESCE(i.packaging, '') ILIKE w.word) IS NOT TRUE))
      )
  ), placed AS (
    SELECT f.*, row_number() OVER (ORDER BY f.rank, f.name, f.id) AS place
    FROM found f
  )
  SELECT jsonb_build_object(
    'items', COALESCE(
      jsonb_agg(
        jsonb_build_object(
          'id', p.id,
          'name', p.name,
          'packaging', p.packaging,
          'description', p.description,
          'active', p.active,
          'track_weight', p.track_weight
        )
        ORDER BY p.place
      ) FILTER (WHERE NOT v_keep_limit OR p.place <= p_limit),
      '[]'::jsonb
    ),
    'total_count', count(*)::integer
  )
  INTO v_answer
  FROM placed p;
  RETURN v_answer;
END;
$$;
ALTER FUNCTION public.search_items_autocomplete(text, boolean, integer, boolean) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION public.search_items_autocomplete(text, boolean, integer, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.search_items_autocomplete(text, boolean, integer, boolean) TO authenticated, service_role;
COMMENT ON FUNCTION public.search_items_autocomplete(text, boolean, integer, boolean) IS
  'Items whose name, packing or description holds the typed text, or whose name and packing hold every typed word. WH-765 (migration 321): with p_keep_limit true, items holds at most p_limit of the best hits and total_count the number of all; without it every hit is sent.';

NOTIFY pgrst, 'reload schema';
