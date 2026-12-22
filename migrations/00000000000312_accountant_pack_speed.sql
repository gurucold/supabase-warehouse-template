-- Migration 312 (topic "accountant_pack_speed", WH-745): the accountant pack reads only the lots that can have a figure, shares each tax figure
-- of an invoice once, and India's date is no longer a slow function. Faults M3, M4 and L9 of the speed review. No figure changes.
--
--  1. L9: warehouse_security.business_date (called about 650,000 times in one pack) carried SET search_path, so PostgreSQL ran it as a function
--     for every row instead of writing its one expression into the query. The setting goes, and the body names its schema instead, as
--     business_day_start beside it does; the expression is the same. invoice_label and financial_year, one-line functions of the same form that
--     the lists and reports call for every row, lose the setting too (as migration 211 did for three others). None of the three is used in an
--     index, a constraint, a policy or a view; all stay executable by supabase_admin only.
--  2. M3: the stock part worked out every lot ever received, also those emptied years ago, whatever the period. It now reads a lot only when it
--     has stock now, was received in the period, or was dispatched since the period's first day: every other lot had 0 at the start, got
--     nothing and sent nothing, and was dropped at the end before. The dispatches are added up once for all lots instead of once for each.
--     Days are compared as moments (the period's limits in India), which is the same as comparing dates.
--  3. M4: accountant_pack_documents worked out the four tax splits of an invoice wherever a result was read, about 12 times for an ordinary one.
--     Each is now worked out once, and only when the invoice has that amount; a split nobody reads (IGST of a sale inside the state, the single
--     tax figure of a document with GST details) is left out.
--
-- Written against get_accountant_pack and accountant_pack_documents of migration 204. No answer, grant or signature changes.

CREATE OR REPLACE FUNCTION warehouse_security.business_date(moment timestamp with time zone) RETURNS date
    LANGUAGE sql STABLE
    AS $$
  SELECT CAST(pg_catalog.timezone('Asia/Kolkata', moment) AS pg_catalog.date)
$$;
COMMENT ON FUNCTION warehouse_security.business_date(timestamptz) IS
  'The calendar day in India of a moment. Without SET search_path on purpose (WH-745): with it PostgreSQL cannot write the expression into the query, and every row costs a function call.';
ALTER FUNCTION warehouse_security.invoice_label(text, bigint) RESET search_path;
ALTER FUNCTION warehouse_security.financial_year(date) RESET search_path;

DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-745 (migration 312)' IN v_def) > 0 THEN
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

SELECT pg_temp.patch_function('warehouse_security.accountant_pack_documents(date, date)'::regprocedure, ARRAY[
$m$  sp AS (
$m$,
$m$           warehouse_security.accountant_split(d.cgst_amount, s.weights) AS cgst,
           warehouse_security.accountant_split(d.sgst_amount, s.weights) AS sgst,
           warehouse_security.accountant_split(d.igst_amount, s.weights) AS igst,
           warehouse_security.accountant_split(d.tax_amount, s.weights) AS tax
$m$
], ARRAY[
$m$  -- WH-745 (migration 312): MATERIALIZED, so that each split is worked out once for a document and not again wherever it is read; one that is
  -- not read below (a head without an amount, the single figure of a document that has heads) is not worked out at all.
  sp AS MATERIALIZED (
$m$,
$m$           CASE WHEN d.doc_type IS DISTINCT FROM 'invoice' AND d.cgst_amount IS NOT NULL
                THEN warehouse_security.accountant_split(d.cgst_amount, s.weights) END AS cgst,
           CASE WHEN d.doc_type IS DISTINCT FROM 'invoice' AND d.sgst_amount IS NOT NULL
                THEN warehouse_security.accountant_split(d.sgst_amount, s.weights) END AS sgst,
           CASE WHEN d.doc_type IS DISTINCT FROM 'invoice' AND d.igst_amount IS NOT NULL
                THEN warehouse_security.accountant_split(d.igst_amount, s.weights) END AS igst,
           CASE WHEN d.doc_type = 'invoice' THEN warehouse_security.accountant_split(d.tax_amount, s.weights) END AS tax
$m$
]);

SELECT pg_temp.patch_function('public.get_accountant_pack(date, date)'::regprocedure, ARRAY[
$m$  -- Stock by GRN line: start (received before From, less dispatches before From), received and sent in the period, end.
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'customer_name', y.customer_name,$m$,
$m$    FROM (SELECT gt.id, COALESCE(c.name, g.customer_name) AS customer_name, g.gr_no, z.grn_day, gt.item_name, gt.packaging,
                 gt.package_mark, gt.weight, g.import_batch_id IS NOT NULL AS imported,
                 CASE WHEN z.grn_day < p_from THEN gt.qty - s.before_from ELSE 0 END AS start_bags,
                 CASE WHEN z.grn_day >= p_from THEN gt.qty ELSE 0 END AS received_bags,
                 s.in_period AS sent_bags
            FROM public.goodsreceived_trl gt
            JOIN public.goodsreceived g ON g.id = gt.gr_id
            LEFT JOIN public.customers c ON c.id = g.customer_id
            CROSS JOIN LATERAL (SELECT warehouse_security.business_date(g.date) AS grn_day) z
            CROSS JOIN LATERAL (
              SELECT COALESCE(sum(dt.disp_qty) FILTER (WHERE warehouse_security.business_date(d.disp_date) < p_from), 0)::integer AS before_from,
                     COALESCE(sum(dt.disp_qty) FILTER (WHERE warehouse_security.business_date(d.disp_date) BETWEEN p_from AND p_to), 0)::integer AS in_period
                FROM public.dispatch_trl dt
                JOIN public.dispatch d ON d.id = dt.disp_id
               WHERE dt.gr_trl_id = gt.id AND d.deleted_at IS NULL AND d.disp_date < v_end) s
           WHERE g.deleted_at IS NULL AND g.date < v_end) y
$m$
], ARRAY[
$m$  -- Stock by GRN line: start (received before From, less dispatches before From), received and sent in the period, end.
  -- WH-745 (migration 312): only lots that can have a figure are read: in stock now, received in the period, or dispatched since From. A dispatch
  -- without a date is not counted below, so its lots are looked at too. v_start and v_end are the first moment of From and of the day after To.
  WITH moved AS (
    SELECT DISTINCT dt.gr_trl_id AS id
      FROM public.dispatch d
      JOIN public.dispatch_trl dt ON dt.disp_id = d.id
     WHERE d.deleted_at IS NULL AND (d.disp_date >= v_start OR d.disp_date IS NULL)),
  lots AS MATERIALIZED (
    SELECT gt.id, COALESCE(c.name, g.customer_name) AS customer_name, g.gr_no, warehouse_security.business_date(g.date) AS grn_day,
           gt.item_name, gt.packaging, gt.package_mark, gt.weight, gt.qty, g.import_batch_id IS NOT NULL AS imported,
           g.date >= v_start AS received_in_period
      FROM public.goodsreceived_trl gt
      JOIN public.goodsreceived g ON g.id = gt.gr_id
      LEFT JOIN public.customers c ON c.id = g.customer_id
      LEFT JOIN moved m ON m.id = gt.id
     WHERE g.deleted_at IS NULL AND g.date < v_end
       AND (gt.stock <> 0 OR g.date >= v_start OR m.id IS NOT NULL)),
  sent AS (
    SELECT dt.gr_trl_id AS id,
           COALESCE(sum(dt.disp_qty) FILTER (WHERE d.disp_date < v_start), 0)::integer AS before_from,
           COALESCE(sum(dt.disp_qty) FILTER (WHERE d.disp_date >= v_start), 0)::integer AS in_period
      FROM lots l
      JOIN public.dispatch_trl dt ON dt.gr_trl_id = l.id
      JOIN public.dispatch d ON d.id = dt.disp_id
     WHERE d.deleted_at IS NULL AND d.disp_date < v_end
     GROUP BY dt.gr_trl_id)
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'customer_name', y.customer_name,$m$,
$m$    FROM (SELECT l.id, l.customer_name, l.gr_no, l.grn_day, l.item_name, l.packaging, l.package_mark, l.weight, l.imported,
                 CASE WHEN l.received_in_period THEN 0 ELSE l.qty - COALESCE(s.before_from, 0) END AS start_bags,
                 CASE WHEN l.received_in_period THEN l.qty ELSE 0 END AS received_bags,
                 COALESCE(s.in_period, 0) AS sent_bags
            FROM lots l
            LEFT JOIN sent s ON s.id = l.id) y
$m$
]);

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
