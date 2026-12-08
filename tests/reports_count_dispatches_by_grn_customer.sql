-- WH-547, topic migration "reports count dispatches by GRN customer": every figure in the customer activity and stock reports
-- follows the goods. A dispatch line counts for the customer whose GRN the lot belongs to (X), whichever customer the dispatch was
-- made for (Y). Y's report does not count X's goods at all; a mixed dispatch counts once for each customer with only its own
-- quantity; soft-deleted dispatches and lines of soft-deleted GRNs are excluded.
--   RPCs: get_customer_activity_detail, get_all_customer_activity_summary, get_customer_stock_summary.
-- Fictional data; runs only in migrations.sh's disposable, network-disabled database. All rows roll back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.rc_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF NOT COALESCE(ok, false) THEN
    RAISE EXCEPTION 'reports count dispatches by GRN customer: %', label;
  END IF;
END $$;

CREATE FUNCTION pg_temp.rc_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.rc_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.rc_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
    WHERE p.mobile = warehouse_security.normalize_phone(phone) ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
END $$;

CREATE FUNCTION pg_temp.rc_try(statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  BEGIN EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN RETURN jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE); END;
  RETURN answer;
END $$;

CREATE FUNCTION pg_temp.rc_customer(answer jsonb, p_cust uuid) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_path_query_first(answer, '$.data.customers[*] ? (@.customer_id == $c)', jsonb_build_object('c', p_cust::text))
$$;

CREATE FUNCTION pg_temp.rc_detail_matches(
  d jsonb,
  exp_dispatches int,
  exp_qty int,
  exp_stock int,
  exp_recent_len int
) RETURNS boolean LANGUAGE sql AS $$
  SELECT d->>'success' = 'true'
    AND (d#>>'{data,summary,total_dispatches}')::int = exp_dispatches
    AND (d#>>'{data,summary,total_dispatch_quantity}')::int = exp_qty
    AND (d#>>'{data,summary,current_stock}')::int = exp_stock
    AND jsonb_array_length(d#>'{data,monthly_trends}') = 1
    AND d#>>'{data,monthly_trends,0,month}' = '2025-06'
    AND (d#>>'{data,monthly_trends,0,dispatch_count}')::int = exp_dispatches
    AND (d#>>'{data,monthly_trends,0,dispatch_quantity}')::int = exp_qty
    AND (d#>>'{data,monthly_trends,0,stock_level_end}')::int = exp_stock
    AND jsonb_array_length(d#>'{data,recent_dispatches}') = exp_recent_len
$$;

CREATE FUNCTION pg_temp.rc_refused(res jsonb) RETURNS boolean LANGUAGE sql AS $$
  SELECT ((res ? 'raised' AND res->>'state' = '42501')
          OR (res->>'success' = 'false' AND res->>'error_code' = '42501'))
     AND NOT (res ? 'data') AND NOT (res ? 'summary')
$$;

-- Auth setup and fictional actors (98888892xx range).
INSERT INTO warehouse_security.auth_config(key, value) VALUES
 ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'), ('auth_mode', 'operator'), ('demo_auth_enabled', 'false')
 ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
 msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST';

SELECT warehouse_security.bootstrap_first_admin('9888889201', 'Report Count Administrator');
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
 (gen_random_uuid(), '919888889202', 'Report Count Staff', 'staff', true, 'approved'),
 (gen_random_uuid(), '919888889203', 'Report Count Account X', 'customer', true, 'approved'),
 (gen_random_uuid(), '919888889204', 'Report Count Account Y', 'customer', true, 'approved');
SELECT pg_temp.rc_login('9888889202') AS staff_claims \gset
SELECT pg_temp.rc_login('9888889203') AS x_claims \gset
SELECT pg_temp.rc_login('9888889204') AS y_claims \gset

INSERT INTO public.customers(name, mobile) VALUES ('Report Owner Traders', '9888889211') RETURNING id AS cust_x \gset
INSERT INTO public.customers(name, mobile) VALUES ('Report Receiver Traders', '9888889212') RETURNING id AS cust_y \gset
INSERT INTO public.items(name, packaging) VALUES ('Report Count Garlic', 'Bag') RETURNING id AS garlic \gset
INSERT INTO public.users_customers_new(user_profile_id, customer_id, active)
 SELECT p.id, c.id, true FROM public.user_profiles p JOIN (VALUES
   ('919888889203', :'cust_x'::uuid),
   ('919888889204', :'cust_y'::uuid)
 ) c(mobile, id) ON c.mobile = p.mobile;

-- Fixture for Case A & Case B:
-- Customer X has GRN RCX1 (2025-06-05, 100 bags across 2 lots: RX1=60, RX2=40).
-- Customer Y has GRN RCY1 (2025-06-06, 20 bags in lot RY1).
-- Dispatch RCD1 (2025-06-10) is made for Y and takes 40 bags of X's GRN RCX1 (25 from RX1, 15 from RX2) to test distinct dispatch counting.
INSERT INTO public.goodsreceived(gr_no, customer_id, customer_name, date, registration, sender_name, supervisor_name, pricing_mode) VALUES
 ('RCX1', :'cust_x', 'Report Owner Traders', '2025-06-05 10:00:00+05:30', 'GJ01RC1111', 'Owner Sender', 'Owner Sup', 'MONTHLY'),
 ('RCY1', :'cust_y', 'Report Receiver Traders', '2025-06-06 10:00:00+05:30', 'GJ01RC2222', 'Receiver Sender', 'Receiver Sup', 'MONTHLY');

INSERT INTO public.goodsreceived_trl(gr_id, item_id, item_name, packaging, qty, stock, weight, rack, package_mark)
 SELECT g.id, :'garlic', 'Report Count Garlic', 'Bag', v.qty, v.stock, 50, v.rack, v.mark
 FROM public.goodsreceived g
 JOIN (VALUES
   ('RCX1', 60, 35, 'RXA1', 'RX1'),
   ('RCX1', 40, 25, 'RXA2', 'RX2'),
   ('RCY1', 20, 20, 'RYA1', 'RY1')
 ) v(gr_no, qty, stock, rack, mark) ON v.gr_no = g.gr_no;

INSERT INTO public.dispatch(disp_no, disp_date, customer_id, customer_name, registration, note, supervisor_name)
 VALUES ('RCD1', '2025-06-10 10:00:00+05:30', :'cust_y', 'Report Receiver Traders', 'GJ01DD1111', 'Cross-customer D1', 'Report Dispatch Sup');
INSERT INTO public.dispatch_trl(gr_id, gr_trl_id, disp_id, disp_qty)
 SELECT t.gr_id, t.id, d.id, v.q
 FROM (VALUES ('RX1', 25), ('RX2', 15)) v(mark, q)
 JOIN public.goodsreceived_trl t ON t.package_mark = v.mark
 JOIN public.dispatch d ON d.disp_no = 'RCD1';

-- Case A: staff reads all three reports after RCD1.
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_customer_activity_detail(:'cust_x'::uuid, '2025-06-01'::date, '2025-06-30'::date) AS a_det_x,
       public.get_customer_activity_detail(:'cust_y'::uuid, '2025-06-01'::date, '2025-06-30'::date) AS a_det_y,
       public.get_all_customer_activity_summary('2025-06-01'::date, '2025-06-30'::date) AS a_all,
       public.get_customer_stock_summary(:'cust_x'::uuid) AS a_stk_x,
       public.get_customer_stock_summary(:'cust_y'::uuid) AS a_stk_y \gset
RESET ROLE;

SELECT pg_temp.rc_assert(pg_temp.rc_detail_matches(:'a_det_x'::jsonb, 1, 40, 60, 1)
  AND :'a_det_x'::jsonb#>>'{data,recent_dispatches,0,dispatch_no}' = 'RCD1'
  AND (:'a_det_x'::jsonb#>>'{data,recent_dispatches,0,total_qty}')::int = 40,
  'Case A staff detail X counts RCD1 once (2 lines -> 1 dispatch, 40 qty, stock_level_end 60): ' || :'a_det_x');

SELECT pg_temp.rc_assert(pg_temp.rc_detail_matches(:'a_det_y'::jsonb, 0, 0, 20, 0),
  'Case A staff detail Y excludes RCD1 completely (0 dispatches, 0 qty, stock_level_end 20, 0 recent): ' || :'a_det_y');

SELECT pg_temp.rc_assert(:'a_all'::jsonb->>'success' = 'true'
  AND (pg_temp.rc_customer(:'a_all'::jsonb, :'cust_x'::uuid)->>'total_dispatches')::int = 1
  AND pg_temp.rc_customer(:'a_all'::jsonb, :'cust_x'::uuid)->>'last_activity_type' = 'dispatch'
  AND warehouse_security.business_date((pg_temp.rc_customer(:'a_all'::jsonb, :'cust_x'::uuid)->>'last_activity_date')::timestamptz) = '2025-06-10'::date
  AND (pg_temp.rc_customer(:'a_all'::jsonb, :'cust_y'::uuid)->>'total_dispatches')::int = 0
  AND pg_temp.rc_customer(:'a_all'::jsonb, :'cust_y'::uuid)->>'last_activity_type' = 'grn'
  AND warehouse_security.business_date((pg_temp.rc_customer(:'a_all'::jsonb, :'cust_y'::uuid)->>'last_activity_date')::timestamptz) = '2025-06-06'::date,
  'Case A staff all-customer summary: X has 1 dispatch (2025-06-10), Y has 0 and last activity is grn (2025-06-06): ' || :'a_all');

SELECT pg_temp.rc_assert(:'a_stk_x'::jsonb#>>'{summary,last_dispatch_no}' = 'RCD1'
  AND (:'a_stk_x'::jsonb#>>'{summary,last_dispatch_date}')::date = '2025-06-10'::date,
  'Case A staff stock summary X names RCD1 on 2025-06-10: ' || (:'a_stk_x'::jsonb->'summary')::text);

SELECT pg_temp.rc_assert((:'a_stk_y'::jsonb#>>'{summary,last_dispatch_no}') IS NULL
  AND (:'a_stk_y'::jsonb#>>'{summary,last_dispatch_date}') IS NULL,
  'Case A staff stock summary Y has null last_dispatch_no and last_dispatch_date: ' || (:'a_stk_y'::jsonb->'summary')::text);

-- Case B: customer accounts X and Y + authorization refusals.
SELECT set_config('request.jwt.claims', :'x_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_customer_activity_detail(:'cust_x'::uuid, '2025-06-01'::date, '2025-06-30'::date) AS bx_det_x,
       public.get_customer_stock_summary(:'cust_x'::uuid) AS bx_stk_x,
       pg_temp.rc_try(format('SELECT public.get_customer_activity_detail(%L::uuid, %L::date, %L::date)', :'cust_y', '2025-06-01', '2025-06-30')) AS bx_det_y_err,
       pg_temp.rc_try(format('SELECT public.get_customer_stock_summary(%L::uuid)', :'cust_y')) AS bx_stk_y_err,
       pg_temp.rc_try('SELECT public.get_all_customer_activity_summary(''2025-06-01''::date, ''2025-06-30''::date)') AS bx_all_err \gset
RESET ROLE;

SELECT set_config('request.jwt.claims', :'y_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_customer_activity_detail(:'cust_y'::uuid, '2025-06-01'::date, '2025-06-30'::date) AS by_det_y,
       public.get_customer_stock_summary(:'cust_y'::uuid) AS by_stk_y,
       pg_temp.rc_try(format('SELECT public.get_customer_activity_detail(%L::uuid, %L::date, %L::date)', :'cust_x', '2025-06-01', '2025-06-30')) AS by_det_x_err,
       pg_temp.rc_try(format('SELECT public.get_customer_stock_summary(%L::uuid)', :'cust_x')) AS by_stk_x_err,
       pg_temp.rc_try('SELECT public.get_all_customer_activity_summary(''2025-06-01''::date, ''2025-06-30''::date)') AS by_all_err \gset
RESET ROLE;

SELECT set_config('request.jwt.claims', '', true);
SET LOCAL ROLE anon;
SELECT pg_temp.rc_try(format('SELECT public.get_customer_activity_detail(%L::uuid, %L::date, %L::date)', :'cust_x', '2025-06-01', '2025-06-30')) AS ba_det_err,
       pg_temp.rc_try('SELECT public.get_all_customer_activity_summary(''2025-06-01''::date, ''2025-06-30''::date)') AS ba_all_err,
       pg_temp.rc_try(format('SELECT public.get_customer_stock_summary(%L::uuid)', :'cust_x')) AS ba_stk_err \gset
RESET ROLE;

SELECT pg_temp.rc_assert(pg_temp.rc_detail_matches(:'bx_det_x'::jsonb, 1, 40, 60, 1)
  AND :'bx_det_x'::jsonb#>>'{data,recent_dispatches,0,dispatch_no}' = 'RCD1'
  AND (:'bx_det_x'::jsonb#>>'{data,recent_dispatches,0,total_qty}')::int = 40
  AND :'bx_stk_x'::jsonb#>>'{summary,last_dispatch_no}' = 'RCD1'
  AND (:'bx_stk_x'::jsonb#>>'{summary,last_dispatch_date}')::date = '2025-06-10'::date,
  'Case B account X sees the same figures as staff for its own goods (including RCD1)');

SELECT pg_temp.rc_assert(pg_temp.rc_detail_matches(:'by_det_y'::jsonb, 0, 0, 20, 0)
  AND (:'by_stk_y'::jsonb#>>'{summary,last_dispatch_no}') IS NULL
  AND (:'by_stk_y'::jsonb#>>'{summary,last_dispatch_date}') IS NULL,
  'Case B account Y sees 0 dispatches, stock 20, null last dispatch');

SELECT pg_temp.rc_assert(pg_temp.rc_refused(:'bx_det_y_err'::jsonb)
  AND pg_temp.rc_refused(:'bx_stk_y_err'::jsonb)
  AND pg_temp.rc_refused(:'bx_all_err'::jsonb)
  AND pg_temp.rc_refused(:'by_det_x_err'::jsonb)
  AND pg_temp.rc_refused(:'by_stk_x_err'::jsonb)
  AND pg_temp.rc_refused(:'by_all_err'::jsonb)
  AND pg_temp.rc_refused(:'ba_det_err'::jsonb)
  AND pg_temp.rc_refused(:'ba_all_err'::jsonb)
  AND pg_temp.rc_refused(:'ba_stk_err'::jsonb),
  'Case B refuses cross-customer detail/stock, customer all-summary, and anon on all three RPCs');

-- Case C: mixed dispatch RCD2 (10 bags of X's RX1 + 5 bags of Y's RY1, made for Y),
-- soft-deleted dispatch RCD3 (2025-06-20, 7 bags of X + 3 bags of Y),
-- and live dispatch RCD4 (2025-06-25, 8 bags of X's soft-deleted GRN RCXDEL).
INSERT INTO public.dispatch(disp_no, disp_date, customer_id, customer_name, registration, note, supervisor_name)
 VALUES ('RCD2', '2025-06-15 10:00:00+05:30', :'cust_y', 'Report Receiver Traders', 'GJ01DD2222', 'Mixed D2', 'Report Dispatch Sup');
INSERT INTO public.dispatch_trl(gr_id, gr_trl_id, disp_id, disp_qty)
 SELECT t.gr_id, t.id, d.id, v.q
 FROM (VALUES ('RX1', 10), ('RY1', 5)) v(mark, q)
 JOIN public.goodsreceived_trl t ON t.package_mark = v.mark
 JOIN public.dispatch d ON d.disp_no = 'RCD2';

UPDATE public.goodsreceived_trl SET stock = stock - 10 WHERE package_mark = 'RX1';
UPDATE public.goodsreceived_trl SET stock = stock - 5 WHERE package_mark = 'RY1';

INSERT INTO public.dispatch(disp_no, disp_date, customer_id, customer_name, registration, note, supervisor_name, deleted_at)
 VALUES ('RCD3', '2025-06-20 10:00:00+05:30', :'cust_y', 'Report Receiver Traders', 'GJ01DD3333', 'Deleted D3', 'Report Dispatch Sup', now());
INSERT INTO public.dispatch_trl(gr_id, gr_trl_id, disp_id, disp_qty)
 SELECT t.gr_id, t.id, d.id, v.q
 FROM (VALUES ('RX2', 7), ('RY1', 3)) v(mark, q)
 JOIN public.goodsreceived_trl t ON t.package_mark = v.mark
 JOIN public.dispatch d ON d.disp_no = 'RCD3';

INSERT INTO public.goodsreceived(gr_no, customer_id, customer_name, date, registration, sender_name, supervisor_name, pricing_mode, deleted_at)
 VALUES ('RCXDEL', :'cust_x', 'Report Owner Traders', '2025-06-04 10:00:00+05:30', 'GJ01RC9999', 'Owner Sender', 'Owner Sup', 'MONTHLY', now());
INSERT INTO public.goodsreceived_trl(gr_id, item_id, item_name, packaging, qty, stock, weight, rack, package_mark)
 SELECT g.id, :'garlic', 'Report Count Garlic', 'Bag', 30, 22, 50, 'RXD1', 'RXDEL'
 FROM public.goodsreceived g WHERE g.gr_no = 'RCXDEL';
INSERT INTO public.dispatch(disp_no, disp_date, customer_id, customer_name, registration, note, supervisor_name)
 VALUES ('RCD4', '2025-06-25 10:00:00+05:30', :'cust_y', 'Report Receiver Traders', 'GJ01DD4444', 'Deleted GRN D4', 'Report Dispatch Sup');
INSERT INTO public.dispatch_trl(gr_id, gr_trl_id, disp_id, disp_qty)
 SELECT t.gr_id, t.id, d.id, 8
 FROM public.goodsreceived_trl t JOIN public.dispatch d ON d.disp_no = 'RCD4'
 WHERE t.package_mark = 'RXDEL';

SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_customer_activity_detail(:'cust_x'::uuid, '2025-06-01'::date, '2025-06-30'::date) AS c_det_x,
       public.get_customer_activity_detail(:'cust_y'::uuid, '2025-06-01'::date, '2025-06-30'::date) AS c_det_y,
       public.get_all_customer_activity_summary('2025-06-01'::date, '2025-06-30'::date) AS c_all,
       public.get_customer_stock_summary(:'cust_x'::uuid) AS c_stk_x,
       public.get_customer_stock_summary(:'cust_y'::uuid) AS c_stk_y \gset
RESET ROLE;

SELECT set_config('request.jwt.claims', :'x_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_customer_activity_detail(:'cust_x'::uuid, '2025-06-01'::date, '2025-06-30'::date) AS cx_det_x,
       public.get_customer_stock_summary(:'cust_x'::uuid) AS cx_stk_x \gset
RESET ROLE;

SELECT set_config('request.jwt.claims', :'y_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_customer_activity_detail(:'cust_y'::uuid, '2025-06-01'::date, '2025-06-30'::date) AS cy_det_y,
       public.get_customer_stock_summary(:'cust_y'::uuid) AS cy_stk_y \gset
RESET ROLE;

SELECT pg_temp.rc_assert(pg_temp.rc_detail_matches(:'c_det_x'::jsonb, 2, 50, 50, 2)
  AND pg_temp.rc_detail_matches(:'cx_det_x'::jsonb, 2, 50, 50, 2)
  AND :'c_det_x'::jsonb#>>'{data,recent_dispatches,0,dispatch_no}' = 'RCD2'
  AND (:'c_det_x'::jsonb#>>'{data,recent_dispatches,0,total_qty}')::int = 10
  AND :'c_det_x'::jsonb#>>'{data,recent_dispatches,1,dispatch_no}' = 'RCD1'
  AND (:'c_det_x'::jsonb#>>'{data,recent_dispatches,1,total_qty}')::int = 40
  AND position('RCD3' IN :'c_det_x') = 0
  AND position('RCD4' IN :'c_det_x') = 0,
  'Case C detail X: RCD2 adds 10 only (total 2 dispatches, 50 qty, stock_level_end 50), RCD3 and RCD4 excluded: ' || :'c_det_x');

SELECT pg_temp.rc_assert(pg_temp.rc_detail_matches(:'c_det_y'::jsonb, 1, 5, 15, 1)
  AND pg_temp.rc_detail_matches(:'cy_det_y'::jsonb, 1, 5, 15, 1)
  AND :'c_det_y'::jsonb#>>'{data,recent_dispatches,0,dispatch_no}' = 'RCD2'
  AND (:'c_det_y'::jsonb#>>'{data,recent_dispatches,0,total_qty}')::int = 5
  AND position('RCD1' IN :'c_det_y') = 0
  AND position('RCD3' IN :'c_det_y') = 0
  AND position('RCD4' IN :'c_det_y') = 0,
  'Case C detail Y: RCD2 adds 5 only (total 1 dispatch, 5 qty, stock_level_end 15), RCD1/RCD3/RCD4 excluded: ' || :'c_det_y');

SELECT pg_temp.rc_assert(:'c_all'::jsonb->>'success' = 'true'
  AND (pg_temp.rc_customer(:'c_all'::jsonb, :'cust_x'::uuid)->>'total_dispatches')::int = 2
  AND pg_temp.rc_customer(:'c_all'::jsonb, :'cust_x'::uuid)->>'last_activity_type' = 'dispatch'
  AND warehouse_security.business_date((pg_temp.rc_customer(:'c_all'::jsonb, :'cust_x'::uuid)->>'last_activity_date')::timestamptz) = '2025-06-15'::date
  AND (pg_temp.rc_customer(:'c_all'::jsonb, :'cust_y'::uuid)->>'total_dispatches')::int = 1
  AND pg_temp.rc_customer(:'c_all'::jsonb, :'cust_y'::uuid)->>'last_activity_type' = 'dispatch'
  AND warehouse_security.business_date((pg_temp.rc_customer(:'c_all'::jsonb, :'cust_y'::uuid)->>'last_activity_date')::timestamptz) = '2025-06-15'::date,
  'Case C all-customer summary: X=2, Y=1, both last activity dispatch on 2025-06-15 (RCD3/RCD4 excluded): ' || :'c_all');

SELECT pg_temp.rc_assert(:'c_stk_x'::jsonb#>>'{summary,last_dispatch_no}' = 'RCD2'
  AND (:'c_stk_x'::jsonb#>>'{summary,last_dispatch_date}')::date = '2025-06-15'::date
  AND :'cx_stk_x'::jsonb#>>'{summary,last_dispatch_no}' = 'RCD2'
  AND (:'cx_stk_x'::jsonb#>>'{summary,last_dispatch_date}')::date = '2025-06-15'::date
  AND :'c_stk_y'::jsonb#>>'{summary,last_dispatch_no}' = 'RCD2'
  AND (:'c_stk_y'::jsonb#>>'{summary,last_dispatch_date}')::date = '2025-06-15'::date
  AND :'cy_stk_y'::jsonb#>>'{summary,last_dispatch_no}' = 'RCD2'
  AND (:'cy_stk_y'::jsonb#>>'{summary,last_dispatch_date}')::date = '2025-06-15'::date,
  'Case C stock summary: X and Y both show RCD2 on 2025-06-15 (RCD3/RCD4 excluded)');

ROLLBACK;
\echo 'Reports count dispatches by GRN customer checks passed.'
