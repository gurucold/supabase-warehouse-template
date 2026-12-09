-- Statement and "Customer dues" take a customer's unmatched payments off what is due (WH-578, migration topic "dues subtract unmatched payments").
-- An unmatched payment is a row of public.payments with no invoice and a customer (the code calls it "unlinked").
--   unpaid    = what is due on the customer's live invoices, as worked out before this migration (unchanged)
--   unmatched = the customer's unmatched payments, never below 0
--   taken_off = the smaller of the two;  due = unpaid - taken_off;  advance = unmatched - taken_off
-- The due keeps its name: invoices_amount (the statement's figures, a dues row, the dues totals) is the lowered figure, so the order, the
-- "who is listed" rule, the totals and the Statement PDF follow with no second rule. New keys carry the rest: invoices_unpaid_amount,
-- unlinked_taken_off_amount and advance_paid_amount (null with Record payments off, where nothing is taken off). unlinked_paid_amount keeps
-- its meaning (all unmatched money, the plain sum). An invoice's own paid, due and status do not change.
-- get_customer_dues and get_customer_dues_for are not redefined (both read customer_dues_rows); get_customer_statement is patched by marker.

-- Section 1: the rule, in one place. Not an RPC: nothing is granted.
CREATE FUNCTION warehouse_security.due_after_unmatched(p_unpaid numeric, p_unmatched numeric) RETURNS TABLE(due numeric, taken_off numeric, advance numeric)
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'pg_catalog'
    AS $$
  SELECT (x.unpaid - LEAST(x.unpaid, x.unmatched))::numeric(14,2),
         LEAST(x.unpaid, x.unmatched)::numeric(14,2),
         (x.unmatched - LEAST(x.unpaid, x.unmatched))::numeric(14,2)
    FROM (SELECT GREATEST(COALESCE(p_unpaid, 0), 0) AS unpaid, GREATEST(COALESCE(p_unmatched, 0), 0) AS unmatched) x
$$;
ALTER FUNCTION warehouse_security.due_after_unmatched(numeric, numeric) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_security.due_after_unmatched(numeric, numeric) FROM PUBLIC;

-- Section 2: the statement's figures (migration 211). With Record payments on: the unpaid sum as before, then the rule.
CREATE OR REPLACE FUNCTION warehouse_security.customer_dues_figures(p_customer_id uuid, p_today date, p_rows boolean) RETURNS jsonb
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_left numeric(14,2);
  v_store numeric(14,2);
  v_left_rows jsonb;
  v_store_rows jsonb;
  v_no_rate jsonb;
  v_invoices numeric(14,2);
  v_unpaid numeric(14,2);
  v_taken_off numeric(14,2);
  v_advance numeric(14,2);
BEGIN
  WITH n AS MATERIALIZED (SELECT * FROM warehouse_security.not_invoiced_grns(p_customer_id, p_today, p_rows))
  SELECT COALESCE(sum(n.left_amount), 0), COALESCE(sum(n.store_amount), 0),
         COALESCE(jsonb_agg(jsonb_build_object('gr_id', n.gr_id, 'gr_no', n.gr_no, 'bags', n.left_bags, 'amount', n.left_amount)
                            ORDER BY n.gr_moment, n.gr_no, n.gr_id) FILTER (WHERE n.left_amount IS NOT NULL), '[]'::jsonb),
         COALESCE(jsonb_agg(jsonb_build_object('gr_id', n.gr_id, 'gr_no', n.gr_no, 'grn_date', n.grn_date,
                              'days_in_store', p_today - n.grn_date, 'bags', n.store_bags, 'amount', n.store_amount, 'lots', n.store_lots)
                            ORDER BY n.gr_moment, n.gr_no, n.gr_id) FILTER (WHERE n.store_amount IS NOT NULL), '[]'::jsonb),
         (SELECT COALESCE(jsonb_agg(DISTINCT to_jsonb(x)), '[]'::jsonb) FROM n n2 CROSS JOIN LATERAL unnest(n2.no_rate_lot_ids) x)
    INTO v_left, v_store, v_left_rows, v_store_rows, v_no_rate
    FROM n;

  IF warehouse_security.payments_enabled() THEN
    SELECT COALESCE(sum((warehouse_security.invoice_payment_state(i.id)->>'due_amount')::numeric), 0) INTO v_unpaid
      FROM public.invoice i WHERE i.customer_id = p_customer_id AND i.deleted_at IS NULL AND i.cancelled_at IS NULL;
    SELECT d.due, d.taken_off, d.advance INTO v_invoices, v_taken_off, v_advance
      FROM warehouse_security.due_after_unmatched(v_unpaid, warehouse_security.unlinked_payments_total(p_customer_id, NULL, NULL)) d;
  ELSE
    SELECT COALESCE(sum(i.total), 0) INTO v_invoices
      FROM public.invoice i WHERE i.customer_id = p_customer_id AND i.deleted_at IS NULL AND i.cancelled_at IS NULL
       AND i.inv_fin_year = warehouse_security.financial_year(p_today);
  END IF;

  RETURN jsonb_build_object('invoices_amount', v_invoices, 'not_invoiced_left', v_left, 'not_invoiced_in_store', v_store,
    'invoices_unpaid_amount', v_unpaid, 'unlinked_taken_off_amount', v_taken_off, 'advance_paid_amount', v_advance,
    'no_rate_lot_ids', v_no_rate,
    'left_rows', CASE WHEN p_rows THEN v_left_rows END, 'in_store_rows', CASE WHEN p_rows THEN v_store_rows END);
END $$;

-- Section 3: the dues rows (migration 211), the unmatched sum of every customer read once, set-based, and the rule applied to each row.
-- listed is the same rule on the lowered figure: a due, a left figure or an in-store figure above 0.
CREATE OR REPLACE FUNCTION warehouse_security.customer_dues_rows(p_customer_id uuid, p_today date, p_payments boolean, p_fin_year integer)
    RETURNS TABLE(customer_id uuid, listed boolean, lots bigint, figures jsonb)
    LANGUAGE sql STABLE
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    SET jit TO 'off'  -- as for not_invoiced_grns: JIT compilation would take longer than the read.
    AS $$
  WITH n AS MATERIALIZED (
    SELECT * FROM warehouse_security.not_invoiced_grns(p_customer_id, p_today, false)
  ), goods AS (
    SELECT n.customer_id, COALESCE(sum(n.left_amount), 0)::numeric(14,2) AS left_amount,
           COALESCE(sum(n.store_amount), 0)::numeric(14,2) AS store_amount
      FROM n GROUP BY n.customer_id
  ), no_rate AS (
    SELECT n.customer_id, count(DISTINCT x) AS lots FROM n CROSS JOIN LATERAL unnest(n.no_rate_lot_ids) x GROUP BY n.customer_id
  ), paid AS (
    SELECT p.invoice_id, sum(p.amount) AS amount FROM public.payments p WHERE p_payments AND p.invoice_id IS NOT NULL GROUP BY p.invoice_id
  ), unmatched AS (
    -- The same rows as unlinked_payments_total(customer, NULL, NULL): no invoice, a customer, every year and day.
    SELECT p.customer_id, sum(p.amount) AS amount FROM public.payments p
     WHERE p_payments AND p.invoice_id IS NULL AND p.customer_id IS NOT NULL
       AND (p_customer_id IS NULL OR p.customer_id = p_customer_id)
     GROUP BY p.customer_id
  ), invoices AS (
    -- Payments on: due on every live invoice, invoice_payment_state's due_amount (the total less what is paid, never below 0) worked
    -- out for all invoices at once. Payments off: the live invoices of the current financial year.
    SELECT i.customer_id,
           COALESCE(sum(CASE WHEN p_payments THEN GREATEST(COALESCE(i.total, 0)::numeric(12,2) - COALESCE(pd.amount, 0)::numeric(14,2), 0)
                             WHEN i.inv_fin_year = p_fin_year THEN i.total END), 0)::numeric(14,2) AS amount
      FROM public.invoice i
      LEFT JOIN paid pd ON pd.invoice_id = i.id
     WHERE i.deleted_at IS NULL AND i.cancelled_at IS NULL
       AND (p_customer_id IS NULL OR i.customer_id = p_customer_id)
     GROUP BY i.customer_id
  ), base AS (
    SELECT c.id, c.name, c.active, COALESCE(iv.amount, 0)::numeric(14,2) AS unpaid_amount, um.amount AS unmatched_amount,
           COALESCE(g.left_amount, 0)::numeric(14,2) AS left_amount, COALESCE(g.store_amount, 0)::numeric(14,2) AS store_amount,
           COALESCE(nr.lots, 0) AS lots
      FROM public.customers c
      LEFT JOIN invoices iv ON iv.customer_id = c.id
      LEFT JOIN unmatched um ON um.customer_id = c.id
      LEFT JOIN goods g ON g.customer_id = c.id
      LEFT JOIN no_rate nr ON nr.customer_id = c.id
     WHERE c.deleted_at IS NULL
       AND (p_customer_id IS NULL OR c.id = p_customer_id)
       AND (iv.customer_id IS NOT NULL OR g.customer_id IS NOT NULL OR c.id = p_customer_id)
  ), figures AS (
    -- Payments off: unmatched is read as nothing, so the due is the invoiced total as before.
    SELECT b.*, d.due, d.taken_off, d.advance
      FROM base b
      CROSS JOIN LATERAL warehouse_security.due_after_unmatched(b.unpaid_amount, CASE WHEN p_payments THEN b.unmatched_amount END) d
  )
  SELECT f.id, f.due > 0 OR f.left_amount > 0 OR f.store_amount > 0, f.lots,
         jsonb_build_object('customer_id', f.id, 'name', f.name, 'active', f.active,
           'invoices_amount', f.due, 'not_invoiced_left', f.left_amount,
           'not_invoiced_in_store', f.store_amount, 'lots_without_rate', f.lots,
           -- All unmatched money, as before: shown beside the figures, the plain sum.
           'unlinked_paid_amount', CASE WHEN p_payments THEN COALESCE(f.unmatched_amount, 0)::numeric(14,2) END,
           'invoices_unpaid_amount', CASE WHEN p_payments THEN f.unpaid_amount END,
           'unlinked_taken_off_amount', CASE WHEN p_payments THEN f.taken_off END,
           'advance_paid_amount', CASE WHEN p_payments THEN f.advance END)
    FROM figures f
$$;

-- Section 4: the statement carries the three new keys beside unlinked_paid_amount. Its figures.invoices_amount already comes from
-- customer_dues_figures. The marker (the unlinked_paid_amount line) is found once and kept; the keys are added after it.
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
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

SELECT pg_temp.patch_function('public.get_customer_statement(uuid)'::regprocedure, ARRAY[
$m$    'unlinked_paid_amount', CASE WHEN v_payments THEN warehouse_security.unlinked_payments_total(p_customer_id, NULL, NULL)::numeric(14,2) END,$m$
], ARRAY[
$m$    'unlinked_paid_amount', CASE WHEN v_payments THEN warehouse_security.unlinked_payments_total(p_customer_id, NULL, NULL)::numeric(14,2) END,
    'invoices_unpaid_amount', v_fig->'invoices_unpaid_amount', 'unlinked_taken_off_amount', v_fig->'unlinked_taken_off_amount',
    'advance_paid_amount', v_fig->'advance_paid_amount',  -- WH-578$m$
]);

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
