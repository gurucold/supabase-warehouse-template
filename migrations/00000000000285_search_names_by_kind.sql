-- Migration 285: search_grn_names can give customers only (topic "search_names_by_kind", WH-671: the Invoices search).
--
-- public.search_grn_names (migration 283) gets a last parameter, p_kind. NULL, the default: customer and item names, as before, so a
-- call without it answers as it did. 'customer': only customer names are read, so names, tiers, the 5-name limit and, in correct mode,
-- "a typed word that is in no name" are all judged against customer names alone; an item is never compared or returned. Any other value
-- is refused with 22023. Who may call and which customers each account gets do not change (authorize_rpc is not touched), and nothing
-- is read before the guard and the search limits.
--
-- The body is patched, not restated. The old signature is dropped: two overloads with defaults would make the older app's call
-- ambiguous. A second run finds no old signature and changes nothing.

DO $patch$
DECLARE
  v_function regprocedure := to_regprocedure('public.search_grn_names(text,text,integer,uuid[],uuid[])');
  v_def text;
  v_old text[] := ARRAY[
    $m$p_exclude_item_ids uuid[] DEFAULT NULL::uuid[])$m$,
    $m$    v_none := CASE v_mode WHEN 'correct'$m$,
    $m$         WHERE i.active IS TRUE$m$
  ];
  v_new text[] := ARRAY[
    $m$p_exclude_item_ids uuid[] DEFAULT NULL::uuid[], p_kind text DEFAULT NULL::text)$m$,
    $m$    IF p_kind <> 'customer' THEN
        RAISE EXCEPTION 'Unknown search kind' USING ERRCODE = '22023';
    END IF;
    v_none := CASE v_mode WHEN 'correct'$m$,
    $m$         WHERE p_kind IS NULL AND i.active IS TRUE$m$
  ];
  v_count integer;
  i integer;
BEGIN
  IF v_function IS NULL THEN RETURN; END IF;
  v_def := pg_get_functiondef(v_function);
  FOR i IN 1 .. array_length(v_old, 1) LOOP
    v_count := (length(v_def) - length(replace(v_def, v_old[i], ''))) / length(v_old[i]);
    IF v_count <> 1 THEN
      RAISE EXCEPTION 'search_grn_names: expected marker % once, found % times', i, v_count;
    END IF;
    v_def := replace(v_def, v_old[i], v_new[i]);
  END LOOP;
  DROP FUNCTION public.search_grn_names(text, text, integer, uuid[], uuid[]);
  EXECUTE v_def;
END $patch$;

ALTER FUNCTION public.search_grn_names(text, text, integer, uuid[], uuid[], text) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION public.search_grn_names(text, text, integer, uuid[], uuid[], text) FROM PUBLIC, anon, authenticated;
GRANT ALL ON FUNCTION public.search_grn_names(text, text, integer, uuid[], uuid[], text) TO service_role;
GRANT ALL ON FUNCTION public.search_grn_names(text, text, integer, uuid[], uuid[], text) TO authenticated;

COMMENT ON FUNCTION public.search_grn_names(text, text, integer, uuid[], uuid[], text) IS
  'The GRN and Invoices lists'' close names (correct) and dropdown (suggest), at most 5, only names the caller may see; p_kind ''customer'' gives customers only (WH-652, WH-671). Never the documents.';

NOTIFY pgrst, 'reload schema';
