-- Accounts deleted by the old chain are marked too (WH-493): topic "deleted participant flag old accounts". Named by topic; its number
-- is taken when the work is assembled for main.
--
-- Migration 254 answers supervisor_details.is_deleted from user_profiles.deleted_at. A deletion made before the baseline by the first
-- chain wrote 'DEL' and ELEVEN hex characters as the mobile, which migration 113's backfill (twelve) did not recognise, so such a row has
-- deleted_at NULL and was answered false. get_grn_details and get_dispatch_details now answer true also for a mobile that starts 'DEL':
-- only account deletion writes that prefix, and a phone number has no letters. No stored row is changed, and a customer account is still
-- not sent the mobile.
--
-- Patched by text with a marker count; a function that already has the new rule is left alone, so a second run changes nothing.
-- CREATE OR REPLACE keeps owner, grants, search_path and volatility.
DO $patch$
DECLARE
  v_old constant text := $m$'is_deleted', u.deleted_at IS NOT NULL$m$;
  v_new constant text := $m$'is_deleted', u.deleted_at IS NOT NULL OR u.mobile LIKE 'DEL%'$m$;
  v_function regprocedure;
  v_def text;
  v_count integer;
BEGIN
  FOREACH v_function IN ARRAY ARRAY['public.get_grn_details(uuid)', 'public.get_dispatch_details(uuid)']::regprocedure[] LOOP
    v_def := pg_get_functiondef(v_function);
    CONTINUE WHEN position(v_new IN v_def) > 0;
    v_count := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
    IF v_count <> 1 THEN RAISE EXCEPTION '%: expected the is_deleted marker once, found % times', v_function, v_count; END IF;
    EXECUTE replace(v_def, v_old, v_new);
  END LOOP;
END
$patch$;
