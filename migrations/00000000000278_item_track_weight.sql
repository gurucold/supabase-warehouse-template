-- WH-605 (migration: item track weight): per-unit / non-weight items (items.track_weight).
--
--  1. Schema: public.items.track_weight boolean NOT NULL DEFAULT true.
--  2. Standard rates: warehouse_security.give_standard_rate returns 0 and inserts nothing when
--     track_weight = false; public.set_standard_rate excludes track_weight = false in both
--     dry-run count and application loop.
--  3. Catalog RPCs: 6-arg public.create_item (p_track_weight DEFAULT true) and 6-arg
--     public.update_item (p_track_weight DEFAULT NULL), dropping old 5-arg overloads first.
--  4. Read RPCs: search_items_autocomplete, get_items, get_item, get_grn_item_rates,
--     get_grn_details (item_details.track_weight), get_item_storage_prices (item_track_weight).
--
-- Single-session safe: pg_temp.patch_function is dropped before NOTIFY pgrst, 'reload schema'.

-- ===== 1. Schema =====
ALTER TABLE public.items
  ADD COLUMN track_weight boolean NOT NULL DEFAULT true;

COMMENT ON COLUMN public.items.track_weight IS
  'WH-605: true when GRNs record weight each (kg) and rates use kg bands; false for flat per-packaging-unit items (e.g. Egg · Tray).';

-- ===== 2. pg_temp.patch_function helper =====
DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF array_length(p_old, 1) IS DISTINCT FROM array_length(p_new, 1) THEN
    RAISE EXCEPTION '%: the marker list and the replacement list differ in length', p_function;
  END IF;
  FOR i IN 1 .. array_length(p_old, 1) LOOP
    IF position(p_old[i] IN p_new[i]) > 0 THEN
      RAISE EXCEPTION '%: the replacement of marker % contains the marker', p_function, i;
    END IF;
    v_count := (length(v_def) - length(replace(v_def, p_old[i], ''))) / length(p_old[i]);
    IF v_count <> 1 THEN
      RAISE EXCEPTION '%: expected marker % once, found % times', p_function, i, v_count;
    END IF;
    v_def := replace(v_def, p_old[i], p_new[i]);
  END LOOP;
  EXECUTE v_def;
END $$;

-- ===== 3. warehouse_security.give_standard_rate =====
CREATE OR REPLACE FUNCTION warehouse_security.give_standard_rate(p_item_id uuid, p_from date) RETURNS integer
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'public'
    AS $$
DECLARE v_profile uuid; v_added integer;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtextextended('item_rates:' || p_item_id || ':default:monthly', 0));
  IF NOT EXISTS (SELECT 1 FROM public.items WHERE id = p_item_id AND track_weight = true) THEN
    RETURN 0;
  END IF;
  IF EXISTS (SELECT 1 FROM public.item_storage_prices r WHERE r.item_id = p_item_id AND r.customer_id IS NULL) THEN
    RETURN 0;
  END IF;
  SELECT up.id INTO v_profile FROM public.user_profiles up WHERE up.auth_user_id = auth.uid() AND up.active;
  INSERT INTO public.item_storage_prices (
    item_id, customer_id, price_type, unit_price, weight_min, weight_max, labour_rate, tax_percent,
    effective_from, effective_to, created_by, unit_price_one_time, unit_price_monthly)
  SELECT p_item_id, NULL, 'monthly', t.unit_price, t.weight_min, t.weight_max, t.labour_rate, t.tax_percent,
         p_from, NULL, v_profile, 0, t.unit_price
    FROM public.standard_rate_tiers t ORDER BY t.weight_min;
  GET DIAGNOSTICS v_added = ROW_COUNT;
  RETURN v_added;
END $$;

ALTER FUNCTION warehouse_security.give_standard_rate(p_item_id uuid, p_from date) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_security.give_standard_rate(p_item_id uuid, p_from date) FROM PUBLIC;

-- ===== 4. public.set_standard_rate (4-arg signature with p_request_key) =====
SELECT pg_temp.patch_function('public.set_standard_rate(jsonb, timestamp with time zone, boolean, text)'::regprocedure, ARRAY[
$m$  IF p_dry_run THEN
    SELECT count(*) INTO v_priced FROM public.items i
     WHERE i.active
       AND NOT EXISTS (SELECT 1 FROM public.item_storage_prices r WHERE r.item_id = i.id AND r.customer_id IS NULL)$m$,
$m$      FROM public.items i
     WHERE i.active
       AND NOT EXISTS (SELECT 1 FROM public.item_storage_prices r WHERE r.item_id = i.id AND r.customer_id IS NULL)
     ORDER BY i.id LOOP$m$
], ARRAY[
$m$  IF p_dry_run THEN
    SELECT count(*) INTO v_priced FROM public.items i
     WHERE i.active
       AND i.track_weight
       AND NOT EXISTS (SELECT 1 FROM public.item_storage_prices r WHERE r.item_id = i.id AND r.customer_id IS NULL)$m$,
$m$      FROM public.items i
     WHERE i.active
       AND i.track_weight
       AND NOT EXISTS (SELECT 1 FROM public.item_storage_prices r WHERE r.item_id = i.id AND r.customer_id IS NULL)
     ORDER BY i.id LOOP$m$
]);

-- ===== 5. public.create_item =====
DROP FUNCTION public.create_item(character varying, character varying, character varying, boolean, uuid);

CREATE FUNCTION public.create_item(
    p_name character varying,
    p_packaging character varying DEFAULT NULL::character varying,
    p_description character varying DEFAULT NULL::character varying,
    p_active boolean DEFAULT true,
    p_rate_from_item uuid DEFAULT NULL::uuid,
    p_track_weight boolean DEFAULT true
) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'utils', 'pg_temp'
    AS $$
DECLARE
    v_new_id uuid;
    v_result jsonb;
    v_source text := 'none';
    v_today date := warehouse_security.business_date(now());
    v_name text := TRIM(p_name);
    v_packaging text := NULLIF(warehouse_security.clean_packaging(p_packaging), '');
    v_description text := NULLIF(TRIM(p_description), '');
    v_constraint text;
    v_staff boolean := false;
    v_track_weight boolean := COALESCE(p_track_weight, true);
    v_source_track_weight boolean;
BEGIN
  PERFORM warehouse_security.authorize_rpc('create_item',jsonb_build_object());
    -- Security check. Staff may add an item with a name and a packaging word only (migration 145, WH-42): authorize_rpc lets staff in
    -- (customers are refused there), and the role decides here, on the server, never the app.
    IF warehouse_security.active_role() = 'staff' THEN
        v_staff := true;
        IF p_rate_from_item IS NOT NULL OR p_active IS NOT DISTINCT FROM false THEN
            RETURN jsonb_build_object(
                'success', false,
                'error_code', 'PERMISSION_DENIED',
                'error', 'Access denied: staff add an active item without a rate',
                'message', 'Access denied: staff add an active item without a rate'
            );
        END IF;
    ELSIF NOT is_admin_or_supervisor() THEN
        RETURN jsonb_build_object(
            'success', false,
            'error_code', 'PERMISSION_DENIED',
            'error', 'Access denied: Admin or supervisor role required',
            'message', 'Access denied: Admin or supervisor role required'
        );
    END IF;

    -- Validate name
    IF v_name IS NULL OR v_name = '' THEN
        RETURN jsonb_build_object(
            'success', false,
            'error_code', 'INVALID_INPUT',
            'error', 'Item name is required',
            'message', 'Item name is required'
        );
    END IF;
    -- The packaging word is required (migration 144).
    IF v_packaging IS NULL THEN
        RETURN jsonb_build_object(
            'success', false,
            'error_code', 'INVALID_INPUT',
            'error', 'Packaging is required',
            'message', 'Packaging is required'
        );
    END IF;
    IF length(v_name) > 80 OR length(v_packaging) > 40 OR length(v_description) > 40 THEN
        RETURN jsonb_build_object(
            'success', false,
            'error_code', 'INVALID_INPUT',
            'error', 'Name is at most 80 characters, packaging and description at most 40',
            'message', 'Name is at most 80 characters, packaging and description at most 40'
        );
    END IF;

    -- Check for a duplicate: the same name and the same packaging word (any item, active or not; upper and lower case are the same,
    -- and a blank word is Bag).
    PERFORM pg_advisory_xact_lock(hashtextextended('item_name:' || LOWER(v_name) || '|' || warehouse_security.packaging_key(v_packaging), 0));
    IF EXISTS (SELECT 1 FROM items
               WHERE LOWER(TRIM(name)) = LOWER(v_name)
                 AND warehouse_security.packaging_key(packaging) = warehouse_security.packaging_key(v_packaging)) THEN
        RETURN jsonb_build_object(
            'success', false,
            'error_code', 'DUPLICATE_NAME',
            'error', 'An item with this name and packaging already exists',
            'message', 'An item with this name and packaging already exists'
        );
    END IF;

    -- WH-605: refuse mismatched rate copy before inserting the item.
    IF NOT v_staff AND p_rate_from_item IS NOT NULL THEN
        SELECT i.track_weight INTO v_source_track_weight
        FROM public.items i
        WHERE i.id = p_rate_from_item;
        IF FOUND AND v_source_track_weight IS DISTINCT FROM v_track_weight THEN
            RETURN jsonb_build_object(
                'success', false,
                'error_code', 'INVALID_INPUT',
                'error', 'Cannot copy rates between weight-tracked and per-unit items',
                'message', 'Cannot copy rates between weight-tracked and per-unit items'
            );
        END IF;
    END IF;

    -- Insert new item. Two saves of the same name and word at once: the unique key answers the second one.
    BEGIN
        INSERT INTO items (name, packaging, description, active, track_weight)
        VALUES (v_name, v_packaging, v_description, COALESCE(p_active, true), v_track_weight)
        RETURNING id INTO v_new_id;
    EXCEPTION WHEN unique_violation THEN
        GET STACKED DIAGNOSTICS v_constraint = CONSTRAINT_NAME;
        IF v_constraint IS DISTINCT FROM 'items_name_packaging_key' THEN RAISE; END IF;
        RETURN jsonb_build_object(
            'success', false,
            'error_code', 'DUPLICATE_NAME',
            'error', 'An item with this name and packaging already exists',
            'message', 'An item with this name and packaging already exists'
        );
    END;

    -- The item's rate (migration 85): a copy of another item's default rows in force today, else
    -- the standard tiers from today, else none. A save of the standard rate in progress is waited
    -- for (it holds the same lock exclusively), so the tiers read below are the committed ones.
    -- Staff never give an item a rate (migration 145): it has no rate rows until a manager sets one, and nothing falls back to the standard rate.
    IF NOT v_staff THEN
      PERFORM pg_advisory_xact_lock_shared(hashtextextended('standard_rate', 0));
    END IF;
    IF v_staff THEN
        NULL;
    ELSIF p_rate_from_item IS NOT NULL
       AND warehouse_security.copy_default_rates(p_rate_from_item, v_new_id, v_today) > 0 THEN
        v_source := 'copied';
    ELSIF v_track_weight
       AND warehouse_security.give_standard_rate(v_new_id, v_today) > 0 THEN
        v_source := 'standard';
    END IF;

    -- Return created item
    SELECT jsonb_build_object(
        'id', id,
        'name', name,
        'packaging', packaging,
        'description', description,
        'active', active,
        'track_weight', track_weight,
        'rate_source', v_source
    ) INTO v_result
    FROM items
    WHERE id = v_new_id;

    RETURN jsonb_build_object(
        'success', true,
        'message', 'Item created successfully',
        'data', v_result
    );
END;
$$;

ALTER FUNCTION public.create_item(p_name character varying, p_packaging character varying, p_description character varying, p_active boolean, p_rate_from_item uuid, p_track_weight boolean) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION public.create_item(p_name character varying, p_packaging character varying, p_description character varying, p_active boolean, p_rate_from_item uuid, p_track_weight boolean) FROM PUBLIC, anon, authenticated;
GRANT ALL ON FUNCTION public.create_item(p_name character varying, p_packaging character varying, p_description character varying, p_active boolean, p_rate_from_item uuid, p_track_weight boolean) TO service_role;
GRANT ALL ON FUNCTION public.create_item(p_name character varying, p_packaging character varying, p_description character varying, p_active boolean, p_rate_from_item uuid, p_track_weight boolean) TO authenticated;

-- ===== 6. public.update_item =====
DROP FUNCTION public.update_item(uuid, character varying, character varying, character varying, boolean);

CREATE FUNCTION public.update_item(
    p_item_id uuid,
    p_name character varying,
    p_packaging character varying DEFAULT NULL::character varying,
    p_description character varying DEFAULT NULL::character varying,
    p_active boolean DEFAULT NULL::boolean,
    p_track_weight boolean DEFAULT NULL::boolean
) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'utils', 'pg_temp'
    AS $$
DECLARE
    v_result jsonb;
    v_was_active boolean;
    v_current_name text;
    v_current_packaging text;
    v_current_description text;
    v_current_track_weight boolean;
    v_found boolean;
    v_new_active boolean;
    v_new_track_weight boolean;
    v_name text := TRIM(p_name);
    v_packaging text := NULLIF(warehouse_security.clean_packaging(p_packaging), '');
    v_description text := NULLIF(TRIM(p_description), '');
    v_constraint text;
    v_added integer := 0;
BEGIN
  PERFORM warehouse_security.authorize_rpc('update_item',jsonb_build_object());
    -- Security check
    IF NOT is_admin_or_supervisor() THEN
        RETURN jsonb_build_object(
            'success', false,
            'error_code', 'PERMISSION_DENIED',
            'error', 'Access denied: Admin or supervisor role required',
            'message', 'Access denied: Admin or supervisor role required'
        );
    END IF;

    -- Check if item exists (and hold its row, so a delete in between cannot slip past)
    SELECT true, active, name, packaging, description, track_weight
      INTO v_found, v_was_active, v_current_name, v_current_packaging, v_current_description, v_current_track_weight
      FROM items WHERE id = p_item_id FOR NO KEY UPDATE;
    IF v_found IS NOT TRUE THEN
        RETURN jsonb_build_object(
            'success', false,
            'error_code', 'NOT_FOUND',
            'error', 'Item not found',
            'message', 'Item not found'
        );
    END IF;

    -- Not sent (NULL) = keep the current value.
    v_new_active := COALESCE(p_active, v_was_active);
    v_new_track_weight := COALESCE(p_track_weight, v_current_track_weight);

    -- Validate name
    IF v_name IS NULL OR v_name = '' THEN
        RETURN jsonb_build_object(
            'success', false,
            'error_code', 'INVALID_INPUT',
            'error', 'Item name is required',
            'message', 'Item name is required'
        );
    END IF;
    -- The packaging word is required (migration 144), except for a call that changes only the active flag: an item saved before this
    -- migration with no word can still be switched off and on, and its word is asked for the next time it is edited.
    IF v_packaging IS NULL
       AND NOT (v_name IS NOT DISTINCT FROM TRIM(v_current_name)
                AND NULLIF(warehouse_security.clean_packaging(v_current_packaging), '') IS NULL
                AND v_description IS NOT DISTINCT FROM NULLIF(TRIM(v_current_description), '')
                AND v_new_track_weight IS NOT DISTINCT FROM v_current_track_weight) THEN
        RETURN jsonb_build_object(
            'success', false,
            'error_code', 'INVALID_INPUT',
            'error', 'Packaging is required',
            'message', 'Packaging is required'
        );
    END IF;
    IF length(v_name) > 80 OR length(v_packaging) > 40 OR length(v_description) > 40 THEN
        RETURN jsonb_build_object(
            'success', false,
            'error_code', 'INVALID_INPUT',
            'error', 'Name is at most 80 characters, packaging and description at most 40',
            'message', 'Name is at most 80 characters, packaging and description at most 40'
        );
    END IF;

    -- Check for a duplicate (excluding self; any item, active or not; upper and lower case are the same, a blank word is Bag).
    -- A name and word left as stored are not checked, so older items that differ only in case stay editable.
    IF v_name IS DISTINCT FROM TRIM(v_current_name)
       OR warehouse_security.packaging_key(v_packaging) IS DISTINCT FROM warehouse_security.packaging_key(v_current_packaging) THEN
      PERFORM pg_advisory_xact_lock(hashtextextended('item_name:' || LOWER(v_name) || '|' || warehouse_security.packaging_key(v_packaging), 0));
      IF EXISTS (SELECT 1 FROM items
                 WHERE LOWER(TRIM(name)) = LOWER(v_name)
                   AND warehouse_security.packaging_key(packaging) = warehouse_security.packaging_key(v_packaging)
                   AND id != p_item_id) THEN
        RETURN jsonb_build_object(
            'success', false,
            'error_code', 'DUPLICATE_NAME',
            'error', 'An item with this name and packaging already exists',
            'message', 'An item with this name and packaging already exists'
        );
      END IF;
    END IF;

    -- Update item
    BEGIN
        UPDATE items
        SET name = v_name,
            packaging = v_packaging,
            description = v_description,
            active = v_new_active,
            track_weight = v_new_track_weight
        WHERE id = p_item_id;
    EXCEPTION WHEN unique_violation THEN
        GET STACKED DIAGNOSTICS v_constraint = CONSTRAINT_NAME;
        IF v_constraint IS DISTINCT FROM 'items_name_packaging_key' THEN RAISE; END IF;
        RETURN jsonb_build_object(
            'success', false,
            'error_code', 'DUPLICATE_NAME',
            'error', 'An item with this name and packaging already exists',
            'message', 'An item with this name and packaging already exists'
        );
    END;

    -- An item that turns active and has no default rate gets the standard tiers from today (migration 85).
    IF COALESCE(v_was_active, false) = false AND v_new_active IS TRUE THEN
        PERFORM pg_advisory_xact_lock_shared(hashtextextended('standard_rate', 0));
        v_added := warehouse_security.give_standard_rate(p_item_id, warehouse_security.business_date(now()));
    END IF;

    -- Return updated item
    SELECT jsonb_build_object(
        'id', id,
        'name', name,
        'packaging', packaging,
        'description', description,
        'active', active,
        'track_weight', track_weight
    ) INTO v_result
    FROM items
    WHERE id = p_item_id;

    RETURN jsonb_build_object(
        'success', true,
        'message', 'Item updated successfully',
        'data', CASE WHEN v_added > 0 THEN v_result || jsonb_build_object('rate_source', 'standard') ELSE v_result END
    );
END;
$$;

ALTER FUNCTION public.update_item(p_item_id uuid, p_name character varying, p_packaging character varying, p_description character varying, p_active boolean, p_track_weight boolean) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION public.update_item(p_item_id uuid, p_name character varying, p_packaging character varying, p_description character varying, p_active boolean, p_track_weight boolean) FROM PUBLIC, anon, authenticated;
GRANT ALL ON FUNCTION public.update_item(p_item_id uuid, p_name character varying, p_packaging character varying, p_description character varying, p_active boolean, p_track_weight boolean) TO service_role;
GRANT ALL ON FUNCTION public.update_item(p_item_id uuid, p_name character varying, p_packaging character varying, p_description character varying, p_active boolean, p_track_weight boolean) TO authenticated;

-- ===== 7. Read RPCs =====
CREATE OR REPLACE FUNCTION public.search_items_autocomplete(p_search_query text DEFAULT ''::text, p_active_only boolean DEFAULT true, p_limit integer DEFAULT 50) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'utils', 'pg_temp'
    AS $$
BEGIN
  PERFORM warehouse_security.authorize_rpc('search_items_autocomplete',jsonb_build_object());
    RETURN (
        SELECT jsonb_build_object(
            'items', COALESCE(
                jsonb_agg(
                    jsonb_build_object(
                        'id', id,
                        'name', name,
                        'packaging', packaging,
                        'description', description,
                        'active', active,
                        'track_weight', track_weight
                    )
                    ORDER BY
                        CASE
                            WHEN name ILIKE p_search_query || '%' THEN 1
                            WHEN name ILIKE '%' || p_search_query || '%' THEN 2
                            ELSE 3
                        END,
                        name ASC
                ),
                '[]'::jsonb
            ),
            'total_count', COUNT(*)::INTEGER
        )
        FROM items
        WHERE (p_active_only = false OR active = true)
          AND (
              p_search_query IS NULL
              OR p_search_query = ''
              OR name ILIKE '%' || p_search_query || '%'
              OR packaging ILIKE '%' || p_search_query || '%'
              OR description ILIKE '%' || p_search_query || '%'
          )
        LIMIT p_limit
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_items(p_search_query text DEFAULT NULL::text, p_active_only boolean DEFAULT true, p_limit integer DEFAULT 50, p_offset integer DEFAULT 0) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'utils', 'pg_temp'
    AS $$
DECLARE
    v_result jsonb;
    v_total_count integer;
BEGIN
  PERFORM warehouse_security.authorize_rpc('get_items',jsonb_build_object());
    -- Get total count
    SELECT COUNT(*) INTO v_total_count
    FROM items
    WHERE (p_active_only = false OR active = true)
      AND (p_search_query IS NULL OR
           name ILIKE '%' || p_search_query || '%' OR
           description ILIKE '%' || p_search_query || '%' OR
           packaging ILIKE '%' || p_search_query || '%');

    -- Get items
    SELECT jsonb_agg(
        jsonb_build_object(
            'id', id,
            'name', name,
            'packaging', packaging,
            'description', description,
            'active', active,
            'track_weight', track_weight
        ) ORDER BY name
    ) INTO v_result
    FROM (
        SELECT id, name, packaging, description, active, track_weight
        FROM items
        WHERE (p_active_only = false OR active = true)
          AND (p_search_query IS NULL OR
               name ILIKE '%' || p_search_query || '%' OR
               description ILIKE '%' || p_search_query || '%' OR
               packaging ILIKE '%' || p_search_query || '%')
        ORDER BY name
        LIMIT p_limit OFFSET p_offset
    ) sub;

    RETURN jsonb_build_object(
        'success', true,
        'data', jsonb_build_object(
            'items', COALESCE(v_result, '[]'::jsonb),
            'total_count', v_total_count,
            'limit', p_limit,
            'offset', p_offset
        )
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_item(p_item_id uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'utils', 'pg_temp'
    AS $$
DECLARE
    v_result jsonb;
BEGIN
  PERFORM warehouse_security.authorize_rpc('get_item',jsonb_build_object());
    SELECT jsonb_build_object(
        'id', id,
        'name', name,
        'packaging', packaging,
        'description', description,
        'active', active,
        'track_weight', track_weight
    ) INTO v_result
    FROM items
    WHERE id = p_item_id;

    IF v_result IS NULL THEN
        RETURN jsonb_build_object(
            'success', false,
            'message', 'Item not found'
        );
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'data', v_result
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_grn_item_rates(p_grn_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'extensions', 'utils', 'pg_temp'
AS $function$
DECLARE
  v_grn_date date; v_pricing_mode text; v_invoiced boolean; v_gr_id uuid;
  v_price_type text;
  v_lot record; v_rates jsonb := '[]'::jsonb;
  v_customer_view boolean;
BEGIN
  PERFORM warehouse_security.authorize_rpc('get_grn_item_rates', jsonb_build_object('p_grn_id', p_grn_id));
  -- Migration 89: a customer account sees every rate as its own (no source, no band edges).
  -- A caller with no app role (service role, database owner) is answered as staff.
  v_customer_view := COALESCE(warehouse_security.active_role() NOT IN ('admin','supervisor','staff'), false);

  SELECT g.id, warehouse_security.business_date(g.date), g.pricing_mode, COALESCE(g.invoiced, false)
    INTO v_gr_id, v_grn_date, v_pricing_mode, v_invoiced
    FROM public.goodsreceived g
   WHERE g.id = p_grn_id AND g.deleted_at IS NULL;
  IF v_gr_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'GRN not found', 'error_code', 'GRN_NOT_FOUND', 'data', NULL);
  END IF;
  v_price_type := CASE WHEN upper(COALESCE(v_pricing_mode, '')) = 'ONE_TIME' THEN 'one_time' ELSE 'monthly' END;

  FOR v_lot IN
    SELECT grt.id,
           jsonb_build_object(
             'grn_item_id', grt.id,
             'item_id', grt.item_id,
             'item_name', grt.item_name,
             'weight', grt.weight,
             'track_weight', COALESCE(i.track_weight, true)
           ) AS row_base
      FROM public.goodsreceived_trl grt
      LEFT JOIN public.items i ON i.id = grt.item_id
     WHERE grt.gr_id = p_grn_id
     ORDER BY grt.id
  LOOP
    -- WH-348: the rule for one lot lives in warehouse_security.grn_lot_rate (also the phone copy's item_rate).
    v_rates := v_rates || jsonb_build_array(
      v_lot.row_base
      || warehouse_security.grn_lot_rate(v_lot.id, v_customer_view));
  END LOOP;

  RETURN jsonb_build_object('success', true, 'data', jsonb_build_object(
    'gr_id', p_grn_id, 'grn_date', v_grn_date, 'price_type', v_price_type, 'invoiced', v_invoiced, 'rates', v_rates));
END;
$function$;

SELECT pg_temp.patch_function('public.get_grn_details(uuid)'::regprocedure, ARRAY[
$m$                                    'item_details', CASE
                                        WHEN i.id IS NOT NULL THEN jsonb_build_object(
                                            'id', i.id,
                                            'name', i.name,
                                            'packaging', i.packaging,
                                            'description', i.description,
                                            'active', i.active
                                        )
                                        ELSE null
                                    END$m$
], ARRAY[
$m$                                    'item_details', CASE
                                        WHEN i.id IS NOT NULL THEN jsonb_build_object(
                                            'id', i.id,
                                            'name', i.name,
                                            'packaging', i.packaging,
                                            'description', i.description,
                                            'active', i.active,
                                            'track_weight', i.track_weight
                                        )
                                        ELSE null
                                    END$m$
]);

SELECT pg_temp.patch_function('public.get_item_storage_prices(jsonb, text, text, integer, integer)'::regprocedure, ARRAY[
$m$                 ''item_name'', i.name,
                 ''item_packaging'', COALESCE(i.packaging, ''''),
                 ''customer_id'', isp.customer_id,$m$
], ARRAY[
$m$                 ''item_name'', i.name,
                 ''item_packaging'', COALESCE(i.packaging, ''''),
                 ''item_track_weight'', COALESCE(i.track_weight, true),
                 ''customer_id'', isp.customer_id,$m$
]);

-- ===== 8. Cleanup & schema reload =====
DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);
NOTIFY pgrst, 'reload schema';
