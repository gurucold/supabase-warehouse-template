-- Migration 305 (topic "who_changed_what", WH-748): four changes that matter in a dispute reach the history log (public.audit_log).
-- Faults S11, S12, S13 and S26 of the backend review.
--
--  1. S11: a login's customers (users_customers_new): given, taken away, given again, or gone with the deleted login. One row each.
--  2. S12: the rates of one GRN (grn_rates): new, changed (old and new) and removed. A rate saved again unchanged writes nothing.
--  3. S13: a deleted photo of a GRN or a dispatch, also when it goes with its document: its file name and place, its document and who added it,
--     not the picture. An upload that was never finished is no photo and writes nothing.
--  4. S26: set_gst_details, set_item_gst_treatment, apply_facility_legal and set_accountant_ledgers stored the profile id as the person; they now
--     store the sign-in id (auth.uid()), as every other entry. Old entries stay as they are; docs/CONTAINER_SECURITY.md, "audit_log retention",
--     shows how to find the name for both.
-- The log's own function writes the entries, so a failed entry is recorded as for the other tables. It now leaves out the columns that a trigger
-- names as its arguments, to keep these entries small. No API role gets a right on the log.

DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-748' IN v_def) > 0 THEN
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

SELECT pg_temp.patch_function('public.audit_trigger_func()'::regprocedure, ARRAY[
$m$        CASE WHEN TG_OP IN ('UPDATE', 'DELETE') THEN to_jsonb(OLD) ELSE NULL END,
        CASE WHEN TG_OP IN ('INSERT', 'UPDATE') THEN to_jsonb(NEW) ELSE NULL END
$m$
], ARRAY[
$m$        -- WH-748: without the columns the trigger names (TG_ARGV is NULL when it names none).
        CASE WHEN TG_OP IN ('UPDATE', 'DELETE') THEN to_jsonb(OLD) - COALESCE(TG_ARGV, '{}'::text[]) ELSE NULL END,
        CASE WHEN TG_OP IN ('INSERT', 'UPDATE') THEN to_jsonb(NEW) - COALESCE(TG_ARGV, '{}'::text[]) ELSE NULL END
$m$
]);

-- ===== 1. A login's customers =====
DROP TRIGGER IF EXISTS audit_users_customers_new ON public.users_customers_new;
CREATE TRIGGER audit_users_customers_new AFTER INSERT OR DELETE ON public.users_customers_new
  FOR EACH ROW EXECUTE FUNCTION public.audit_trigger_func();
DROP TRIGGER IF EXISTS audit_users_customers_new_update ON public.users_customers_new;
CREATE TRIGGER audit_users_customers_new_update AFTER UPDATE ON public.users_customers_new
  FOR EACH ROW WHEN ((old.user_profile_id, old.customer_id, old.active, old.assigned_by)
                     IS DISTINCT FROM (new.user_profile_id, new.customer_id, new.active, new.assigned_by))
  EXECUTE FUNCTION public.audit_trigger_func();

-- ===== 2. The rates of one GRN =====
-- A new rate: who and when are on the entry itself. A changed or removed one keeps who had set the old value, and when.
DROP TRIGGER IF EXISTS audit_grn_rates ON public.grn_rates;
CREATE TRIGGER audit_grn_rates AFTER INSERT ON public.grn_rates
  FOR EACH ROW EXECUTE FUNCTION public.audit_trigger_func('created_by', 'created_at', 'updated_by', 'updated_at');
DROP TRIGGER IF EXISTS audit_grn_rates_update ON public.grn_rates;
CREATE TRIGGER audit_grn_rates_update AFTER UPDATE ON public.grn_rates
  FOR EACH ROW WHEN ((old.gr_id, old.item_id, old.price_type, old.weight_min, old.weight_max, old.unit_price, old.labour_rate, old.tax_percent)
                     IS DISTINCT FROM (new.gr_id, new.item_id, new.price_type, new.weight_min, new.weight_max, new.unit_price, new.labour_rate, new.tax_percent))
  EXECUTE FUNCTION public.audit_trigger_func('created_by', 'created_at');
DROP TRIGGER IF EXISTS audit_grn_rates_delete ON public.grn_rates;
CREATE TRIGGER audit_grn_rates_delete AFTER DELETE ON public.grn_rates
  FOR EACH ROW EXECUTE FUNCTION public.audit_trigger_func();

-- ===== 3. Deleted photos =====
DROP TRIGGER IF EXISTS audit_grn_images_delete ON public.grn_images;
CREATE TRIGGER audit_grn_images_delete AFTER DELETE ON public.grn_images
  FOR EACH ROW WHEN (old.status IS DISTINCT FROM 'pending')
  EXECUTE FUNCTION public.audit_trigger_func('file_size', 'mime_type', 'display_order', 'updated_at', 'status', 'upload_token');
DROP TRIGGER IF EXISTS audit_dispatch_images_delete ON public.dispatch_images;
CREATE TRIGGER audit_dispatch_images_delete AFTER DELETE ON public.dispatch_images
  FOR EACH ROW WHEN (old.status IS DISTINCT FROM 'pending')
  EXECUTE FUNCTION public.audit_trigger_func('file_size', 'mime_type', 'display_order', 'updated_at', 'status', 'upload_token');

-- ===== 4. The person of the settings entries =====
SELECT pg_temp.patch_function('public.set_gst_details(jsonb)'::regprocedure, ARRAY[
$m$CASE WHEN v_stored ? 'gstSavedAt' THEN 'UPDATED' ELSE 'CREATED' END, v_profile, v_old,$m$
], ARRAY[
$m$CASE WHEN v_stored ? 'gstSavedAt' THEN 'UPDATED' ELSE 'CREATED' END, auth.uid() /* WH-748: the sign-in id */, v_old,$m$
]);

SELECT pg_temp.patch_function('public.set_item_gst_treatment(uuid, text)'::regprocedure, ARRAY[
$m$    VALUES ('items', 'GST_TREATMENT', public.get_current_user_profile_id(),$m$
], ARRAY[
$m$    VALUES ('items', 'GST_TREATMENT', auth.uid(),  -- WH-748: the sign-in id$m$
]);

SELECT pg_temp.patch_function('warehouse_security.apply_facility_legal(jsonb, uuid)'::regprocedure, ARRAY[
$m$    VALUES ('facility_legal', 'UPDATED', p_profile, v_old, warehouse_security.facility_legal());$m$
], ARRAY[
$m$    -- WH-748: the sign-in id, as every other entry; NULL from the server's own scripts.
    VALUES ('facility_legal', 'UPDATED', (SELECT p.auth_user_id FROM public.user_profiles p WHERE p.id = p_profile), v_old,
            warehouse_security.facility_legal());$m$
]);

SELECT pg_temp.patch_function('public.set_accountant_ledgers(jsonb)'::regprocedure, ARRAY[
$m$    VALUES ('accountant_export', 'UPDATED', public.get_current_user_profile_id(), v_old,$m$
], ARRAY[
$m$    VALUES ('accountant_export', 'UPDATED', auth.uid() /* WH-748: the sign-in id */, v_old,$m$
]);

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
