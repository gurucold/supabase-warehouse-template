-- Migration 315 (topic "customer_reads_and_new_names", WH-764): faults S28 and S30 of the security review.
--
--  S28. A customer account could read, straight from the tables, the internal numbers (not the names) of the staff who made its papers.
--     - public.dispatch: every signed-in person reads named columns now, not the whole row. Left out: supervisor_id, created_by,
--       updated_by, deleted_by, accepted_by, and the marks of an offline send (request_key, request_digest). No app asks this table for
--       anything; the dispatch PDF reads its columns by name (functions/_shared/document-columns.ts). A column added to the table later is
--       not readable until a migration grants it.
--     - public.invoice: created_by and deleted_by are no longer granted. Nothing reads them from the table.
--     - public.grn_images, public.dispatch_images: a customer account reads no row of them any more. It never did in any app (its photos
--       come with get_grn_details and get_dispatch_details); staff, supervisors and administrators read them as before. The photo FILES stay
--       open to it by the same rule as before (a confirmed photo of a document of its own customer that is not deleted): the two policies
--       on storage.objects now ask warehouse_security.customer_photo_file, which looks for them past the row rules.
--     Not narrowed yet: public.goodsreceived and public.customers. All roles share the database role "authenticated", so a column taken from
--     customers is taken from everybody, and every app that may still connect reads both tables with "*" on the screens of staff and managers.
--     The phones' copy of a customer account never had these columns (warehouse_sync.customer_hidden_columns).
--
--  S30. A name was checked at sign-up only; later a person could give themselves an empty or misleading one. A trigger on user_profiles now
--     holds every change of name or display_name to the rule of the sign-up (warehouse_security.clean_person_name): the cleaned name is
--     stored, and one that is empty or not allowed is refused. A name that is stored already stays, also when the row is saved again.
--
-- storage.objects is made by the storage service after the migrations of a new install; there scripts/configure-storage.sql makes the two
-- policies, with the same text. An installed facility has them already, so they are changed here, before the rows they read are closed.

-- ===== S28: photo files of a customer account =====
CREATE OR REPLACE FUNCTION warehouse_security.customer_photo_file(p_bucket text, p_name text) RETURNS boolean
 LANGUAGE sql STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
  SELECT CASE p_bucket
    WHEN 'grn-images' THEN EXISTS (
      SELECT 1 FROM public.grn_images i JOIN public.goodsreceived g ON g.id = i.grn_id
      WHERE i.storage_path = p_name AND i.status = 'confirmed' AND g.deleted_at IS NULL AND warehouse_security.owns_customer(g.customer_id))
    WHEN 'dispatch-images' THEN EXISTS (
      SELECT 1 FROM public.dispatch_images i JOIN public.dispatch d ON d.id = i.dispatch_id
      WHERE i.storage_path = p_name AND i.status = 'confirmed' AND d.deleted_at IS NULL AND warehouse_security.owns_customer(d.customer_id))
    ELSE false END
$$;
COMMENT ON FUNCTION warehouse_security.customer_photo_file(text, text) IS
  'WH-764: the file is a confirmed photo of a document, not deleted, of a customer the caller holds. For the two customer policies on storage.objects.';
REVOKE ALL ON FUNCTION warehouse_security.customer_photo_file(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION warehouse_security.customer_photo_file(text, text) TO authenticated;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'storage' AND tablename = 'objects' AND policyname = 'starter_customer_grn_images') THEN
    ALTER POLICY starter_customer_grn_images ON storage.objects
      USING (bucket_id = 'grn-images' AND warehouse_security.customer_photo_file('grn-images', name));
  END IF;
  IF EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'storage' AND tablename = 'objects' AND policyname = 'starter_customer_dispatch_images') THEN
    ALTER POLICY starter_customer_dispatch_images ON storage.objects
      USING (bucket_id = 'dispatch-images' AND warehouse_security.customer_photo_file('dispatch-images', name));
  END IF;
END $$;

DROP POLICY IF EXISTS starter_customer ON public.grn_images;
DROP POLICY IF EXISTS starter_customer ON public.dispatch_images;

-- ===== S28: dispatches and invoices by column =====
REVOKE SELECT ON public.dispatch FROM authenticated;
GRANT SELECT (id, disp_no, registration, disp_date, customer_id, customer_name, supervisor_name, note, disp_image_url, created_at, updated_at,
              source_order_id, source_order_no, deleted_at, import_batch_id, recorded_at)
  ON public.dispatch TO authenticated;
REVOKE SELECT (created_by, deleted_by) ON public.invoice FROM authenticated;

-- ===== S30: a changed name follows the rule of the sign-up =====
CREATE OR REPLACE FUNCTION warehouse_security.check_changed_name() RETURNS trigger
 LANGUAGE plpgsql SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
BEGIN
  IF NEW.name IS DISTINCT FROM OLD.name THEN
    NEW.name := warehouse_security.clean_person_name(NEW.name);
    IF NEW.name IS NULL THEN
      RAISE EXCEPTION 'This name is empty or has characters that a name cannot have' USING ERRCODE = '22023';
    END IF;
  END IF;
  IF NEW.display_name IS DISTINCT FROM OLD.display_name THEN
    NEW.display_name := warehouse_security.clean_person_name(NEW.display_name);
    IF NEW.display_name IS NULL THEN
      RAISE EXCEPTION 'This name is empty or has characters that a name cannot have' USING ERRCODE = '22023';
    END IF;
  END IF;
  RETURN NEW;
END $$;
COMMENT ON FUNCTION warehouse_security.check_changed_name() IS
  'WH-764: a changed name or display_name of a profile is cleaned as at sign-up (clean_person_name); an empty or not allowed one is refused.';
REVOKE ALL ON FUNCTION warehouse_security.check_changed_name() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS check_changed_name ON public.user_profiles;
CREATE TRIGGER check_changed_name BEFORE UPDATE OF name, display_name ON public.user_profiles
  FOR EACH ROW EXECUTE FUNCTION warehouse_security.check_changed_name();

NOTIFY pgrst, 'reload schema';
