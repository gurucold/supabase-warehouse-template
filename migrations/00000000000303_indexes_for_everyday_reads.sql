-- Migration 303 (topic "indexes_for_everyday_reads", WH-741): reads that went through a whole table use an index, and indexes nobody needs go.
-- Faults M6, L2, L16, L18, L23, L26 and L46 of the backend review (M16, jit, is one line in docker/docker-compose.yml).
--
--  1. M6: the next number of a GRN or dispatch series (rules "sequence" and "year") is read from the list index on document_number_sort_key: the
--     range of its prefix, highest first. A prefix that ends in a digit cannot be told from the number there and is read as before. The rule
--     "letters" for dispatches gets the index GRNs have had since migration 125. The numbers suggested are the same: deleted and imported
--     documents count, gaps are not filled, numbers of more than 7 digits do not count.
--  2. L2, L46: an id is compared as an id. uuid_or_null answers NULL for a text that is not an id as the server writes it, so such a text finds
--     nothing, as before, and never fails. Also in save_invoice and record_payment, where a repeated send looks for its saved answer.
--  3. L16, L18, L23, L2: indexes for the newest dispatches of orders, the newest GRNs and dispatches, the used sign-in keys of a session, and
--     the held photo of a file.
--  4. L26: the indexes dropped. Each is covered by the one named, or serves no query of the functions, services and app:
--       idx_dispatch_source_order_id         first column of idx_dispatch_source_order_latest, which holds every row too (it has no condition), so it
--                                            serves each lookup by order and the check of the foreign key when an order is deleted
--       idx_dispatch_disp_no_num             only its condition (numbers I1 to I9999999) was still used, by the next number of a series with the prefix
--                                            I; that is read from idx_dispatch_list_no_asc now (1.), and the letters from idx_dispatch_disp_no_series
--       idx_dispatch_trl_source_type         source_type is read only together with disp_id
--       unique_dispatch_grn_item             the same pair is unique in dispatch_trl_gr_trl_id_disp_id_key; idx_dispatch_trl_disp_item_qty serves disp_id
--       idx_order_items_sort_order           read only within one order
--       idx_orders_customer_id               one_cart_per_customer is unique on the same column, for every row (also for the foreign key to customers)
--       idx_user_profiles_auth_uid_role, _rls_check, _rls_composite    auth_user_id is unique (user_profiles_auth_user_id_key)
--     Named in the review and kept: idx_goodsreceived_trl_gr_stock, _gr_totals, _gr_item_weight and _grn (reports and the GRN list read some of
--     them without the table), idx_goodsreceived_gr_id_no, idx_dispatch_trl_disp_item_qty, the three on deleted_at, and
--     idx_sensor_readings_device_time: the sensor alerts read the last readings of each device by recorded_at every 5 minutes with it
--     (SENSOR_ALERTS_SQL in scripts/sensor-alerts.mjs).
--
-- No answer, grant or rule changes. The functions already patched are left alone on a second run.

CREATE OR REPLACE FUNCTION warehouse_security.uuid_or_null(p_text text) RETURNS uuid
    LANGUAGE sql IMMUTABLE PARALLEL SAFE
    SET search_path TO 'pg_catalog'
    AS $$ SELECT CASE WHEN p_text ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN p_text::uuid END $$;
ALTER FUNCTION warehouse_security.uuid_or_null(text) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_security.uuid_or_null(text) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION warehouse_security.uuid_or_null(text) IS
  'WH-741: the id a stored text holds, or NULL when it is not an id as the server writes it. For comparing an id column with JSON through its index.';

-- 1. The highest number of a letter, for dispatches (as idx_goodsreceived_gr_no_series).
CREATE INDEX IF NOT EXISTS idx_dispatch_disp_no_series ON public.dispatch
  (("left"(disp_no::text, 1)) COLLATE "C", ((SUBSTRING(disp_no FROM 2))::integer))
  WHERE disp_no::text ~ '^[A-Z][0-9]{1,7}$';

-- 3. The newest rows, the keys of a session, the photo of a file.
CREATE INDEX IF NOT EXISTS idx_goodsreceived_created_active ON public.goodsreceived (created_at DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_dispatch_created_active ON public.dispatch (created_at DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_dispatch_of_order_created ON public.dispatch (created_at DESC, id) WHERE source_order_id IS NOT NULL AND deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS consumed_refresh_tokens_session ON warehouse_security.consumed_refresh_tokens (session_id);
CREATE INDEX IF NOT EXISTS held_item_photos_path ON public.held_item_photos (path);

-- 4. The indexes that go.
DROP INDEX IF EXISTS public.idx_dispatch_source_order_id;
DROP INDEX IF EXISTS public.idx_dispatch_disp_no_num;
DROP INDEX IF EXISTS public.idx_dispatch_trl_source_type;
ALTER TABLE public.dispatch_trl DROP CONSTRAINT IF EXISTS unique_dispatch_grn_item;
DROP INDEX IF EXISTS public.idx_order_items_sort_order;
DROP INDEX IF EXISTS public.idx_orders_customer_id;
DROP INDEX IF EXISTS public.idx_user_profiles_auth_uid_role;
DROP INDEX IF EXISTS public.idx_user_profiles_rls_check;
DROP INDEX IF EXISTS public.idx_user_profiles_rls_composite;

DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-741' IN v_def) > 0 THEN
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

SELECT pg_temp.patch_function('warehouse_security.document_number_suggestion(text, date, integer)'::regprocedure, ARRAY[
$m$  v_series jsonb;
BEGIN$m$,
$m$  EXECUTE format('SELECT max(CAST(substr(%1$I, $2) AS INTEGER)) FROM public.%2$I WHERE %1$I ~ $1', v_column, v_table)
    INTO v_n USING '^' || v_prefix || '[0-9]{1,7}$', char_length(v_prefix) + 1;
$m$
], ARRAY[
$m$  v_series jsonb;
  v_from text;
BEGIN$m$,
$m$  IF v_prefix ~ '[0-9]$' THEN
    -- The digits of such a prefix cannot be told from the number in the sort key: every number is read.
    EXECUTE format('SELECT max(CAST(substr(%1$I, $2) AS INTEGER)) FROM public.%2$I WHERE %1$I ~ $1', v_column, v_table)
      INTO v_n USING '^' || v_prefix || '[0-9]{1,7}$', char_length(v_prefix) + 1;
  ELSE
    -- WH-741: the highest number is the last sort key of this prefix (document_number_sort_key: three digits, chr(1), prefix, chr(1), the
    -- number in 20 digits), which the list indexes of both tables hold.
    v_from := left(warehouse_security.document_number_sort_key(v_prefix || '0'), char_length(v_prefix) + 5);
    EXECUTE format('SELECT CAST(substr(%1$I, $2) AS INTEGER) FROM public.%2$I
        WHERE warehouse_security.document_number_sort_key(%1$I::text) COLLATE "C" >= $3
          AND warehouse_security.document_number_sort_key(%1$I::text) COLLATE "C" < $4
          AND %1$I ~ $1
        ORDER BY warehouse_security.document_number_sort_key(%1$I::text) COLLATE "C" DESC LIMIT 1', v_column, v_table)
      INTO v_n USING '^' || v_prefix || '[0-9]{1,7}$', char_length(v_prefix) + 1, v_from, left(v_from, -1) || chr(2);
  END IF;
$m$
]);

SELECT pg_temp.patch_function('warehouse_security.staff_may_remove_image_file(text, text)'::regprocedure, ARRAY[
$m$        WHERE g.id::text = substring(p_name from '^(?:headers|items)/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})/[^/]')
$m$,
$m$        WHERE d.id::text = substring(p_name from '^([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})/[^/]')
$m$
], ARRAY[
$m$        -- WH-741: as an id, which the primary key answers; the pattern lets only an id through.
        WHERE g.id = substring(p_name from '^(?:headers|items)/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})/[^/]')::uuid
$m$,
$m$        WHERE d.id = substring(p_name from '^([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})/[^/]')::uuid
$m$
]);

SELECT pg_temp.patch_function('public.get_submission_result(text)'::regprocedure, ARRAY[
$m$            WHEN 'create_dispatch_with_stock_check' THEN EXISTS (
                SELECT 1 FROM dispatch d WHERE d.id::text = k.response->>'dispatch_id' AND d.deleted_at IS NULL)
            WHEN 'update_dispatch_smart' THEN EXISTS (
                SELECT 1 FROM dispatch d WHERE d.id::text = k.response->>'dispatch_id' AND d.deleted_at IS NULL)
            WHEN 'save_grn' THEN EXISTS (
                SELECT 1 FROM goodsreceived g WHERE g.id::text = k.response #>> '{data,grn_id}' AND g.deleted_at IS NULL)
            WHEN 'update_grn' THEN EXISTS (
                SELECT 1 FROM goodsreceived g WHERE g.id::text = k.response #>> '{grn,id}' AND g.deleted_at IS NULL)
            WHEN 'save_invoice' THEN (k.response->>'linked_invoice_id' IS NULL  -- Migration 173: both documents of a two-document save.
                                 OR EXISTS (SELECT 1 FROM invoice l WHERE l.id::text = k.response->>'linked_invoice_id' AND l.deleted_at IS NULL))
                            AND EXISTS (
                SELECT 1 FROM invoice i WHERE i.id::text = k.response->>'invoice_id' AND i.deleted_at IS NULL)
            WHEN 'update_invoice' THEN EXISTS (
                SELECT 1 FROM invoice i WHERE i.id::text = k.response->>'invoice_id' AND i.deleted_at IS NULL)
            WHEN 'replace_item_rates' THEN true
            WHEN 'set_standard_rate' THEN true
            WHEN 'record_payment' THEN EXISTS (SELECT 1 FROM payments p WHERE p.id::text = k.response->>'payment_id')
            WHEN 'update_payment' THEN EXISTS (SELECT 1 FROM payments p WHERE p.id::text = k.response->>'payment_id')
            WHEN 'delete_payment' THEN true
            WHEN 'set_lot_rack_and_mark' THEN EXISTS (SELECT 1 FROM goodsreceived_trl t WHERE t.id::text = k.response #>> '{lot,id}')
            WHEN 'apply_grn_changes' THEN EXISTS (SELECT 1 FROM goodsreceived g WHERE g.id::text = k.response ->> 'grn_id' AND g.deleted_at IS NULL)
$m$
], ARRAY[
$m$            -- WH-741: ids are compared as ids (uuid_or_null), so the primary keys answer.
            WHEN 'create_dispatch_with_stock_check' THEN EXISTS (
                SELECT 1 FROM dispatch d WHERE d.id = warehouse_security.uuid_or_null(k.response->>'dispatch_id') AND d.deleted_at IS NULL)
            WHEN 'update_dispatch_smart' THEN EXISTS (
                SELECT 1 FROM dispatch d WHERE d.id = warehouse_security.uuid_or_null(k.response->>'dispatch_id') AND d.deleted_at IS NULL)
            WHEN 'save_grn' THEN EXISTS (
                SELECT 1 FROM goodsreceived g WHERE g.id = warehouse_security.uuid_or_null(k.response #>> '{data,grn_id}') AND g.deleted_at IS NULL)
            WHEN 'update_grn' THEN EXISTS (
                SELECT 1 FROM goodsreceived g WHERE g.id = warehouse_security.uuid_or_null(k.response #>> '{grn,id}') AND g.deleted_at IS NULL)
            WHEN 'save_invoice' THEN (k.response->>'linked_invoice_id' IS NULL  -- Migration 173: both documents of a two-document save.
                                 OR EXISTS (SELECT 1 FROM invoice l WHERE l.id = warehouse_security.uuid_or_null(k.response->>'linked_invoice_id') AND l.deleted_at IS NULL))
                            AND EXISTS (
                SELECT 1 FROM invoice i WHERE i.id = warehouse_security.uuid_or_null(k.response->>'invoice_id') AND i.deleted_at IS NULL)
            WHEN 'update_invoice' THEN EXISTS (
                SELECT 1 FROM invoice i WHERE i.id = warehouse_security.uuid_or_null(k.response->>'invoice_id') AND i.deleted_at IS NULL)
            WHEN 'replace_item_rates' THEN true
            WHEN 'set_standard_rate' THEN true
            WHEN 'record_payment' THEN EXISTS (SELECT 1 FROM payments p WHERE p.id = warehouse_security.uuid_or_null(k.response->>'payment_id'))
            WHEN 'update_payment' THEN EXISTS (SELECT 1 FROM payments p WHERE p.id = warehouse_security.uuid_or_null(k.response->>'payment_id'))
            WHEN 'delete_payment' THEN true
            WHEN 'set_lot_rack_and_mark' THEN EXISTS (SELECT 1 FROM goodsreceived_trl t WHERE t.id = warehouse_security.uuid_or_null(k.response #>> '{lot,id}'))
            WHEN 'apply_grn_changes' THEN EXISTS (SELECT 1 FROM goodsreceived g WHERE g.id = warehouse_security.uuid_or_null(k.response ->> 'grn_id') AND g.deleted_at IS NULL)
$m$
]);

SELECT pg_temp.patch_function((SELECT p.oid::regprocedure FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'save_invoice'), ARRAY[
$m$i.id::text = v_cached_response->>'invoice_id' AND$m$,
$m$l.id::text = v_cached_response->>'linked_invoice_id' AND$m$
], ARRAY[
$m$i.id = warehouse_security.uuid_or_null(v_cached_response->>'invoice_id') /* WH-741 */ AND$m$,
$m$l.id = warehouse_security.uuid_or_null(v_cached_response->>'linked_invoice_id') AND$m$
]);

SELECT pg_temp.patch_function((SELECT p.oid::regprocedure FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'record_payment'), ARRAY[
$m$p.id::text = v_cached->>'payment_id'$m$
], ARRAY[
$m$p.id = warehouse_security.uuid_or_null(v_cached->>'payment_id') /* WH-741 */$m$
]);

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
