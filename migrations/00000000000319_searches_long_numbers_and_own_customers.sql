-- Migration 319 (topic "searches_long_numbers_and_own_customers", WH-765): faults S24, L25 and L45 of the backend review. (L21, the limit of the
-- item search, is not here: three lists of the app would end without a word.)
--
--  1. S24: the search on the order screen made a whole number of the digits typed before it looked at marks and GRN numbers, so ten digits
--     (a phone number used as a mark) ended with "integer out of range" and the screen was empty. The number stays a numeric now, which has room
--     for any length. A range with a number that no weight can have (above 2,147,483,647) also looks in item names, marks and GRN numbers, as one
--     long number does; any other range looks at weights only, as before.
--  2. L25: the row rule by which a customer account sees its own customers asked warehouse_security.owns_customer once for each customer of the
--     facility. It compares with the account's own list now, worked out once for each question (warehouse_security.own_customer_ids, the same
--     conditions). Who sees which customer does not change: administrators and supervisors see every customer by the rule starter_staff, staff by
--     starter_grn_staff_read, and both rules are untouched.
--  3. L45: search_customers reads the customers the caller may see once, not inside the WHERE, as migration 286 did for its two sisters.
--
-- Patched by text with a marker count; a function that already carries this change (its 'WH-765' comment) is left alone, so a second run
-- changes nothing. No signature or grant of an existing function changes. The helper is dropped at the end.

DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-765' IN v_def) > 0 THEN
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

-- ===== 1. a number of any length on the order screen =====
SELECT pg_temp.patch_function('public.search_customer_items_for_order(text, uuid, text, integer, integer, integer, uuid, numeric, numeric)'::regprocedure, ARRAY[
$m$    v_weight_min_final INTEGER;
    v_weight_max_final INTEGER;
$m$,
$m$        v_weight_min_final := COALESCE(p_weight_min, 0)::INTEGER;
        v_weight_max_final := COALESCE(p_weight_max, 999999)::INTEGER;
$m$,
$m$        v_weight_min_final := round(split_part(p_search_query, '-', 1)::numeric)::INTEGER;
        v_weight_max_final := round(split_part(p_search_query, '-', 2)::numeric)::INTEGER;
$m$,
$m$        v_weight_min_final := round(COALESCE(p_weight_min, p_search_query::numeric))::INTEGER;
$m$,
$m$= 'all'
                    OR (v_search_type_final = 'weight_exact' AND ($m$,
$m$= 'all'
                OR (v_search_type_final = 'weight_exact' AND ($m$
], ARRAY[
$m$    -- WH-765 (migration 319): numeric, because the digits typed can be a mark or a GRN number longer than a whole number has room for. 100 digits
    -- are enough to see that it is no weight.
    v_weight_min_final numeric;
    v_weight_max_final numeric;
$m$,
$m$        v_weight_min_final := round(COALESCE(p_weight_min, 0));
        v_weight_max_final := round(COALESCE(p_weight_max, 999999));
$m$,
$m$        v_weight_min_final := round(left(split_part(p_search_query, '-', 1), 100)::numeric);
        v_weight_max_final := round(left(split_part(p_search_query, '-', 2), 100)::numeric);
        v_digits_are_text_too := GREATEST(v_weight_min_final, v_weight_max_final) > 2147483647;
$m$,
$m$        v_weight_min_final := round(COALESCE(p_weight_min, left(p_search_query, 100)::numeric));
$m$,
$m$= 'all'
                    OR (v_search_type_final = 'weight_range' AND v_digits_are_text_too AND (
                        grt.item_name ILIKE '%' || p_search_query || '%'
                        OR grt.package_mark ILIKE '%' || p_search_query || '%'
                        OR gr.gr_no ILIKE '%' || p_search_query || '%'
                    ))
                    OR (v_search_type_final = 'weight_exact' AND ($m$,
$m$= 'all'
                OR (v_search_type_final = 'weight_range' AND v_digits_are_text_too AND (
                    grt.item_name ILIKE '%' || p_search_query || '%'
                    OR grt.package_mark ILIKE '%' || p_search_query || '%'
                    OR gr.gr_no ILIKE '%' || p_search_query || '%'
                ))
                OR (v_search_type_final = 'weight_exact' AND ($m$
]);

-- ===== 2. a customer account's own customers =====
CREATE OR REPLACE FUNCTION warehouse_security.own_customer_ids() RETURNS uuid[]
 LANGUAGE sql STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
  SELECT CASE WHEN warehouse_security.active_role() IS NULL THEN ARRAY[]::uuid[] ELSE ARRAY(
    SELECT a.customer_id FROM public.users_customers_new a JOIN public.user_profiles p ON p.id = a.user_profile_id
      JOIN public.customers c ON c.id = a.customer_id AND c.deleted_at IS NULL
    WHERE a.active AND p.active AND p.auth_user_id = auth.uid()) END
$$;
ALTER FUNCTION warehouse_security.own_customer_ids() OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_security.own_customer_ids() FROM PUBLIC, anon, service_role;
-- The row rule runs as the caller.
GRANT EXECUTE ON FUNCTION warehouse_security.own_customer_ids() TO authenticated;
COMMENT ON FUNCTION warehouse_security.own_customer_ids() IS
  'WH-765 (migration 319): the customers, not deleted, that the caller is assigned to: those for which owns_customer is true by an assignment. Empty without an approved, active profile and a live session. For the row rule starter_customer on customers, once for each question.';

ALTER POLICY starter_customer ON public.customers
  USING (id = ANY ((SELECT warehouse_security.own_customer_ids())::uuid[]));

-- ===== 3. the customers a caller may see, once for each search =====
SELECT pg_temp.patch_function('public.search_customers(text, integer, boolean)'::regprocedure, ARRAY[
$m$    v_dkey text;
$m$,
$m$    v_dkey := utils.mobile_key(v_digits);
$m$,
$m$ AND c.id = ANY(user_accessible_customers()) END)$m$
], ARRAY[
$m$    v_dkey text;
    v_accessible uuid[];
$m$,
$m$    v_dkey := utils.mobile_key(v_digits);
    -- WH-765 (migration 319): the customers this account may see, read once, only when they limit the answer (the CASE's ELSE below).
    IF v_inactive IS NOT TRUE THEN
        v_accessible := user_accessible_customers();
    END IF;
$m$,
$m$ AND c.id = ANY(v_accessible) END)$m$
]);

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
