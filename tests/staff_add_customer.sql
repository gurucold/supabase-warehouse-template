-- WH-643, topic staff_add_customer: staff may add a customer, and nothing more.
--   * create_customer: an active administrator, supervisor or staff account adds one; a customer account, a deactivated account and anon do not;
--   * staff meet the same name, mobile and duplicate checks as a manager, and the new customer is audited under their own account;
--   * every other customer write stays refused for staff, through the RPCs and on the table;
--   * import_batch keeps its own rule (operator command only) and still adds customers through create_customer.
-- Fictional data; runs only in migrations.sh's disposable, network-disabled database; rolls back.
\set ON_ERROR_STOP on
BEGIN;
CREATE FUNCTION pg_temp.sc_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok,false) THEN RAISE EXCEPTION 'staff add customer: %',label; END IF; END $$;
CREATE FUNCTION pg_temp.sc_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
 DECLARE c jsonb; l jsonb; claims jsonb;
 BEGIN
  c:=public.operator_prepare_otp(phone);
  PERFORM pg_temp.sc_assert(c->>'success'='true','challenge prepared for '||phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid,true,'mock-provider-only');
  l:=public.operator_verify_otp(phone,c#>>'{data,otp_code}');
  PERFORM pg_temp.sc_assert(l#>>'{data,action}'='login','login for '||phone);
  SELECT jsonb_build_object('role','authenticated','sub',p.auth_user_id,'session_id',r.id) INTO claims
   FROM public.user_profiles p JOIN warehouse_security.refresh_sessions r ON r.user_id=p.auth_user_id
   WHERE p.mobile=warehouse_security.normalize_phone(phone) ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
 END $$;
-- The statement's jsonb answer under these claims, or {"raised": message, "state": sqlstate}.
CREATE FUNCTION pg_temp.sc_as(claims jsonb, statement text, db_role text DEFAULT 'authenticated') RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  PERFORM set_config('request.jwt.claims',claims::text,true);
  EXECUTE format('SET LOCAL ROLE %I',db_role);
  BEGIN EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN answer := jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE); END;
  EXECUTE 'RESET ROLE';
  RETURN answer;
END $$;
-- Refused for lack of permission: raised, or caught by the function itself and answered as DATABASE_ERROR with the SQLSTATE in details.
CREATE FUNCTION pg_temp.sc_denied(answer jsonb) RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
  SELECT COALESCE(answer->>'state', answer#>>'{error,details}') = '42501' $$;
INSERT INTO warehouse_security.auth_config(key,value) VALUES
 ('jwt_secret','isolated-test-secret-not-for-any-deployment-12345'),('auth_mode','operator'),('demo_auth_enabled','false')
 ON CONFLICT(key) DO UPDATE SET value=excluded.value;
UPDATE public.sms_config SET provider='msg91',production_mode=true,msg91_auth_key='isolated-test-key',
 msg91_template_id='000000000000000000000001',msg91_pe_id='0000000000000000001',msg91_sender_id='SCTEST'
 WHERE id=(SELECT id FROM public.sms_config ORDER BY id DESC LIMIT 1);
SELECT warehouse_security.bootstrap_first_admin('9811100001','StaffAdd Administrator') AS admin_user \gset
INSERT INTO public.user_profiles(auth_user_id,mobile,name,role,active,enrollment_status) VALUES
 (gen_random_uuid(),'919811100002','StaffAdd Supervisor','supervisor',true,'approved'),
 (gen_random_uuid(),'919811100003','StaffAdd Staff','staff',true,'approved'),
 (gen_random_uuid(),'919811100004','StaffAdd Customer Account','customer',true,'approved'),
 (gen_random_uuid(),'919811100005','StaffAdd Former Staff','staff',true,'approved'),
 (gen_random_uuid(),'919811100006','StaffAdd Former Supervisor','supervisor',true,'approved');
SELECT pg_temp.sc_login('9811100001') AS admin_claims \gset
SELECT pg_temp.sc_login('9811100002') AS supervisor_claims \gset
SELECT pg_temp.sc_login('9811100003') AS staff_claims \gset
SELECT pg_temp.sc_login('9811100004') AS customer_claims \gset
SELECT pg_temp.sc_login('9811100005') AS former_staff_claims \gset
SELECT pg_temp.sc_login('9811100006') AS former_supervisor_claims \gset
-- Deactivated after signing in: the token is still on the phone.
UPDATE public.user_profiles SET active=false, enrollment_status='disabled' WHERE mobile IN ('919811100005','919811100006');

-- 1. Staff add a customer, with every field of the form; the row holds what was sent and the audit names the staff account.
SELECT pg_temp.sc_as(:'staff_claims'::jsonb, $q$SELECT public.create_customer('StaffAdd Traders','+91 98111-00101','traders@example.invalid',
 '1 Demo Road','Demo City','Gujarat','380000','24AAAAA0000A1Z5','AAAAA0000A','Demo Contact','9811100102','contact@example.invalid')$q$) AS made \gset
SELECT pg_temp.sc_assert(:'made'::jsonb->>'success'='true','an active staff account adds a customer: '||:'made');
SELECT pg_temp.sc_assert((SELECT count(*)=1 FROM public.customers c WHERE c.id=(:'made'::jsonb#>>'{data,customer_id}')::uuid
 AND c.name='StaffAdd Traders' AND c.mobile='919811100101' AND c.email='traders@example.invalid' AND c.address='1 Demo Road'
 AND c.city='Demo City' AND c.state='Gujarat' AND c.pincode='380000' AND c.gst='24AAAAA0000A1Z5' AND c.pan='AAAAA0000A'
 AND c.contact_person='Demo Contact' AND c.contact_mobile='9811100102' AND c.contact_email='contact@example.invalid' AND c.active),
 'the customer staff added is stored as sent');
SELECT :'made'::jsonb#>>'{data,customer_id}' AS made_id \gset
SELECT pg_temp.sc_assert((SELECT count(*)=1 FROM public.audit_log WHERE table_name='customers' AND action='INSERT'
 AND new_data->>'id'=:'made_id' AND user_id=(:'staff_claims'::jsonb->>'sub')::uuid),'the addition is audited under the staff account');

-- 2. The same checks as for a manager, and a refused call adds nothing.
INSERT INTO public.customers(name,mobile,active) VALUES ('StaffAdd Dormant','9811100103',false);
SELECT count(*) AS before_refusals FROM public.customers \gset
SELECT pg_temp.sc_as(:'staff_claims'::jsonb,$q$SELECT public.create_customer('   ','9811100111')$q$) AS r \gset
SELECT pg_temp.sc_assert(:'r'::jsonb#>>'{error,code}'='VALIDATION_FAILED' AND :'r'::jsonb#>>'{error,field}'='name','staff need a name: '||:'r');
SELECT pg_temp.sc_as(:'staff_claims'::jsonb,$q$SELECT public.create_customer('StaffAdd Short Number','12345')$q$) AS r \gset
SELECT pg_temp.sc_assert(:'r'::jsonb#>>'{error,code}'='VALIDATION_FAILED' AND :'r'::jsonb#>>'{error,field}'='mobile','staff need a 10-15 digit mobile: '||:'r');
SELECT pg_temp.sc_as(:'staff_claims'::jsonb,$q$SELECT public.create_customer('StaffAdd Other Name','9811100101')$q$) AS r \gset
SELECT pg_temp.sc_assert(:'r'::jsonb#>>'{error,code}'='DUPLICATE_MOBILE' AND :'r'::jsonb#>>'{error,details,customer_id}'=:'made_id'
 AND :'r'::jsonb#>>'{error,details,name}'='StaffAdd Traders','staff are refused a mobile already in use: '||:'r');
SELECT pg_temp.sc_as(:'staff_claims'::jsonb,$q$SELECT public.create_customer('staffadd  TRADERS','9811100112')$q$) AS r \gset
SELECT pg_temp.sc_assert(:'r'::jsonb#>>'{error,code}'='DUPLICATE_NAME' AND :'r'::jsonb#>>'{error,details,active}'='true','staff are refused a name already in use: '||:'r');
SELECT pg_temp.sc_as(:'staff_claims'::jsonb,$q$SELECT public.create_customer('StaffAdd Dormant','9811100113')$q$) AS r \gset
SELECT pg_temp.sc_assert(:'r'::jsonb#>>'{error,code}'='DUPLICATE_NAME' AND :'r'::jsonb#>>'{error,details,active}'='false','staff are told the name is a deactivated customer: '||:'r');
SELECT pg_temp.sc_assert((SELECT count(*) FROM public.customers)=:before_refusals,'the refused staff calls added nothing');

-- 3. Administrators and supervisors still add customers.
SELECT pg_temp.sc_as(:'admin_claims'::jsonb,$q$SELECT public.create_customer('StaffAdd By Admin','9811100121')$q$) AS r \gset
SELECT pg_temp.sc_assert(:'r'::jsonb->>'success'='true','an administrator adds a customer: '||:'r');
SELECT pg_temp.sc_as(:'supervisor_claims'::jsonb,$q$SELECT public.create_customer('StaffAdd By Supervisor','9811100122')$q$) AS r \gset
SELECT pg_temp.sc_assert(:'r'::jsonb->>'success'='true','a supervisor adds a customer: '||:'r');

-- 4. Customer accounts, deactivated accounts and anon add nothing.
SELECT count(*) AS before_denials FROM public.customers \gset
SELECT pg_temp.sc_as(:'customer_claims'::jsonb,$q$SELECT public.create_customer('StaffAdd By Customer','9811100131')$q$) AS r \gset
SELECT pg_temp.sc_assert(pg_temp.sc_denied(:'r'::jsonb),'a customer account is refused: '||:'r');
SELECT pg_temp.sc_as(:'former_staff_claims'::jsonb,$q$SELECT public.create_customer('StaffAdd By Former Staff','9811100132')$q$) AS r \gset
SELECT pg_temp.sc_assert(pg_temp.sc_denied(:'r'::jsonb),'a deactivated staff account is refused: '||:'r');
SELECT pg_temp.sc_as(:'former_supervisor_claims'::jsonb,$q$SELECT public.create_customer('StaffAdd By Former Supervisor','9811100133')$q$) AS r \gset
SELECT pg_temp.sc_assert(pg_temp.sc_denied(:'r'::jsonb),'a deactivated supervisor account is refused: '||:'r');
SELECT pg_temp.sc_as('{"role":"anon"}'::jsonb,$q$SELECT public.create_customer('StaffAdd By Anon','9811100134')$q$,'anon') AS r \gset
SELECT pg_temp.sc_assert(pg_temp.sc_denied(:'r'::jsonb),'anon is refused: '||:'r');
SELECT pg_temp.sc_assert((SELECT count(*) FROM public.customers)=:before_denials,'the refused accounts added nothing');

-- 5. Staff still change no customer: not the one they added, not another.
SELECT to_jsonb(c) AS kept FROM public.customers c WHERE c.id=:'made_id'::uuid \gset
SELECT pg_temp.sc_as(:'staff_claims'::jsonb,format('SELECT public.update_customer(%L::uuid,p_name=>%L)',:'made_id','StaffAdd Renamed')) AS r \gset
SELECT pg_temp.sc_assert(pg_temp.sc_denied(:'r'::jsonb),'staff may not edit a customer: '||:'r');
SELECT pg_temp.sc_as(:'staff_claims'::jsonb,format('SELECT public.update_customer(%L::uuid,p_active=>false)',:'made_id')) AS r \gset
SELECT pg_temp.sc_assert(pg_temp.sc_denied(:'r'::jsonb),'staff may not deactivate a customer through update_customer: '||:'r');
SELECT pg_temp.sc_as(:'staff_claims'::jsonb,format('SELECT to_jsonb(public.set_customer_active(%L::uuid,false))',:'made_id')) AS r \gset
SELECT pg_temp.sc_assert(pg_temp.sc_denied(:'r'::jsonb),'staff may not switch a customer off: '||:'r');
SELECT pg_temp.sc_as(:'staff_claims'::jsonb,format('SELECT to_jsonb(public.assign_customer_to_user(%L,%L::uuid,%L))','919811100004',:'made_id','fixture')) AS r \gset
SELECT pg_temp.sc_assert(pg_temp.sc_denied(:'r'::jsonb),'staff may not assign a customer to an account: '||:'r');
SELECT pg_temp.sc_as(:'staff_claims'::jsonb,format('SELECT to_jsonb(public.remove_customer_assignment(%L,%L::uuid))','919811100004',:'made_id')) AS r \gset
SELECT pg_temp.sc_assert(pg_temp.sc_denied(:'r'::jsonb),'staff may not remove a customer assignment: '||:'r');
SELECT pg_temp.sc_as(:'staff_claims'::jsonb,$q$WITH w AS (INSERT INTO public.customers(name,mobile) VALUES ('StaffAdd Direct','9811100141') RETURNING 1) SELECT to_jsonb(count(*)) FROM w$q$) AS r \gset
SELECT pg_temp.sc_assert(pg_temp.sc_denied(:'r'::jsonb),'staff may not insert into the customers table: '||:'r');
SELECT pg_temp.sc_as(:'staff_claims'::jsonb,format('WITH w AS (UPDATE public.customers SET active=false WHERE id=%L RETURNING 1) SELECT to_jsonb(count(*)) FROM w',:'made_id')) AS r \gset
SELECT pg_temp.sc_assert(pg_temp.sc_denied(:'r'::jsonb),'staff may not update the customers table: '||:'r');
SELECT pg_temp.sc_as(:'staff_claims'::jsonb,format('WITH w AS (DELETE FROM public.customers WHERE id=%L RETURNING 1) SELECT to_jsonb(count(*)) FROM w',:'made_id')) AS r \gset
SELECT pg_temp.sc_assert(pg_temp.sc_denied(:'r'::jsonb),'staff may not delete from the customers table: '||:'r');
SELECT pg_temp.sc_assert((SELECT to_jsonb(c) FROM public.customers c WHERE c.id=:'made_id'::uuid)=:'kept'::jsonb,'the customer is unchanged');

-- 6. import_batch keeps its own rule: no app account runs it, and the operator command still adds customers.
SELECT pg_temp.sc_assert(NOT has_function_privilege('anon','public.import_batch(jsonb,boolean)','EXECUTE')
 AND NOT has_function_privilege('authenticated','public.import_batch(jsonb,boolean)','EXECUTE')
 AND has_function_privilege('service_role','public.import_batch(jsonb,boolean)','EXECUTE'),'import_batch is granted to the operator command only');
SELECT format('SELECT public.import_batch(%L::jsonb,true)',
 '{"customers":[{"line":2,"name":"StaffAdd Imported","mobile":"9811100151"}]}') AS import_call \gset
SELECT pg_temp.sc_as(:'staff_claims'::jsonb,:'import_call') AS r \gset
SELECT pg_temp.sc_assert(pg_temp.sc_denied(:'r'::jsonb) AND NOT EXISTS (SELECT 1 FROM public.customers WHERE name='StaffAdd Imported'),'staff do not run the import: '||:'r');
SELECT pg_temp.sc_as('{"role":"service_role"}'::jsonb,:'import_call','service_role') AS r \gset
SELECT pg_temp.sc_assert(:'r'::jsonb->>'success'='true' AND :'r'::jsonb->>'applied'='true'
 AND (SELECT count(*)=1 FROM public.customers WHERE name='StaffAdd Imported'),'the operator import still adds a customer: '||:'r');
ROLLBACK;
\echo 'Staff add a customer: staff, supervisor and administrator add; others refused; staff change nothing; the import keeps its rule.'
