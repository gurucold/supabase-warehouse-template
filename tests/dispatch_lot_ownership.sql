-- Migration 39 (its dispatch lot refusals removed by WH-537, topic "dispatch takes another customer's lots"): a receipt
-- with dispatches, invoices or cart lines keeps its customer. Also asserts the
-- migration 25 refusals of update_dispatch_smart, which had no test. Fictional
-- data; runs only in migrations.sh's disposable, network-disabled database.
\set ON_ERROR_STOP on
BEGIN;
-- The one-argument save_invoice(jsonb) is gone (migration 123): the app's save, a header and an array of lines, is used. This takes
-- the header with its lines under 'items' (as the old call did) and adds what the save asks of each line: its lot and a duration of 1.
CREATE FUNCTION pg_temp.save_invoice_doc(doc jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.save_invoice(NULL::uuid, doc - 'items', ARRAY(
    SELECT jsonb_build_object('grn_item_id', (SELECT d.gr_trl_id FROM public.dispatch_trl d WHERE d.id = (i->>'disp_trl_id')::uuid), 'duration', 1) || i
    FROM jsonb_array_elements(doc->'items') i)) $$;
CREATE FUNCTION pg_temp.lot_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok,false) THEN RAISE EXCEPTION 'dispatch lot ownership: %',label; END IF; END $$;
-- True when the statement raises an error whose text matches the pattern.
CREATE FUNCTION pg_temp.lot_raises(statement text, pattern text) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
  BEGIN EXECUTE statement; EXCEPTION WHEN OTHERS THEN RETURN SQLERRM LIKE pattern; END;
  RETURN false;
END $$;
CREATE FUNCTION pg_temp.lot_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
 DECLARE c jsonb; l jsonb; claims jsonb;
 BEGIN
  c:=public.operator_prepare_otp(phone);
  PERFORM pg_temp.lot_assert(c->>'success'='true','challenge prepared for '||phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid,true,'mock-provider-only');
  l:=public.operator_verify_otp(phone,c#>>'{data,otp_code}');
  PERFORM pg_temp.lot_assert(l#>>'{data,action}'='login','login for '||phone);
  SELECT jsonb_build_object('role','authenticated','sub',p.auth_user_id,'session_id',r.id) INTO claims
   FROM public.user_profiles p JOIN warehouse_security.refresh_sessions r ON r.user_id=p.auth_user_id
   WHERE p.mobile=warehouse_security.normalize_phone(phone) ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
 END $$;
INSERT INTO warehouse_security.auth_config(key,value) VALUES
 ('jwt_secret','isolated-test-secret-not-for-any-deployment-12345'),
 ('auth_mode','operator'),('demo_auth_enabled','false')
 ON CONFLICT(key) DO UPDATE SET value=excluded.value;
UPDATE public.sms_config SET provider='msg91',production_mode=true,msg91_auth_key='isolated-test-key',
 msg91_template_id='000000000000000000000001',msg91_pe_id='0000000000000000001',msg91_sender_id='CITEST'
 WHERE id=(SELECT id FROM public.sms_config ORDER BY id DESC LIMIT 1);
SELECT warehouse_security.bootstrap_first_admin('9888888841','Lot Rule Administrator') AS admin_user \gset
SELECT id AS admin_profile FROM public.user_profiles WHERE auth_user_id=:'admin_user'::uuid \gset
INSERT INTO public.user_profiles(auth_user_id,mobile,name,role,active,enrollment_status) VALUES
 (gen_random_uuid(),'919888888842','Lot Rule Staff','staff',true,'approved'),
 (gen_random_uuid(),'919888888843','Lot Rule Customer Reader','customer',true,'approved');
SELECT pg_temp.lot_login('9888888841') AS admin_claims \gset
SELECT pg_temp.lot_login('9888888842') AS staff_claims \gset
SELECT pg_temp.lot_login('9888888843') AS customer_claims \gset

-- Fixture, as the administrator: customers A and B and five receipts.
--   LOTA   A, 100 bags: dispatched in full on LOTA1 + LOTA2 and invoiced
--   LOTA2  A, two lines of 50 and 30 bags: the editable dispatch LOTD1
--   LOTB   B, 40 bags: the foreign lot
--   LOTB2  B, 10 bags: in B's cart only
--   LOTB3  B, 10 bags: nothing depends on it
SELECT set_config('request.jwt.claims',:'admin_claims',true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.lot_assert(public.create_customer('Lot Rule Customer A','9888888844')->>'success'='true','customer A');
SELECT pg_temp.lot_assert(public.create_customer('Lot Rule Customer B','9888888845')->>'success'='true','customer B');
SELECT pg_temp.lot_assert(public.create_item('Lot Rule Potatoes','Bag')->>'success'='true','catalog item');
SELECT id AS customer_a FROM public.customers WHERE name='Lot Rule Customer A' \gset
SELECT id AS customer_b FROM public.customers WHERE name='Lot Rule Customer B' \gset
SELECT id AS item_id FROM public.items WHERE name='Lot Rule Potatoes' \gset
SELECT pg_temp.lot_assert(public.replace_item_rates(:'item_id'::uuid,:'customer_a'::uuid,'monthly','2026-01-01'::date,jsonb_build_array(jsonb_build_object('weight_min',0,'weight_max',100,'unit_price',5,'labour_rate',2,'tax_percent',5)))->>'success'='true','price for A');
SELECT pg_temp.lot_assert(public.save_grn(p_sender_name=>'Fixture Sender',p_supervisor_id=>(SELECT id FROM public.user_profiles WHERE NOT is_service_account ORDER BY created_at LIMIT 1),p_supervisor_name=>'Fixture Supervisor',p_gr_no=>'LOTA',p_date=>'2026-04-01T12:00:00Z',p_customer_id=>:'customer_a'::uuid,
 p_customer_name=>'Lot Rule Customer A',p_pricing_mode=>'MONTHLY',p_idempotency_key=>'lot-rule-a',
 p_items=>jsonb_build_array(jsonb_build_object('item_id',:'item_id','item_name','Lot Rule Potatoes',
 'packaging','Bag','qty',100,'weight',10,'rack','R1')))->>'success'='true','receipt LOTA');
SELECT pg_temp.lot_assert(public.save_grn(p_sender_name=>'Fixture Sender',p_supervisor_id=>(SELECT id FROM public.user_profiles WHERE NOT is_service_account ORDER BY created_at LIMIT 1),p_supervisor_name=>'Fixture Supervisor',p_gr_no=>'LOTA2',p_date=>'2026-04-01T12:00:00Z',p_customer_id=>:'customer_a'::uuid,
 p_customer_name=>'Lot Rule Customer A',p_pricing_mode=>'MONTHLY',p_idempotency_key=>'lot-rule-a2',
 p_items=>jsonb_build_array(
  jsonb_build_object('item_id',:'item_id','item_name','Lot Rule Potatoes','packaging','Bag','qty',50,'weight',10,'rack','R2'),
  jsonb_build_object('item_id',:'item_id','item_name','Lot Rule Potatoes','packaging','Bag','qty',30,'weight',10,'rack','R3')))->>'success'='true','receipt LOTA2');
SELECT pg_temp.lot_assert(public.save_grn(p_sender_name=>'Fixture Sender',p_supervisor_id=>(SELECT id FROM public.user_profiles WHERE NOT is_service_account ORDER BY created_at LIMIT 1),p_supervisor_name=>'Fixture Supervisor',p_gr_no=>'LOTB',p_date=>'2026-04-01T12:00:00Z',p_customer_id=>:'customer_b'::uuid,
 p_customer_name=>'Lot Rule Customer B',p_pricing_mode=>'MONTHLY',p_idempotency_key=>'lot-rule-b',
 p_items=>jsonb_build_array(jsonb_build_object('item_id',:'item_id','item_name','Lot Rule Potatoes',
 'packaging','Bag','qty',40,'weight',10,'rack','R4')))->>'success'='true','receipt LOTB');
SELECT pg_temp.lot_assert(public.save_grn(p_sender_name=>'Fixture Sender',p_supervisor_id=>(SELECT id FROM public.user_profiles WHERE NOT is_service_account ORDER BY created_at LIMIT 1),p_supervisor_name=>'Fixture Supervisor',p_gr_no=>'LOTB2',p_date=>'2026-04-01T12:00:00Z',p_customer_id=>:'customer_b'::uuid,
 p_customer_name=>'Lot Rule Customer B',p_pricing_mode=>'MONTHLY',p_idempotency_key=>'lot-rule-b2',
 p_items=>jsonb_build_array(jsonb_build_object('item_id',:'item_id','item_name','Lot Rule Potatoes',
 'packaging','Bag','qty',10,'weight',10,'rack','R5')))->>'success'='true','receipt LOTB2');
SELECT pg_temp.lot_assert(public.save_grn(p_sender_name=>'Fixture Sender',p_supervisor_id=>(SELECT id FROM public.user_profiles WHERE NOT is_service_account ORDER BY created_at LIMIT 1),p_supervisor_name=>'Fixture Supervisor',p_gr_no=>'LOTB3',p_date=>'2026-04-01T12:00:00Z',p_customer_id=>:'customer_b'::uuid,
 p_customer_name=>'Lot Rule Customer B',p_pricing_mode=>'MONTHLY',p_idempotency_key=>'lot-rule-b3',
 p_items=>jsonb_build_array(jsonb_build_object('item_id',:'item_id','item_name','Lot Rule Potatoes',
 'packaging','Bag','qty',10,'weight',10,'rack','R6')))->>'success'='true','receipt LOTB3');
SELECT id AS grn_a FROM public.goodsreceived WHERE gr_no='LOTA' \gset
SELECT id AS grn_a2 FROM public.goodsreceived WHERE gr_no='LOTA2' \gset
SELECT id AS grn_b FROM public.goodsreceived WHERE gr_no='LOTB' \gset
SELECT id AS grn_b2 FROM public.goodsreceived WHERE gr_no='LOTB2' \gset
SELECT id AS grn_b3 FROM public.goodsreceived WHERE gr_no='LOTB3' \gset
SELECT id AS lot_a FROM public.goodsreceived_trl WHERE gr_id=:'grn_a'::uuid \gset
SELECT id AS lot_a2 FROM public.goodsreceived_trl WHERE gr_id=:'grn_a2'::uuid AND qty=50 \gset
SELECT id AS lot_a3 FROM public.goodsreceived_trl WHERE gr_id=:'grn_a2'::uuid AND qty=30 \gset
SELECT id AS lot_b FROM public.goodsreceived_trl WHERE gr_id=:'grn_b'::uuid \gset
SELECT id AS lot_b2 FROM public.goodsreceived_trl WHERE gr_id=:'grn_b2'::uuid \gset
SELECT id AS lot_b3 FROM public.goodsreceived_trl WHERE gr_id=:'grn_b3'::uuid \gset
SELECT jsonb_build_object('disp_date','2026-05-02T12:00:00Z','customer_id',:'customer_a',
 'customer_name','Lot Rule Customer A','supervisor_id',:'admin_profile','supervisor_name','Lot Rule Administrator') AS for_a \gset

-- WH-537: creation with another customer's lot is accepted for the administrator (the four-argument wrapper) and for staff (the
-- five-argument wrapper), alone or mixed with an own lot: the dispatch is for A, the lot stays B's, B's stock falls, the lines and the
-- audit rows are those of any dispatch. (Before WH-537 each was refused as "Item belongs to another customer".)
-- A's dues and statement before any of B's goods leaves for A.
SELECT public.get_customer_statement(:'customer_a'::uuid) AS st_a_before, public.get_customer_dues() AS dues_before \gset
SELECT public.create_dispatch_with_stock_check(:'for_a'::jsonb || '{"disp_no":"LOTX1"}'::jsonb,
 ARRAY[jsonb_build_object('gr_trl_id',:'lot_b','disp_qty',1)],0,'lot-rule-foreign-admin') AS foreign_admin \gset
SELECT pg_temp.lot_assert(:'foreign_admin'::jsonb->>'success'='true',
 'administrator dispatches another customer''s lot: ' || :'foreign_admin');
RESET ROLE;
SELECT set_config('request.jwt.claims',:'staff_claims',true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.lot_assert(warehouse_security.active_role()='staff','actual staff role');
SELECT public.create_dispatch_with_stock_check(:'for_a'::jsonb || '{"disp_no":"LOTX2"}'::jsonb,
 ARRAY[jsonb_build_object('gr_trl_id',:'lot_b','disp_qty',1)],false,0,'lot-rule-foreign-staff') AS foreign_staff \gset
SELECT pg_temp.lot_assert(:'foreign_staff'::jsonb->>'success'='true',
 'staff dispatches another customer''s lot: ' || :'foreign_staff');
-- A has received B's goods and owes nothing for them: A's statement and its row of the dues list are as before (LOTX3, which also holds
-- one bag of A's own lot, comes after this check).
RESET ROLE;
SELECT set_config('request.jwt.claims',:'admin_claims',true);
SET LOCAL ROLE authenticated;
SELECT public.get_customer_statement(:'customer_a'::uuid) AS st_a_after, public.get_customer_dues() AS dues_after \gset
RESET ROLE;
SELECT pg_temp.lot_assert((:'st_a_before'::jsonb#>>'{figures,not_invoiced_in_store}')::numeric > 0
 AND :'st_a_before'::jsonb->'figures' = :'st_a_after'::jsonb->'figures' AND :'st_a_before'::jsonb->'left' = :'st_a_after'::jsonb->'left'
 AND :'st_a_before'::jsonb->'in_store' = :'st_a_after'::jsonb->'in_store' AND :'st_a_before'::jsonb->'invoices' = :'st_a_after'::jsonb->'invoices',
 'A''s statement does not change when B''s goods are dispatched for A: ' || :'st_a_after');
SELECT pg_temp.lot_assert((SELECT c FROM jsonb_array_elements(:'dues_before'::jsonb->'customers') c WHERE c->>'customer_id'=:'customer_a')
 IS NOT DISTINCT FROM (SELECT c FROM jsonb_array_elements(:'dues_after'::jsonb->'customers') c WHERE c->>'customer_id'=:'customer_a')
 AND EXISTS (SELECT 1 FROM jsonb_array_elements(:'dues_after'::jsonb->'customers') c WHERE c->>'customer_id'=:'customer_a'),
 'A''s row of the dues list does not change');
SELECT set_config('request.jwt.claims',:'staff_claims',true);
SET LOCAL ROLE authenticated;
SELECT public.create_dispatch_with_stock_check(:'for_a'::jsonb || '{"disp_no":"LOTX3"}'::jsonb,
 ARRAY[jsonb_build_object('gr_trl_id',:'lot_a2','disp_qty',1),jsonb_build_object('gr_trl_id',:'lot_b','disp_qty',1)],
 false,0,'lot-rule-mixed-staff') AS mixed_staff \gset
SELECT pg_temp.lot_assert(:'mixed_staff'::jsonb->>'success'='true',
 'a dispatch mixing two customers'' lots is made: ' || :'mixed_staff');
RESET ROLE;
SELECT pg_temp.lot_assert((SELECT count(*)=3 AND bool_and(customer_id=:'customer_a'::uuid AND customer_name='Lot Rule Customer A')
 FROM public.dispatch WHERE disp_no IN ('LOTX1','LOTX2','LOTX3')),'the three dispatches exist, all for A');
SELECT pg_temp.lot_assert((SELECT count(*)=3 AND bool_and(disp_qty=1) FROM public.dispatch_trl WHERE gr_trl_id=:'lot_b'::uuid)
 AND (SELECT count(*)=1 AND bool_and(disp_qty=1) FROM public.dispatch_trl WHERE gr_trl_id=:'lot_a2'::uuid),'B''s lot has three lines of 1 bag and A''s lot one');
SELECT pg_temp.lot_assert((SELECT stock=37 FROM public.goodsreceived_trl WHERE id=:'lot_b'::uuid),'the other customer''s stock falls by the 3 bags dispatched (40 to 37)');
SELECT pg_temp.lot_assert((SELECT stock=49 FROM public.goodsreceived_trl WHERE id=:'lot_a2'::uuid),'own stock falls by the 1 bag of the mixed dispatch (50 to 49)');
SELECT pg_temp.lot_assert((SELECT customer_id=:'customer_b'::uuid FROM public.goodsreceived WHERE id=:'grn_b'::uuid),'the lot''s receipt stays B''s');
SELECT pg_temp.lot_assert((SELECT count(*)=3 AND bool_and(user_id IS NOT NULL) FROM public.audit_log
 WHERE table_name='dispatch_trl' AND action='INSERT' AND new_data->>'gr_trl_id'=:'lot_b'),'the three lines of B''s lot are audited as inserts with the user, like any dispatch line');
SET LOCAL ROLE authenticated;

-- Creation with own lots still works: LOTD1 for the editing checks, and LOTA
-- dispatched in full and invoiced for the invoiced-line check.
SELECT public.create_dispatch_with_stock_check(:'for_a'::jsonb || '{"disp_no":"LOTD1","note":"Original note"}'::jsonb,
 ARRAY[jsonb_build_object('gr_trl_id',:'lot_a2','disp_qty',10)],false,0,'lot-rule-own') AS own \gset
SELECT pg_temp.lot_assert(:'own'::jsonb->>'success'='true','staff dispatches the customer''s own lot: ' || :'own');
SELECT (:'own'::jsonb->>'dispatch_id') AS dispatch_d1 \gset
SELECT public.create_dispatch_with_stock_check(:'for_a'::jsonb || '{"disp_no":"LOTA1"}'::jsonb,
 ARRAY[jsonb_build_object('gr_trl_id',:'lot_a','disp_qty',20)],false,0,'lot-rule-a-partial') AS partial \gset
SELECT pg_temp.lot_assert(:'partial'::jsonb->>'success'='true','partial dispatch of LOTA');
SELECT public.create_dispatch_with_stock_check(:'for_a'::jsonb || '{"disp_no":"LOTA2"}'::jsonb,
 ARRAY[jsonb_build_object('gr_trl_id',:'lot_a','disp_qty',80)],0,'lot-rule-a-final') AS final \gset
SELECT pg_temp.lot_assert(:'final'::jsonb->>'success'='true','final dispatch of LOTA through the four-argument wrapper');
SELECT (:'partial'::jsonb->>'dispatch_id') AS dispatch_a1 \gset
RESET ROLE;
SELECT pg_temp.lot_assert((SELECT stock=39 FROM public.goodsreceived_trl WHERE id=:'lot_a2'::uuid),'own dispatch takes 10 of the 49 left');
SELECT pg_temp.lot_assert((SELECT stock=0 FROM public.goodsreceived_trl WHERE id=:'lot_a'::uuid),'LOTA fully dispatched');
SELECT jsonb_agg(jsonb_build_object('disp_trl_id',t.id,'charge',5,'tax',5,'labour_rate',2)) AS invoice_items
 FROM public.dispatch_trl t WHERE t.gr_trl_id=:'lot_a'::uuid \gset
SET LOCAL ROLE authenticated;
SELECT pg_temp.save_invoice_doc(jsonb_build_object('inv_no',20261039,'inv_fin_year',2026,'gr_id',:'grn_a','gr_no','LOTA',
 'customer_id',:'customer_a','customer_name','Lot Rule Customer A','inv_date','2026-05-02T12:00:00Z',
 'total',998,'tax_amount',48,'discount',0,'duration_mode','legacy','items',:'invoice_items'::jsonb)) AS saved \gset
SELECT pg_temp.lot_assert(:'saved'::jsonb->>'success'='true','invoice for LOTA: ' || :'saved');

-- update_dispatch_smart, as staff. A plain edit works (10 -> 15 bags).
SELECT public.update_dispatch_smart(:'dispatch_d1'::uuid,'{"note":"Edited note"}'::jsonb,
 ARRAY[jsonb_build_object('gr_trl_id',:'lot_a2','disp_qty',15)]) AS edited \gset
SELECT pg_temp.lot_assert(:'edited'::jsonb->>'success'='true','staff edits a dispatch: ' || :'edited');
-- WH-537: adding another customer's lot in an edit is accepted: B's stock falls by the line, the note is saved, the line is audited.
SELECT public.update_dispatch_smart(:'dispatch_d1'::uuid,'{"note":"Added B lot"}'::jsonb,
 ARRAY[jsonb_build_object('gr_trl_id',:'lot_a2','disp_qty',15),jsonb_build_object('gr_trl_id',:'lot_b','disp_qty',1)]) AS add_foreign \gset
SELECT pg_temp.lot_assert(:'add_foreign'::jsonb->>'success'='true','edit adds another customer''s lot: ' || :'add_foreign');
RESET ROLE;
SELECT pg_temp.lot_assert((SELECT note='Added B lot' AND customer_id=:'customer_a'::uuid FROM public.dispatch WHERE id=:'dispatch_d1'::uuid)
 AND (SELECT count(*)=2 FROM public.dispatch_trl WHERE disp_id=:'dispatch_d1'::uuid)
 AND (SELECT stock=36 FROM public.goodsreceived_trl WHERE id=:'lot_b'::uuid) AND (SELECT stock=34 FROM public.goodsreceived_trl WHERE id=:'lot_a2'::uuid),
 'the edit saved: two lines, B''s stock 37 to 36, A''s stock unchanged');
SELECT pg_temp.lot_assert((SELECT count(*)=4 FROM public.audit_log WHERE table_name='dispatch_trl' AND action='INSERT' AND new_data->>'gr_trl_id'=:'lot_b'),
 'the added line of B''s lot is audited as an insert, as the three before it');
SET LOCAL ROLE authenticated;
-- Taking the line out again puts the stock back (the later checks start from the figures before this edit).
SELECT public.update_dispatch_smart(:'dispatch_d1'::uuid,'{"note":"Edited note"}'::jsonb,
 ARRAY[jsonb_build_object('gr_trl_id',:'lot_a2','disp_qty',15)]) AS remove_foreign \gset
SELECT pg_temp.lot_assert(:'remove_foreign'::jsonb->>'success'='true','edit removes the other customer''s lot again: ' || :'remove_foreign');
RESET ROLE;
SELECT pg_temp.lot_assert((SELECT stock=37 FROM public.goodsreceived_trl WHERE id=:'lot_b'::uuid) AND (SELECT count(*)=1 FROM public.dispatch_trl WHERE disp_id=:'dispatch_d1'::uuid),
 'removing the line gives B''s stock back (37) and leaves the one line');
SET LOCAL ROLE authenticated;
-- Migration 25 refusal: more than the lot holds (49 in all, 56 asked).
SELECT public.update_dispatch_smart(:'dispatch_d1'::uuid,'{"note":"Must roll back"}'::jsonb,
 ARRAY[jsonb_build_object('gr_trl_id',:'lot_a2','disp_qty',56)]) AS too_many \gset
SELECT pg_temp.lot_assert(:'too_many'::jsonb->>'success'='false' AND :'too_many'::jsonb->>'error' LIKE 'Insufficient stock:%',
 'edit beyond the stock is refused: ' || :'too_many');
-- Migration 25 refusal: a line already on an invoice, changed or removed.
SELECT public.update_dispatch_smart(:'dispatch_a1'::uuid,'{"note":"Must roll back"}'::jsonb,
 ARRAY[jsonb_build_object('gr_trl_id',:'lot_a','disp_qty',19)]) AS invoiced_qty \gset
SELECT pg_temp.lot_assert(:'invoiced_qty'::jsonb->>'success'='false' AND :'invoiced_qty'::jsonb->>'error' LIKE 'Cannot modify invoiced items:%',
 'an invoiced line cannot change quantity: ' || :'invoiced_qty');
SELECT public.update_dispatch_smart(:'dispatch_a1'::uuid,NULL,
 ARRAY[jsonb_build_object('gr_trl_id',:'lot_a3','disp_qty',1)]) AS invoiced_removed \gset
SELECT pg_temp.lot_assert(:'invoiced_removed'::jsonb->>'success'='false' AND :'invoiced_removed'::jsonb->>'error' LIKE 'Cannot modify invoiced items:%',
 'an invoiced line cannot be removed: ' || :'invoiced_removed');
-- WH-537: the header customer can change and the lines stay with the lot's owner, whether the lines are left alone or sent again.
SELECT public.update_dispatch_smart(:'dispatch_d1'::uuid,
 jsonb_build_object('customer_id',:'customer_b','customer_name','Lot Rule Customer B'),NULL) AS move_header \gset
SELECT pg_temp.lot_assert(:'move_header'::jsonb->>'success'='true','header customer changes and the lines are kept: ' || :'move_header');
RESET ROLE;
SELECT pg_temp.lot_assert((SELECT customer_id=:'customer_b'::uuid AND customer_name='Lot Rule Customer B' AND note='Edited note'
 FROM public.dispatch WHERE id=:'dispatch_d1'::uuid),'the dispatch is now B''s and keeps its note');
SELECT pg_temp.lot_assert((SELECT count(*)=1 AND bool_and(gr_trl_id=:'lot_a2'::uuid AND disp_qty=15)
 FROM public.dispatch_trl WHERE disp_id=:'dispatch_d1'::uuid) AND (SELECT stock=34 FROM public.goodsreceived_trl WHERE id=:'lot_a2'::uuid),
 'the one line of 15 from A''s lot stays, and A''s stock does not move');
SET LOCAL ROLE authenticated;
SELECT public.update_dispatch_smart(:'dispatch_d1'::uuid,
 jsonb_build_object('customer_id',:'customer_a','customer_name','Lot Rule Customer A'),
 ARRAY[jsonb_build_object('gr_trl_id',:'lot_a2','disp_qty',15)]) AS move_header_same_lines \gset
SELECT pg_temp.lot_assert(:'move_header_same_lines'::jsonb->>'success'='true',
 'header customer changes back when the same lines are sent again: ' || :'move_header_same_lines');
RESET ROLE;
SELECT pg_temp.lot_assert((SELECT note='Edited note' AND customer_id=:'customer_a'::uuid AND customer_name='Lot Rule Customer A'
 FROM public.dispatch WHERE id=:'dispatch_d1'::uuid),'the header is A''s again with its note; the refusals above left it as it was');
SELECT pg_temp.lot_assert((SELECT count(*)=1 AND bool_and(gr_trl_id=:'lot_a2'::uuid AND disp_qty=15)
 FROM public.dispatch_trl WHERE disp_id=:'dispatch_d1'::uuid),'the one line of 15 is as it was');
SELECT pg_temp.lot_assert((SELECT stock=34 FROM public.goodsreceived_trl WHERE id=:'lot_a2'::uuid),'own stock reflects only the accepted edit (49 less 15)');
SELECT pg_temp.lot_assert((SELECT stock=37 FROM public.goodsreceived_trl WHERE id=:'lot_b'::uuid),'B''s stock reflects only the three dispatches made above');
SELECT pg_temp.lot_assert((SELECT stock=30 FROM public.goodsreceived_trl WHERE id=:'lot_a3'::uuid),'the lot offered in place of an invoiced line is untouched');
SELECT pg_temp.lot_assert((SELECT count(*)=1 AND bool_and(disp_qty=20 AND gr_trl_id=:'lot_a'::uuid)
 FROM public.dispatch_trl WHERE disp_id=:'dispatch_a1'::uuid),'the invoiced line is unchanged');
SET LOCAL ROLE authenticated;
-- Adding a second own lot is still allowed.
SELECT public.update_dispatch_smart(:'dispatch_d1'::uuid,NULL,
 ARRAY[jsonb_build_object('gr_trl_id',:'lot_a2','disp_qty',15),jsonb_build_object('gr_trl_id',:'lot_a3','disp_qty',5)]) AS add_own \gset
SELECT pg_temp.lot_assert(:'add_own'::jsonb->>'success'='true','edit adds a second own lot: ' || :'add_own');
RESET ROLE;
SELECT pg_temp.lot_assert((SELECT stock=25 FROM public.goodsreceived_trl WHERE id=:'lot_a3'::uuid),'the added own lot gives 5 of 30');
-- A customer account cannot edit a dispatch at all.
INSERT INTO public.users_customers_new(user_profile_id,customer_id,active)
 SELECT id,:'customer_a'::uuid,true FROM public.user_profiles WHERE mobile='919888888843';
SELECT set_config('request.jwt.claims',:'customer_claims',true);
SET LOCAL ROLE authenticated;
SELECT public.update_dispatch_smart(:'dispatch_d1'::uuid,'{"note":"Customer edit"}'::jsonb,NULL) AS customer_edit \gset
SELECT pg_temp.lot_assert(:'customer_edit'::jsonb->>'success'='false' AND :'customer_edit'::jsonb->>'error' LIKE '%Staff access required%',
 'a customer account cannot edit its own dispatch: ' || :'customer_edit');
RESET ROLE;
SELECT pg_temp.lot_assert((SELECT note='Edited note' FROM public.dispatch WHERE id=:'dispatch_d1'::uuid),'the customer''s attempt changed nothing');

-- Moving a dispatch to another customer is allowed when every line is replaced
-- by that customer's lots in the same edit (as the administrator).
SELECT set_config('request.jwt.claims',:'admin_claims',true);
SET LOCAL ROLE authenticated;
SELECT public.update_dispatch_smart(:'dispatch_d1'::uuid,
 jsonb_build_object('customer_id',:'customer_b','customer_name','Lot Rule Customer B'),
 ARRAY[jsonb_build_object('gr_trl_id',:'lot_b','disp_qty',4)]) AS moved \gset
SELECT pg_temp.lot_assert(:'moved'::jsonb->>'success'='true','customer and all lines change together: ' || :'moved');
RESET ROLE;
SELECT pg_temp.lot_assert((SELECT customer_id=:'customer_b'::uuid FROM public.dispatch WHERE id=:'dispatch_d1'::uuid),'dispatch now belongs to B');
SELECT pg_temp.lot_assert((SELECT stock=33 FROM public.goodsreceived_trl WHERE id=:'lot_b'::uuid),'B''s lot gives 4 of the 37 left');
SELECT pg_temp.lot_assert((SELECT stock=49 FROM public.goodsreceived_trl WHERE id=:'lot_a2'::uuid)
 AND (SELECT stock=30 FROM public.goodsreceived_trl WHERE id=:'lot_a3'::uuid),'A''s lots get their stock back');
-- Records saved before this rule may already mix customers. The rule looks only
-- at what an edit adds or moves, so such a dispatch can still be edited.
UPDATE public.dispatch SET customer_id=:'customer_a'::uuid, customer_name='Lot Rule Customer A' WHERE id=:'dispatch_d1'::uuid;
SET LOCAL ROLE authenticated;
SELECT public.update_dispatch_smart(:'dispatch_d1'::uuid,'{"note":"Older mixed record"}'::jsonb,
 ARRAY[jsonb_build_object('gr_trl_id',:'lot_b','disp_qty',3)]) AS legacy_edit \gset
SELECT pg_temp.lot_assert(:'legacy_edit'::jsonb->>'success'='true','an older mixed dispatch can still be edited: ' || :'legacy_edit');
RESET ROLE;
SELECT pg_temp.lot_assert((SELECT stock=34 FROM public.goodsreceived_trl WHERE id=:'lot_b'::uuid),'the older mixed line changes quantity (4 to 3)');
UPDATE public.dispatch SET customer_id=:'customer_b'::uuid, customer_name='Lot Rule Customer B' WHERE id=:'dispatch_d1'::uuid;

-- update_grn, as staff: the customer of a receipt with dispatch lines (LOTB),
-- an invoice (LOTA) or a cart line (LOTB2) cannot change; LOTB3 has none.
SELECT set_config('request.jwt.claims',:'staff_claims',true);
SET LOCAL ROLE authenticated;
SELECT public.get_or_create_cart(:'customer_b'::uuid) AS cart_b \gset
SELECT pg_temp.lot_assert(public.add_item_to_order(:'cart_b'::uuid,:'lot_b2'::uuid,2)->>'success'='true','LOTB2 goes into B''s cart');
SELECT pg_temp.lot_assert(pg_temp.lot_raises(format(
 'SELECT public.update_grn(p_grn_id=>%L::uuid,p_customer_id=>%L::uuid,p_customer_name=>''Lot Rule Customer A'',p_note=>''Must roll back'',p_items=>%L::jsonb)',
 :'grn_b',:'customer_a',jsonb_build_array(jsonb_build_object('id',:'lot_b','item_id',:'item_id','item_name','Lot Rule Potatoes','packaging','Bag','qty',40,'weight',10,'rack','R4'))::text),
 'Cannot change the customer of a GRN that has dispatches, invoices or order items'),'customer of a dispatched receipt cannot change');
SELECT pg_temp.lot_assert(pg_temp.lot_raises(format(
 'SELECT public.update_grn(p_grn_id=>%L::uuid,p_customer_id=>%L::uuid,p_customer_name=>''Lot Rule Customer B'',p_note=>''Must roll back'',p_items=>%L::jsonb)',
 :'grn_a',:'customer_b',jsonb_build_array(jsonb_build_object('id',:'lot_a','item_id',:'item_id','item_name','Lot Rule Potatoes','packaging','Bag','qty',100,'weight',10,'rack','R1'))::text),
 'Cannot change the customer of a GRN that has dispatches, invoices or order items'),'customer of an invoiced receipt cannot change');
SELECT pg_temp.lot_assert(pg_temp.lot_raises(format(
 'SELECT public.update_grn(p_grn_id=>%L::uuid,p_customer_id=>%L::uuid,p_customer_name=>''Lot Rule Customer A'',p_note=>''Must roll back'',p_items=>%L::jsonb)',
 :'grn_b2',:'customer_a',jsonb_build_array(jsonb_build_object('id',:'lot_b2','item_id',:'item_id','item_name','Lot Rule Potatoes','packaging','Bag','qty',10,'weight',10,'rack','R5'))::text),
 'Cannot change the customer of a GRN that has dispatches, invoices or order items'),'customer of a receipt in a cart cannot change');
-- Sending the same customer again is an ordinary edit of a dispatched receipt.
SELECT public.update_grn(p_grn_id=>:'grn_b'::uuid,p_customer_id=>:'customer_b'::uuid,p_customer_name=>'Lot Rule Customer B',p_note=>'Same customer',
 p_items=>jsonb_build_array(jsonb_build_object('id',:'lot_b','item_id',:'item_id','item_name','Lot Rule Potatoes','packaging','Bag','qty',40,'weight',10,'rack','R4'))) AS same_customer \gset
SELECT pg_temp.lot_assert(:'same_customer'::jsonb->>'success'='true','dispatched receipt edits with its own customer: ' || :'same_customer');
-- A receipt nothing depends on can move to another customer.
SELECT public.update_grn(p_grn_id=>:'grn_b3'::uuid,p_customer_id=>:'customer_a'::uuid,p_customer_name=>'Lot Rule Customer A',
 p_items=>jsonb_build_array(jsonb_build_object('id',:'lot_b3','item_id',:'item_id','item_name','Lot Rule Potatoes','packaging','Bag','qty',10,'weight',10,'rack','R6'))) AS moved_grn \gset
SELECT pg_temp.lot_assert(:'moved_grn'::jsonb->>'success'='true','receipt without dependants changes customer: ' || :'moved_grn');
RESET ROLE;
SELECT pg_temp.lot_assert((SELECT customer_id=:'customer_b'::uuid AND note='Same customer' FROM public.goodsreceived WHERE id=:'grn_b'::uuid),'dispatched receipt keeps B and takes the ordinary edit');
SELECT pg_temp.lot_assert((SELECT customer_id=:'customer_a'::uuid AND note IS DISTINCT FROM 'Must roll back' FROM public.goodsreceived WHERE id=:'grn_a'::uuid),'invoiced receipt keeps A');
SELECT pg_temp.lot_assert((SELECT customer_id=:'customer_b'::uuid AND note IS DISTINCT FROM 'Must roll back' FROM public.goodsreceived WHERE id=:'grn_b2'::uuid),'receipt in a cart keeps B');
SELECT pg_temp.lot_assert((SELECT customer_id=:'customer_a'::uuid AND customer_name='Lot Rule Customer A' FROM public.goodsreceived WHERE id=:'grn_b3'::uuid),'free receipt moved to A');
SELECT pg_temp.lot_assert(NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid IN ('public.goodsreceived_trl'::regclass,'public.goodsreceived'::regclass,'public.items'::regclass) AND NOT tgisinternal AND tgname NOT LIKE 'zz_change_feed%' AND tgenabled<>'O'),
 'refused receipt edits leave no trigger of the receipt, its lines or the items disabled');

-- Migration 87 (BR-06): a dispatch made from a cart belongs to the cart's customer. B's cart (cart_b)
-- holds 2 bags of LOTB2.
INSERT INTO public.user_profiles(auth_user_id,mobile,name,role,active,enrollment_status)
 VALUES (gen_random_uuid(),'919888888846','Lot Rule Customer B Reader','customer',true,'approved');
INSERT INTO public.users_customers_new(user_profile_id,customer_id,active)
 SELECT id,:'customer_b'::uuid,true FROM public.user_profiles WHERE mobile='919888888846';
SELECT pg_temp.lot_login('9888888846') AS reader_b_claims \gset
SELECT set_config('request.jwt.claims',:'staff_claims',true);
SET LOCAL ROLE authenticated;
-- A's lot, A's header, B's cart: refused with the text, nothing stored.
SELECT public.create_dispatch_with_stock_check(:'for_a'::jsonb || jsonb_build_object('disp_no','LOTC1','source_order_id',:'cart_b'),
 ARRAY[jsonb_build_object('gr_trl_id',:'lot_a2','disp_qty',1)],false,0,'lot-rule-other-cart') AS other_cart \gset
SELECT pg_temp.lot_assert(:'other_cart'::jsonb->>'success'='false' AND :'other_cart'::jsonb->>'error'='The order belongs to another customer'
 AND :'other_cart'::jsonb->>'error_code'='WH409','a dispatch cannot be made from another customer''s cart: ' || :'other_cart');
-- A cart that does not exist is refused the same way.
SELECT public.create_dispatch_with_stock_check(:'for_a'::jsonb || jsonb_build_object('disp_no','LOTC1','source_order_id',gen_random_uuid()),
 ARRAY[jsonb_build_object('gr_trl_id',:'lot_a2','disp_qty',1)],false,0,'lot-rule-no-cart') AS no_cart \gset
SELECT pg_temp.lot_assert(:'no_cart'::jsonb->>'success'='false' AND :'no_cart'::jsonb->>'error'='The order belongs to another customer',
 'a missing cart is refused: ' || :'no_cart');
RESET ROLE;
SELECT pg_temp.lot_assert((SELECT count(*)=0 FROM public.dispatch WHERE disp_no='LOTC1')
 AND (SELECT stock=49 FROM public.goodsreceived_trl WHERE id=:'lot_a2'::uuid)
 AND (SELECT requested_quantity=2 FROM public.order_items WHERE order_id=:'cart_b'::uuid AND grn_items_id=:'lot_b2'::uuid),
 'the refused cart dispatches stored nothing, moved no stock and left B''s cart line');
-- B's own cart still works: 1 of the 2 bags.
SELECT set_config('request.jwt.claims',:'staff_claims',true);
SET LOCAL ROLE authenticated;
SELECT public.create_dispatch_with_stock_check(jsonb_build_object('disp_no','LOTC3','disp_date','2026-05-02T12:00:00Z','customer_id',:'customer_b',
 'customer_name','Lot Rule Customer B','supervisor_id',:'admin_profile','supervisor_name','Lot Rule Administrator','source_order_id',:'cart_b'),
 ARRAY[jsonb_build_object('gr_trl_id',:'lot_b2','disp_qty',1)],false,0,'lot-rule-own-cart') AS own_cart \gset
SELECT pg_temp.lot_assert(:'own_cart'::jsonb->>'success'='true','a dispatch from the customer''s own cart is made: ' || :'own_cart');
SELECT (:'own_cart'::jsonb->>'dispatch_id') AS dispatch_c3 \gset
RESET ROLE;
-- A record that links A's dispatch to B's cart (made before this rule) is not named in B's order list or order detail.
INSERT INTO public.dispatch(disp_no,disp_date,customer_id,customer_name,source_order_id)
 VALUES ('LOTC2','2026-05-02',:'customer_a'::uuid,'Lot Rule Customer A',:'cart_b'::uuid);
SELECT set_config('request.jwt.claims',:'reader_b_claims',true);
SET LOCAL ROLE authenticated;
-- The order list and the order detail do not name A's LOTC2 either (migration 87). B's own LOTC3 is
-- unlinked for the first reading so that LOTC2 is the only dispatch that follows the cart.
RESET ROLE;
UPDATE public.dispatch SET source_order_id=NULL WHERE id=:'dispatch_c3'::uuid;
SELECT set_config('request.jwt.claims',:'reader_b_claims',true);
SET LOCAL ROLE authenticated;
SELECT public.get_orders_list(:'customer_b'::uuid) AS b_orders \gset
SELECT public.get_order_with_items(:'cart_b'::uuid) AS b_order \gset
SELECT pg_temp.lot_assert(:'b_orders'::jsonb->>'success'='true' AND position('LOTC2' IN :'b_orders')=0
 AND position('"id": "' || :'cart_b' || '"' IN :'b_orders')>0,
 'B''s order list does not name A''s LOTC2: ' || :'b_orders');
SELECT pg_temp.lot_assert(:'b_order'::jsonb->>'success'='true' AND position('LOTC2' IN :'b_order')=0,
 'B''s order detail does not name A''s LOTC2: ' || :'b_order');
RESET ROLE;
UPDATE public.dispatch SET source_order_id=:'cart_b'::uuid WHERE id=:'dispatch_c3'::uuid;
SELECT set_config('request.jwt.claims',:'reader_b_claims',true);
SET LOCAL ROLE authenticated;
SELECT public.get_order_with_items(:'cart_b'::uuid) AS b_order \gset
SELECT public.get_orders_list(:'customer_b'::uuid) AS b_orders \gset
SELECT pg_temp.lot_assert(position('LOTC3' IN :'b_order')>0 AND position('LOTC2' IN :'b_order')=0
 AND position('LOTC3' IN :'b_orders')>0 AND position('LOTC2' IN :'b_orders')=0,
 'with its own dispatch linked again, B''s order detail and list name LOTC3 and not LOTC2: ' || :'b_order');
-- A cart-sourced dispatch cannot be handed to another customer: the new line is A's own lot, so only this rule can refuse (migration 120 refuses an empty line list, and the old lines are B's).
SELECT set_config('request.jwt.claims',:'admin_claims',true);
SELECT public.update_dispatch_smart(:'dispatch_c3'::uuid,jsonb_build_object('customer_id',:'customer_a','customer_name','Lot Rule Customer A'),
 ARRAY[jsonb_build_object('gr_trl_id',:'lot_a3','disp_qty',1)]) AS move_cart \gset
SELECT pg_temp.lot_assert(:'move_cart'::jsonb->>'success'='false' AND :'move_cart'::jsonb->>'error'='The order belongs to another customer',
 'a cart dispatch cannot change customer: ' || :'move_cart');
RESET ROLE;
SELECT pg_temp.lot_assert((SELECT customer_id=:'customer_b'::uuid FROM public.dispatch WHERE id=:'dispatch_c3'::uuid)
 AND (SELECT count(*)=1 FROM public.dispatch_trl WHERE disp_id=:'dispatch_c3'::uuid),
 'the refused customer change left the dispatch and its line');
-- A record that was linked to another customer's cart before this rule can be repaired by moving it to
-- the cart's customer (LOTC2: A's dispatch, B's cart, no lines).
SELECT set_config('request.jwt.claims',:'admin_claims',true);
SET LOCAL ROLE authenticated;
SELECT public.update_dispatch_smart((SELECT id FROM public.dispatch WHERE disp_no='LOTC2'),
 jsonb_build_object('customer_id',:'customer_b','customer_name','Lot Rule Customer B'),NULL) AS repair_cart \gset
RESET ROLE;
SELECT pg_temp.lot_assert(:'repair_cart'::jsonb->>'success'='true'
 AND (SELECT customer_id=:'customer_b'::uuid FROM public.dispatch WHERE disp_no='LOTC2'),
 'a mismatched cart dispatch can be moved to the cart''s customer: ' || :'repair_cart');

-- WH-537, reads. LOTX1 is A's dispatch of 1 bag of B's lot (receipt LOTB).
SELECT id AS dispatch_x1 FROM public.dispatch WHERE disp_no='LOTX1' \gset
CREATE FUNCTION pg_temp.lot_try(statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  BEGIN EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN RETURN jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE); END;
  RETURN answer;
END $$;
-- Administrator, staff: the line names its GRN's customer (id and name) in the dispatch details and in the dispatch list.
SELECT set_config('request.jwt.claims',:'admin_claims',true);
SET LOCAL ROLE authenticated;
SELECT public.get_dispatch_details(:'dispatch_x1'::uuid) AS det_admin,
       public.get_dispatch_list_with_items(:'customer_a'::uuid,'{"disp_no":"LOTX1"}'::jsonb,'dispatch_date','desc',1,50,true) AS list_admin \gset
SELECT set_config('request.jwt.claims',:'staff_claims',true);
SELECT public.get_dispatch_details(:'dispatch_x1'::uuid) AS det_staff,
       public.get_dispatch_list_with_items(:'customer_a'::uuid,'{"disp_no":"LOTX1"}'::jsonb,'dispatch_date','desc',1,50,true) AS list_staff \gset
SELECT pg_temp.lot_assert(:'det_admin'::jsonb->>'success'='true' AND :'det_staff'::jsonb->>'success'='true'
 AND jsonb_path_query_first(:'det_admin'::jsonb,'$.**.grn_details ? (@.gr_no == "LOTB")')->>'customer_id' = :'customer_b'
 AND jsonb_path_query_first(:'det_staff'::jsonb,'$.**.grn_details ? (@.gr_no == "LOTB")')->>'customer_id' = :'customer_b'
 AND jsonb_path_query_first(:'det_admin'::jsonb,'$.**.grn_details ? (@.gr_no == "LOTB")')->>'customer_name' = 'Lot Rule Customer B',
 'dispatch details name the owner of the line''s GRN: ' || :'det_admin');
SELECT pg_temp.lot_assert(:'list_admin'::jsonb->>'success'='true' AND :'list_staff'::jsonb->>'success'='true'
 AND jsonb_path_query_first(:'list_admin'::jsonb,'$.data.dispatches[*].items[*] ? (@.gr_no == "LOTB")')->>'grn_customer_id' = :'customer_b'
 AND jsonb_path_query_first(:'list_admin'::jsonb,'$.data.dispatches[*].items[*] ? (@.gr_no == "LOTB")')->>'grn_customer_name' = 'Lot Rule Customer B'
 AND jsonb_path_query_first(:'list_staff'::jsonb,'$.data.dispatches[*].items[*] ? (@.gr_no == "LOTB")')->>'grn_customer_id' = :'customer_b',
 'the dispatch list items name the owner of the line''s GRN: ' || :'list_admin');
-- A line of the dispatch's own customer names that customer, so the app can tell the two apart.
SELECT set_config('request.jwt.claims',:'admin_claims',true);
SET LOCAL ROLE authenticated;
SELECT public.get_dispatch_list_with_items(:'customer_a'::uuid,'{"disp_no":"LOTX3"}'::jsonb,'dispatch_date','desc',1,50,true) AS list_x3 \gset
RESET ROLE;
SELECT pg_temp.lot_assert(jsonb_path_query_first(:'list_x3'::jsonb,'$.data.dispatches[*].items[*] ? (@.gr_no == "LOTA2")')->>'grn_customer_id' = :'customer_a'
 AND jsonb_path_query_first(:'list_x3'::jsonb,'$.data.dispatches[*].items[*] ? (@.gr_no == "LOTB")')->>'grn_customer_id' = :'customer_b',
 'a mixed dispatch names A for its own lot and B for B''s: ' || :'list_x3');

-- A customer account (A): its dispatch details and its dispatch list (get_customer_dispatch_list) name the owner of B's line (WH-537, Dev note on the
-- contract), the other customers' GRNs are not readable, and get_grn_details of B's GRN is refused.
SELECT set_config('request.jwt.claims',:'customer_claims',true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.lot_try(format('SELECT public.get_dispatch_details(%L::uuid)',:'dispatch_x1')) AS det_cust,
       public.get_customer_dispatch_list(:'customer_a'::uuid, 100, 0, true) AS list_cust,
       pg_temp.lot_try(format('SELECT public.get_grn_details(%L::uuid)',:'grn_b')) AS grn_cust,
       (SELECT count(*) FROM public.goodsreceived WHERE customer_id <> :'customer_a'::uuid) AS other_rows,
       (SELECT count(*) FROM public.goodsreceived WHERE gr_no ILIKE '%LOT%' AND customer_id <> :'customer_a'::uuid) AS other_search_rows,
       (SELECT count(*) FROM public.goodsreceived WHERE customer_id = :'customer_a'::uuid) AS own_rows \gset
RESET ROLE;
SELECT pg_temp.lot_assert(:'other_rows'::int = 0 AND :'other_search_rows'::int = 0 AND :'own_rows'::int > 0,
 'a customer account''s search of goods received finds none of the other customers'' GRNs (' || :'other_rows' || ' rows) and finds its own (' || :'own_rows' || ')');
SELECT pg_temp.lot_assert((:'grn_cust'::jsonb ? 'raised' OR :'grn_cust'::jsonb->>'success'='false') AND position('LOTB' IN :'grn_cust')=0,
 'a customer account is refused get_grn_details of another customer''s GRN: ' || :'grn_cust');
SELECT pg_temp.lot_assert(jsonb_path_query_first(:'det_cust'::jsonb,'$.**.grn_details ? (@.gr_no == "LOTB")')->>'customer_id' = :'customer_b'
 AND jsonb_path_query_first(:'det_cust'::jsonb,'$.**.grn_details ? (@.gr_no == "LOTB")')->>'customer_name' = 'Lot Rule Customer B',
 'a customer account''s dispatch details name the owner (id and name) of the line''s GRN, for the "Goods of" mark (WH-537, Product 2026-12-07): ' || :'det_cust');
SELECT pg_temp.lot_assert(jsonb_path_query_first(:'list_cust'::jsonb,'$.data.dispatches[*].items[*] ? (@.gr_no == "LOTB")')->>'grn_customer_id' = :'customer_b'
 AND jsonb_path_query_first(:'list_cust'::jsonb,'$.data.dispatches[*].items[*] ? (@.gr_no == "LOTB")')->>'grn_customer_name' = 'Lot Rule Customer B'
 AND jsonb_path_query_first(:'list_cust'::jsonb,'$.data.dispatches[*].items[*] ? (@.gr_no == "LOTA2")')->>'grn_customer_id' = :'customer_a'
 AND jsonb_path_query_first(:'list_cust'::jsonb,'$.data.dispatches[*].items[*] ? (@.gr_no == "LOTA2")')->>'grn_customer_name' = 'Lot Rule Customer A',
 'a customer account''s dispatch list items (get_customer_dispatch_list) carry grn_customer_id and grn_customer_name: B for B''s line, A for its own: ' || :'list_cust');
ROLLBACK;
\echo 'Dispatch lot ownership, dispatch edit refusals and receipt customer change checks passed.'
