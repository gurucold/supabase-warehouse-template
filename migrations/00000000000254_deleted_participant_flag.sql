-- A deleted participant is marked on the detail answers (WH-493): topic "deleted participant flag". Named by topic; its number is taken
-- when the work is assembled for main.
--
-- get_grn_details (data.grn.supervisor_details) and get_dispatch_details (data.dispatch.supervisor_details) gain `is_deleted` (boolean):
-- true when that person deleted their account (user_profiles.deleted_at, migration 113). It is answered to every role that gets the
-- object, a customer account included, which is not sent the mobile number the app recognised a deleted account by. Nothing else is added
-- or removed: id, name and display_name stay for every role, mobile and role for administrators, supervisors and staff only. An older
-- app ignores the key.
--
-- Patched by text with a marker count; a function that already answers the key is left alone, so a second run changes nothing.
-- CREATE OR REPLACE keeps owner, grants, search_path and volatility.
DO $patch$
DECLARE
  v_old constant text := $m$'display_name', u.display_name
                        ) - CASE$m$;
  v_new constant text := $m$'display_name', u.display_name,
                            'is_deleted', u.deleted_at IS NOT NULL
                        ) - CASE$m$;
  v_function regprocedure;
  v_def text;
  v_count integer;
BEGIN
  FOREACH v_function IN ARRAY ARRAY['public.get_grn_details(uuid)', 'public.get_dispatch_details(uuid)']::regprocedure[] LOOP
    v_def := pg_get_functiondef(v_function);
    CONTINUE WHEN position(v_new IN v_def) > 0;
    v_count := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
    IF v_count <> 1 THEN RAISE EXCEPTION '%: expected the supervisor marker once, found % times', v_function, v_count; END IF;
    EXECUTE replace(v_def, v_old, v_new);
  END LOOP;
END
$patch$;
