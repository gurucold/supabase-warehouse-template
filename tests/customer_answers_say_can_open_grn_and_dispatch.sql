-- WH-551, topic migration "customer answers say can open grn and dispatch":
-- Customer reports and dispatch views carry can_open / can_open_grn booleans matching whether the caller may
-- actually open the target document:
--   1. Privilege check: warehouse_security.can_open_grn(uuid) has NO EXECUTE for PUBLIC, anon, authenticated,
--      or service_role (and authenticated calling it directly is refused with 42501).
--   2. get_customer_activity_detail: recent_dispatches[].can_open is false for customer X on Y's dispatch carrying
--      X's goods, true on X's own dispatch, and true on both for a multi-customer X+Y account and staff/admin.
--   3. get_dispatch_details: items[].grn_details.can_open survives migration 260 key subtraction and is false for
--      customer Y on X's GRN line (and on Y's own soft-deleted GRN), true on Y's live GRN, and true for X+Y/staff/admin
--      (with staff/admin also true on soft-deleted GRNs).
--   4. get_customer_dispatch_list: dispatches[].items[].can_open_grn survives migration 260 key subtraction and
--      follows the same rules.
--   5. get_customer_dispatch_activity: dispatches[].items[].can_open_grn survives migration 260 key subtraction and
--      follows the same rules.
--   6. Soft-deleted target GRN/dispatch & nonexistent UUID: customer owner gets false on soft-deleted target;
--      staff/admin gets true on existing soft-deleted GRN/dispatch and false on a random nonexistent UUID.
-- Fictional data (98888896xx); runs only in migrations.sh's disposable, network-disabled database. All rows roll back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.co_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF NOT COALESCE(ok, false) THEN
    RAISE EXCEPTION 'customer answers say can open grn and dispatch: %', label;
  END IF;
END $$;

CREATE FUNCTION pg_temp.co_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.co_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.co_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id)
    INTO claims
    FROM public.user_profiles p
    JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
   WHERE p.mobile = warehouse_security.normalize_phone(phone)
   ORDER BY r.created_at DESC
   LIMIT 1;
  RETURN claims;
END $$;

CREATE FUNCTION pg_temp.co_try(statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  BEGIN
    EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE);
  END;
  RETURN answer;
END $$;

CREATE FUNCTION pg_temp.co_refused(res jsonb) RETURNS boolean LANGUAGE sql AS $$
  SELECT (
    (res ? 'raised' AND res->>'state' = '42501')
    OR (
      res->>'success' = 'false'
      AND (
        res->>'error_code' = '42501'
        OR res->>'message' ~* 'access denied|active account required|not found'
      )
    )
  )
  AND COALESCE(res->'data', 'null'::jsonb) = 'null'::jsonb
  AND COALESCE(res->'summary', 'null'::jsonb) = 'null'::jsonb
$$;

CREATE FUNCTION pg_temp.co_recent_disp(answer jsonb, p_disp_no text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_path_query_first(answer, '$.data.recent_dispatches[*] ? (@.dispatch_no == $d)', jsonb_build_object('d', p_disp_no))
$$;

CREATE FUNCTION pg_temp.co_det_line(answer jsonb, p_gr_no text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_path_query_first(answer, '$.data.dispatch.items[*] ? (@.grn_details.gr_no == $g)', jsonb_build_object('g', p_gr_no))
$$;

CREATE FUNCTION pg_temp.co_list_item(answer jsonb, p_gr_no text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_path_query_first(answer, '$.data.dispatches[*].items[*] ? (@.gr_no == $g)', jsonb_build_object('g', p_gr_no))
$$;

CREATE FUNCTION pg_temp.co_act_item(answer jsonb, p_gr_no text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_path_query_first(answer, '$.dispatches[*].items[*] ? (@.source_grn == $g)', jsonb_build_object('g', p_gr_no))
$$;

CREATE FUNCTION pg_temp.co_bool(obj jsonb, key text) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.co_assert(
    obj IS NOT NULL AND (obj ? key) AND jsonb_typeof(obj->key) = 'boolean',
    format('expected boolean key %s in %s', key, COALESCE(obj::text, 'NULL'))
  );
  RETURN (obj->>key)::boolean;
END $$;

-- 1. Privilege checks on warehouse_security.can_open_grn(uuid) (and can_open_dispatch(uuid)).
SELECT pg_temp.co_assert(
  NOT has_function_privilege('public', 'warehouse_security.can_open_grn(uuid)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'warehouse_security.can_open_grn(uuid)', 'EXECUTE')
  AND NOT has_function_privilege('authenticated', 'warehouse_security.can_open_grn(uuid)', 'EXECUTE')
  AND NOT has_function_privilege('service_role', 'warehouse_security.can_open_grn(uuid)', 'EXECUTE'),
  'warehouse_security.can_open_grn(uuid) has NO EXECUTE privilege for PUBLIC, anon, authenticated, or service_role'
);
SELECT pg_temp.co_assert(
  NOT has_function_privilege('public', 'warehouse_security.can_open_dispatch(uuid)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'warehouse_security.can_open_dispatch(uuid)', 'EXECUTE')
  AND NOT has_function_privilege('authenticated', 'warehouse_security.can_open_dispatch(uuid)', 'EXECUTE')
  AND NOT has_function_privilege('service_role', 'warehouse_security.can_open_dispatch(uuid)', 'EXECUTE'),
  'warehouse_security.can_open_dispatch(uuid) has NO EXECUTE privilege for PUBLIC, anon, authenticated, or service_role'
);

-- 2. Auth setup and fictional actors (98888896xx range).
INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'),
  ('auth_mode', 'operator'),
  ('demo_auth_enabled', 'false')
ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
  msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST';

SELECT warehouse_security.bootstrap_first_admin('9888889601', 'CanOpen Admin');
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
  (gen_random_uuid(), '919888889602', 'CanOpen Staff',        'staff',      true, 'approved'),
  (gen_random_uuid(), '919888889603', 'CanOpen Supervisor',   'supervisor', true, 'approved'),
  (gen_random_uuid(), '919888889604', 'CanOpen Account X',    'customer',   true, 'approved'),
  (gen_random_uuid(), '919888889605', 'CanOpen Account Y',    'customer',   true, 'approved'),
  (gen_random_uuid(), '919888889606', 'CanOpen Account Both', 'customer',   true, 'approved');
SELECT pg_temp.co_login('9888889601') AS admin_claims \gset
SELECT pg_temp.co_login('9888889602') AS staff_claims \gset
SELECT pg_temp.co_login('9888889603') AS sup_claims \gset
SELECT pg_temp.co_login('9888889604') AS x_claims \gset
SELECT pg_temp.co_login('9888889605') AS y_claims \gset
SELECT pg_temp.co_login('9888889606') AS both_claims \gset

INSERT INTO public.customers(name, mobile) VALUES ('CanOpen Owner X', '9888889611') RETURNING id AS cust_x \gset
INSERT INTO public.customers(name, mobile) VALUES ('CanOpen Receiver Y', '9888889612') RETURNING id AS cust_y \gset
INSERT INTO public.items(name, packaging) VALUES ('CanOpen Garlic', 'Bag') RETURNING id AS garlic \gset
INSERT INTO public.users_customers_new(user_profile_id, customer_id, active)
  SELECT p.id, c.id, true FROM public.user_profiles p JOIN (VALUES
    ('919888889604', :'cust_x'::uuid),
    ('919888889605', :'cust_y'::uuid),
    ('919888889606', :'cust_x'::uuid),
    ('919888889606', :'cust_y'::uuid)
  ) c(mobile, id) ON c.mobile = p.mobile;

-- Fixture:
--   COXG1  : live GRN of X (100 bags)
--   COYG1  : live GRN of Y (50 bags)
--   COYDEL : soft-deleted GRN of Y (30 bags)
--   COXDEL : soft-deleted GRN of X (20 bags)
INSERT INTO public.goodsreceived(gr_no, customer_id, customer_name, date, registration, sender_name, supervisor_name, pricing_mode, deleted_at) VALUES
  ('COXG1',  :'cust_x', 'CanOpen Owner X',    '2025-06-05 10:00:00+05:30', 'GJ01COX111', 'X Sender', 'X Sup', 'MONTHLY', NULL),
  ('COYG1',  :'cust_y', 'CanOpen Receiver Y', '2025-06-06 10:00:00+05:30', 'GJ01COY222', 'Y Sender', 'Y Sup', 'MONTHLY', NULL),
  ('COYDEL', :'cust_y', 'CanOpen Receiver Y', '2025-06-04 10:00:00+05:30', 'GJ01COY999', 'Y Del',    'Y Sup', 'MONTHLY', now()),
  ('COXDEL', :'cust_x', 'CanOpen Owner X',    '2025-06-04 11:00:00+05:30', 'GJ01COX999', 'X Del',    'X Sup', 'MONTHLY', now());
SELECT id AS grn_x_live FROM public.goodsreceived WHERE gr_no = 'COXG1' \gset
SELECT id AS grn_y_live FROM public.goodsreceived WHERE gr_no = 'COYG1' \gset
SELECT id AS grn_y_del  FROM public.goodsreceived WHERE gr_no = 'COYDEL' \gset
SELECT id AS grn_x_del  FROM public.goodsreceived WHERE gr_no = 'COXDEL' \gset

INSERT INTO public.goodsreceived_trl(gr_id, item_id, item_name, packaging, qty, stock, weight, rack, package_mark)
  SELECT g.id, :'garlic', 'CanOpen Garlic', 'Bag', v.qty, v.stock, 50, v.rack, v.mark
  FROM public.goodsreceived g
  JOIN (VALUES
    ('COXG1',  100, 65, 'RCX1', 'MCX1'),
    ('COYG1',   50, 40, 'RCY1', 'MCY1'),
    ('COYDEL',  30, 25, 'RCYD', 'MCYD'),
    ('COXDEL',  20, 20, 'RCXD', 'MCXD')
  ) v(gr_no, qty, stock, rack, mark) ON v.gr_no = g.gr_no;

-- Dispatches:
--   COD_Y_CROSS (2025-06-12): live dispatch made for Y carrying 20 of COXG1 (X), 10 of COYG1 (Y), 5 of COYDEL (Y deleted)
--   COD_X_OWN   (2025-06-10): live dispatch made for X carrying 15 of COXG1 (X)
--   COD_X_DEL   (2025-06-08): soft-deleted dispatch made for X carrying 5 of COXG1 (X)
--   COD_Y_DEL   (2025-06-09): soft-deleted dispatch made for Y carrying 5 of COYG1 (Y)
INSERT INTO public.dispatch(disp_no, disp_date, customer_id, customer_name, registration, note, supervisor_name, deleted_at) VALUES
  ('COD_Y_CROSS', '2025-06-12 10:00:00+05:30', :'cust_y', 'CanOpen Receiver Y', 'GJ01CD1111', 'Y cross',   'Disp Sup', NULL),
  ('COD_X_OWN',   '2025-06-10 10:00:00+05:30', :'cust_x', 'CanOpen Owner X',    'GJ01CD2222', 'X own',     'Disp Sup', NULL),
  ('COD_X_DEL',   '2025-06-08 10:00:00+05:30', :'cust_x', 'CanOpen Owner X',    'GJ01CD3333', 'X deleted', 'Disp Sup', now()),
  ('COD_Y_DEL',   '2025-06-09 10:00:00+05:30', :'cust_y', 'CanOpen Receiver Y', 'GJ01CD4444', 'Y deleted', 'Disp Sup', now());
SELECT id AS disp_y_cross FROM public.dispatch WHERE disp_no = 'COD_Y_CROSS' \gset
SELECT id AS disp_x_own   FROM public.dispatch WHERE disp_no = 'COD_X_OWN' \gset
SELECT id AS disp_x_del   FROM public.dispatch WHERE disp_no = 'COD_X_DEL' \gset
SELECT id AS disp_y_del   FROM public.dispatch WHERE disp_no = 'COD_Y_DEL' \gset

INSERT INTO public.dispatch_trl(gr_id, gr_trl_id, disp_id, disp_qty)
  SELECT t.gr_id, t.id, d.id, v.q
  FROM (VALUES
    ('COD_Y_CROSS', 'MCX1', 20),
    ('COD_Y_CROSS', 'MCY1', 10),
    ('COD_Y_CROSS', 'MCYD',  5),
    ('COD_X_OWN',   'MCX1', 15),
    ('COD_X_DEL',   'MCX1',  5),
    ('COD_Y_DEL',   'MCY1',  5)
  ) v(disp_no, mark, q)
  JOIN public.dispatch d ON d.disp_no = v.disp_no
  JOIN public.goodsreceived_trl t ON t.package_mark = v.mark;

-- Authenticated direct call to warehouse_security.can_open_grn is refused with 42501.
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.co_try(format('SELECT warehouse_security.can_open_grn(%L::uuid)', :'grn_x_live')) AS direct_can_open_grn_err \gset
RESET ROLE;
SELECT pg_temp.co_assert(
  :'direct_can_open_grn_err'::jsonb->>'state' = '42501',
  'authenticated direct call to warehouse_security.can_open_grn must fail with 42501: ' || :'direct_can_open_grn_err'
);

-- 3. Collect RPC answers for each caller role.
-- Customer X: activity detail for cust_x, plus real get_dispatch_details for COD_Y_CROSS (refused) and COD_X_OWN (allowed).
SELECT set_config('request.jwt.claims', :'x_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_customer_activity_detail(:'cust_x'::uuid, '2025-06-01'::date, '2025-06-30'::date) AS x_act_det,
       pg_temp.co_try(format('SELECT public.get_dispatch_details(%L::uuid)', :'disp_y_cross')) AS x_open_y_cross,
       public.get_dispatch_details(:'disp_x_own'::uuid) AS x_open_x_own \gset
RESET ROLE;

-- Customer Y: get_dispatch_details(COD_Y_CROSS), get_customer_dispatch_list(cust_y), get_customer_dispatch_activity(cust_y),
-- plus real get_grn_details for COXG1 (refused), COYG1 (allowed), COYDEL (refused), and get_dispatch_details(COD_Y_DEL) (refused).
SELECT set_config('request.jwt.claims', :'y_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_dispatch_details(:'disp_y_cross'::uuid) AS y_det,
       public.get_customer_dispatch_list(:'cust_y'::uuid, 20, 0, true) AS y_list,
       public.get_customer_dispatch_activity(:'cust_y'::uuid, '2025-06-01'::date, '2025-06-30'::date) AS y_act,
       pg_temp.co_try(format('SELECT public.get_grn_details(%L::uuid)', :'grn_x_live')) AS y_real_grn_x,
       public.get_grn_details(:'grn_y_live'::uuid) AS y_real_grn_y,
       public.get_grn_details(:'grn_y_del'::uuid) AS y_real_grn_y_del,
       public.get_dispatch_details(:'disp_y_del'::uuid) AS y_real_disp_y_del \gset
RESET ROLE;

-- Multi-customer account holding BOTH X and Y.
SELECT set_config('request.jwt.claims', :'both_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_customer_activity_detail(:'cust_x'::uuid, '2025-06-01'::date, '2025-06-30'::date) AS both_act_det,
       public.get_dispatch_details(:'disp_y_cross'::uuid) AS both_det,
       public.get_customer_dispatch_list(:'cust_y'::uuid, 20, 0, true) AS both_list,
       public.get_customer_dispatch_activity(:'cust_y'::uuid, '2025-06-01'::date, '2025-06-30'::date) AS both_act,
       public.get_dispatch_details(:'disp_y_cross'::uuid) AS both_open_y_cross,
       public.get_dispatch_details(:'disp_x_own'::uuid) AS both_open_x_own \gset
RESET ROLE;

-- Staff.
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_customer_activity_detail(:'cust_x'::uuid, '2025-06-01'::date, '2025-06-30'::date) AS staff_act_det,
       public.get_dispatch_details(:'disp_y_cross'::uuid) AS staff_det,
       public.get_customer_dispatch_list(:'cust_y'::uuid, 20, 0, true) AS staff_list,
       public.get_customer_dispatch_activity(:'cust_y'::uuid, '2025-06-01'::date, '2025-06-30'::date) AS staff_act,
       public.get_grn_details(:'grn_y_del'::uuid) AS staff_real_grn_y_del,
       public.get_dispatch_details(:'disp_y_del'::uuid) AS staff_real_disp_y_del \gset
RESET ROLE;

-- Admin.
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_customer_activity_detail(:'cust_x'::uuid, '2025-06-01'::date, '2025-06-30'::date) AS admin_act_det,
       public.get_dispatch_details(:'disp_y_cross'::uuid) AS admin_det,
       public.get_customer_dispatch_list(:'cust_y'::uuid, 20, 0, true) AS admin_list,
       public.get_customer_dispatch_activity(:'cust_y'::uuid, '2025-06-01'::date, '2025-06-30'::date) AS admin_act,
       public.get_grn_details(:'grn_y_del'::uuid) AS admin_real_grn_y_del,
       public.get_dispatch_details(:'disp_y_del'::uuid) AS admin_real_disp_y_del \gset
RESET ROLE;

-- 4. Assertions: get_customer_activity_detail recent_dispatches[].can_open
SELECT pg_temp.co_assert(
  :'x_act_det'::jsonb->>'success' = 'true'
  AND jsonb_array_length(:'x_act_det'::jsonb#>'{data,recent_dispatches}') = 2
  AND pg_temp.co_bool(pg_temp.co_recent_disp(:'x_act_det'::jsonb, 'COD_Y_CROSS'), 'can_open') = false
  AND pg_temp.co_bool(pg_temp.co_recent_disp(:'x_act_det'::jsonb, 'COD_X_OWN'),   'can_open') = true
  AND pg_temp.co_refused(:'x_open_y_cross'::jsonb)
  AND :'x_open_x_own'::jsonb->>'success' = 'true',
  'get_customer_activity_detail as X: Y cross-customer dispatch has can_open=false (and get_dispatch_details refuses), X own has can_open=true: ' || :'x_act_det'
);

SELECT pg_temp.co_assert(
  :'both_act_det'::jsonb->>'success' = 'true'
  AND pg_temp.co_bool(pg_temp.co_recent_disp(:'both_act_det'::jsonb, 'COD_Y_CROSS'), 'can_open') = true
  AND pg_temp.co_bool(pg_temp.co_recent_disp(:'both_act_det'::jsonb, 'COD_X_OWN'),   'can_open') = true
  AND :'both_open_y_cross'::jsonb->>'success' = 'true'
  AND :'both_open_x_own'::jsonb->>'success' = 'true',
  'get_customer_activity_detail as X+Y account: both dispatches have can_open=true'
);

SELECT pg_temp.co_assert(
  :'staff_act_det'::jsonb->>'success' = 'true'
  AND pg_temp.co_bool(pg_temp.co_recent_disp(:'staff_act_det'::jsonb, 'COD_Y_CROSS'), 'can_open') = true
  AND pg_temp.co_bool(pg_temp.co_recent_disp(:'staff_act_det'::jsonb, 'COD_X_OWN'),   'can_open') = true
  AND :'admin_act_det'::jsonb->>'success' = 'true'
  AND pg_temp.co_bool(pg_temp.co_recent_disp(:'admin_act_det'::jsonb, 'COD_Y_CROSS'), 'can_open') = true
  AND pg_temp.co_bool(pg_temp.co_recent_disp(:'admin_act_det'::jsonb, 'COD_X_OWN'),   'can_open') = true,
  'get_customer_activity_detail as staff and admin: both dispatches have can_open=true'
);

-- 5. Assertions: get_dispatch_details items[].grn_details.can_open (survives migration 260 key subtraction)
SELECT pg_temp.co_assert(
  :'y_det'::jsonb->>'success' = 'true'
  AND pg_temp.co_bool(pg_temp.co_det_line(:'y_det'::jsonb, 'COXG1')->'grn_details',  'can_open') = false
  AND NOT ((pg_temp.co_det_line(:'y_det'::jsonb, 'COXG1')->'grn_details') ?| ARRAY['registration', 'sender_name', 'invoiced', 'out_of_stock'])
  AND pg_temp.co_bool(pg_temp.co_det_line(:'y_det'::jsonb, 'COYG1')->'grn_details',  'can_open') = true
  AND pg_temp.co_bool(pg_temp.co_det_line(:'y_det'::jsonb, 'COYDEL')->'grn_details', 'can_open') = false
  AND pg_temp.co_refused(:'y_real_grn_x'::jsonb)
  AND :'y_real_grn_y'::jsonb->>'success' = 'true'
  AND pg_temp.co_refused(:'y_real_grn_y_del'::jsonb)
  AND pg_temp.co_refused(:'y_real_disp_y_del'::jsonb),
  'get_dispatch_details as Y: COXG1 can_open=false (and 260 keys hidden), COYG1 can_open=true, soft-deleted COYDEL can_open=false'
);

SELECT pg_temp.co_assert(
  :'both_det'::jsonb->>'success' = 'true'
  AND pg_temp.co_bool(pg_temp.co_det_line(:'both_det'::jsonb, 'COXG1')->'grn_details',  'can_open') = true
  AND pg_temp.co_bool(pg_temp.co_det_line(:'both_det'::jsonb, 'COYG1')->'grn_details',  'can_open') = true
  AND pg_temp.co_bool(pg_temp.co_det_line(:'both_det'::jsonb, 'COYDEL')->'grn_details', 'can_open') = false,
  'get_dispatch_details as X+Y account: live COXG1 and COYG1 can_open=true, soft-deleted COYDEL can_open=false'
);

SELECT pg_temp.co_assert(
  :'staff_det'::jsonb->>'success' = 'true'
  AND pg_temp.co_bool(pg_temp.co_det_line(:'staff_det'::jsonb, 'COXG1')->'grn_details',  'can_open') = true
  AND pg_temp.co_bool(pg_temp.co_det_line(:'staff_det'::jsonb, 'COYG1')->'grn_details',  'can_open') = true
  AND pg_temp.co_bool(pg_temp.co_det_line(:'staff_det'::jsonb, 'COYDEL')->'grn_details', 'can_open') = true
  AND :'staff_real_grn_y_del'::jsonb->>'success' = 'true'
  AND :'staff_real_disp_y_del'::jsonb->>'success' = 'true'
  AND :'admin_det'::jsonb->>'success' = 'true'
  AND pg_temp.co_bool(pg_temp.co_det_line(:'admin_det'::jsonb, 'COXG1')->'grn_details',  'can_open') = true
  AND pg_temp.co_bool(pg_temp.co_det_line(:'admin_det'::jsonb, 'COYG1')->'grn_details',  'can_open') = true
  AND pg_temp.co_bool(pg_temp.co_det_line(:'admin_det'::jsonb, 'COYDEL')->'grn_details', 'can_open') = true
  AND :'admin_real_grn_y_del'::jsonb->>'success' = 'true'
  AND :'admin_real_disp_y_del'::jsonb->>'success' = 'true',
  'get_dispatch_details as staff and admin: COXG1, COYG1, and soft-deleted COYDEL all have can_open=true'
);

-- 6. Assertions: get_customer_dispatch_list dispatches[].items[].can_open_grn (survives migration 260 key subtraction)
SELECT pg_temp.co_assert(
  :'y_list'::jsonb->>'success' = 'true'
  AND pg_temp.co_bool(pg_temp.co_list_item(:'y_list'::jsonb, 'COXG1'),  'can_open_grn') = false
  AND NOT (pg_temp.co_list_item(:'y_list'::jsonb, 'COXG1') ? 'grn_qty')
  AND pg_temp.co_bool(pg_temp.co_list_item(:'y_list'::jsonb, 'COYG1'),  'can_open_grn') = true
  AND pg_temp.co_bool(pg_temp.co_list_item(:'y_list'::jsonb, 'COYDEL'), 'can_open_grn') = false,
  'get_customer_dispatch_list as Y: COXG1 can_open_grn=false (and grn_qty hidden), COYG1 true, COYDEL false'
);

SELECT pg_temp.co_assert(
  :'both_list'::jsonb->>'success' = 'true'
  AND pg_temp.co_bool(pg_temp.co_list_item(:'both_list'::jsonb, 'COXG1'),  'can_open_grn') = true
  AND pg_temp.co_bool(pg_temp.co_list_item(:'both_list'::jsonb, 'COYG1'),  'can_open_grn') = true
  AND pg_temp.co_bool(pg_temp.co_list_item(:'both_list'::jsonb, 'COYDEL'), 'can_open_grn') = false,
  'get_customer_dispatch_list as X+Y account: COXG1 and COYG1 true, soft-deleted COYDEL false'
);

SELECT pg_temp.co_assert(
  :'staff_list'::jsonb->>'success' = 'true'
  AND pg_temp.co_bool(pg_temp.co_list_item(:'staff_list'::jsonb, 'COXG1'),  'can_open_grn') = true
  AND pg_temp.co_bool(pg_temp.co_list_item(:'staff_list'::jsonb, 'COYG1'),  'can_open_grn') = true
  AND pg_temp.co_bool(pg_temp.co_list_item(:'staff_list'::jsonb, 'COYDEL'), 'can_open_grn') = true
  AND :'admin_list'::jsonb->>'success' = 'true'
  AND pg_temp.co_bool(pg_temp.co_list_item(:'admin_list'::jsonb, 'COXG1'),  'can_open_grn') = true
  AND pg_temp.co_bool(pg_temp.co_list_item(:'admin_list'::jsonb, 'COYG1'),  'can_open_grn') = true
  AND pg_temp.co_bool(pg_temp.co_list_item(:'admin_list'::jsonb, 'COYDEL'), 'can_open_grn') = true,
  'get_customer_dispatch_list as staff and admin: COXG1, COYG1, and COYDEL all true'
);

-- 6b. WH-563 (topic migration "customer dispatch list items carry grn id"): dispatches[].items[].grn_id is the id of the line's GRN.
-- The app links the GRN cell only when can_open_grn is true; the id itself is also sent on a line the caller may not open.
CREATE FUNCTION pg_temp.co_list_items_missing_grn_id(answer jsonb) RETURNS integer LANGUAGE sql AS $$
  SELECT count(*)::integer
    FROM jsonb_path_query(answer, '$.data.dispatches[*].items[*]') AS i
   WHERE jsonb_typeof(i->'grn_id') IS DISTINCT FROM 'string'
$$;
CREATE FUNCTION pg_temp.co_list_items_wrong_grn_id(answer jsonb) RETURNS integer LANGUAGE sql AS $$
  SELECT count(*)::integer
    FROM jsonb_path_query(answer, '$.data.dispatches[*].items[*]') AS i
    LEFT JOIN public.goodsreceived g ON g.id::text = i->>'grn_id'
   WHERE g.gr_no IS DISTINCT FROM i->>'gr_no'
$$;

SELECT pg_temp.co_assert(
  pg_temp.co_list_item(:'y_list'::jsonb, 'COYG1')->>'grn_id' = :'grn_y_live'
  AND pg_temp.co_bool(pg_temp.co_list_item(:'y_list'::jsonb, 'COYG1'), 'can_open_grn') = true,
  'get_customer_dispatch_list as Y: own live line COYG1 carries grn_id = the GRN id, can_open_grn true'
);
SELECT pg_temp.co_assert(
  pg_temp.co_list_item(:'y_list'::jsonb, 'COXG1')->>'grn_id' = :'grn_x_live'
  AND pg_temp.co_bool(pg_temp.co_list_item(:'y_list'::jsonb, 'COXG1'), 'can_open_grn') = false,
  'get_customer_dispatch_list as Y: another customer''s line COXG1 carries that GRN''s id with can_open_grn false'
);
SELECT pg_temp.co_assert(
  pg_temp.co_list_item(:'y_list'::jsonb, 'COYDEL')->>'grn_id' = :'grn_y_del'
  AND pg_temp.co_bool(pg_temp.co_list_item(:'y_list'::jsonb, 'COYDEL'), 'can_open_grn') = false,
  'get_customer_dispatch_list as Y: deleted GRN line COYDEL carries its grn_id, can_open_grn false'
);
SELECT pg_temp.co_assert(
  pg_temp.co_list_item(:'both_list'::jsonb, 'COXG1')->>'grn_id'  = :'grn_x_live'
  AND pg_temp.co_list_item(:'both_list'::jsonb, 'COYG1')->>'grn_id'  = :'grn_y_live'
  AND pg_temp.co_list_item(:'both_list'::jsonb, 'COYDEL')->>'grn_id' = :'grn_y_del',
  'get_customer_dispatch_list as X+Y account: grn_id is the GRN id on COXG1, COYG1 and COYDEL'
);
SELECT pg_temp.co_assert(
  pg_temp.co_list_item(:'staff_list'::jsonb, 'COXG1')->>'grn_id'  = :'grn_x_live'
  AND pg_temp.co_list_item(:'staff_list'::jsonb, 'COYG1')->>'grn_id'  = :'grn_y_live'
  AND pg_temp.co_list_item(:'staff_list'::jsonb, 'COYDEL')->>'grn_id' = :'grn_y_del'
  AND pg_temp.co_list_item(:'admin_list'::jsonb, 'COXG1')->>'grn_id'  = :'grn_x_live'
  AND pg_temp.co_list_item(:'admin_list'::jsonb, 'COYG1')->>'grn_id'  = :'grn_y_live'
  AND pg_temp.co_list_item(:'admin_list'::jsonb, 'COYDEL')->>'grn_id' = :'grn_y_del',
  'get_customer_dispatch_list as staff and admin: grn_id is the GRN id on COXG1, COYG1 and COYDEL'
);
SELECT pg_temp.co_assert(
  pg_temp.co_list_items_missing_grn_id(:'y_list'::jsonb) = 0
  AND pg_temp.co_list_items_missing_grn_id(:'both_list'::jsonb) = 0
  AND pg_temp.co_list_items_missing_grn_id(:'staff_list'::jsonb) = 0
  AND pg_temp.co_list_items_missing_grn_id(:'admin_list'::jsonb) = 0
  AND pg_temp.co_list_items_wrong_grn_id(:'y_list'::jsonb) = 0
  AND pg_temp.co_list_items_wrong_grn_id(:'both_list'::jsonb) = 0
  AND pg_temp.co_list_items_wrong_grn_id(:'staff_list'::jsonb) = 0
  AND pg_temp.co_list_items_wrong_grn_id(:'admin_list'::jsonb) = 0
  AND jsonb_array_length(jsonb_path_query_array(:'y_list'::jsonb, '$.data.dispatches[*].items[*]')) = 3,
  'get_customer_dispatch_list: every item (3 for Y) has a grn_id string equal to the id of the GRN named by its gr_no'
);
SELECT pg_temp.co_assert(
  pg_temp.co_list_item(:'y_list'::jsonb, 'COYG1') ?& ARRAY['gr_no', 'grn_item_id', 'can_open_grn', 'grn_id', 'grn_qty']
  AND NOT (pg_temp.co_list_item(:'y_list'::jsonb, 'COXG1') ? 'grn_qty')
  AND pg_temp.co_list_item(:'y_list'::jsonb, 'COXG1') ?& ARRAY['gr_no', 'grn_item_id', 'can_open_grn', 'grn_id'],
  'get_customer_dispatch_list: grn_id sits beside gr_no, grn_item_id and can_open_grn; grn_qty still hidden on X''s line only'
);
-- Signature and grants: same argument types, jsonb result, one overload, and the same execute grants as the sibling answer
-- get_customer_dispatch_activity (customer-callable list RPC; the grant set is not changed by WH-563).
SELECT pg_temp.co_assert(
  (SELECT count(*) FROM pg_proc WHERE proname = 'get_customer_dispatch_list' AND pronamespace = 'public'::regnamespace) = 1
  AND (SELECT p.prorettype = 'jsonb'::regtype
              AND p.proargtypes::oid[] = ARRAY['uuid'::regtype::oid, 'integer'::regtype::oid, 'integer'::regtype::oid, 'boolean'::regtype::oid]
         FROM pg_proc p WHERE p.oid = 'public.get_customer_dispatch_list(uuid, integer, integer, boolean)'::regprocedure)
  AND (SELECT p.prosecdef FROM pg_proc p WHERE p.oid = 'public.get_customer_dispatch_list(uuid, integer, integer, boolean)'::regprocedure)
      = (SELECT p.prosecdef FROM pg_proc p WHERE p.oid = 'public.get_customer_dispatch_activity(uuid, date, date)'::regprocedure)
  AND (SELECT array_agg(has_function_privilege(r, 'public.get_customer_dispatch_list(uuid, integer, integer, boolean)', 'EXECUTE') ORDER BY r)
         FROM unnest(ARRAY['public', 'anon', 'authenticated', 'service_role']) r)
      = (SELECT array_agg(has_function_privilege(r, 'public.get_customer_dispatch_activity(uuid, date, date)', 'EXECUTE') ORDER BY r)
           FROM unnest(ARRAY['public', 'anon', 'authenticated', 'service_role']) r),
  'get_customer_dispatch_list keeps its (uuid, integer, integer, boolean) -> jsonb signature and the grants of its sibling answers'
);

-- 7. Assertions: get_customer_dispatch_activity dispatches[].items[].can_open_grn (survives migration 260 key subtraction)
SELECT pg_temp.co_assert(
  :'y_act'::jsonb->'summary' IS NOT NULL
  AND pg_temp.co_bool(pg_temp.co_act_item(:'y_act'::jsonb, 'COXG1'),  'can_open_grn') = false
  AND NOT (pg_temp.co_act_item(:'y_act'::jsonb, 'COXG1') ? 'orig_qty')
  AND pg_temp.co_bool(pg_temp.co_act_item(:'y_act'::jsonb, 'COYG1'),  'can_open_grn') = true
  AND pg_temp.co_bool(pg_temp.co_act_item(:'y_act'::jsonb, 'COYDEL'), 'can_open_grn') = false,
  'get_customer_dispatch_activity as Y: COXG1 can_open_grn=false (and orig_qty hidden), COYG1 true, COYDEL false'
);

SELECT pg_temp.co_assert(
  :'both_act'::jsonb->'summary' IS NOT NULL
  AND pg_temp.co_bool(pg_temp.co_act_item(:'both_act'::jsonb, 'COXG1'),  'can_open_grn') = true
  AND pg_temp.co_bool(pg_temp.co_act_item(:'both_act'::jsonb, 'COYG1'),  'can_open_grn') = true
  AND pg_temp.co_bool(pg_temp.co_act_item(:'both_act'::jsonb, 'COYDEL'), 'can_open_grn') = false,
  'get_customer_dispatch_activity as X+Y account: COXG1 and COYG1 true, soft-deleted COYDEL false'
);

SELECT pg_temp.co_assert(
  :'staff_act'::jsonb->'summary' IS NOT NULL
  AND pg_temp.co_bool(pg_temp.co_act_item(:'staff_act'::jsonb, 'COXG1'),  'can_open_grn') = true
  AND pg_temp.co_bool(pg_temp.co_act_item(:'staff_act'::jsonb, 'COYG1'),  'can_open_grn') = true
  AND pg_temp.co_bool(pg_temp.co_act_item(:'staff_act'::jsonb, 'COYDEL'), 'can_open_grn') = true
  AND :'admin_act'::jsonb->'summary' IS NOT NULL
  AND pg_temp.co_bool(pg_temp.co_act_item(:'admin_act'::jsonb, 'COXG1'),  'can_open_grn') = true
  AND pg_temp.co_bool(pg_temp.co_act_item(:'admin_act'::jsonb, 'COYG1'),  'can_open_grn') = true
  AND pg_temp.co_bool(pg_temp.co_act_item(:'admin_act'::jsonb, 'COYDEL'), 'can_open_grn') = true,
  'get_customer_dispatch_activity as staff and admin: COXG1, COYG1, and COYDEL all true'
);

-- 8. Direct helper matrix (called as supabase_admin with JWT claims set):
--    soft-deleted target GRN / dispatch + random nonexistent UUID.
SELECT set_config('request.jwt.claims', :'y_claims', true);
SELECT pg_temp.co_assert(
  warehouse_security.can_open_grn(:'grn_y_del'::uuid) = false
  AND warehouse_security.can_open_grn(:'grn_y_live'::uuid) = true
  AND warehouse_security.can_open_grn(:'grn_x_live'::uuid) = false
  AND warehouse_security.can_open_grn(gen_random_uuid()) = false
  AND warehouse_security.can_open_dispatch(:'disp_y_del'::uuid) = false
  AND warehouse_security.can_open_dispatch(:'disp_y_cross'::uuid) = true
  AND warehouse_security.can_open_dispatch(:'disp_x_own'::uuid) = false
  AND warehouse_security.can_open_dispatch(gen_random_uuid()) = false,
  'can_open_grn and can_open_dispatch as customer Y: false on soft-deleted own docs, other customer docs, and nonexistent UUID; true on live own docs'
);

SELECT set_config('request.jwt.claims', :'x_claims', true);
SELECT pg_temp.co_assert(
  warehouse_security.can_open_grn(:'grn_x_del'::uuid) = false
  AND warehouse_security.can_open_grn(:'grn_x_live'::uuid) = true
  AND warehouse_security.can_open_dispatch(:'disp_x_del'::uuid) = false
  AND warehouse_security.can_open_dispatch(:'disp_x_own'::uuid) = true
  AND warehouse_security.can_open_dispatch(:'disp_y_cross'::uuid) = false,
  'can_open_grn and can_open_dispatch as customer X: false on soft-deleted own docs and Y dispatch; true on live own docs'
);

SELECT set_config('request.jwt.claims', :'staff_claims', true);
SELECT pg_temp.co_assert(
  warehouse_security.can_open_grn(:'grn_y_del'::uuid) = true
  AND warehouse_security.can_open_grn(:'grn_x_del'::uuid) = true
  AND warehouse_security.can_open_grn(gen_random_uuid()) = false
  AND warehouse_security.can_open_dispatch(:'disp_y_del'::uuid) = true
  AND warehouse_security.can_open_dispatch(:'disp_x_del'::uuid) = true
  AND warehouse_security.can_open_dispatch(gen_random_uuid()) = false,
  'can_open_grn and can_open_dispatch as staff: true on existing soft-deleted GRNs/dispatches, false on nonexistent UUID'
);

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SELECT pg_temp.co_assert(
  warehouse_security.can_open_grn(:'grn_y_del'::uuid) = true
  AND warehouse_security.can_open_grn(:'grn_x_del'::uuid) = true
  AND warehouse_security.can_open_grn(gen_random_uuid()) = false
  AND warehouse_security.can_open_dispatch(:'disp_y_del'::uuid) = true
  AND warehouse_security.can_open_dispatch(:'disp_x_del'::uuid) = true
  AND warehouse_security.can_open_dispatch(gen_random_uuid()) = false,
  'can_open_grn and can_open_dispatch as admin: true on existing soft-deleted GRNs/dispatches, false on nonexistent UUID'
);

-- 9. Authorization refusals across all 4 RPCs (anon and cross-customer).
SELECT set_config('request.jwt.claims', '', true);
SET LOCAL ROLE anon;
SELECT pg_temp.co_try(format('SELECT public.get_customer_activity_detail(%L::uuid, %L::date, %L::date)', :'cust_x', '2025-06-01', '2025-06-30')) AS anon_act_det_err,
       pg_temp.co_try(format('SELECT public.get_dispatch_details(%L::uuid)', :'disp_y_cross')) AS anon_det_err,
       pg_temp.co_try(format('SELECT public.get_customer_dispatch_list(%L::uuid, 20, 0, true)', :'cust_y')) AS anon_list_err,
       pg_temp.co_try(format('SELECT public.get_customer_dispatch_activity(%L::uuid, %L::date, %L::date)', :'cust_y', '2025-06-01', '2025-06-30')) AS anon_act_err \gset
RESET ROLE;

SELECT set_config('request.jwt.claims', :'y_claims', true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.co_try(format('SELECT public.get_customer_activity_detail(%L::uuid, %L::date, %L::date)', :'cust_x', '2025-06-01', '2025-06-30')) AS y_act_det_x_err,
       pg_temp.co_try(format('SELECT public.get_customer_dispatch_list(%L::uuid, 20, 0, true)', :'cust_x')) AS y_list_x_err,
       pg_temp.co_try(format('SELECT public.get_customer_dispatch_activity(%L::uuid, %L::date, %L::date)', :'cust_x', '2025-06-01', '2025-06-30')) AS y_act_x_err \gset
RESET ROLE;

SELECT pg_temp.co_assert(
  pg_temp.co_refused(:'anon_act_det_err'::jsonb)
  AND pg_temp.co_refused(:'anon_det_err'::jsonb)
  AND pg_temp.co_refused(:'anon_list_err'::jsonb)
  AND pg_temp.co_refused(:'anon_act_err'::jsonb)
  AND pg_temp.co_refused(:'y_act_det_x_err'::jsonb)
  AND pg_temp.co_refused(:'y_list_x_err'::jsonb)
  AND pg_temp.co_refused(:'y_act_x_err'::jsonb),
  'all four RPCs refuse anon and cross-customer calls with 42501'
);

ROLLBACK;
\echo 'WH-551 customer answers say can open grn and dispatch checks passed.'
