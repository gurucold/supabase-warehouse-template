\set ON_ERROR_STOP on
BEGIN;
INSERT INTO storage.buckets(id,name,public,file_size_limit,allowed_mime_types) VALUES
  ('documents','documents',false,52428800,ARRAY['application/pdf']),
  ('grn-images','grn-images',false,10485760,ARRAY['image/jpeg','image/png','image/webp']),
  ('dispatch-images','dispatch-images',false,10485760,ARRAY['image/jpeg','image/png','image/webp'])
ON CONFLICT(id) DO NOTHING;
-- Earlier versions also created the bucket customer-images. Nothing uses it (GRN and dispatch
-- photos live in grn-images and dispatch-images). An existing install loses it here, but only
-- while it is empty: a file in it is never deleted by this script.
DO $$ DECLARE has_uploads boolean := false; BEGIN
  IF EXISTS (SELECT 1 FROM storage.buckets WHERE id='customer-images') THEN
    IF EXISTS (SELECT 1 FROM storage.objects WHERE bucket_id='customer-images') THEN
      RAISE EXCEPTION 'The bucket customer-images still holds files; move or delete them, then run setup again';
    END IF;
    IF to_regclass('storage.s3_multipart_uploads') IS NOT NULL THEN
      EXECUTE 'SELECT EXISTS (SELECT 1 FROM storage.s3_multipart_uploads WHERE bucket_id = $1)' INTO has_uploads USING 'customer-images';
      IF has_uploads THEN
        RAISE EXCEPTION 'The bucket customer-images still holds unfinished uploads; finish or delete them, then run setup again';
      END IF;
    END IF;
    -- Storage guards storage.buckets with a statement trigger (protect_buckets_delete) that refuses
    -- every DELETE unless this setting is on. It is on for this transaction only, for this one delete.
    PERFORM set_config('storage.allow_delete_query','true',true);
    DELETE FROM storage.buckets WHERE id='customer-images';
    PERFORM set_config('storage.allow_delete_query','false',true);
  END IF;
END $$;
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM storage.buckets WHERE id IN ('documents','grn-images','dispatch-images') AND public) THEN
    RAISE EXCEPTION 'A starter bucket is public; review it before continuing';
  END IF;
END $$;
ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;
-- Administrators and supervisors read every image object and upload new ones, but the file of a saved photo stays as it is: no signed-in
-- person writes over it, moves it or renames it, and none is put where a saved photo's file is missing (WH-774). A file is saved when a
-- grn_images or dispatch_images row that is not pending, a document header column or a confirmed photo of a held item names it. A photo
-- still on its way (its row is pending, or it is a held photo marked missing) may be sent again over the first file: the app does that for the
-- photos of held items (upsert), also after the item was accepted.
-- They delete only an object that nothing references any more: no grn_images or
-- dispatch_images row and no document header column names it. (The staff helper
-- warehouse_security.staff_may_remove_image_file is staff-only and also needs a
-- live document, so the manager rule is written out here; it covers the files of
-- deleted documents too.)
DROP POLICY IF EXISTS starter_staff_images ON storage.objects;
DROP POLICY IF EXISTS starter_manager_images_select ON storage.objects;
CREATE POLICY starter_manager_images_select ON storage.objects FOR SELECT TO authenticated
USING (bucket_id IN ('grn-images','dispatch-images') AND (SELECT warehouse_security.active_role()) IN ('admin','supervisor'));
-- One text for both rules, so an upload, an overwrite and a move (its old and its new name) are held to the same check. The held-photo clause
-- is added only when its helper exists (migration saved_photo_file_stays), for the reason given at the delete rule below.
DROP POLICY IF EXISTS starter_manager_images_insert ON storage.objects;
DROP POLICY IF EXISTS starter_manager_images_update ON storage.objects;
DO $policy$
DECLARE
  v_held text := CASE WHEN to_regprocedure('warehouse_security.held_photo_file_saved(text)') IS NOT NULL
    THEN E'\n  AND NOT warehouse_security.held_photo_file_saved(name)' ELSE '' END;
  v_rule text := $sql$(bucket_id IN ('grn-images','dispatch-images') AND (SELECT warehouse_security.active_role()) IN ('admin','supervisor')
  AND NOT EXISTS (SELECT 1 FROM public.grn_images i WHERE i.storage_path=name AND i.status IS DISTINCT FROM 'pending')
  AND NOT EXISTS (SELECT 1 FROM public.dispatch_images i WHERE i.storage_path=name AND i.status IS DISTINCT FROM 'pending')
  AND NOT EXISTS (SELECT 1 FROM public.goodsreceived g WHERE g.gr_image_url IS NOT NULL AND position(name IN g.gr_image_url) > 0)
  AND NOT EXISTS (SELECT 1 FROM public.dispatch d WHERE d.disp_image_url IS NOT NULL AND position(name IN d.disp_image_url) > 0)$sql$ || v_held || ')';
BEGIN
  EXECUTE 'CREATE POLICY starter_manager_images_insert ON storage.objects FOR INSERT TO authenticated WITH CHECK ' || v_rule;
  EXECUTE 'CREATE POLICY starter_manager_images_update ON storage.objects FOR UPDATE TO authenticated USING ' || v_rule || ' WITH CHECK ' || v_rule;
END
$policy$;
-- A signed upload address (POST /object/upload/sign/...) lets its holder write the file for a minute without these rules, so one asked for
-- while a photo is on its way could replace the picture after it was saved. The app asks for none; nobody signed in gets one.
-- The rule names the two ways a signed-in person may send a file (POST and PUT /object/<bucket>/<path>; every app version uses the first) and
-- refuses every other one, also when Storage gives no operation (NULL or empty) or a name that is not known here: a signed address, a
-- resumable or S3 upload, a copy. Read in storage-api v1.98.5: dist/http/routes/operations.js holds the names, and every request sets
-- storage.operation in its transaction. This one policy is enough there: with or without x-upsert Storage asks the permission for an address
-- with an INSERT (upsert: INSERT ... ON CONFLICT DO UPDATE), and PostgreSQL holds each proposed row to the INSERT rules before it looks for
-- the conflict; a file is never sent through a bare UPDATE (that is a move, held to the UPDATE rule above). Check the names again with every
-- new Storage version (docker/storage/README.md): a renamed one stops all photo uploads.
DROP POLICY IF EXISTS starter_no_signed_uploads ON storage.objects;
CREATE POLICY starter_no_signed_uploads ON storage.objects AS RESTRICTIVE FOR INSERT TO authenticated
WITH CHECK (COALESCE((SELECT storage.operation()) IN ('storage.object.upload','storage.object.upload_update'), false));
-- The held-photo clause (migration 240, held_item_photos_upload) is added only when its helper exists: this script also runs against a
-- schema that has not had migration 240 yet, and setup.sh runs it again after every migrate, so the next run creates the full policy.
DROP POLICY IF EXISTS starter_manager_images_delete ON storage.objects;
DO $policy$
DECLARE
  v_held text := CASE WHEN to_regprocedure('warehouse_security.held_photo_file_named(text)') IS NOT NULL
    THEN E'\n  AND NOT warehouse_security.held_photo_file_named(name)' ELSE '' END;
BEGIN
  EXECUTE $sql$CREATE POLICY starter_manager_images_delete ON storage.objects FOR DELETE TO authenticated
USING (bucket_id IN ('grn-images','dispatch-images') AND (SELECT warehouse_security.active_role()) IN ('admin','supervisor')
  AND NOT EXISTS (SELECT 1 FROM public.grn_images i WHERE i.storage_path=name)
  AND NOT EXISTS (SELECT 1 FROM public.dispatch_images i WHERE i.storage_path=name)
  AND NOT EXISTS (SELECT 1 FROM public.goodsreceived g WHERE g.gr_image_url IS NOT NULL AND position(name IN g.gr_image_url) > 0)
  AND NOT EXISTS (SELECT 1 FROM public.dispatch d WHERE d.disp_image_url IS NOT NULL AND position(name IN d.disp_image_url) > 0)$sql$ || v_held || ')';
END
$policy$;
-- The files of held items (WH-304, migration 240 held_item_photos_upload): under held/<held id>/ of the two photo buckets. Staff upload only
-- the pending file they registered for a held item still held or already accepted (a photo still on its way) or a rejected photos item
-- (kept with it, WH-520), and read the files of the items they recorded; the helpers read
-- held_item_photos, which no app role may read. Managers are covered by the manager policies above. Created only once migration 240's
-- two helpers exist (the next run of this script after that migration creates them).
DROP POLICY IF EXISTS starter_held_photo_staff_read ON storage.objects;
DROP POLICY IF EXISTS starter_held_photo_staff_insert ON storage.objects;
DROP POLICY IF EXISTS starter_held_photo_staff_update ON storage.objects;
DO $policy$
BEGIN
  IF to_regprocedure('warehouse_security.held_photo_file_access(text,text,boolean)') IS NOT NULL
     AND to_regprocedure('warehouse_security.held_photo_file_named(text)') IS NOT NULL THEN
    CREATE POLICY starter_held_photo_staff_read ON storage.objects FOR SELECT TO authenticated
    USING (bucket_id IN ('grn-images','dispatch-images') AND warehouse_security.held_photo_file_access(bucket_id, name, false));
    CREATE POLICY starter_held_photo_staff_insert ON storage.objects FOR INSERT TO authenticated
    WITH CHECK (bucket_id IN ('grn-images','dispatch-images') AND warehouse_security.held_photo_file_access(bucket_id, name, true));
    CREATE POLICY starter_held_photo_staff_update ON storage.objects FOR UPDATE TO authenticated
    USING (bucket_id IN ('grn-images','dispatch-images') AND warehouse_security.held_photo_file_access(bucket_id, name, true))
    WITH CHECK (bucket_id IN ('grn-images','dispatch-images') AND warehouse_security.held_photo_file_access(bucket_id, name, true));
  END IF;
END
$policy$;
-- A customer reads the file of a confirmed photo of an assigned customer's document only while the document is not deleted. Since migration
-- 315 a customer account reads no row of grn_images or dispatch_images itself, so the policies ask a helper that looks past the row rules.
-- An older schema has no helper yet: there the policies read the rows themselves, and the run after that migration makes them anew.
DROP POLICY IF EXISTS starter_customer_grn_images ON storage.objects;
DROP POLICY IF EXISTS starter_customer_dispatch_images ON storage.objects;
DO $policy$
BEGIN
  IF to_regprocedure('warehouse_security.customer_photo_file(text,text)') IS NOT NULL THEN
    CREATE POLICY starter_customer_grn_images ON storage.objects FOR SELECT TO authenticated
    USING (bucket_id='grn-images' AND warehouse_security.customer_photo_file('grn-images', name));
    CREATE POLICY starter_customer_dispatch_images ON storage.objects FOR SELECT TO authenticated
    USING (bucket_id='dispatch-images' AND warehouse_security.customer_photo_file('dispatch-images', name));
  ELSE
    CREATE POLICY starter_customer_grn_images ON storage.objects FOR SELECT TO authenticated USING (
      bucket_id='grn-images' AND EXISTS (SELECT 1 FROM public.grn_images i JOIN public.goodsreceived g ON g.id=i.grn_id
        WHERE i.storage_path=name AND i.status='confirmed' AND g.deleted_at IS NULL AND (SELECT warehouse_security.owns_customer(g.customer_id)))
    );
    CREATE POLICY starter_customer_dispatch_images ON storage.objects FOR SELECT TO authenticated USING (
      bucket_id='dispatch-images' AND EXISTS (SELECT 1 FROM public.dispatch_images i JOIN public.dispatch d ON d.id=i.dispatch_id
        WHERE i.storage_path=name AND i.status='confirmed' AND d.deleted_at IS NULL AND (SELECT warehouse_security.owns_customer(d.customer_id)))
    );
  END IF;
END
$policy$;
-- Staff can read GRN attachments and upload only their registered pending
-- objects. A file that an image row names cannot be deleted or overwritten by
-- staff, and unrelated buckets remain restricted.
DROP POLICY IF EXISTS starter_grn_staff_read ON storage.objects;
CREATE POLICY starter_grn_staff_read ON storage.objects FOR SELECT TO authenticated
USING (bucket_id='grn-images' AND (SELECT warehouse_security.active_role())='staff' AND EXISTS (
  SELECT 1 FROM public.grn_images i WHERE i.storage_path=name
    AND (i.status='confirmed' OR i.uploaded_by=(SELECT public.get_current_user_profile_id()))
));
DROP POLICY IF EXISTS starter_grn_staff_insert ON storage.objects;
CREATE POLICY starter_grn_staff_insert ON storage.objects FOR INSERT TO authenticated
WITH CHECK (bucket_id='grn-images' AND (SELECT warehouse_security.active_role())='staff' AND EXISTS (
  SELECT 1 FROM public.grn_images i WHERE i.storage_path=name AND i.status='pending'
    AND i.uploaded_by=(SELECT public.get_current_user_profile_id())
));
DROP POLICY IF EXISTS starter_grn_staff_update ON storage.objects;
CREATE POLICY starter_grn_staff_update ON storage.objects FOR UPDATE TO authenticated
USING (bucket_id='grn-images' AND (SELECT warehouse_security.active_role())='staff' AND EXISTS (
  SELECT 1 FROM public.grn_images i WHERE i.storage_path=name AND i.status='pending'
    AND i.uploaded_by=(SELECT public.get_current_user_profile_id())
))
WITH CHECK (bucket_id='grn-images' AND (SELECT warehouse_security.active_role())='staff' AND EXISTS (
  SELECT 1 FROM public.grn_images i WHERE i.storage_path=name AND i.status='pending'
    AND i.uploaded_by=(SELECT public.get_current_user_profile_id())
));
-- Staff dispatch attachments follow the same contract (migration 23): read
-- confirmed or own pending metadata, upload only registered pending objects.
DROP POLICY IF EXISTS starter_dispatch_staff_read ON storage.objects;
CREATE POLICY starter_dispatch_staff_read ON storage.objects FOR SELECT TO authenticated
USING (bucket_id='dispatch-images' AND (SELECT warehouse_security.active_role())='staff' AND EXISTS (
  SELECT 1 FROM public.dispatch_images i WHERE i.storage_path=name
    AND (i.status='confirmed' OR i.uploaded_by=(SELECT public.get_current_user_profile_id()))
));
DROP POLICY IF EXISTS starter_dispatch_staff_insert ON storage.objects;
CREATE POLICY starter_dispatch_staff_insert ON storage.objects FOR INSERT TO authenticated
WITH CHECK (bucket_id='dispatch-images' AND (SELECT warehouse_security.active_role())='staff' AND EXISTS (
  SELECT 1 FROM public.dispatch_images i WHERE i.storage_path=name AND i.status='pending'
    AND i.uploaded_by=(SELECT public.get_current_user_profile_id())
));
DROP POLICY IF EXISTS starter_dispatch_staff_update ON storage.objects;
CREATE POLICY starter_dispatch_staff_update ON storage.objects FOR UPDATE TO authenticated
USING (bucket_id='dispatch-images' AND (SELECT warehouse_security.active_role())='staff' AND EXISTS (
  SELECT 1 FROM public.dispatch_images i WHERE i.storage_path=name AND i.status='pending'
    AND i.uploaded_by=(SELECT public.get_current_user_profile_id())
))
WITH CHECK (bucket_id='dispatch-images' AND (SELECT warehouse_security.active_role())='staff' AND EXISTS (
  SELECT 1 FROM public.dispatch_images i WHERE i.storage_path=name AND i.status='pending'
    AND i.uploaded_by=(SELECT public.get_current_user_profile_id())
));
-- Photo removal by staff (migrations 45 and 47): delete_grn_image /
-- delete_dispatch_image remove the image row, then the app removes the file.
-- Staff may read and delete a file in the two photo buckets only when it lies
-- in the folder of a receipt or dispatch that is not deleted and no image row
-- names it. A file that a document still shows, and every file of a deleted
-- document, cannot be read, deleted or overwritten by staff through these.
-- The read policy is there because the Storage API looks the object up before
-- it deletes it; this was not checked against a running Storage API.
DROP POLICY IF EXISTS starter_staff_removed_image_read ON storage.objects;
CREATE POLICY starter_staff_removed_image_read ON storage.objects FOR SELECT TO authenticated
USING (bucket_id IN ('grn-images','dispatch-images') AND (SELECT warehouse_security.active_role())='staff'
  AND warehouse_security.staff_may_remove_image_file(bucket_id,name));
DROP POLICY IF EXISTS starter_staff_removed_image_delete ON storage.objects;
CREATE POLICY starter_staff_removed_image_delete ON storage.objects FOR DELETE TO authenticated
USING (bucket_id IN ('grn-images','dispatch-images') AND (SELECT warehouse_security.active_role())='staff'
  AND warehouse_security.staff_may_remove_image_file(bucket_id,name));
-- Generated PDFs have no direct client-read policy. Authorized Edge functions issue expiring links.
COMMIT;
