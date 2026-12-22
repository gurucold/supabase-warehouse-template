-- Migration 314 (topic "requests_have_limits", WH-752): what one login can ask for has a limit. Faults S7, S8 and S25 of the security review.
-- The app asks for none of this; it takes a login and a request made by hand.
--
--  1. S7: get_customer_activity_detail made one row for every month of the range it was given, so a range of thousands of years kept the
--     database busy until the time limit. Every report that takes a first and a last day now refuses a range that is empty, runs backwards or
--     is longer than 50 years, before it reads anything: {success:false, error, error_code:'INVALID_INPUT'}. None of the eight had a check:
--     get_customer_activity_detail, get_all_customer_activity_summary, get_all_grn_activity, get_all_dispatch_activity,
--     get_customer_dispatch_activity, get_operations_dashboard, and, after their own defaults for a day left out, get_customer_grn_activity
--     and get_customer_invoice_summary. In the last one a day after today counts as today for the length: a customer account's invoice list asks
--     for 2000-01-01 to 2999-12-31, its "everything", and a later day is no more work (the months come from the invoices).
--     (get_accountant_pack, get_temperature_report and get_sensor_hourly have narrower limits of their own. The lists that take moments, such as get_all_grn_items, stay open to both sides: the app sends 1900 to 9999 for "no end", and a
--     wider range is no more work for them than none.)
--  2. S7, rows: fourteen lists gave as many rows as they were asked for. They give at most 5,000 now; NULL, which meant "all", is the same
--     5,000 (the largest number the app or a report asks for is 2,001). get_all_dispatch_items answers a number over its own 1,000 with
--     20 rows, as before; there only NULL was open. Two more had a limit of their own that NULL passed: get_customer_dispatch_list gives NULL
--     its own most, 100, and get_dispatch_autocomplete its usual 10, as for every other number it does not take.
--  3. S25: submit_connection_notes stores at most 2,000 notes of one login in 24 hours. Further ones are answered as done, so the phone drops
--     them, and are not stored. The calls of one login are counted one after the other, so several at the same moment cannot pass it together.
--  4. S8: warehouse_security.pdfs_made holds one row per PDF a login asked for, for the limit over the last 60 minutes. The numbers, 300 for
--     an administrator, supervisor or staff member and 60 for everybody else, stand in functions/_shared/pdf-limit.ts and nowhere else.
--     public.operator_pdf_take(user, limit) writes the row before the work starts and answers its id, or null when the limit is reached;
--     public.operator_pdf_give_back(id) removes it again when no PDF came of it. Both are for the server's own functions (service_role): a
--     login that could call them could clear its own count.
--     run_database_retention removes what is left with the other rate-limit records (retention key ephemeral_auth, 7 days).
--
-- Patched by text with a marker count; a function that already carries this change (its 'WH-752' comment) is left alone, so a second run
-- changes nothing. No signature or grant of an existing function changes. The helpers are dropped at the end.

DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-752' IN v_def) > 0 THEN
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

-- The same text put after a function's first check, warehouse_security.authorize_rpc: the caller is known, nothing is read yet.
DROP FUNCTION IF EXISTS pg_temp.after_authorize(text, text);
CREATE FUNCTION pg_temp.after_authorize(p_name text, p_text text) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_function regprocedure;
  v_line text;
BEGIN
  SELECT p.oid::regprocedure INTO STRICT v_function FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname = p_name;
  v_line := (regexp_match(pg_get_functiondef(v_function), '\n *PERFORM warehouse_security\.authorize_rpc\(''' || p_name || '''[^\n]*;\n'))[1];
  IF v_line IS NULL THEN
    RAISE EXCEPTION '%: no line with its authorize_rpc', v_function;
  END IF;
  PERFORM pg_temp.patch_function(v_function, ARRAY[v_line], ARRAY[v_line || p_text]);
END $$;

-- ===== 1. the range of a report =====
CREATE OR REPLACE FUNCTION warehouse_security.report_range_refused(p_from date, p_to date) RETURNS boolean
 LANGUAGE sql IMMUTABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
  -- 18,263 days: the most that 50 years can have. (An endless date has no difference in days, so it is looked at first.)
  SELECT CASE WHEN p_from IS NULL OR p_to IS NULL OR NOT isfinite(p_from) OR NOT isfinite(p_to) THEN true
              ELSE p_to < p_from OR p_to - p_from > 18263 END
$$;
ALTER FUNCTION warehouse_security.report_range_refused(date, date) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_security.report_range_refused(date, date) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION warehouse_security.report_range_refused(date, date) IS
  'WH-752 (migration 314): true for a range no report is made for: a day missing or endless, backwards, or longer than 50 years.';

SELECT pg_temp.after_authorize(r.name, $t$  -- WH-752 (migration 314): an empty, backward or endless range is refused before any work.
    IF warehouse_security.report_range_refused(p_from_date, p_to_date) THEN
        RETURN jsonb_build_object('success', false, 'error', 'Choose a period of 50 years or less that does not end before it starts', 'error_code', 'INVALID_INPUT');
    END IF;
$t$) FROM (VALUES ('get_customer_activity_detail'), ('get_all_customer_activity_summary'), ('get_all_grn_activity'), ('get_all_dispatch_activity'),
                  ('get_customer_dispatch_activity'), ('get_operations_dashboard')) r(name);

SELECT pg_temp.patch_function(r.name::regprocedure, ARRAY[
$m$    v_to_date := COALESCE(p_to_date, warehouse_security.business_date(now()));
$m$
], ARRAY[
$m$    v_to_date := COALESCE(p_to_date, warehouse_security.business_date(now()));
    -- WH-752 (migration 314): an empty, backward or endless range is refused before any work.
    IF warehouse_security.report_range_refused(v_from_date, v_to_date) THEN
        RETURN jsonb_build_object('success', false, 'error', 'Choose a period of 50 years or less that does not end before it starts', 'error_code', 'INVALID_INPUT');
    END IF;
$m$
]) FROM (VALUES ('public.get_customer_grn_activity(uuid,date,date)')) r(name);

SELECT pg_temp.patch_function('public.get_customer_invoice_summary(uuid,date,date,integer)'::regprocedure, ARRAY[
$m$    v_to_date := COALESCE(p_to_date, warehouse_security.business_date(now()));
$m$
], ARRAY[
$m$    v_to_date := COALESCE(p_to_date, warehouse_security.business_date(now()));
    -- WH-752 (migration 314): an empty, backward or endless range is refused before any work. A last day after today counts as today for the length:
    -- the invoice list of a customer account asks for 2000-01-01 to 2999-12-31, which is all of its invoices.
    IF warehouse_security.report_range_refused(v_from_date, CASE WHEN isfinite(v_to_date)
         THEN LEAST(v_to_date, GREATEST(v_from_date, warehouse_security.business_date(now()))) ELSE v_to_date END) THEN
        RETURN jsonb_build_object('success', false, 'error', 'Choose a period of 50 years or less that does not end before it starts', 'error_code', 'INVALID_INPUT');
    END IF;
$m$
]);

-- ===== 2. the rows of a list =====
SELECT pg_temp.after_authorize(r.name, format($t$  -- WH-752 (migration 314): at most 5,000 rows, whatever is asked for (NULL is no limit in SQL, and LEAST passes over it).
    %1$s := LEAST(%1$s, 5000);
$t$, r.parameter)) FROM (VALUES
  ('get_all_grn_items', 'p_limit'), ('get_all_dispatch_items', 'p_limit'), ('get_customer_dispatch_items', 'p_limit'),
  ('get_customer_items_for_order_selection', 'p_page_size'), ('search_customer_items_for_order', 'p_page_size'),
  ('get_invoiceable_grns', 'p_limit'), ('get_items', 'p_limit'), ('search_items_autocomplete', 'p_limit'),
  ('get_item_storage_prices', 'p_limit'), ('get_item_wise_stock_list', 'p_limit'), ('get_order_change_log', 'p_limit'),
  ('get_recent_dispatched_orders', 'p_limit'), ('get_vehicle_suggestions', 'p_limit'), ('search_customers', 'p_limit')) r(name, parameter);

-- These two check the number themselves, but NULL passed the check (a comparison with NULL is not true).
SELECT pg_temp.patch_function('public.get_customer_dispatch_list(uuid,integer,integer,boolean)'::regprocedure, ARRAY[
$m$  IF p_limit < 1 OR p_limit > 100 OR p_offset < 0 THEN
$m$
], ARRAY[
$m$  -- WH-752 (migration 314): no number is the most this list gives, never all of it.
  p_limit := COALESCE(p_limit, 100);
  p_offset := COALESCE(p_offset, 0);
  IF p_limit < 1 OR p_limit > 100 OR p_offset < 0 THEN
$m$
]);
SELECT pg_temp.patch_function('public.get_dispatch_autocomplete(text,integer)'::regprocedure, ARRAY[
$m$      IF p_limit < 1 OR p_limit > 50 THEN
$m$
], ARRAY[
$m$      IF p_limit IS NULL OR p_limit < 1 OR p_limit > 50 THEN  -- NULL: WH-752 (migration 314)
$m$
]);

-- ===== 3. the connection notes =====
-- The count below reads one login's notes of a day; the primary key would read all 90 days of them.
CREATE INDEX connection_gap_notes_user_idx ON warehouse_security.connection_gap_notes (user_id, received_at);

SELECT pg_temp.patch_function('public.submit_connection_notes(jsonb)'::regprocedure, ARRAY[
$m$  v_done jsonb := '[]'::jsonb;
$m$,
$m$  FOR v_note IN SELECT value FROM jsonb_array_elements(p_notes) LOOP
$m$,
$m$    IF v_age BETWEEN 0 AND 3456000 AND$m$,
$m$      ON CONFLICT (user_id, note_id) DO NOTHING;
$m$
], ARRAY[
$m$  v_done jsonb := '[]'::jsonb;
  v_left bigint;
$m$,
$m$  -- WH-752 (migration 314): 2,000 notes of one login in 24 hours. Past that a note is answered as done, so the phone drops it, and not stored.
  -- One call of a login after the other, so that several at the same moment cannot pass the limit together.
  PERFORM pg_advisory_xact_lock(hashtextextended('connection_gap_notes:' || v_user::text, 0));
  SELECT 2000 - count(*) INTO v_left
    FROM warehouse_security.connection_gap_notes c
   WHERE c.user_id = v_user AND c.received_at > v_now - interval '24 hours';

  FOR v_note IN SELECT value FROM jsonb_array_elements(p_notes) LOOP
$m$,
$m$    IF v_left > 0 AND v_age BETWEEN 0 AND 3456000 AND$m$,
$m$      ON CONFLICT (user_id, note_id) DO NOTHING;
      IF FOUND THEN v_left := v_left - 1; END IF;
$m$
]);

-- ===== 4. the PDFs of a login =====
CREATE TABLE warehouse_security.pdfs_made (
  id       uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id  uuid NOT NULL,
  taken_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX pdfs_made_user_idx ON warehouse_security.pdfs_made (user_id, taken_at);
ALTER TABLE warehouse_security.pdfs_made OWNER TO supabase_admin;
ALTER TABLE warehouse_security.pdfs_made ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE warehouse_security.pdfs_made FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON TABLE warehouse_security.pdfs_made IS
  'One row per PDF a login asked for, for the limit over the last 60 minutes (WH-752, migration 314). Who and when only, nothing of the document. Removed after the ephemeral_auth retention days.';

CREATE FUNCTION public.operator_pdf_take(p_user_id uuid, p_limit integer) RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
  v_id uuid;
BEGIN
  IF p_user_id IS NULL OR p_limit IS NULL THEN
    RAISE EXCEPTION 'operator_pdf_take: a user and a limit are required' USING ERRCODE = '22004';
  END IF;
  -- One request of a login after the other, so that several at the same moment cannot pass the limit together.
  PERFORM pg_advisory_xact_lock(hashtextextended('pdfs_made:' || p_user_id::text, 0));
  -- clock_timestamp(): after the wait, now() would still be the moment this request began.
  IF (SELECT count(*) FROM warehouse_security.pdfs_made m
       WHERE m.user_id = p_user_id AND m.taken_at > clock_timestamp() - interval '60 minutes') < p_limit THEN
    INSERT INTO warehouse_security.pdfs_made(user_id, taken_at) VALUES (p_user_id, clock_timestamp()) RETURNING id INTO v_id;
  END IF;
  RETURN jsonb_build_object('success', true, 'data', jsonb_build_object('id', v_id));
END $function$;
ALTER FUNCTION public.operator_pdf_take(uuid, integer) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION public.operator_pdf_take(uuid, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.operator_pdf_take(uuid, integer) TO service_role;
COMMENT ON FUNCTION public.operator_pdf_take(uuid, integer) IS
  'WH-752 (migration 314): counts one PDF for this login and answers its id, or id null when the login has p_limit PDFs in the last 60 minutes. For the PDF functions of the server only.';

CREATE FUNCTION public.operator_pdf_give_back(p_id uuid) RETURNS jsonb
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
  DELETE FROM warehouse_security.pdfs_made m WHERE m.id = p_id;
  SELECT jsonb_build_object('success', true);
$function$;
ALTER FUNCTION public.operator_pdf_give_back(uuid) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION public.operator_pdf_give_back(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.operator_pdf_give_back(uuid) TO service_role;
COMMENT ON FUNCTION public.operator_pdf_give_back(uuid) IS
  'WH-752 (migration 314): takes a PDF off the count again when none came of the request. For the PDF functions of the server only.';

-- Written against run_database_retention as migrations 288 and 304 left it.
SELECT pg_temp.patch_function('warehouse_maintenance.run_database_retention(timestamptz, boolean)'::regprocedure, ARRAY[
$m$    GET DIAGNOSTICS affected = ROW_COUNT; result := result || jsonb_build_object('register_photo_reads', affected);
$m$,
$m$      'register_photo_reads', (SELECT count(*) FROM warehouse_security.register_photo_reads$m$
], ARRAY[
$m$    GET DIAGNOSTICS affected = ROW_COUNT; result := result || jsonb_build_object('register_photo_reads', affected);
    -- WH-752 (migration 314): the PDFs counted for the hourly limit.
    DELETE FROM warehouse_security.pdfs_made WHERE taken_at < auth_cutoff;
    GET DIAGNOSTICS affected = ROW_COUNT; result := result || jsonb_build_object('pdfs_made', affected);
$m$,
$m$      'pdfs_made', (SELECT count(*) FROM warehouse_security.pdfs_made WHERE taken_at < auth_cutoff),
      'register_photo_reads', (SELECT count(*) FROM warehouse_security.register_photo_reads$m$
]);

DROP FUNCTION pg_temp.after_authorize(text, text);
DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
