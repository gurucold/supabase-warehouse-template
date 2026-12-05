-- Migration "deleted participant flag old accounts" (WH-493): get_grn_details and get_dispatch_details answer supervisor_details.is_deleted
-- true also for a profile whose mobile starts 'DEL' with deleted_at NULL, as the first chain left a deleted account ('DEL' + 11 hex).
-- Fixture: receipt and dispatch each with an old-chain deleted supervisor (OGG, ODG; deleted_at NULL, mobile DEL + 11 hex), a live
-- supervisor (OLG, ODL). Read as administrator, supervisor, staff and the customer account.
-- Runs ONLY in migrations.sh's fresh, network-disabled database. All rows roll back.
\set ON_ERROR_STOP on
BEGIN;
CREATE FUNCTION pg_temp.do_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'deleted participant flag old accounts: %', label; END IF; END $$;
CREATE FUNCTION pg_temp.do_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE challenge jsonb; login jsonb; claims jsonb;
BEGIN
  challenge := public.operator_prepare_otp(phone);
  PERFORM public.operator_finish_otp((challenge#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  login := public.operator_verify_otp(phone, challenge#>>'{data,otp_code}');
  PERFORM pg_temp.do_assert(login#>>'{data,action}' = 'login', 'login ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', s.id)
    INTO claims FROM public.user_profiles p JOIN warehouse_security.refresh_sessions s ON s.user_id = p.auth_user_id
    WHERE p.mobile = warehouse_security.normalize_phone(phone) ORDER BY s.created_at DESC LIMIT 1;
  RETURN claims;
END $$;
CREATE FUNCTION pg_temp.do_keys(o jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(k, ',' ORDER BY k) FROM jsonb_object_keys(o) k $$;
INSERT INTO warehouse_security.auth_config(key, value) VALUES
 ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'), ('auth_mode', 'operator'), ('demo_auth_enabled', 'false')
 ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
 msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST';
SELECT warehouse_security.bootstrap_first_admin('9888895001', 'Old Flag Administrator');
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
 (gen_random_uuid(), '919888895002', 'Old Flag Staff', 'staff', true, 'approved'),
 (gen_random_uuid(), '919888895003', 'Old Flag Customer', 'customer', true, 'approved'),
 (gen_random_uuid(), '919888895004', 'Old Flag Live Supervisor', 'supervisor', true, 'approved');
-- As the old chain left it: DEL + eleven hex characters, deleted_at NULL (the 113 backfill matched twelve).
INSERT INTO public.user_profiles(auth_user_id, mobile, name, display_name, role, active, enrollment_status)
 VALUES (gen_random_uuid(), 'DEL0123456789a', 'Deleted User', 'Deleted User', 'supervisor', false, 'disabled');
SELECT pg_temp.do_login('9888895001') AS admin_claims \gset
SELECT pg_temp.do_login('9888895002') AS staff_claims \gset
SELECT pg_temp.do_login('9888895003') AS cust_claims \gset
SELECT pg_temp.do_login('9888895004') AS sup_claims \gset
SELECT id AS live_id FROM public.user_profiles WHERE mobile = '919888895004' \gset
SELECT id AS old_id FROM public.user_profiles WHERE mobile = 'DEL0123456789a' \gset
SELECT pg_temp.do_assert(length('DEL0123456789a') = 14 AND (SELECT deleted_at IS NULL FROM public.user_profiles WHERE id = :'old_id'::uuid),
 'fixture: DEL + 11 hex and deleted_at NULL');
INSERT INTO public.customers(name, mobile) VALUES ('Old Flag Cold', '9888895011') RETURNING id AS cust \gset
INSERT INTO public.items(name, packaging) VALUES ('Old Flag Garlic', 'Bag') RETURNING id AS garlic \gset
INSERT INTO public.users_customers_new(user_profile_id, customer_id, active)
 SELECT id, :'cust'::uuid, true FROM public.user_profiles WHERE mobile = '919888895003';
INSERT INTO public.goodsreceived(gr_no, customer_id, customer_name, date, supervisor_id, supervisor_name)
 SELECT v.gr_no, :'cust', 'Old Flag Cold', now() - interval '2 days', v.sup, v.sup_name
 FROM (VALUES ('OLG', :'live_id'::uuid, 'Old Flag Live Supervisor'), ('OGG', :'old_id'::uuid, 'Deleted User')) v(gr_no, sup, sup_name);
INSERT INTO public.goodsreceived_trl(gr_id, item_id, item_name, qty, stock, package_mark)
 SELECT g.id, :'garlic', 'Old Flag Garlic', 10, 10, 'M' || g.gr_no FROM public.goodsreceived g WHERE g.gr_no IN ('OLG', 'OGG');
INSERT INTO public.dispatch(disp_no, disp_date, customer_id, customer_name, supervisor_id, supervisor_name)
 SELECT v.disp_no, now() - interval '1 day', :'cust', 'Old Flag Cold', v.sup, v.sup_name
 FROM (VALUES ('ODL', :'live_id'::uuid, 'Old Flag Live Supervisor'), ('ODG', :'old_id'::uuid, 'Deleted User')) v(disp_no, sup, sup_name);
INSERT INTO public.dispatch_trl(gr_id, gr_trl_id, disp_id, disp_qty)
 SELECT t.gr_id, t.id, d.id, 1 FROM (VALUES ('MOLG', 'ODL'), ('MOGG', 'ODG')) v(mark, disp_no)
 JOIN public.goodsreceived_trl t ON t.package_mark = v.mark JOIN public.dispatch d ON d.disp_no = v.disp_no;
SELECT id AS grn_live FROM public.goodsreceived WHERE gr_no = 'OLG' \gset
SELECT id AS grn_old FROM public.goodsreceived WHERE gr_no = 'OGG' \gset
SELECT id AS dsp_live FROM public.dispatch WHERE disp_no = 'ODL' \gset
SELECT id AS dsp_old FROM public.dispatch WHERE disp_no = 'ODG' \gset

SELECT set_config('request.jwt.claims', :'admin_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_grn_details(:'grn_live') AS a_gl, public.get_grn_details(:'grn_old') AS a_go,
       public.get_dispatch_details(:'dsp_live') AS a_dl, public.get_dispatch_details(:'dsp_old') AS a_do \gset
RESET ROLE;
SELECT set_config('request.jwt.claims', :'sup_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_grn_details(:'grn_live') AS p_gl, public.get_grn_details(:'grn_old') AS p_go,
       public.get_dispatch_details(:'dsp_live') AS p_dl, public.get_dispatch_details(:'dsp_old') AS p_do \gset
RESET ROLE;
SELECT set_config('request.jwt.claims', :'staff_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_grn_details(:'grn_live') AS s_gl, public.get_grn_details(:'grn_old') AS s_go,
       public.get_dispatch_details(:'dsp_live') AS s_dl, public.get_dispatch_details(:'dsp_old') AS s_do \gset
RESET ROLE;
SELECT set_config('request.jwt.claims', :'cust_claims', true);
SET LOCAL ROLE authenticated;
SELECT public.get_grn_details(:'grn_live') AS c_gl, public.get_grn_details(:'grn_old') AS c_go,
       public.get_dispatch_details(:'dsp_live') AS c_dl, public.get_dispatch_details(:'dsp_old') AS c_do \gset
RESET ROLE;

-- Old-chain deleted account: flag true for all four roles on both documents.
SELECT pg_temp.do_assert(
 (SELECT bool_and(d#>'{data,grn,supervisor_details,is_deleted}' = 'true'::jsonb) FROM (VALUES (:'a_go'::jsonb), (:'p_go'::jsonb), (:'s_go'::jsonb), (:'c_go'::jsonb)) t(d)),
 'GRN details: an old-chain deleted supervisor (DEL + 11 hex, deleted_at NULL) is flagged for every role: ' || :'c_go');
SELECT pg_temp.do_assert(
 (SELECT bool_and(d#>'{data,dispatch,supervisor_details,is_deleted}' = 'true'::jsonb) FROM (VALUES (:'a_do'::jsonb), (:'p_do'::jsonb), (:'s_do'::jsonb), (:'c_do'::jsonb)) t(d)),
 'dispatch details: an old-chain deleted supervisor is flagged for every role: ' || :'c_do');
-- Live person: still false.
SELECT pg_temp.do_assert(
 (SELECT bool_and(d#>'{data,grn,supervisor_details,is_deleted}' = 'false'::jsonb) FROM (VALUES (:'a_gl'::jsonb), (:'p_gl'::jsonb), (:'s_gl'::jsonb), (:'c_gl'::jsonb)) t(d))
 AND (SELECT bool_and(d#>'{data,dispatch,supervisor_details,is_deleted}' = 'false'::jsonb) FROM (VALUES (:'a_dl'::jsonb), (:'p_dl'::jsonb), (:'s_dl'::jsonb), (:'c_dl'::jsonb)) t(d)),
 'a live supervisor is still not flagged');
-- The customer is still not sent a mobile, a role, or any DEL text.
SELECT pg_temp.do_assert(
 pg_temp.do_keys(:'c_go'::jsonb#>'{data,grn,supervisor_details}') = 'display_name,id,is_deleted,name'
 AND pg_temp.do_keys(:'c_do'::jsonb#>'{data,dispatch,supervisor_details}') = 'display_name,id,is_deleted,name'
 AND :'c_go'::text NOT LIKE '%DEL%' AND :'c_do'::text NOT LIKE '%DEL%' AND :'c_go'::text NOT LIKE '%0123456789a%'
 AND :'c_do'::text NOT LIKE '%0123456789a%', 'the customer is sent no mobile, no role and no DEL text: ' || :'c_go');
-- Staff still see the keys they saw (nothing but is_deleted is new).
SELECT pg_temp.do_assert(pg_temp.do_keys(:'s_go'::jsonb#>'{data,grn,supervisor_details}') = 'display_name,id,is_deleted,mobile,name,role'
 AND pg_temp.do_keys(:'s_do'::jsonb#>'{data,dispatch,supervisor_details}') = 'display_name,id,is_deleted,mobile,name,role',
 'staff keys unchanged: ' || :'s_go');

-- Running the patch again changes nothing (the text of migration 255, run a second time).
SELECT string_agg(pg_get_functiondef(f), E'\n') AS defs_before
 FROM unnest(ARRAY['public.get_grn_details(uuid)', 'public.get_dispatch_details(uuid)']::regprocedure[]) f \gset
DO $patch$
DECLARE
  v_old constant text := $m$'is_deleted', u.deleted_at IS NOT NULL$m$;
  v_new constant text := $m$'is_deleted', u.deleted_at IS NOT NULL OR u.mobile LIKE 'DEL%'$m$;
  v_function regprocedure;
  v_def text;
  v_count integer;
BEGIN
  FOREACH v_function IN ARRAY ARRAY['public.get_grn_details(uuid)', 'public.get_dispatch_details(uuid)']::regprocedure[] LOOP
    v_def := pg_get_functiondef(v_function);
    CONTINUE WHEN position(v_new IN v_def) > 0;
    v_count := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
    IF v_count <> 1 THEN RAISE EXCEPTION '%: expected the is_deleted marker once, found % times', v_function, v_count; END IF;
    EXECUTE replace(v_def, v_old, v_new);
  END LOOP;
END
$patch$;
SELECT string_agg(pg_get_functiondef(f), E'\n') AS defs_after
 FROM unnest(ARRAY['public.get_grn_details(uuid)', 'public.get_dispatch_details(uuid)']::regprocedure[]) f \gset
SELECT pg_temp.do_assert(:'defs_before' = :'defs_after' AND position('u.mobile LIKE ''DEL%''' IN :'defs_after') > 0
 AND (length(:'defs_after') - length(replace(:'defs_after', 'u.mobile LIKE ''DEL%''', ''))) / length('u.mobile LIKE ''DEL%''') = 2,
 'a second run of the patch leaves both function definitions unchanged, the rule present once in each');
ROLLBACK;
