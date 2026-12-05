-- Migration "deleted participant flag" (WH-493): get_grn_details (data.grn.supervisor_details) and get_dispatch_details
-- (data.dispatch.supervisor_details) answer `is_deleted`, true when the person deleted their account (user_profiles.deleted_at),
-- to every role that gets the object, a customer account included; the customer is still not sent mobile or role.
-- Fixture: receipt and dispatch each with a live supervisor (FLG, FDL), a supervisor who then deletes the account the way the app does,
-- delete_user_account() (FGG, FDG), and no supervisor (FNG, FDN). Customer one is linked to a customer account; customer two to another.
-- Runs ONLY in migrations.sh's fresh, network-disabled database. All rows roll back.
\set ON_ERROR_STOP on
BEGIN;
CREATE FUNCTION pg_temp.dp_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'deleted participant flag: %', label; END IF; END $$;
CREATE FUNCTION pg_temp.dp_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE challenge jsonb; login jsonb; claims jsonb;
BEGIN
  challenge := public.operator_prepare_otp(phone);
  PERFORM public.operator_finish_otp((challenge#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  login := public.operator_verify_otp(phone, challenge#>>'{data,otp_code}');
  PERFORM pg_temp.dp_assert(login#>>'{data,action}' = 'login', 'login ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', s.id)
    INTO claims FROM public.user_profiles p JOIN warehouse_security.refresh_sessions s ON s.user_id = p.auth_user_id
    WHERE p.mobile = warehouse_security.normalize_phone(phone) ORDER BY s.created_at DESC LIMIT 1;
  RETURN claims;
END $$;
-- The sorted key list of an object, so a key added or lost shows as a difference.
CREATE FUNCTION pg_temp.dp_keys(o jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(k, ',' ORDER BY k) FROM jsonb_object_keys(o) k $$;
INSERT INTO warehouse_security.auth_config(key, value) VALUES
 ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'), ('auth_mode', 'operator'), ('demo_auth_enabled', 'false')
 ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
 msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST';
SELECT warehouse_security.bootstrap_first_admin('9888894001', 'Flag Administrator');
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
 (gen_random_uuid(), '919888894002', 'Flag Staff', 'staff', true, 'approved'),
 (gen_random_uuid(), '919888894003', 'Flag Customer', 'customer', true, 'approved'),
 (gen_random_uuid(), '919888894004', 'Flag Live Supervisor', 'supervisor', true, 'approved'),
 (gen_random_uuid(), '919888894005', 'Flag Leaving Supervisor', 'supervisor', true, 'approved'),
 (gen_random_uuid(), '919888894006', 'Flag Other Customer', 'customer', true, 'approved');
SELECT pg_temp.dp_login('9888894001') AS admin_claims \gset
SELECT pg_temp.dp_login('9888894002') AS staff_claims \gset
SELECT pg_temp.dp_login('9888894003') AS cust_claims \gset
SELECT pg_temp.dp_login('9888894004') AS sup_claims \gset
SELECT pg_temp.dp_login('9888894005') AS leaver_claims \gset
SELECT pg_temp.dp_login('9888894006') AS other_claims \gset
SELECT id AS live_id FROM public.user_profiles WHERE mobile = '919888894004' \gset
SELECT id AS gone_id FROM public.user_profiles WHERE mobile = '919888894005' \gset
INSERT INTO public.customers(name, mobile) VALUES ('Flag Cold One', '9888894011') RETURNING id AS cust \gset
INSERT INTO public.customers(name, mobile) VALUES ('Flag Cold Two', '9888894012') RETURNING id AS cust2 \gset
INSERT INTO public.items(name, packaging) VALUES ('Flag Garlic', 'Bag') RETURNING id AS garlic \gset
INSERT INTO public.users_customers_new(user_profile_id, customer_id, active)
 SELECT id, :'cust'::uuid, true FROM public.user_profiles WHERE mobile = '919888894003'
 UNION ALL SELECT id, :'cust2'::uuid, true FROM public.user_profiles WHERE mobile = '919888894006';
INSERT INTO public.goodsreceived(gr_no, customer_id, customer_name, date, supervisor_id, supervisor_name)
 SELECT v.gr_no, :'cust', 'Flag Cold One', now() - interval '2 days', v.sup, v.sup_name
 FROM (VALUES ('FLG', :'live_id'::uuid, 'Flag Live Supervisor'), ('FGG', :'gone_id'::uuid, 'Flag Leaving Supervisor'),
              ('FNG', NULL::uuid, NULL::text)) v(gr_no, sup, sup_name);
INSERT INTO public.goodsreceived_trl(gr_id, item_id, item_name, qty, stock, package_mark)
 SELECT g.id, :'garlic', 'Flag Garlic', 10, 10, 'M' || g.gr_no FROM public.goodsreceived g WHERE g.gr_no IN ('FLG', 'FGG', 'FNG');
INSERT INTO public.dispatch(disp_no, disp_date, customer_id, customer_name, supervisor_id, supervisor_name)
 SELECT v.disp_no, now() - interval '1 day', :'cust', 'Flag Cold One', v.sup, v.sup_name
 FROM (VALUES ('FDL', :'live_id'::uuid, 'Flag Live Supervisor'), ('FDG', :'gone_id'::uuid, 'Flag Leaving Supervisor'),
              ('FDN', NULL::uuid, NULL::text)) v(disp_no, sup, sup_name);
INSERT INTO public.dispatch_trl(gr_id, gr_trl_id, disp_id, disp_qty)
 SELECT t.gr_id, t.id, d.id, 1 FROM (VALUES ('MFLG', 'FDL'), ('MFGG', 'FDG'), ('MFNG', 'FDN')) v(mark, disp_no)
 JOIN public.goodsreceived_trl t ON t.package_mark = v.mark JOIN public.dispatch d ON d.disp_no = v.disp_no;
SELECT id AS grn_live FROM public.goodsreceived WHERE gr_no = 'FLG' \gset
SELECT id AS grn_gone FROM public.goodsreceived WHERE gr_no = 'FGG' \gset
SELECT id AS grn_none FROM public.goodsreceived WHERE gr_no = 'FNG' \gset
SELECT id AS dsp_live FROM public.dispatch WHERE disp_no = 'FDL' \gset
SELECT id AS dsp_gone FROM public.dispatch WHERE disp_no = 'FDG' \gset
SELECT id AS dsp_none FROM public.dispatch WHERE disp_no = 'FDN' \gset

-- Before the account is deleted: the flag is false for the same person.
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_grn_details(:'grn_gone') AS a_grn_before, public.get_dispatch_details(:'dsp_gone') AS a_dsp_before \gset
RESET ROLE;
SELECT pg_temp.dp_assert(:'a_grn_before'::jsonb#>'{data,grn,supervisor_details,is_deleted}' = 'false'::jsonb
 AND :'a_dsp_before'::jsonb#>'{data,dispatch,supervisor_details,is_deleted}' = 'false'::jsonb
 AND :'a_grn_before'::jsonb#>>'{data,grn,supervisor_details,name}' = 'Flag Leaving Supervisor',
 'a live person is not flagged before the account is deleted: ' || :'a_grn_before');

-- The person deletes the account the way the app does.
SELECT set_config('request.jwt.claims', :'leaver_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.delete_user_account() AS del \gset
RESET ROLE;
SELECT pg_temp.dp_assert(:'del'::jsonb->>'success' = 'true'
 AND (SELECT deleted_at IS NOT NULL FROM public.user_profiles WHERE id = :'gone_id'::uuid), 'account deleted: ' || :'del');

-- Read every document as each role that may read it.
SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_grn_details(:'grn_live') AS a_gl, public.get_grn_details(:'grn_gone') AS a_gg, public.get_grn_details(:'grn_none') AS a_gn,
       public.get_dispatch_details(:'dsp_live') AS a_dl, public.get_dispatch_details(:'dsp_gone') AS a_dg, public.get_dispatch_details(:'dsp_none') AS a_dn \gset
RESET ROLE;
SELECT set_config('request.jwt.claims', :'sup_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_grn_details(:'grn_live') AS p_gl, public.get_grn_details(:'grn_gone') AS p_gg,
       public.get_dispatch_details(:'dsp_live') AS p_dl, public.get_dispatch_details(:'dsp_gone') AS p_dg \gset
RESET ROLE;
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_grn_details(:'grn_live') AS s_gl, public.get_grn_details(:'grn_gone') AS s_gg,
       public.get_dispatch_details(:'dsp_live') AS s_dl, public.get_dispatch_details(:'dsp_gone') AS s_dg \gset
RESET ROLE;
SELECT set_config('request.jwt.claims', :'cust_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_grn_details(:'grn_live') AS c_gl, public.get_grn_details(:'grn_gone') AS c_gg, public.get_grn_details(:'grn_none') AS c_gn,
       public.get_dispatch_details(:'dsp_live') AS c_dl, public.get_dispatch_details(:'dsp_gone') AS c_dg, public.get_dispatch_details(:'dsp_none') AS c_dn \gset
RESET ROLE;
-- A customer account of another customer may not read these documents.
SELECT set_config('request.jwt.claims', :'other_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_grn_details(:'grn_gone') AS o_gg, public.get_dispatch_details(:'dsp_gone') AS o_dg \gset
RESET ROLE;
-- No login at all: the grant is absent.
SELECT pg_temp.dp_assert(NOT has_function_privilege('anon', 'public.get_grn_details(uuid)', 'EXECUTE')
 AND NOT has_function_privilege('anon', 'public.get_dispatch_details(uuid)', 'EXECUTE'), 'anon has no EXECUTE on the detail reads');

-- Deleted person: flag true, for administrator, supervisor, staff and customer, on both documents.
SELECT pg_temp.dp_assert(
 (SELECT bool_and(d#>'{data,grn,supervisor_details,is_deleted}' = 'true'::jsonb) FROM (VALUES (:'a_gg'::jsonb), (:'p_gg'::jsonb), (:'s_gg'::jsonb), (:'c_gg'::jsonb)) t(d)),
 'GRN details: a deleted supervisor is flagged for administrator, supervisor, staff and customer: ' || :'c_gg');
SELECT pg_temp.dp_assert(
 (SELECT bool_and(d#>'{data,dispatch,supervisor_details,is_deleted}' = 'true'::jsonb) FROM (VALUES (:'a_dg'::jsonb), (:'p_dg'::jsonb), (:'s_dg'::jsonb), (:'c_dg'::jsonb)) t(d)),
 'dispatch details: a deleted supervisor is flagged for administrator, supervisor, staff and customer: ' || :'c_dg');
-- Live person: flag false (present, boolean, not null), for the same four roles.
SELECT pg_temp.dp_assert(
 (SELECT bool_and(d#>'{data,grn,supervisor_details,is_deleted}' = 'false'::jsonb) FROM (VALUES (:'a_gl'::jsonb), (:'p_gl'::jsonb), (:'s_gl'::jsonb), (:'c_gl'::jsonb)) t(d)),
 'GRN details: a live supervisor is not flagged: ' || :'c_gl');
SELECT pg_temp.dp_assert(
 (SELECT bool_and(d#>'{data,dispatch,supervisor_details,is_deleted}' = 'false'::jsonb) FROM (VALUES (:'a_dl'::jsonb), (:'p_dl'::jsonb), (:'s_dl'::jsonb), (:'c_dl'::jsonb)) t(d)),
 'dispatch details: a live supervisor is not flagged: ' || :'c_dl');
-- No supervisor on the document: supervisor_details stays null, with no flag made up.
SELECT pg_temp.dp_assert(:'a_gn'::jsonb#>'{data,grn,supervisor_details}' = 'null'::jsonb
 AND :'c_gn'::jsonb#>'{data,grn,supervisor_details}' = 'null'::jsonb
 AND :'a_dn'::jsonb#>'{data,dispatch,supervisor_details}' = 'null'::jsonb
 AND :'c_dn'::jsonb#>'{data,dispatch,supervisor_details}' = 'null'::jsonb, 'no supervisor: supervisor_details stays null');

-- Shape: only is_deleted is new. Administrator, supervisor and staff keep id, name, display_name, mobile, role; the customer keeps
-- id, name, display_name only, and is never sent the deleted account's number (DEL...) or role.
SELECT pg_temp.dp_assert(
 (SELECT bool_and(pg_temp.dp_keys(d#>'{data,grn,supervisor_details}') = 'display_name,id,is_deleted,mobile,name,role')
   FROM (VALUES (:'a_gl'::jsonb), (:'a_gg'::jsonb), (:'p_gl'::jsonb), (:'p_gg'::jsonb), (:'s_gl'::jsonb), (:'s_gg'::jsonb)) t(d))
 AND (SELECT bool_and(pg_temp.dp_keys(d#>'{data,dispatch,supervisor_details}') = 'display_name,id,is_deleted,mobile,name,role')
   FROM (VALUES (:'a_dl'::jsonb), (:'a_dg'::jsonb), (:'p_dl'::jsonb), (:'p_dg'::jsonb), (:'s_dl'::jsonb), (:'s_dg'::jsonb)) t(d)),
 'supervisor_details keys for administrator, supervisor and staff: ' || :'s_gg');
SELECT pg_temp.dp_assert(
 (SELECT bool_and(pg_temp.dp_keys(d#>'{data,grn,supervisor_details}') = 'display_name,id,is_deleted,name') FROM (VALUES (:'c_gl'::jsonb), (:'c_gg'::jsonb)) t(d))
 AND (SELECT bool_and(pg_temp.dp_keys(d#>'{data,dispatch,supervisor_details}') = 'display_name,id,is_deleted,name') FROM (VALUES (:'c_dl'::jsonb), (:'c_dg'::jsonb)) t(d)),
 'supervisor_details keys for the customer: ' || :'c_gg');
SELECT pg_temp.dp_assert(:'c_gg'::text NOT LIKE '%DEL%' AND :'c_dg'::text NOT LIKE '%DEL%' AND :'c_gg'::text NOT LIKE '%919888894005%'
 AND :'c_dg'::text NOT LIKE '%919888894005%', 'the customer is not sent the deleted account''s number: ' || :'c_gg');
-- The rest of each answer keeps its shape: the same keys whether the supervisor is live, deleted or absent.
SELECT pg_temp.dp_assert(pg_temp.dp_keys(:'a_gl'::jsonb#>'{data,grn}') = pg_temp.dp_keys(:'a_gg'::jsonb#>'{data,grn}')
 AND pg_temp.dp_keys(:'a_dl'::jsonb#>'{data,dispatch}') = pg_temp.dp_keys(:'a_dg'::jsonb#>'{data,dispatch}')
 AND pg_temp.dp_keys(:'a_gl'::jsonb#>'{data,grn}') = pg_temp.dp_keys(:'a_gn'::jsonb#>'{data,grn}')
 AND pg_temp.dp_keys(:'a_dl'::jsonb#>'{data,dispatch}') = pg_temp.dp_keys(:'a_dn'::jsonb#>'{data,dispatch}')
 AND pg_temp.dp_keys(:'a_gl'::jsonb->'data') = pg_temp.dp_keys(:'a_gg'::jsonb->'data'),
 'the document keys do not depend on the supervisor: ' || pg_temp.dp_keys(:'a_gl'::jsonb#>'{data,grn}'));
-- Deleting the account changes only supervisor_details (and the row's own update stamp) in the same document.
SELECT pg_temp.dp_assert((:'a_grn_before'::jsonb#>'{data,grn}') - 'supervisor_details'::text - 'updated_at'::text = (:'a_gg'::jsonb#>'{data,grn}') - 'supervisor_details'::text - 'updated_at'::text
 AND (:'a_dsp_before'::jsonb#>'{data,dispatch}') - 'supervisor_details'::text - 'updated_at'::text = (:'a_dg'::jsonb#>'{data,dispatch}') - 'supervisor_details'::text - 'updated_at'::text,
 'deleting the account changes nothing else in the document, only supervisor_details');
SELECT pg_temp.dp_assert(:'a_gg'::jsonb#>>'{data,grn,supervisor_details,name}' = 'Deleted User'
 AND :'a_gg'::jsonb#>>'{data,grn,supervisor_details,id}' = :'gone_id', 'the deleted person is the same row, named by the server as before');

-- A customer account of another customer cannot read the documents, and learns nothing of the flag.
SELECT pg_temp.dp_assert(:'o_gg'::text NOT LIKE '%is_deleted%' AND :'o_dg'::text NOT LIKE '%is_deleted%'
 AND :'o_gg'::text NOT LIKE '%Flag Cold One%' AND :'o_dg'::text NOT LIKE '%Flag Cold One%',
 'another customer''s account gets no document and no flag: ' || :'o_gg' || :'o_dg');
ROLLBACK;
\echo 'Deleted participant flag checks passed.'
