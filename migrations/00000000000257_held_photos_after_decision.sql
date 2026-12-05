-- WH-520, topic "held photos after decision" (follows "held photos after accept", migration 244, and "held item phone name", 246). Named by
-- topic; its number is taken when the work is assembled for main.
-- A held GRN's or dispatch's waiting photos item (needs_decision false) is decided only with the item it follows (migration 236). One handed
-- over after that decision stayed held for good (HELD_NO_DECISION); photo files still on the phone when the item was rejected were refused.
--  1. A waiting photos item handed over after its parent was decided takes the parent's decision at once (trigger on insert, which locks the
--     parent so a decision running beside the hand-over is not missed). Accepted: its photos then attach as they are confirmed (migration 244).
--     hold_items answers the row's real state.
--  2. A REJECTED photos item still takes its photos (register, confirm, mark missing, and the file write), so they are kept with it. A rejected
--     item of another kind keeps the refusal HELD_ALREADY_DECIDED.
--  3. Items already left held behind a decided parent are settled the same way, and the photos already uploaded under an accepted one are
--     attached to its document (a deleted document or line takes nothing).
-- Safe to run again. No role is created, altered or dropped. No new public function. The pg_temp helper is dropped at the end.

-- ===== 1. a late waiting-photos item takes its parent's decision =====
CREATE OR REPLACE FUNCTION warehouse_security.held_follower_takes_decision() RETURNS trigger
  LANGUAGE plpgsql SECURITY DEFINER
  SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $$
DECLARE
  p public.held_items;
BEGIN
  -- Shared lock: a decision of the parent either finished before this (and is read here) or waits and then takes this row with it.
  SELECT x.* INTO p FROM public.held_items x WHERE x.id = NEW.follows FOR SHARE;
  IF FOUND AND p.state <> 'held' THEN
    NEW.state := p.state;
    NEW.decided_by := p.decided_by;
    NEW.decided_at := p.decided_at;
    NEW.reject_reason := p.reject_reason;
    NEW.result := p.result;
    NEW.item_mapping := p.item_mapping;
  END IF;
  RETURN NEW;
END $$;
ALTER FUNCTION warehouse_security.held_follower_takes_decision() OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_security.held_follower_takes_decision() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS held_follower_takes_decision ON public.held_items;
CREATE TRIGGER held_follower_takes_decision BEFORE INSERT ON public.held_items
  FOR EACH ROW WHEN (NEW.kind = 'photos' AND NOT NEW.needs_decision AND NEW.follows IS NOT NULL AND NEW.state = 'held')
  EXECUTE FUNCTION warehouse_security.held_follower_takes_decision();

-- hold_items answers the state the row was written with (patched by text; skipped when already patched).
DO $patch$
DECLARE
  v_def text := pg_get_functiondef('public.hold_items(jsonb, uuid, text)'::regprocedure);
  v_old constant text := $m$'id', v_id, 'state', 'held');$m$;
  v_new constant text := $m$'id', v_id, 'state', (SELECT x.state FROM public.held_items x WHERE x.id = v_id));$m$;
  v_count integer;
BEGIN
  IF position(v_new IN v_def) > 0 THEN RETURN; END IF;
  v_count := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
  IF v_count <> 1 THEN
    RAISE EXCEPTION 'hold_items: expected the answer marker once, found % times', v_count;
  END IF;
  EXECUTE replace(v_def, v_old, v_new);
END $patch$;

-- ===== 2. a rejected photos item still takes its photos =====
CREATE OR REPLACE FUNCTION warehouse_security.held_photo_refusal(p_held_id uuid) RETURNS jsonb
  LANGUAGE plpgsql STABLE SECURITY DEFINER
  SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $$
DECLARE
  v_role text := warehouse_security.active_role();
  v_caller uuid;
  h public.held_items%ROWTYPE;
BEGIN
  SELECT p.id INTO v_caller FROM public.user_profiles p WHERE p.auth_user_id = auth.uid();
  IF v_role IS NULL OR v_role NOT IN ('admin', 'supervisor', 'staff') OR v_caller IS NULL THEN
    RAISE EXCEPTION 'Staff access required' USING ERRCODE = '42501';
  END IF;
  SELECT x.* INTO h FROM public.held_items x WHERE x.id = p_held_id;
  IF NOT FOUND THEN
    RETURN warehouse_security.refuse('HELD_NOT_FOUND', 'That held item is not there.');
  END IF;
  IF NOT (h.recorded_by = v_caller OR (h.handed_by = v_caller AND v_role = 'admin')) THEN
    RETURN warehouse_security.refuse('HELD_PHOTO_NOT_YOURS', 'Only the person who recorded this item can add photos to it.');
  END IF;
  -- Still held or accepted (a photo still on its way is taken afterwards), or a rejected photos item (its photos are kept with it).
  IF NOT (h.state IN ('held', 'accepted') OR (h.state = 'rejected' AND h.kind = 'photos')) THEN
    RETURN warehouse_security.refuse('HELD_ALREADY_DECIDED', 'This item is already decided.');
  END IF;
  RETURN NULL;
END $$;
ALTER FUNCTION warehouse_security.held_photo_refusal(uuid) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_security.held_photo_refusal(uuid) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION warehouse_security.held_photo_refusal(uuid) IS
  'WH-304, WH-520: NULL when the caller is the recorder of this held item (or the administrator who moved it) and it is held, accepted or a rejected photos item, else the refusal.';

CREATE OR REPLACE FUNCTION warehouse_security.held_photo_file_access(p_bucket text, p_name text, p_write boolean) RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER
  SET search_path TO 'pg_catalog'
AS $$
  SELECT warehouse_security.active_role() = 'staff' AND EXISTS (
    SELECT 1 FROM public.held_item_photos x JOIN public.held_items h ON h.id = x.held_id
    JOIN public.user_profiles pr ON pr.auth_user_id = auth.uid()
    WHERE x.path = p_name
      AND p_bucket = CASE x.role WHEN 'dispatch' THEN 'dispatch-images' ELSE 'grn-images' END
      AND CASE WHEN p_write THEN x.state = 'pending' AND x.uploaded_by = pr.id
                                 AND (h.state IN ('held', 'accepted') OR (h.state = 'rejected' AND h.kind = 'photos'))
               ELSE h.recorded_by = pr.id OR x.uploaded_by = pr.id END);
$$;
ALTER FUNCTION warehouse_security.held_photo_file_access(text, text, boolean) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_security.held_photo_file_access(text, text, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION warehouse_security.held_photo_file_access(text, text, boolean) TO authenticated;

-- ===== 3. the items already left behind =====
DO $backfill$
DECLARE
  v_ids uuid[];
  v_id uuid;
  v_photo text;
BEGIN
  WITH settled AS (
    UPDATE public.held_items c
       SET state = p.state, decided_by = p.decided_by, decided_at = p.decided_at, reject_reason = p.reject_reason, result = p.result,
           item_mapping = p.item_mapping
      FROM public.held_items p
     WHERE p.id = c.follows AND c.kind = 'photos' AND NOT c.needs_decision AND c.state = 'held' AND p.state <> 'held'
    RETURNING c.id, c.state)
  SELECT array_agg(s.id) INTO v_ids FROM settled s WHERE s.state = 'accepted';

  FOREACH v_id IN ARRAY COALESCE(v_ids, ARRAY[]::uuid[]) LOOP
    -- Photos uploaded while the item was stuck: attached one by one as a late confirm attaches them (held_attach_one takes a photo that is
    -- not yet confirmed, and writes nothing when its document or line is gone).
    FOR v_photo IN SELECT x.client_photo_id FROM public.held_item_photos x
                    WHERE x.held_id = v_id AND x.state = 'confirmed' AND x.attached_at IS NULL ORDER BY x.created_at, x.client_photo_id LOOP
      UPDATE public.held_item_photos x SET state = 'pending' WHERE x.held_id = v_id AND x.client_photo_id = v_photo;
      PERFORM warehouse_security.held_attach_one(v_id, v_photo);
      UPDATE public.held_item_photos x SET state = 'confirmed' WHERE x.held_id = v_id AND x.client_photo_id = v_photo;
    END LOOP;
    PERFORM warehouse_security.held_attach_late(v_id);
  END LOOP;
END $backfill$;

NOTIFY pgrst, 'reload schema';
