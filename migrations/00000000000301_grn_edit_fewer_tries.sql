-- Migration 301 (topic "grn_edit_fewer_tries", WH-737): a refused GRN edit tries at most 10 of its changes alone, a trial of a held edit none,
-- and an index answers "was this GRN imported". Faults M7 and L3 of the backend review.
--
--  1. apply_grn_changes looked for the change at fault by trying every change alone, with the save lock 71040 held, also in the trial that
--     opening a held edit runs. Now it tries the first 10 (order header, lots, lines added, lines removed); the changes after the tenth are
--     listed in "refused" with the code of the whole edit's refusal. A trial (held_run says so with the setting warehouse.held_trial) tries
--     none and lists every change with that code. The edit itself is refused or taken exactly as before, and a refused one stays whole.
--  2. held_store_reason: the list alone does not replace the stored reason, so opening a held edit keeps the field the refused send named.
--  3. An index on imported_documents (doc_id), which grn_lock_build looks up for every GRN it reads. The function does not change.
--
-- No table, column, role or grant of an app role changes.

DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-737' IN v_def) > 0 THEN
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

-- 1. The search for the field at fault stops after p_limit changes.
DROP FUNCTION warehouse_security.grn_changes_probe(uuid, jsonb);
CREATE FUNCTION warehouse_security.grn_changes_probe(p_grn_id uuid, p_changes jsonb, p_limit integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_change jsonb;
  v_answer jsonb;
  v_detail text;
  v_out jsonb := '[]'::jsonb;
BEGIN
  FOR v_change IN SELECT x.c FROM jsonb_array_elements(p_changes) WITH ORDINALITY AS x(c, i) WHERE x.i <= p_limit ORDER BY x.i LOOP
    BEGIN
      v_answer := warehouse_security.grn_changes_call(p_grn_id, jsonb_build_array(v_change)) -> 'answer';
      -- Raised only to roll the try back.
      RAISE EXCEPTION 'apply_grn_changes: trial' USING ERRCODE = 'WH303', DETAIL = v_answer::text;
    EXCEPTION WHEN SQLSTATE 'WH303' THEN
      GET STACKED DIAGNOSTICS v_detail = PG_EXCEPTION_DETAIL;
      v_answer := v_detail::jsonb;
    END;
    IF v_answer ->> 'success' IS DISTINCT FROM 'true' THEN
      v_out := v_out || jsonb_build_array(jsonb_build_object('n', (v_change ->> 'n')::integer, 'path', v_change ->> 'path',
        'code', COALESCE(v_answer ->> 'reason', 'GRN_CHANGE_REFUSED'), 'answer', v_answer));
    END IF;
  END LOOP;
  RETURN v_out;
END $function$;
REVOKE ALL ON FUNCTION warehouse_security.grn_changes_probe(uuid, jsonb, integer) FROM PUBLIC, anon, authenticated, service_role;

SELECT pg_temp.patch_function('public.apply_grn_changes(uuid,jsonb,text)', ARRAY[
$a$  v_answer jsonb;
BEGIN$a$,
$a$      -- Which changes are refused: each alone. A refusal only the changes together meet is listed against every one of them.
      v_refused := warehouse_security.grn_changes_probe(p_grn_id, v_effective);
      IF jsonb_array_length(v_refused) = 0 THEN
        SELECT jsonb_agg(jsonb_build_object('n', (c ->> 'n')::integer, 'path', c ->> 'path',
                 'code', COALESCE(v_refusal ->> 'reason', 'GRN_CHANGE_REFUSED'), 'answer', v_refusal))
          INTO v_refused FROM jsonb_array_elements(v_effective) AS c;
      END IF;$a$,
$a$    v_refused := v_refused || warehouse_security.grn_changes_probe(p_grn_id, v_effective);$a$], ARRAY[
$b$  v_answer jsonb;
  -- WH-737: how many changes of a refused edit are tried alone, to name the one at fault; none in a trial (held_run).
  v_tries integer := CASE WHEN current_setting('warehouse.held_trial', true) = 'on' THEN 0 ELSE 10 END;
BEGIN$b$,
$b$      -- Which changes are refused: the first v_tries, each alone (an edit of one change needs no try). The changes not tried are listed under
      -- the refusal of the whole edit; so is every change when all were tried and none is refused alone (only together they are).
      IF jsonb_array_length(v_effective) = 1 THEN v_tries := 0; END IF;
      v_refused := warehouse_security.grn_changes_probe(p_grn_id, v_effective, v_tries);
      SELECT v_refused || COALESCE(jsonb_agg(jsonb_build_object('n', (x.c ->> 'n')::integer, 'path', x.c ->> 'path',
               'code', COALESCE(v_refusal ->> 'reason', 'GRN_CHANGE_REFUSED'), 'answer', v_refusal) ORDER BY x.i), '[]'::jsonb)
        INTO v_refused
        FROM jsonb_array_elements(v_effective) WITH ORDINALITY AS x(c, i)
       WHERE x.i > v_tries OR (jsonb_array_length(v_refused) = 0 AND jsonb_array_length(v_effective) <= v_tries);$b$,
$b$    v_refused := v_refused || warehouse_security.grn_changes_probe(p_grn_id, v_effective, v_tries);$b$]);

SELECT pg_temp.patch_function('warehouse_security.held_run(uuid,jsonb,boolean)', ARRAY[
$a$    PERFORM set_config('warehouse.held_acting', h.recorded_by::text, true);$a$,
$a$  PERFORM set_config('warehouse.held_acting', '', true);$a$], ARRAY[
$b$    PERFORM set_config('warehouse.held_acting', h.recorded_by::text, true);
    -- WH-737: a trial asks only whether the save would be taken; apply_grn_changes then does not look for the field at fault.
    PERFORM set_config('warehouse.held_trial', CASE WHEN p_trial THEN 'on' ELSE '' END, true);$b$,
$b$  PERFORM set_config('warehouse.held_acting', '', true);
  PERFORM set_config('warehouse.held_trial', '', true);$b$]);

-- A trial lists every change under the common refusal: a list alone does not replace the stored reason, so the list the refused send
-- brought (the field at fault) stays, and opening a held item writes nothing while the refusal is the same.
SELECT pg_temp.patch_function('warehouse_security.held_store_reason(uuid,jsonb)', ARRAY[
$a$(h.reason, h.reason_code, h.reason_data) IS DISTINCT FROM (v_family, v_code, v_data)$a$], ARRAY[
$b$(h.reason, h.reason_code, h.reason_data - 'refused'::text) IS DISTINCT FROM (v_family, v_code, v_data - 'refused'::text)$b$]);

-- 2. Whether a GRN was imported, by its id.
CREATE INDEX IF NOT EXISTS imported_documents_doc_id_idx ON warehouse_security.imported_documents (doc_id);

ALTER FUNCTION warehouse_security.grn_changes_probe(uuid, jsonb, integer) OWNER TO supabase_admin;

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);
