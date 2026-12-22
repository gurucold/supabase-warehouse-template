-- Migration 298 (topic "saved_photo_file_stays", WH-774): the picture of a saved photo cannot be replaced, moved or renamed by anybody signed in.
-- The rule itself is in the storage policies of scripts/configure-storage.sql (setup.sh runs it after every migrate). This helper is what they
-- ask about the photos of held items, because a policy cannot read held_item_photos, which no app role may read.
-- True once the photo is confirmed (it arrived; it is kept with the held item, and goes onto the document on accept). A photo still on its
-- way (pending) or marked missing is not saved: the phone sends its file again over the first one (upsert), also after the item was accepted.
-- Reads no storage table, so it applies on a new install, where Storage creates its tables after the migrations. Safe to run again. No role
-- is created, altered or dropped. No new public function.
CREATE OR REPLACE FUNCTION warehouse_security.held_photo_file_saved(p_name text) RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER
  SET search_path TO 'pg_catalog'
AS $$
  SELECT EXISTS (SELECT 1 FROM public.held_item_photos x WHERE x.path = p_name AND x.state = 'confirmed');
$$;
ALTER FUNCTION warehouse_security.held_photo_file_saved(text) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_security.held_photo_file_saved(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION warehouse_security.held_photo_file_saved(text) TO authenticated;
COMMENT ON FUNCTION warehouse_security.held_photo_file_saved(text) IS
  'WH-774: true when a confirmed photo of a held item names this file, so its picture may not be replaced, moved or renamed. A pending or missing photo is still being sent and may be.';
