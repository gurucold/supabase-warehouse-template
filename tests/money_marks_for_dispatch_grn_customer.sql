-- WH-548, topic migration "money marks for dispatch GRN customer":
-- Changing a dispatch or dispatch_trl row emits 'money' stale marks in warehouse_sync.change_log for BOTH the
-- dispatch's customer (Y) AND every affected line's GRN customer (X), deduplicated with no NULLs:
--   1. Cross-customer dispatch UPDATE (e.g. disp_date) marks Y and X (and X1, X2 for multi-GRN; deduplicated when
--      two lines share one GRN customer).
--   2. Cross-customer dispatch soft-delete (deleted_at = now()) marks Y and X.
--   3. dispatch_trl INSERT, UPDATE (changing gr_id from X1 to X2, or changing disp_qty), and DELETE mark both old
--      and new GRN customers (o->>'gr_id', n->>'gr_id') as well as Y.
--   4. Own-customer dispatch (Y's dispatch carrying only Y's lot) emits a single deduplicated 'money' mark for Y.
--   5. warehouse_sync.caller_log delivers each emitted mark to the matching customer account and admin, never staff
--      or an unrelated customer.
-- Fictional data (98888895xx); runs only in migrations.sh's disposable, network-disabled database. All rows roll back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.mm548_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF NOT COALESCE(ok, false) THEN
    RAISE EXCEPTION 'money marks for dispatch GRN customer: %', label;
  END IF;
END $$;

CREATE FUNCTION pg_temp.mm548_expect_marks(label text, expected uuid[], all_customers uuid[]) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  cur_xid xid8 := pg_current_xact_id();
  nxt_xid xid8 := warehouse_sync.next_xid(cur_xid);
  got_keys text[];
  want_keys text[];
  got_count integer;
  bad_rows integer;
  c uuid;
  c_count integer;
  admin_keys text[];
  staff_count integer;
BEGIN
  SELECT COALESCE(array_agg(u::text ORDER BY u::text), '{}')
    INTO want_keys
    FROM (SELECT DISTINCT x AS u FROM unnest(expected) x WHERE x IS NOT NULL) t;

  SELECT count(*),
         count(*) FILTER (
           WHERE row_key IS NULL
              OR old_customer IS NULL
              OR new_customer IS NULL
              OR op <> 'U'
              OR old_customer::text <> row_key
              OR new_customer::text <> row_key
         ),
         COALESCE(array_agg(row_key ORDER BY row_key), '{}')
    INTO got_count, bad_rows, got_keys
    FROM warehouse_sync.change_log
   WHERE xid = cur_xid AND tbl = 'money';

  PERFORM pg_temp.mm548_assert(
    bad_rows = 0,
    format('%s: money rows in change_log must have non-null matching row_key/old_customer/new_customer and op=U (bad=%s)', label, bad_rows)
  );
  PERFORM pg_temp.mm548_assert(
    got_count = cardinality(want_keys) AND got_keys = want_keys,
    format('%s: expected deduplicated money marks %s (count=%s), got %s (count=%s)',
           label, want_keys, cardinality(want_keys), got_keys, got_count)
  );

  SELECT COALESCE(array_agg(row_key ORDER BY row_key), '{}')
    INTO admin_keys
    FROM warehouse_sync.caller_log('admin', NULL, cur_xid, nxt_xid, 100)
   WHERE tbl = 'money';
  PERFORM pg_temp.mm548_assert(
    admin_keys = want_keys,
    format('%s: admin caller_log expected %s, got %s', label, want_keys, admin_keys)
  );

  SELECT count(*)
    INTO staff_count
    FROM warehouse_sync.caller_log('staff', NULL, cur_xid, nxt_xid, 100)
   WHERE tbl = 'money';
  PERFORM pg_temp.mm548_assert(
    staff_count = 0,
    format('%s: staff caller_log must receive 0 money marks, got %s', label, staff_count)
  );

  FOREACH c IN ARRAY all_customers LOOP
    SELECT count(*)
      INTO c_count
      FROM warehouse_sync.caller_log('customer', ARRAY[c], cur_xid, nxt_xid, 100)
     WHERE tbl = 'money' AND row_key = c::text;
    IF c = ANY (expected) THEN
      PERFORM pg_temp.mm548_assert(
        c_count = 1,
        format('%s: customer %s must see 1 money mark in caller_log, got %s', label, c, c_count)
      );
    ELSE
      PERFORM pg_temp.mm548_assert(
        c_count = 0,
        format('%s: unrelated customer %s must see 0 money marks in caller_log, got %s', label, c, c_count)
      );
    END IF;
  END LOOP;
END $$;

-- Premise: migrations.sh runs test_files with invoice_as_goods_leave = false so sync_grn_invoiced does not emit
-- secondary goodsreceived updates that would mask dispatch/dispatch_trl trigger behaviour.
SELECT pg_temp.mm548_assert(
  NOT warehouse_security.invoice_as_goods_leave(),
  'premise: invoice_as_goods_leave must be false in this suite'
);

-- Fixture: receiver customer Y, GRN owner customers X1 and X2, bystander customer Z.
INSERT INTO public.customers(name, mobile) VALUES
  ('Money Mark Receiver Y',  '9888889511'),
  ('Money Mark Owner X1',    '9888889512'),
  ('Money Mark Owner X2',    '9888889513'),
  ('Money Mark Bystander Z', '9888889514');
SELECT id AS cust_y  FROM public.customers WHERE mobile = '9888889511' \gset
SELECT id AS cust_x1 FROM public.customers WHERE mobile = '9888889512' \gset
SELECT id AS cust_x2 FROM public.customers WHERE mobile = '9888889513' \gset
SELECT id AS cust_z  FROM public.customers WHERE mobile = '9888889514' \gset

INSERT INTO public.items(name, packaging) VALUES ('Money Mark 548 Garlic', 'Bag') RETURNING id AS garlic \gset

INSERT INTO public.goodsreceived(gr_no, customer_id, customer_name, date, registration, sender_name, supervisor_name, pricing_mode) VALUES
  ('MM548X1', :'cust_x1', 'Money Mark Owner X1',   '2025-06-05 10:00:00+05:30', 'GJ01MM1001', 'Sender X1', 'Sup X1', 'MONTHLY'),
  ('MM548X2', :'cust_x2', 'Money Mark Owner X2',   '2025-06-05 11:00:00+05:30', 'GJ01MM1002', 'Sender X2', 'Sup X2', 'MONTHLY'),
  ('MM548Y1', :'cust_y',  'Money Mark Receiver Y', '2025-06-06 10:00:00+05:30', 'GJ01MM1003', 'Sender Y1', 'Sup Y1', 'MONTHLY');
SELECT id AS grn_x1 FROM public.goodsreceived WHERE gr_no = 'MM548X1' \gset
SELECT id AS grn_x2 FROM public.goodsreceived WHERE gr_no = 'MM548X2' \gset
SELECT id AS grn_y  FROM public.goodsreceived WHERE gr_no = 'MM548Y1' \gset

INSERT INTO public.goodsreceived_trl(gr_id, item_id, item_name, packaging, qty, stock, weight, rack, package_mark)
  SELECT g.id, :'garlic', 'Money Mark 548 Garlic', 'Bag', v.qty, v.stock, 50, v.rack, v.mark
  FROM public.goodsreceived g
  JOIN (VALUES
    ('MM548X1', 60, 40, 'MRX1', 'MMX1A'),
    ('MM548X1', 50, 35, 'MRX2', 'MMX1B'),
    ('MM548X1', 25, 20, 'MRX4', 'MMX1C'),
    ('MM548X2', 40, 30, 'MRX3', 'MMX2A'),
    ('MM548Y1', 30, 20, 'MRY1', 'MMYY1'),
    ('MM548Y1', 15, 15, 'MRY2', 'MMYY2')
  ) v(gr_no, qty, stock, rack, mark) ON v.gr_no = g.gr_no;
SELECT id AS lot_x1a FROM public.goodsreceived_trl WHERE package_mark = 'MMX1A' \gset
SELECT id AS lot_x1b FROM public.goodsreceived_trl WHERE package_mark = 'MMX1B' \gset
SELECT id AS lot_x1c FROM public.goodsreceived_trl WHERE package_mark = 'MMX1C' \gset
SELECT id AS lot_x2a FROM public.goodsreceived_trl WHERE package_mark = 'MMX2A' \gset
SELECT id AS lot_y1  FROM public.goodsreceived_trl WHERE package_mark = 'MMYY1' \gset
SELECT id AS lot_y2  FROM public.goodsreceived_trl WHERE package_mark = 'MMYY2' \gset

-- Dispatches (all made for Y):
--   D_CROSS: carries 1 lot from X1
--   D_MULTI: carries 1 lot from X1 and 1 lot from X2
--   D_SAME_GRN_CUST: carries 2 lots from X1 (verifies deduplication)
--   D_OWN: carries 1 lot from Y only
INSERT INTO public.dispatch(disp_no, disp_date, customer_id, customer_name, registration, note, supervisor_name) VALUES
  ('MM548DC', '2025-06-10 10:00:00+05:30', :'cust_y', 'Money Mark Receiver Y', 'GJ01MD0001', 'Cross single', 'Sup D'),
  ('MM548DM', '2025-06-11 10:00:00+05:30', :'cust_y', 'Money Mark Receiver Y', 'GJ01MD0002', 'Cross multi',  'Sup D'),
  ('MM548DS', '2025-06-12 10:00:00+05:30', :'cust_y', 'Money Mark Receiver Y', 'GJ01MD0003', 'Same cust 2',  'Sup D'),
  ('MM548DO', '2025-06-13 10:00:00+05:30', :'cust_y', 'Money Mark Receiver Y', 'GJ01MD0004', 'Own only',     'Sup D');
SELECT id AS d_cross FROM public.dispatch WHERE disp_no = 'MM548DC' \gset
SELECT id AS d_multi FROM public.dispatch WHERE disp_no = 'MM548DM' \gset
SELECT id AS d_same  FROM public.dispatch WHERE disp_no = 'MM548DS' \gset
SELECT id AS d_own   FROM public.dispatch WHERE disp_no = 'MM548DO' \gset

INSERT INTO public.dispatch_trl(gr_id, gr_trl_id, disp_id, disp_qty) VALUES
  (:'grn_x1', :'lot_x1a', :'d_cross', 10),
  (:'grn_x1', :'lot_x1b', :'d_multi',  8),
  (:'grn_x2', :'lot_x2a', :'d_multi',  6),
  (:'grn_x1', :'lot_x1a', :'d_same',   4),
  (:'grn_x1', :'lot_x1b', :'d_same',   5),
  (:'grn_y',  :'lot_y1',  :'d_own',    7);

-- 1. Cross-customer dispatch UPDATE (disp_date): marks both Y and X1, deduplicated with no NULLs.
DELETE FROM warehouse_sync.change_log;
UPDATE public.dispatch SET disp_date = disp_date + interval '1 day' WHERE id = :'d_cross';
SELECT pg_temp.mm548_expect_marks(
  '1. cross-customer dispatch disp_date UPDATE',
  ARRAY[:'cust_y'::uuid, :'cust_x1'::uuid],
  ARRAY[:'cust_y'::uuid, :'cust_x1'::uuid, :'cust_x2'::uuid, :'cust_z'::uuid]
);

-- 2. Cross-customer dispatch soft-delete (deleted_at = now()): marks both Y and X1.
DELETE FROM warehouse_sync.change_log;
UPDATE public.dispatch SET deleted_at = now() WHERE id = :'d_cross';
SELECT pg_temp.mm548_expect_marks(
  '2a. cross-customer dispatch soft-delete',
  ARRAY[:'cust_y'::uuid, :'cust_x1'::uuid],
  ARRAY[:'cust_y'::uuid, :'cust_x1'::uuid, :'cust_x2'::uuid, :'cust_z'::uuid]
);
DELETE FROM warehouse_sync.change_log;
UPDATE public.dispatch SET deleted_at = NULL WHERE id = :'d_cross';
SELECT pg_temp.mm548_expect_marks(
  '2b. cross-customer dispatch un-delete',
  ARRAY[:'cust_y'::uuid, :'cust_x1'::uuid],
  ARRAY[:'cust_y'::uuid, :'cust_x1'::uuid, :'cust_x2'::uuid, :'cust_z'::uuid]
);

-- 3. Multi-GRN cross-customer dispatch UPDATE (disp_date): marks Y, X1, and X2.
DELETE FROM warehouse_sync.change_log;
UPDATE public.dispatch SET disp_date = disp_date + interval '1 day' WHERE id = :'d_multi';
SELECT pg_temp.mm548_expect_marks(
  '3a. multi-GRN cross-customer dispatch disp_date UPDATE',
  ARRAY[:'cust_y'::uuid, :'cust_x1'::uuid, :'cust_x2'::uuid],
  ARRAY[:'cust_y'::uuid, :'cust_x1'::uuid, :'cust_x2'::uuid, :'cust_z'::uuid]
);

-- 3b. Cross-customer dispatch with two lots from the same GRN customer (X1): marks Y and X1 once each (2 rows, not 3).
DELETE FROM warehouse_sync.change_log;
UPDATE public.dispatch SET disp_date = disp_date + interval '1 day' WHERE id = :'d_same';
SELECT pg_temp.mm548_expect_marks(
  '3b. same-GRN-customer multi-lot dispatch disp_date UPDATE',
  ARRAY[:'cust_y'::uuid, :'cust_x1'::uuid],
  ARRAY[:'cust_y'::uuid, :'cust_x1'::uuid, :'cust_x2'::uuid, :'cust_z'::uuid]
);

-- 4. dispatch_trl INSERT, UPDATE (gr_id X1 -> X2, and disp_qty), and DELETE.
DELETE FROM warehouse_sync.change_log;
INSERT INTO public.dispatch_trl(gr_id, gr_trl_id, disp_id, disp_qty)
  VALUES (:'grn_x1', :'lot_x1c', :'d_cross', 3)
  RETURNING id AS dt_probe \gset
SELECT pg_temp.mm548_expect_marks(
  '4a. dispatch_trl INSERT (X1 lot on Y dispatch)',
  ARRAY[:'cust_y'::uuid, :'cust_x1'::uuid],
  ARRAY[:'cust_y'::uuid, :'cust_x1'::uuid, :'cust_x2'::uuid, :'cust_z'::uuid]
);

DELETE FROM warehouse_sync.change_log;
UPDATE public.dispatch_trl
   SET gr_id = :'grn_x2', gr_trl_id = :'lot_x2a'
 WHERE id = :'dt_probe';
SELECT pg_temp.mm548_expect_marks(
  '4b. dispatch_trl UPDATE gr_id from X1 GRN to X2 GRN marks Y, X1 (old), and X2 (new)',
  ARRAY[:'cust_y'::uuid, :'cust_x1'::uuid, :'cust_x2'::uuid],
  ARRAY[:'cust_y'::uuid, :'cust_x1'::uuid, :'cust_x2'::uuid, :'cust_z'::uuid]
);

DELETE FROM warehouse_sync.change_log;
UPDATE public.dispatch_trl SET disp_qty = disp_qty + 2 WHERE id = :'dt_probe';
SELECT pg_temp.mm548_expect_marks(
  '4c. dispatch_trl UPDATE disp_qty (X2 lot on Y dispatch)',
  ARRAY[:'cust_y'::uuid, :'cust_x2'::uuid],
  ARRAY[:'cust_y'::uuid, :'cust_x1'::uuid, :'cust_x2'::uuid, :'cust_z'::uuid]
);

DELETE FROM warehouse_sync.change_log;
DELETE FROM public.dispatch_trl WHERE id = :'dt_probe';
SELECT pg_temp.mm548_expect_marks(
  '4d. dispatch_trl DELETE (X2 lot on Y dispatch)',
  ARRAY[:'cust_y'::uuid, :'cust_x2'::uuid],
  ARRAY[:'cust_y'::uuid, :'cust_x1'::uuid, :'cust_x2'::uuid, :'cust_z'::uuid]
);

-- 5. Own-customer dispatch (Y's dispatch carrying only Y's lot): single deduplicated mark for Y across dispatch & dispatch_trl changes.
DELETE FROM warehouse_sync.change_log;
UPDATE public.dispatch SET disp_date = disp_date + interval '1 day' WHERE id = :'d_own';
SELECT pg_temp.mm548_expect_marks(
  '5a. own-customer dispatch disp_date UPDATE',
  ARRAY[:'cust_y'::uuid],
  ARRAY[:'cust_y'::uuid, :'cust_x1'::uuid, :'cust_x2'::uuid, :'cust_z'::uuid]
);

DELETE FROM warehouse_sync.change_log;
INSERT INTO public.dispatch_trl(gr_id, gr_trl_id, disp_id, disp_qty)
  VALUES (:'grn_y', :'lot_y2', :'d_own', 2)
  RETURNING id AS dt_own_probe \gset
SELECT pg_temp.mm548_expect_marks(
  '5b. own-customer dispatch_trl INSERT',
  ARRAY[:'cust_y'::uuid],
  ARRAY[:'cust_y'::uuid, :'cust_x1'::uuid, :'cust_x2'::uuid, :'cust_z'::uuid]
);

DELETE FROM warehouse_sync.change_log;
UPDATE public.dispatch_trl SET disp_qty = disp_qty + 1 WHERE id = :'dt_own_probe';
SELECT pg_temp.mm548_expect_marks(
  '5c. own-customer dispatch_trl UPDATE disp_qty',
  ARRAY[:'cust_y'::uuid],
  ARRAY[:'cust_y'::uuid, :'cust_x1'::uuid, :'cust_x2'::uuid, :'cust_z'::uuid]
);

DELETE FROM warehouse_sync.change_log;
DELETE FROM public.dispatch_trl WHERE id = :'dt_own_probe';
SELECT pg_temp.mm548_expect_marks(
  '5d. own-customer dispatch_trl DELETE',
  ARRAY[:'cust_y'::uuid],
  ARRAY[:'cust_y'::uuid, :'cust_x1'::uuid, :'cust_x2'::uuid, :'cust_z'::uuid]
);

DELETE FROM warehouse_sync.change_log;
UPDATE public.dispatch SET deleted_at = now() WHERE id = :'d_own';
SELECT pg_temp.mm548_expect_marks(
  '5e. own-customer dispatch soft-delete',
  ARRAY[:'cust_y'::uuid],
  ARRAY[:'cust_y'::uuid, :'cust_x1'::uuid, :'cust_x2'::uuid, :'cust_z'::uuid]
);

-- 6. Empty dispatch INSERT (no lines yet): marks Y cleanly without NULLs.
DELETE FROM warehouse_sync.change_log;
INSERT INTO public.dispatch(disp_no, disp_date, customer_id, customer_name, registration, note, supervisor_name)
  VALUES ('MM548DE', '2025-06-14 10:00:00+05:30', :'cust_y', 'Money Mark Receiver Y', 'GJ01MD0005', 'Empty insert', 'Sup D');
SELECT pg_temp.mm548_expect_marks(
  '6. dispatch INSERT with no lines yet',
  ARRAY[:'cust_y'::uuid],
  ARRAY[:'cust_y'::uuid, :'cust_x1'::uuid, :'cust_x2'::uuid, :'cust_z'::uuid]
);

ROLLBACK;
\echo 'WH-548 money marks for dispatch GRN customer checks passed.'
