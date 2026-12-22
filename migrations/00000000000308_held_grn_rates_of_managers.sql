-- Migration 308 (topic "held_grn_rates_of_managers", WH-751): a manager's Accept saves no rate that staff put into a held GRN, and
-- everything a held item stores counts for its size limit. Faults S4 and S29 of the security review.
--
--  1. S4: staff may not set a rate (docs/STAFF_GRN_POLICY.md, RATES_MANAGER_ONLY). hold_items stored a new GRN with rates all the same (the
--     app never sends such a body, a request made by hand can), and the accept saved them, because save_grn looks at the role of the manager
--     who accepts. Product, 2026-12-22: rates recorded by a person who may not set rates are dropped and the GRN is accepted; rates recorded
--     by an administrator or a supervisor stay, whoever accepts.
--       * held_staff_rates(item) answers the rates to drop. The role is read from user_profiles and its history in the log, never from the
--         request: the recorder must have been an administrator or a supervisor at the recorded time and until the item was handed over. The
--         recorded time comes from the phone, so it alone could be set back to the days before a person lost that role. A role that changed
--         after the hand-over does not matter. Items that wait already are judged the same way at their accept.
--       * held_run (accept, accept with changes, trial) leaves those rates out. An accept with changes keeps what the manager entered in the
--         form: only entries that equal a recorded one go.
--       * get_held_item leaves them out of "body", so the form of "Accept with changes" does not offer them as saved rates.
--       * An accept that dropped rates writes one entry in the log: table_name held_items, action RATES_DROPPED, user_id the manager,
--         old_data the item, its recorder and the rates, new_data the GRN.
--     The other held kinds carry no field that only a manager may set: a dispatch, a rack or mark change and photos have none, and an edit of
--     a GRN has no rates (one that would remove a rate of the GRN is refused to staff and waits here for that very reason).
--  2. S29: the limit of 65,536 bytes counted the body and "what"; the refusal and the request key are stored too and count now. The answer is
--     the same, HELD_BODY_TOO_LARGE. A new GRN of 100 lots with Gujarati names, ten rates and a full note takes about 46,000 bytes.
--
-- Written against held_run as migration 301 left it. No grant of an API role, table or signature changes.

DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-751' IN v_def) > 0 THEN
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

-- 1. The rates of a held new GRN that its recorder may not set; NULL when there are none or the recorder may set them.
CREATE OR REPLACE FUNCTION warehouse_security.held_staff_rates(h public.held_items) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
DECLARE
  v_rates jsonb := NULLIF(NULLIF(h.body #> '{args,p_rates}', 'null'::jsonb), '[]'::jsonb);
  v_managers constant text[] := ARRAY['admin', 'supervisor'];
  v_role text;
BEGIN
  IF h.kind <> 'newGrn' OR v_rates IS NULL THEN
    RETURN NULL;
  END IF;
  -- The role at the hand-over: the one that the first change after it replaced, else today's.
  SELECT a.old_data ->> 'role' INTO v_role
    FROM public.audit_log a
   WHERE a.table_name = 'user_profiles' AND a.created_at > h.handed_at AND a.old_data ->> 'id' = h.recorded_by::text
   ORDER BY a.created_at, (a.old_data ->> 'role') = ANY (v_managers)
   LIMIT 1;
  IF NOT FOUND THEN
    SELECT p.role::text INTO v_role FROM public.user_profiles p WHERE p.id = h.recorded_by;
  END IF;
  IF COALESCE(v_role = ANY (v_managers), false)
     -- And no other role between the recorded time and the hand-over.
     AND NOT EXISTS (SELECT 1 FROM public.audit_log a
                      WHERE a.table_name = 'user_profiles' AND a.created_at > h.recorded_at AND a.created_at <= h.handed_at
                        AND a.old_data ->> 'id' = h.recorded_by::text
                        AND NOT COALESCE((a.old_data ->> 'role') = ANY (v_managers), false)) THEN
    RETURN NULL;
  END IF;
  RETURN v_rates;
END $$;
ALTER FUNCTION warehouse_security.held_staff_rates(public.held_items) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_security.held_staff_rates(public.held_items) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION warehouse_security.held_staff_rates(public.held_items) IS
  'WH-751: the rates in a held new GRN that its recorder had no right to set (role from user_profiles and its history in audit_log), which an accept leaves out; NULL when none. Internal.';

SELECT pg_temp.patch_function('warehouse_security.held_run(uuid, jsonb, boolean)'::regprocedure, ARRAY[
$m$  v_image uuid;
  v_text text;
BEGIN
$m$,
$m$      v_args := v_body -> 'args';
      v_answer := public.save_grn($m$,
$m$      IF NOT p_trial THEN
        IF h.kind IN ('newGrn', 'newDispatch') THEN
$m$
], ARRAY[
$m$  v_image uuid;
  v_text text;
  v_staff_rates jsonb;
  v_own_rates jsonb;
BEGIN
$m$,
$m$      v_args := v_body -> 'args';
      -- WH-751: rates recorded by a person who may not set them are left out; of an accept with changes the entries stay that the manager made.
      v_staff_rates := warehouse_security.held_staff_rates(h);
      IF v_staff_rates IS NOT NULL THEN
        SELECT jsonb_agg(r.e ORDER BY r.n) INTO v_own_rates
          FROM jsonb_array_elements(CASE WHEN jsonb_typeof(v_args -> 'p_rates') = 'array' THEN v_args -> 'p_rates' ELSE '[]'::jsonb END)
               WITH ORDINALITY AS r(e, n)
         WHERE p_body IS NOT NULL
           AND r.e NOT IN (SELECT s.e FROM jsonb_array_elements(CASE WHEN jsonb_typeof(v_staff_rates) = 'array' THEN v_staff_rates ELSE '[]'::jsonb END) s(e));
        v_args := (v_args - 'p_rates') || CASE WHEN v_own_rates IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('p_rates', v_own_rates) END;
        v_body := jsonb_set(v_body, '{args}', v_args);
      END IF;
      v_answer := public.save_grn($m$,
$m$      IF NOT p_trial THEN
        IF v_staff_rates IS NOT NULL THEN
          INSERT INTO public.audit_log (table_name, action, user_id, old_data, new_data)
          VALUES ('held_items', 'RATES_DROPPED', auth.uid(),
                  jsonb_build_object('id', h.id, 'request_key', h.request_key, 'recorded_by', h.recorded_by, 'recorded_at', h.recorded_at,
                                     'handed_at', h.handed_at, 'rates', v_staff_rates), v_result);
        END IF;
        IF h.kind IN ('newGrn', 'newDispatch') THEN
$m$
]);

SELECT pg_temp.patch_function('public.get_held_item(uuid)'::regprocedure, ARRAY[
$m$      'body', h.body,
$m$
], ARRAY[
$m$      -- WH-751: without the rates an accept leaves out.
      'body', CASE WHEN warehouse_security.held_staff_rates(h) IS NULL THEN h.body ELSE h.body #- '{args,p_rates}' END,
$m$
]);

-- 2. The size of everything that is stored.
SELECT pg_temp.patch_function('public.hold_items(jsonb, uuid, text)'::regprocedure, ARRAY[
$m$    IF octet_length((v_e -> 'body')::text) + octet_length(COALESCE(NULLIF(v_e -> 'what', 'null'::jsonb), '{}'::jsonb)::text) > 65536 THEN
$m$
], ARRAY[
$m$    -- WH-751: all that is stored counts, the refusal and the request key too.
    IF octet_length((v_e -> 'body')::text) + octet_length(COALESCE(NULLIF(v_e -> 'what', 'null'::jsonb), '{}'::jsonb)::text)
       + octet_length(COALESCE(NULLIF(v_e -> 'refusal', 'null'::jsonb), '{}'::jsonb)::text) + octet_length(v_key) > 65536 THEN
$m$
]);

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
