-- WH-537, topic migration "dispatch takes another customer's lots": the history import accepts a dispatch line whose GRN belongs to another
-- customer than the dispatch (the store's practice: 1,013 lines of its history). Before, import_history raised one error per such line
-- ("GRN ... belongs to another customer than dispatch ...") and saved nothing. Fictional data; runs only in migrations.sh's disposable,
-- network-disabled database. The files are staged as tests/import_past_years_180.sql stages them and import_history is called as the
-- service role.
--   Customer X (the GRN's customer): GRN X0001 of 2023-05-05, 100 bags, 60 left.
--   Customer Y: dispatch J0001 of 2023-06-14, 30 bags from X0001 (the line goes to Y); dispatch J0002 of 2023-06-20, 10 bags from X0001
--   to X itself. Invoice GC/7001 of X for the line of J0001 (the invoice part tests the GRN against the invoice customer only).
\set ON_ERROR_STOP on
BEGIN;
CREATE FUNCTION pg_temp.io_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok,false) THEN RAISE EXCEPTION 'import of other customer dispatch lines: %',label; END IF; END $$;
CREATE FUNCTION pg_temp.io_svc(statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  PERFORM set_config('request.jwt.claims','{"role":"service_role"}',true);
  EXECUTE 'SET LOCAL ROLE service_role';
  BEGIN EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN answer := jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE); END;
  EXECUTE 'RESET ROLE';
  RETURN answer;
END $$;
INSERT INTO public.customers(name,mobile) VALUES ('Import Owner Traders','9888888921') RETURNING id AS cust_x \gset
INSERT INTO public.customers(name,mobile) VALUES ('Import Receiver Traders','9888888922') RETURNING id AS cust_y \gset
INSERT INTO public.items(name,packaging) VALUES ('Import Owner Potato','Bag') RETURNING id AS item_id \gset
UPDATE warehouse_security.charging_rule SET step_days = 15, minimum_days = 30, days_counted = 'legacy', rounding = 'up', invoice_as_goods_leave = true WHERE id;

INSERT INTO warehouse_import.stage_grns(line,gr_no,gr_date,customer,pricing) VALUES
 (2,'X0001','2023-05-05','Import Owner Traders','MONTHLY');
INSERT INTO warehouse_import.stage_grn_lines(line,gr_no,gr_date,line_no,item,packaging,qty,weight,rack,mark,stock_now) VALUES
 (2,'X0001','2023-05-05',1,'Import Owner Potato','Bag',100,50,'A1','ET',60);
INSERT INTO warehouse_import.stage_dispatches(line,disp_no,disp_date,customer) VALUES
 (2,'J0001','2023-06-14','Import Receiver Traders'),
 (3,'J0002','2023-06-20','Import Owner Traders');
INSERT INTO warehouse_import.stage_dispatch_lines(line,disp_no,disp_date,gr_no,gr_date,grn_line,qty) VALUES
 (2,'J0001','2023-06-14','X0001','2023-05-05',1,30),
 (3,'J0002','2023-06-20','X0001','2023-05-05',1,10);
INSERT INTO warehouse_import.stage_invoices(line,inv_label,inv_no,inv_prefix,inv_date,customer,gr_no,gr_date,labour,tax,total) VALUES
 (2,'GC/7001',7001,'GC/','2023-06-20','Import Owner Traders','X0001','2023-05-05',60.00,0.00,1560.00);
INSERT INTO warehouse_import.stage_invoice_lines(line,inv_label,inv_no,inv_date,item,packaging,qty,disp_no,disp_date,grn_line,months,rate,labour_rate,tax_pct,storage,labour,tax_amount) VALUES
 (2,'GC/7001',7001,'2023-06-20','Import Owner Potato','Bag',30,'J0001','2023-06-14',1,1,50.00,2.00,0,1500.00,60.00,0.00);

-- The dry run: no error for the line that goes to another customer, and no note about it either.
SELECT pg_temp.io_svc($q$SELECT public.import_history('{}'::jsonb, false)$q$) AS dry \gset
SELECT pg_temp.io_assert(:'dry'::jsonb->>'success' = 'true' AND :'dry'::jsonb->>'applied' = 'false', 'the dry run is clean: ' || :'dry');
SELECT pg_temp.io_assert(position('another customer' IN :'dry') = 0, 'the dry run does not mention another customer: ' || :'dry');
SELECT pg_temp.io_assert((SELECT count(*) FROM public.goodsreceived WHERE import_batch_id IS NOT NULL) = 0, 'a dry run wrote nothing');

-- The import saves it.
SELECT pg_temp.io_svc($q$SELECT public.import_history('{}'::jsonb, true)$q$) AS applied \gset
SELECT pg_temp.io_assert(:'applied'::jsonb->>'success' = 'true' AND :'applied'::jsonb->>'applied' = 'true', 'the import applies: ' || :'applied');
SELECT id AS grn_x FROM public.goodsreceived WHERE gr_no = 'X0001' \gset
SELECT pg_temp.io_assert((SELECT count(*) FROM public.dispatch WHERE disp_no IN ('J0001','J0002') AND import_batch_id IS NOT NULL) = 2
  AND (SELECT customer_id = :'cust_y'::uuid FROM public.dispatch WHERE disp_no = 'J0001')
  AND (SELECT customer_id = :'cust_x'::uuid FROM public.dispatch WHERE disp_no = 'J0002'), 'both dispatches are saved, J0001 for Y and J0002 for X');
SELECT pg_temp.io_assert((SELECT count(*) = 2 AND sum(t.disp_qty) = 40 FROM public.dispatch_trl t WHERE t.gr_id = :'grn_x'::uuid)
  AND EXISTS (SELECT 1 FROM public.dispatch_trl t JOIN public.dispatch d ON d.id = t.disp_id WHERE d.disp_no = 'J0001' AND t.gr_id = :'grn_x'::uuid AND t.disp_qty = 30),
  'J0001 holds the 30 bags of X''s GRN');
SELECT pg_temp.io_assert((SELECT stock FROM public.goodsreceived_trl WHERE gr_id = :'grn_x'::uuid) = 60, 'X''s stock is received less dispatched (100 - 30 - 10)');
SELECT pg_temp.io_assert((SELECT count(*) FROM public.invoice WHERE inv_no = 7001 AND customer_id = :'cust_x'::uuid AND gr_id = :'grn_x'::uuid AND total = 1560.00) = 1
  AND EXISTS (SELECT 1 FROM public.invoice_trl it JOIN public.invoice i ON i.id = it.invoice_id JOIN public.dispatch_trl t ON t.id = it.disp_trl_id
              JOIN public.dispatch d ON d.id = t.disp_id WHERE i.inv_no = 7001 AND d.disp_no = 'J0001'),
  'the invoice of X bills the line of J0001 (the dispatch for Y)');
-- Run again: nothing new, nothing refused.
SELECT pg_temp.io_svc($q$SELECT public.import_history('{}'::jsonb, true)$q$) AS again \gset
SELECT pg_temp.io_assert(:'again'::jsonb->>'success' = 'true' AND (SELECT count(*) FROM public.dispatch WHERE disp_no IN ('J0001','J0002')) = 2, 'a second run is clean: ' || :'again');
ROLLBACK;
\echo 'Import of dispatch lines of another customer checks passed.'
