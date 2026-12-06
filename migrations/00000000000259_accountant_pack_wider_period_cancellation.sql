-- WH-203: Count a later pack whose period covers c.doc_date (e.g. a wider quarterly pack ending strictly after the
-- pre-cancel pack) as having already carried the cancellation, while keeping WH-158 criterion 14 (re-running the
-- same pre-cancel period still lets the next period carry it).
--
-- Topic migration (unnumbered until assembly for main). Replaces only warehouse_security.accountant_pack_cancellations
-- from migration 204; safe to re-run, no new role, no pg_temp helper.

CREATE OR REPLACE FUNCTION warehouse_security.accountant_pack_cancellations(p_from date, p_to date, p_now timestamptz) RETURNS jsonb
    LANGUAGE sql STABLE
    SET search_path TO 'pg_catalog', 'public'
    AS $$
  WITH k AS (SELECT interval '10 minutes' AS slack),
  c AS (
    SELECT i.id, i.doc_type, i.inv_prefix, i.inv_no, warehouse_security.business_date(i.inv_date) AS doc_date,
           i.cancelled_at, warehouse_security.business_date(i.cancelled_at) AS cancelled_on,
           i.customer_id, COALESCE(cu.name, i.customer_name) AS customer_name
      FROM public.invoice i
      LEFT JOIN public.customers cu ON cu.id = i.customer_id
     WHERE i.cancelled_at IS NOT NULL AND i.cancelled_at <= p_now
       AND i.deleted_at IS NULL AND i.import_batch_id IS NULL
       AND i.inv_date < ((p_to + 1)::timestamp AT TIME ZONE 'Asia/Kolkata')),
  r AS (
    SELECT c.*,
           CASE WHEN c.doc_date BETWEEN p_from AND p_to THEN 'in_period'
                WHEN c.doc_date < p_from AND c.cancelled_on BETWEEN p_from AND p_to THEN 'cancelled_in_period'
                WHEN c.doc_date < p_from
                 -- A recorded pack covering its date, made before the cancel (10 minutes' slack: a pack made while the cancel was
                 -- committing still counts as before it), and no pack ending before From made after the cancel (with the same slack)
                 -- carried it already (either a between-pack after doc_date, or a pack ending strictly after a's period_to).
                 AND EXISTS (SELECT 1 FROM warehouse_security.accountant_packs a, k
                              WHERE a.period_from <= c.doc_date AND a.period_to >= c.doc_date
                                AND a.made_at < c.cancelled_at + k.slack AND a.made_at <= p_now
                                AND NOT EXISTS (SELECT 1 FROM warehouse_security.accountant_packs b
                                                 WHERE b.period_to < p_from
                                                   AND b.made_at > c.cancelled_at + k.slack AND b.made_at <= p_now
                                                   AND (b.period_from > c.doc_date OR b.period_to > a.period_to)))
                THEN 'exported' END AS reason
      FROM c)
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', r.id, 'doc_type', r.doc_type, 'number', warehouse_security.invoice_label(r.inv_prefix, r.inv_no),
           'date', to_char(r.doc_date, 'YYYY-MM-DD'), 'cancelled_on', to_char(r.cancelled_on, 'YYYY-MM-DD'),
           'customer_id', r.customer_id, 'customer_name', r.customer_name, 'reason', r.reason)
         ORDER BY r.doc_date, r.inv_prefix, r.inv_no), '[]'::jsonb)
    FROM r WHERE r.reason IS NOT NULL
$$;
ALTER FUNCTION warehouse_security.accountant_pack_cancellations(date, date, timestamptz) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_security.accountant_pack_cancellations(date, date, timestamptz) FROM PUBLIC, anon, authenticated, service_role;
