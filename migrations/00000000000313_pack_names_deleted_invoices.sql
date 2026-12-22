-- Migration 313 (topic "pack_names_deleted_invoices", WH-746): the accountant pack names the invoices of earlier periods that were deleted in its
-- period, and gives missing numbers as ranges. Faults S10 (security review) and W3 (speed review).
--
--  1. S10: an invoice the accountant had booked from an earlier pack and that was then deleted appeared nowhere in the next pack: its row is
--     gone, and every list of the pack starts from public.invoice. get_accountant_pack answers a new key, deleted_earlier: one entry for each
--     invoice that the history log (public.audit_log) shows as deleted in the period and that is dated before it:
--       {number, date, customer_name, total, deleted_on, number_used_again}
--     from the row as it was when it was deleted. An invoice that was moved into the period first (its date changed) and then deleted belongs to
--     an earlier period all the same: it is named with the number and date it had before. An invoice dated in the period is not named.
--     number_used_again: another invoice of that financial year carries the full number now (a deleted number may be given again).
--     The pack cannot know whether an earlier pack was handed over; one named too many does no harm. A period in which nothing happened but
--     such a deletion is no longer refused as NOTHING_IN_PERIOD.
--  2. W3: missing_numbers listed every single number between the lowest and the highest of the period, so one mistyped number (12501250 for
--     1250), or numbers that begin with the year, made the answer enormous or ran into the time limit. The gaps are now read from the numbers
--     that exist. A single missing number stays a text ("1251"); two or more in a row are {first, last, count}.
--
-- The two Tally files carry nothing of a deletion; the README of the pack says what the accountant has to do.
-- Written against get_accountant_pack as migration 312 left it. No grant or signature changes; generate-accountant-pack is the only reader.

DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-746 (migration 313)' IN v_def) > 0 THEN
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

SELECT pg_temp.patch_function('public.get_accountant_pack(date, date)'::regprocedure, ARRAY[
$m$  v_changed jsonb;
$m$,
$m$  v_cancellations := warehouse_security.accountant_pack_cancellations(p_from, p_to, v_now);
$m$,
$m$  IF jsonb_array_length(v_documents) = 0 AND jsonb_array_length(v_cancellations) = 0
$m$,
$m$  -- Missing numbers: per year and prefix, each number between the period's lowest and highest that no invoice of that year holds.
  SELECT COALESCE(jsonb_agg(warehouse_security.invoice_label(m.inv_prefix, m.n) ORDER BY m.inv_fin_year, m.inv_prefix, m.n), '[]'::jsonb)
$m$,
$m$    FROM (SELECT b.inv_fin_year, b.inv_prefix, gs.n
$m$,
$m$            CROSS JOIN LATERAL generate_series(b.lo, b.hi) gs(n)
           WHERE NOT EXISTS (SELECT 1 FROM public.invoice h
                              WHERE h.inv_fin_year = b.inv_fin_year AND h.inv_no = gs.n AND h.deleted_at IS NULL)) m;
$m$,
$m$    'changed_earlier', v_changed,
$m$
], ARRAY[
$m$  v_changed jsonb;
  v_deleted jsonb;
$m$,
$m$  v_cancellations := warehouse_security.accountant_pack_cancellations(p_from, p_to, v_now);

  -- WH-746 (migration 313): invoices of earlier periods deleted in this one, from the history log (the rows themselves are gone). gone: the
  -- deletions, with the row as it was then (one already marked as deleted before does not count). moved: such an
  -- invoice as it was when the period began, when its date was moved into the period since (it cannot be dated in the future, so the change
  -- itself lies in the period, too).
  WITH gone AS MATERIALIZED (
    SELECT a.old_data->>'id' AS id, a.created_at, (a.old_data->>'inv_date')::timestamptz AS inv_date, a.old_data->>'inv_prefix' AS inv_prefix,
           (a.old_data->>'inv_no')::bigint AS inv_no, (a.old_data->>'inv_fin_year')::integer AS inv_fin_year,
           (a.old_data->>'customer_id')::uuid AS customer_id, a.old_data->>'customer_name' AS customer_name,
           (a.old_data->>'total')::numeric AS total
      FROM public.audit_log a
     WHERE a.table_name = 'invoice' AND a.action = 'DELETE' AND a.created_at >= v_start AND a.created_at < v_end
       AND a.old_data->>'deleted_at' IS NULL),
  moved AS (
    SELECT DISTINCT ON (a.old_data->>'id') a.old_data->>'id' AS id, (a.old_data->>'inv_date')::timestamptz AS inv_date,
           a.old_data->>'inv_prefix' AS inv_prefix, (a.old_data->>'inv_no')::bigint AS inv_no,
           (a.old_data->>'inv_fin_year')::integer AS inv_fin_year
      FROM public.audit_log a
     WHERE a.table_name = 'invoice' AND a.action = 'UPDATE' AND a.created_at >= v_start AND a.created_at < v_end
       AND EXISTS (SELECT 1 FROM gone g WHERE g.inv_date >= v_start AND g.id = a.old_data->>'id')
       AND (a.old_data->>'inv_date')::timestamptz < v_start
     ORDER BY a.old_data->>'id', a.created_at),
  named AS (
    SELECT g.created_at, g.customer_id, g.customer_name, g.total,
           CASE WHEN m.id IS NULL THEN g.inv_date ELSE m.inv_date END AS inv_date,
           COALESCE(CASE WHEN m.id IS NULL THEN g.inv_prefix ELSE m.inv_prefix END, '') AS inv_prefix,
           CASE WHEN m.id IS NULL THEN g.inv_no ELSE m.inv_no END AS inv_no,
           CASE WHEN m.id IS NULL THEN g.inv_fin_year ELSE m.inv_fin_year END AS inv_fin_year
      FROM gone g
      LEFT JOIN moved m ON m.id = g.id
     WHERE g.inv_date < v_start OR m.id IS NOT NULL)
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'number', warehouse_security.invoice_label(n.inv_prefix, n.inv_no),
           'date', to_char(warehouse_security.business_date(n.inv_date), 'YYYY-MM-DD'),
           'customer_name', COALESCE(c.name, n.customer_name), 'total', n.total,
           'deleted_on', to_char(warehouse_security.business_date(n.created_at), 'YYYY-MM-DD'),
           'number_used_again', EXISTS (SELECT 1 FROM public.invoice h
                                         WHERE h.inv_fin_year = n.inv_fin_year AND h.inv_no = n.inv_no AND h.inv_prefix = n.inv_prefix
                                           AND h.deleted_at IS NULL))
         ORDER BY n.inv_date, n.inv_prefix, n.inv_no, n.created_at), '[]'::jsonb)
    INTO v_deleted
    FROM named n
    LEFT JOIN public.customers c ON c.id = n.customer_id;
$m$,
$m$  IF jsonb_array_length(v_documents) = 0 AND jsonb_array_length(v_cancellations) = 0 AND jsonb_array_length(v_deleted) = 0
$m$,
$m$  -- Missing numbers: per year and prefix, the gaps between the period's lowest and highest number that no invoice of that year fills. WH-746
  -- (migration 313): read from the numbers that exist, so a jump of millions costs nothing; one number as a text, more in a row as a range.
  SELECT COALESCE(jsonb_agg(CASE WHEN m.n = 1 THEN to_jsonb(warehouse_security.invoice_label(m.inv_prefix, m.first_no))
                                 ELSE jsonb_build_object('first', warehouse_security.invoice_label(m.inv_prefix, m.first_no),
                                                         'last', warehouse_security.invoice_label(m.inv_prefix, m.last_no), 'count', m.n) END
                            ORDER BY m.inv_fin_year, m.inv_prefix, m.first_no), '[]'::jsonb)
$m$,
$m$    FROM (SELECT b.inv_fin_year, b.inv_prefix, h.inv_no + 1 AS first_no, h.next_no - 1 AS last_no, h.next_no - h.inv_no - 1 AS n
$m$,
$m$            CROSS JOIN LATERAL (SELECT i.inv_no, lead(i.inv_no) OVER (ORDER BY i.inv_no) AS next_no
                                  FROM public.invoice i
                                 WHERE i.inv_fin_year = b.inv_fin_year AND i.inv_no BETWEEN b.lo AND b.hi AND i.deleted_at IS NULL) h
           WHERE h.next_no > h.inv_no + 1) m;
$m$,
$m$    'changed_earlier', v_changed,
    'deleted_earlier', v_deleted,
$m$
]);

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
