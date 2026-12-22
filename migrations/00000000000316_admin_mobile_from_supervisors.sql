-- Migration 316 (topic "admin_mobile_from_supervisors", WH-764): fault S27 of the security review. A supervisor gets no mobile number of an
-- administrator any more, as docs/STAFF_GRN_POLICY.md says of the user list ("without administrators"). Name and role stay, papers need them.
--
--  1. public.user_profiles: a supervisor reads the rows of everybody but the administrators (policy starter_profile_read). The user list and a
--     user's details (get_users_list, get_user_details) already left them out.
--  2. The phones' copy: the row of an administrator in a supervisor's copy has mobile null (warehouse_sync.entity_rows; the checksums of
--     get_sync_checksums are made from the same rows).
--  3. The copies of supervisors get another key (warehouse_sync.caller), so each of their phones reads its copy anew after the upgrade (the
--     answer reload_all ACCESS_CHANGED, which every app with a copy knows) and keeps no number it may no longer read. The format stays 8.
--  4. get_supervisors leaves out "phone", and get_grn_details and get_dispatch_details leave out supervisor_details.mobile, for an
--     administrator when a supervisor asks. The apps in use know both without it: staff and customer accounts get them so.
--
-- Unchanged: what an administrator, staff and a customer account get, and the contact shown to a person without a customer and in Help
-- (warehouse_security.facility_admin_contact), which is an administrator's number on purpose (WH-595).
--
-- Patched by text with a marker count; a function that already carries this change (its 'WH-764' comment) is left alone, so a second run
-- changes nothing. No signature or grant changes. The helper is dropped at the end.

DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-764' IN v_def) > 0 THEN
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

-- ===== 1. the table =====
ALTER POLICY starter_profile_read ON public.user_profiles USING (
  (SELECT warehouse_security.active_role()) = 'admin'
  OR ((SELECT warehouse_security.active_role()) = 'supervisor' AND role <> 'admin')
  OR (auth_user_id = (SELECT auth.uid()) AND active)
);

-- ===== 2. the phones' copy =====
SELECT pg_temp.patch_function('warehouse_sync.entity_rows(text,uuid,uuid[],text,text[],text,integer)', ARRAY[
$a$  SELECT string_agg(format('t.%I', a.attname), ', ' ORDER BY a.attnum) INTO v_cols
$a$], ARRAY[
$b$  -- WH-764: a supervisor's copy has the administrators without their mobile number.
  SELECT string_agg(CASE WHEN p_entity = 'user_profiles' AND p_role = 'supervisor' AND a.attname = 'mobile'
                         THEN 'CASE WHEN t.role <> ''admin'' THEN t.mobile END AS mobile'
                         ELSE format('t.%I', a.attname) END, ', ' ORDER BY a.attnum) INTO v_cols
$b$]);

-- ===== 3. the key of a supervisor's copy =====
SELECT pg_temp.patch_function('warehouse_sync.caller()', ARRAY[
$a$  access := md5(concat_ws('|', profile, role, array_to_string(customers, ',')));$a$], ARRAY[
$b$  -- WH-764: supervisors have a key of their own since their copy lost the administrators' mobile numbers; a copy made before is read anew.
  access := md5(concat_ws('|', profile, role, array_to_string(customers, ','), CASE WHEN role = 'supervisor' THEN 'no admin mobile' END));$b$]);

-- ===== 4. the supervisor picker, a GRN's and a dispatch's details =====
SELECT pg_temp.patch_function('public.get_supervisors(text)', ARRAY[
$a$CASE WHEN warehouse_security.active_role() IN ('admin', 'supervisor')$a$], ARRAY[
$b$CASE WHEN warehouse_security.active_role() = 'admin'
                         OR (warehouse_security.active_role() = 'supervisor' AND role <> 'admin')  -- WH-764$b$]);

DO $do$
DECLARE v_name text;
BEGIN
  FOREACH v_name IN ARRAY ARRAY['public.get_grn_details(uuid)', 'public.get_dispatch_details(uuid)'] LOOP
    PERFORM pg_temp.patch_function(v_name::regprocedure, ARRAY[
$a$) - CASE WHEN v_role IN ('admin', 'supervisor', 'staff')$a$], ARRAY[
$b$) - CASE WHEN v_role = 'supervisor' AND u.role = 'admin' THEN ARRAY['mobile']  -- WH-764
                                 WHEN v_role IN ('admin', 'supervisor', 'staff')$b$]);
  END LOOP;
END $do$;

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
