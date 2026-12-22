-- Migration 307 (topic "invoice_history_once", WH-749): saving an invoice writes one entry for each document and line in the history log
-- (public.audit_log), with the final amounts. Fault M17 of the speed review: about 20 entries for a new invoice of 5 lines.
--
-- save_invoice and update_invoice store an invoice in steps (first with zeros, then the GST columns, the totals, the tax split), and each step
-- wrote the whole old and new row. The steps stay exactly as they are, so no amount can differ; only their entries go. While the two functions
-- write, audit_trigger_func leaves out invoice and invoice_trl, and write_invoice_audit writes at the end what the save did to them:
--
--   * a new invoice: one INSERT for the invoice and one for each line; with two GST documents one INSERT for each document;
--   * an edit: one UPDATE for the invoice when a column other than updated_at differs, with the row before the save and the row after it; the
--     same for the other document of a GST pair (it takes the new date); one UPDATE for each line that differs, one INSERT for each line that
--     was added, one DELETE for each that was taken off. An edit that changes nothing writes nothing.
--
-- An edit stores all lines anew, so a line that stays gets a new id: lines are compared by their dispatch line, the id and the time at which
-- the package mark and rack were copied (marking_kept_at) are no difference, and a line's UPDATE shows the old id in old_data and the new one
-- in new_data. Person and time are those of the save, as before. Entries of earlier saves stay as they are.
--
-- The marker warehouse.invoice_audit is set for the transaction only, and an error in the save puts it back together with the save's writes.
-- A failed entry does not stop the save; it is recorded in warehouse_security.audit_write_failures, as the trigger does. Cancelling and
-- deleting an invoice and the import are logged as before. The accountant pack finds invoices of an earlier period that were changed in this
-- log; an edit that changed nothing no longer puts one on that list.
--
-- Written against audit_trigger_func of migration 305 and the two save functions as migration 306 left them.

DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-749 (migration 307)' IN v_def) > 0 THEN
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

-- The documents and their lines as the log stores them, by a key that an edit does not change.
CREATE OR REPLACE FUNCTION warehouse_security.invoice_audit_rows(p_invoice_ids uuid[]) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
  SELECT jsonb_build_object(
    'invoice', COALESCE((SELECT jsonb_object_agg(i.id::text, to_jsonb(i)) FROM public.invoice i WHERE i.id = ANY (p_invoice_ids)), '{}'::jsonb),
    'invoice_trl', COALESCE((SELECT jsonb_object_agg(t.invoice_id::text || ' ' || COALESCE(t.disp_trl_id, t.id)::text, to_jsonb(t))
                               FROM public.invoice_trl t WHERE t.invoice_id = ANY (p_invoice_ids)), '{}'::jsonb))
$$;
ALTER FUNCTION warehouse_security.invoice_audit_rows(uuid[]) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_security.invoice_audit_rows(uuid[]) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION warehouse_security.invoice_audit_rows(uuid[]) IS
  'WH-749: the given invoices and their lines as JSON, for write_invoice_audit. Internal.';

-- p_before: invoice_audit_rows from before the first write, NULL for a new invoice.
CREATE OR REPLACE FUNCTION warehouse_security.write_invoice_audit(p_before jsonb, p_invoice_ids uuid[]) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
DECLARE
  v_state text;
  v_message text;
BEGIN
  PERFORM set_config('warehouse.invoice_audit', '', true);
  BEGIN
    INSERT INTO public.audit_log (table_name, action, user_id, old_data, new_data)
    SELECT k.name, CASE WHEN b.value IS NULL THEN 'INSERT' WHEN a.value IS NULL THEN 'DELETE' ELSE 'UPDATE' END, auth.uid(), b.value, a.value
      FROM (VALUES ('invoice', ARRAY['updated_at']), ('invoice_trl', ARRAY['id', 'marking_kept_at'])) AS k(name, no_difference)
     CROSS JOIN (SELECT warehouse_security.invoice_audit_rows(p_invoice_ids) AS saved) s
     CROSS JOIN LATERAL (SELECT jsonb_object_keys(COALESCE(p_before->k.name, '{}'::jsonb) || (s.saved->k.name)) AS row_key) r
     CROSS JOIN LATERAL (SELECT p_before->k.name->r.row_key AS value) b
     CROSS JOIN LATERAL (SELECT s.saved->k.name->r.row_key AS value) a
     WHERE (b.value - k.no_difference) IS DISTINCT FROM (a.value - k.no_difference);
  EXCEPTION WHEN OTHERS THEN
    -- As audit_trigger_func (WH-115): the save goes through, and the failure is recorded for the monitor.
    v_state := SQLSTATE;
    v_message := SQLERRM;
    RAISE WARNING 'write_invoice_audit failed for invoice %: % - %', p_invoice_ids[1], v_state, v_message;
    BEGIN
      INSERT INTO warehouse_security.audit_write_failures (table_name, row_id, action, error_state, error_message)
      SELECT 'invoice', d.id::text, CASE WHEN p_before IS NULL THEN 'INSERT' ELSE 'UPDATE' END, v_state, left(v_message, 500)
        FROM unnest(p_invoice_ids) AS d(id) WHERE d.id IS NOT NULL;
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'write_invoice_audit could not record its failure for invoice %: % - %', p_invoice_ids[1], SQLSTATE, SQLERRM;
    END;
  END;
END $$;
ALTER FUNCTION warehouse_security.write_invoice_audit(jsonb, uuid[]) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_security.write_invoice_audit(jsonb, uuid[]) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION warehouse_security.write_invoice_audit(jsonb, uuid[]) IS
  'WH-749: the history log entries of one invoice save, one per document and line that differs from before it. Ends the marker warehouse.invoice_audit. Internal.';

SELECT pg_temp.patch_function('public.audit_trigger_func()'::regprocedure, ARRAY[
$m$    INSERT INTO public.audit_log (table_name, action, user_id, old_data, new_data)
$m$
], ARRAY[
$m$    -- WH-749 (migration 307): the steps of save_invoice and update_invoice; warehouse_security.write_invoice_audit writes their entries.
    IF TG_TABLE_NAME IN ('invoice', 'invoice_trl') AND current_setting('warehouse.invoice_audit', true) = 'on' THEN
        RETURN COALESCE(NEW, OLD);
    END IF;
    INSERT INTO public.audit_log (table_name, action, user_id, old_data, new_data)
$m$
]);

SELECT pg_temp.patch_function('public.save_invoice_internal(uuid, jsonb, jsonb[])'::regprocedure, ARRAY[
$m$    IF p_invoice_id IS NOT NULL THEN
        INSERT INTO invoice ($m$,
$m$    UPDATE goodsreceived SET invoiced = true WHERE id = v_new_gr_id AND invoiced IS NOT TRUE;
$m$
], ARRAY[
$m$    -- WH-749 (migration 307): from here to write_invoice_audit the single steps are not logged. An error undoes the marker with the writes.
    PERFORM set_config('warehouse.invoice_audit', 'on', true);
    IF p_invoice_id IS NOT NULL THEN
        INSERT INTO invoice ($m$,
$m$    PERFORM warehouse_security.write_invoice_audit(NULL, ARRAY[v_final_invoice_id,
        (SELECT x.linked_invoice_id FROM invoice x WHERE x.id = v_final_invoice_id)]);

    UPDATE goodsreceived SET invoiced = true WHERE id = v_new_gr_id AND invoiced IS NOT TRUE;
$m$
]);

SELECT pg_temp.patch_function('public.update_invoice(uuid, jsonb, jsonb[])'::regprocedure, ARRAY[
$m$    v_pair_second text;
$m$,
$m$    UPDATE invoice SET
        inv_fin_year = $m$,
$m$    SELECT i.updated_at INTO v_new_updated_at FROM invoice i WHERE i.id = p_invoice_id;
$m$
], ARRAY[
$m$    v_pair_second text;
    v_audit_before jsonb;
$m$,
$m$    -- WH-749 (migration 307): from here to write_invoice_audit the single steps are not logged. An error undoes the marker with the writes.
    v_audit_before := warehouse_security.invoice_audit_rows(ARRAY[p_invoice_id, v_pair_id]);
    PERFORM set_config('warehouse.invoice_audit', 'on', true);
    UPDATE invoice SET
        inv_fin_year = $m$,
$m$    PERFORM warehouse_security.write_invoice_audit(v_audit_before, ARRAY[p_invoice_id, v_pair_id]);
    SELECT i.updated_at INTO v_new_updated_at FROM invoice i WHERE i.id = p_invoice_id;
$m$
]);

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
