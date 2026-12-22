-- Migration 299: the import finds its lines through indexes and with fresh row counts, a trial run leaves the save lock alone, and a customer
-- that differs is a skipped conflict (WH-736, topic "import_speed_and_conflicts"; faults H5, L20, L22, M10 and W5 of the backend review).
--
-- What an import saves, counts and names is unchanged, except the order of an invoice's lines (point 3) and point 5. The answer of import_batch loses its key "rows" (point 6).
--
--  1. import_history: indexes on the work tables where a line is looked up once per row (the dispatch lines of a GRN line, the invoice lines
--     of a dispatch line, an invoice by its new id), and the used-number check asks the two unique indexes of public.invoice one by one.
--  2. The staged tables, customers, items and rates are counted (ANALYZE) before the work tables are made, and each document table as soon as
--     this run's rows are in it. Without it every later statement is planned for the tables as they were before the run. In a new
--     facility that is "no rows", and the time then grew with the cube of the number of documents.
--  3. Both functions first forget the old row counts of the tables they write (pg_clear_relation_stats, PostgreSQL 18). A trial that was rolled
--     back leaves pages without rows; vacuumed, they count as an empty table, and the next run is planned for that. The roll-back of a trial
--     brings the old counts back, so a trial leaves the facility's statistics as they were. 2 and 3 run inside the transaction and stop no save.
--     The lines of an invoice are saved in the order of the file: screens and prints read them in the order they were saved, and that order
--     was the plan's.
--  4. A trial run never takes the save lock 71040. Both functions say "warehouse.import_trial" for their own transaction when nothing will be
--     kept, and create_customer then leaves the lock out: a trial's rows are rolled back, so no save has to wait for them. Believed only from
--     a superuser's login (the operator command), as warehouse_sync.quiet is (migration 247). A run that saves takes the lock as before.
--  5. import_batch: a customer that exists with other details is a conflict naming the field. Before, the row failed with "malformed array
--     literal" and nothing was saved. Eleven places.
--  6. import_batch no longer collects the list "rows" (one entry per row of the files). Nobody read it, and every row copied all of it.
--  7. An index for the mobile number comparison of create_customer, update_customer and set_customer_active (utils.mobile_key). An index works
--     its function out as the role that writes the row, so service_role gets EXECUTE on it (no USAGE on schema utils: it still cannot call it
--     by name), as for utils.customer_name_key and warehouse_security.packaging_key (253).
--
-- Signatures, owners, grants of the functions, search_path and volatility stay. No role is created, altered or dropped.

DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[], integer[]);
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[], p_times integer[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF array_length(p_old, 1) IS DISTINCT FROM array_length(p_new, 1) OR array_length(p_old, 1) IS DISTINCT FROM array_length(p_times, 1) THEN
    RAISE EXCEPTION '%: the lists differ in length', p_function;
  END IF;
  IF position('WH-736' IN v_def) > 0 THEN
    RETURN;  -- Already patched.
  END IF;
  FOR i IN 1 .. array_length(p_old, 1) LOOP
    v_count := (length(v_def) - length(replace(v_def, p_old[i], ''))) / length(p_old[i]);
    IF v_count <> p_times[i] THEN
      RAISE EXCEPTION '%: expected marker % % times, found %', p_function, i, p_times[i], v_count;
    END IF;
    v_def := replace(v_def, p_old[i], p_new[i]);
  END LOOP;
  EXECUTE v_def;
END $$;

-- ===== 1 to 4. import_history =====
SELECT pg_temp.patch_function('public.import_history(jsonb, boolean)'::regprocedure, ARRAY[
$m$  BEGIN  -- the work: rolled back as a whole when this block raises 'import_rollback'
    -- (1) Customers, items and rates first, through WH-142's import, kept within this transaction.
$m$,
$m$    -- (2) Work tables. They live until COMMIT; a second call in one transaction starts from empty ones.
$m$,
$m$    CREATE INDEX ON imp_disp_line (disp_key, grn_key, grn_line);
$m$,
$m$    CREATE INDEX ON imp_inv (doc_key);
$m$,
$m$     WHERE x.disp_no IS NOT NULL AND x.dt_id IS NULL AND x.grn_key IS NOT NULL;
$m$,
$m$       AND EXISTS (SELECT 1 FROM public.invoice x
                    WHERE x.inv_fin_year = i.fy AND x.import_batch_id IS NULL
                      AND (x.inv_no = i.inv_no OR warehouse_security.invoice_label(x.inv_prefix, x.inv_no) = warehouse_security.invoice_label(i.inv_prefix, i.inv_no)))
$m$,
$m$        INSERT INTO warehouse_security.import_batches (id, started_at, applied_at, files)
$m$,
$m$        INSERT INTO warehouse_security.imported_grn_lines (grn_doc_key, line_no, grn_item_id)
$m$,
$m$        INSERT INTO public.invoice (id, inv_fin_year, inv_no, inv_prefix, gr_id, gr_no, customer_id, customer_name, inv_name, inv_date,
$m$,
$m$          LEFT JOIN public.goodsreceived_trl gt ON gt.id = dt.gr_trl_id
         WHERE l.inv_status = 'add';
$m$,
$m$        -- Dispatches taken as billed (section 5 above), over every imported invoice and dispatch line, this run's and earlier ones. A
$m$,
$m$        INSERT INTO public.imported_billed_dispatches (disp_trl_id, invoice_id) SELECT disp_trl_id, invoice_id FROM imp_billed;
$m$
], ARRAY[
$m$  BEGIN  -- the work: rolled back as a whole when this block raises 'import_rollback'
    -- WH-736: a trial's new customers do not take the save lock either (create_customer reads this). Set here, so the roll-back undoes it.
    IF NOT COALESCE(p_apply, false) THEN
      PERFORM set_config('warehouse.import_trial', 'on', true);
    END IF;
    -- (1) Customers, items and rates first, through WH-142's import, kept within this transaction.
$m$,
$m$    -- WH-736: count what was just staged (import_batch above counted the customers, items and rates).
    ANALYZE warehouse_import.stage_grns, warehouse_import.stage_grn_lines, warehouse_import.stage_dispatches, warehouse_import.stage_dispatch_lines,
      warehouse_import.stage_invoices, warehouse_import.stage_invoice_lines, warehouse_import.stage_payments;

    -- (2) Work tables. They live until COMMIT; a second call in one transaction starts from empty ones.
$m$,
$m$    CREATE INDEX ON imp_disp_line (disp_key, grn_key, grn_line);
    CREATE INDEX ON imp_disp_line (trl_id);  -- WH-736: the dispatches of one GRN line (its stock)
$m$,
$m$    CREATE INDEX ON imp_inv (doc_key);
    CREATE INDEX ON imp_inv (new_id);
$m$,
$m$     WHERE x.disp_no IS NOT NULL AND x.dt_id IS NULL AND x.grn_key IS NOT NULL;
    CREATE INDEX ON imp_inv_line (dt_id);  -- after the updates above: the lines that name one dispatch line
$m$,
$m$       AND (EXISTS (SELECT 1 FROM public.invoice x WHERE x.inv_fin_year = i.fy AND x.inv_no = i.inv_no AND x.import_batch_id IS NULL)
            OR EXISTS (SELECT 1 FROM public.invoice x WHERE x.inv_fin_year = i.fy
                          AND x.inv_prefix::text || x.inv_no::text = warehouse_security.invoice_label(i.inv_prefix, i.inv_no)
                          AND x.import_batch_id IS NULL))
$m$,
$m$        -- WH-736: forget the row counts of the tables written below, then count again (ANALYZE) after each write. With an old count of no
        -- rows (a new facility, or one vacuumed after a trial) every statement on them is planned for an empty table and takes hours. The
        -- roll-back of a trial brings the old counts back. Neither stops a save.
        PERFORM pg_clear_relation_stats('public', t) FROM unnest(ARRAY['goodsreceived', 'goodsreceived_trl', 'dispatch', 'dispatch_trl', 'invoice',
          'invoice_trl', 'payments', 'imported_billed_dispatches']) t;
        PERFORM pg_clear_relation_stats('warehouse_security', t) FROM unnest(ARRAY['imported_documents', 'imported_grn_lines']) t;
        INSERT INTO warehouse_security.import_batches (id, started_at, applied_at, files)
$m$,
$m$        ANALYZE public.goodsreceived, public.goodsreceived_trl;
        INSERT INTO warehouse_security.imported_grn_lines (grn_doc_key, line_no, grn_item_id)
$m$,
$m$        ANALYZE public.dispatch, public.dispatch_trl;

        INSERT INTO public.invoice (id, inv_fin_year, inv_no, inv_prefix, gr_id, gr_no, customer_id, customer_name, inv_name, inv_date,
$m$,
$m$          LEFT JOIN public.goodsreceived_trl gt ON gt.id = dt.gr_trl_id
         WHERE l.inv_status = 'add'
         ORDER BY l.line;  -- WH-736: an invoice's lines are shown in the order they were saved; the file's order, not the plan's
$m$,
$m$        ANALYZE public.invoice, public.invoice_trl, public.payments, public.imported_billed_dispatches, warehouse_security.imported_documents;

        -- Dispatches taken as billed (section 5 above), over every imported invoice and dispatch line, this run's and earlier ones. A
$m$,
$m$        INSERT INTO public.imported_billed_dispatches (disp_trl_id, invoice_id) SELECT disp_trl_id, invoice_id FROM imp_billed;
        ANALYZE public.imported_billed_dispatches;
        ANALYZE imp_billed;
$m$
], ARRAY[1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1]);

-- ===== 3 to 6. import_batch =====
SELECT pg_temp.patch_function('public.import_batch(jsonb, boolean)'::regprocedure, ARRAY[
$m$  BEGIN  -- the work: rolled back as a whole when this block raises 'import_rollback'
$m$,
$m$v_diff := v_diff || 'mobile';$m$, $m$v_diff := v_diff || 'email';$m$, $m$v_diff := v_diff || 'address';$m$, $m$v_diff := v_diff || 'city';$m$,
$m$v_diff := v_diff || 'state';$m$, $m$v_diff := v_diff || 'pincode';$m$, $m$v_diff := v_diff || 'gst';$m$, $m$v_diff := v_diff || 'pan';$m$,
$m$v_diff := v_diff || 'contact_person';$m$, $m$v_diff := v_diff || 'contact_mobile';$m$, $m$v_diff := v_diff || 'contact_email';$m$,
$m$    -- Leave the actor switched off (a kept service account never opens a session), then decide.
$m$,
$m$  v_rows jsonb := '[]'::jsonb;
$m$,
$m$            v_rows := v_rows || jsonb_build_array(jsonb_build_object('file', 'customers', 'line', v_rec.line, 'result', 'skip'));
$m$,
$m$            v_rows := v_rows || jsonb_build_array(jsonb_build_object('file', 'customers', 'line', v_rec.line, 'result', 'conflict'));
$m$,
$m$            v_rows := v_rows || jsonb_build_array(jsonb_build_object('file', 'customers', 'line', v_rec.line, 'result', 'add'));
$m$,
$m$            v_rows := v_rows || jsonb_build_array(jsonb_build_object('file', 'items', 'line', v_rec.line, 'result', 'skip'));
$m$,
$m$            v_rows := v_rows || jsonb_build_array(jsonb_build_object('file', 'items', 'line', v_rec.line, 'result', 'conflict'));
$m$,
$m$            v_rows := v_rows || jsonb_build_array(jsonb_build_object('file', 'items', 'line', v_rec.line, 'result', 'add'));
$m$,
$m$            v_rows := v_rows || (SELECT jsonb_agg(jsonb_build_object('file', 'rates', 'line', l, 'result', 'conflict')) FROM unnest(v_g.band_lines) l);
$m$,
$m$          v_rows := v_rows || (SELECT jsonb_agg(jsonb_build_object('file', 'rates', 'line', l, 'result', 'conflict')) FROM unnest(v_g.band_lines) l);
$m$,
$m$            v_rows := v_rows || (SELECT jsonb_agg(jsonb_build_object('file', 'rates', 'line', l, 'result', 'skip')) FROM unnest(v_g.band_lines) l);
$m$,
$m$          v_rows := v_rows || (SELECT jsonb_agg(jsonb_build_object('file', 'rates', 'line', l, 'result', 'add')) FROM unnest(v_g.band_lines) l);
$m$,
$m$, 'rows', v_rows);
$m$
], ARRAY[
$m$  BEGIN  -- the work: rolled back as a whole when this block raises 'import_rollback'
    -- WH-736: a trial's new customers do not take the save lock (create_customer reads this). Set here, so the roll-back undoes it.
    IF NOT COALESCE(p_apply, false) THEN
      PERFORM set_config('warehouse.import_trial', 'on', true);
    END IF;
    -- Row counts forgotten, as in import_history: with "no rows" every check of a new row against the rows before it reads the whole table.
    PERFORM pg_clear_relation_stats('public', t) FROM unnest(ARRAY['customers', 'items', 'item_storage_prices']) t;
$m$,
$m$v_diff := array_append(v_diff, 'mobile');$m$, $m$v_diff := array_append(v_diff, 'email');$m$, $m$v_diff := array_append(v_diff, 'address');$m$, $m$v_diff := array_append(v_diff, 'city');$m$,
$m$v_diff := array_append(v_diff, 'state');$m$, $m$v_diff := array_append(v_diff, 'pincode');$m$, $m$v_diff := array_append(v_diff, 'gst');$m$, $m$v_diff := array_append(v_diff, 'pan');$m$,
$m$v_diff := array_append(v_diff, 'contact_person');$m$, $m$v_diff := array_append(v_diff, 'contact_mobile');$m$, $m$v_diff := array_append(v_diff, 'contact_email');$m$,
$m$    ANALYZE public.customers, public.items, public.item_storage_prices;  -- WH-736: counted again, for what reads them next
    -- Leave the actor switched off (a kept service account never opens a session), then decide.
$m$,
'', '', '', '', '', '', '', '', '', '', '',
$m$);
$m$
], ARRAY[1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 1, 1, 1]);

-- ===== 4. create_customer leaves the save lock out of a trial =====
SELECT pg_temp.patch_function((SELECT p.oid::regprocedure FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'create_customer'), ARRAY[
$m$    PERFORM pg_advisory_xact_lock(71040);
$m$
], ARRAY[
$m$    -- WH-736: not in a trial run of the operator's import, whose rows are rolled back: a save in the app never waits for a trial.
    IF current_setting('warehouse.import_trial', true) IS DISTINCT FROM 'on'
       OR NOT COALESCE((SELECT r.rolsuper FROM pg_catalog.pg_roles r WHERE r.rolname = session_user), false) THEN
        PERFORM pg_advisory_xact_lock(71040);
    END IF;
$m$
], ARRAY[1]);

-- ===== 7. the mobile number comparison =====
CREATE INDEX IF NOT EXISTS customers_mobile_key_idx ON public.customers (utils.mobile_key(mobile::text)) WHERE active AND deleted_at IS NULL;
GRANT EXECUTE ON FUNCTION utils.mobile_key(text) TO service_role;

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[], integer[]);
