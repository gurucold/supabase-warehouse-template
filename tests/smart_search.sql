-- WH-652, topic smart_search: public.search_grn_names, the GRN list's close names and dropdown, from the server contract
-- (smart-search-grn-list) and the screen design. Order: access first, then the two modes on the examples, then limits.
--   * admin, supervisor, staff: active, not deleted customers and active items; a customer account: its own live customers (none
--     when it has one) and only items with a line in a non-deleted GRN of those customers; anon and a deactivated account: 42501;
--   * correct: outcome none | one | several, typed, corrected_search, names; only when a typed word is in no visible name;
--   * suggest: tier, names each with its tier: all_words, else close names of the whole text then last_word names, else close by word.
-- Fictional data; runs only in migrations.sh's disposable, network-disabled database; rolls back.
\set ON_ERROR_STOP on
BEGIN;
CREATE FUNCTION pg_temp.ss_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok,false) THEN RAISE EXCEPTION 'smart search: %',label; END IF; END $$;
CREATE FUNCTION pg_temp.ss_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
 DECLARE c jsonb; l jsonb; claims jsonb;
 BEGIN
  c:=public.operator_prepare_otp(phone);
  PERFORM pg_temp.ss_assert(c->>'success'='true','challenge prepared for '||phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid,true,'mock-provider-only');
  l:=public.operator_verify_otp(phone,c#>>'{data,otp_code}');
  PERFORM pg_temp.ss_assert(l#>>'{data,action}'='login','login for '||phone);
  SELECT jsonb_build_object('role','authenticated','sub',p.auth_user_id,'session_id',r.id) INTO claims
   FROM public.user_profiles p JOIN warehouse_security.refresh_sessions r ON r.user_id=p.auth_user_id
   WHERE p.mobile=warehouse_security.normalize_phone(phone) ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
 END $$;
-- The statement's jsonb answer under these claims, or {"raised": message, "state": sqlstate}.
CREATE FUNCTION pg_temp.ss_as(claims jsonb, statement text, db_role text DEFAULT 'authenticated') RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  PERFORM set_config('request.jwt.claims',claims::text,true);
  EXECUTE format('SET LOCAL ROLE %I',db_role);
  BEGIN EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN answer := jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE); END;
  EXECUTE 'RESET ROLE';
  RETURN answer;
END $$;
-- The data of a successful answer for the caller named in ss.<who>.
CREATE FUNCTION pg_temp.ss_data(who text, typed text, mode text, more text DEFAULT '') RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  answer := pg_temp.ss_as(current_setting('ss.'||who)::jsonb, format('SELECT public.search_grn_names(%L,%L%s)',typed,mode,more));
  PERFORM pg_temp.ss_assert(answer->>'success'='true' AND jsonb_typeof(answer#>'{data,names}')='array',
    format('%s, %s "%s": a successful answer with names: %s',who,mode,typed,answer));
  RETURN answer->'data';
END $$;
-- The names of an answer's data, in its order, and sorted.
CREATE FUNCTION pg_temp.ss_names(data jsonb) RETURNS text[] LANGUAGE sql AS $$
  SELECT ARRAY(SELECT e.n->>'name' FROM jsonb_array_elements(data->'names') WITH ORDINALITY e(n,i) ORDER BY e.i) $$;
CREATE FUNCTION pg_temp.ss_sorted(data jsonb) RETURNS text[] LANGUAGE sql AS $$
  SELECT ARRAY(SELECT unnest(pg_temp.ss_names(data)) ORDER BY 1) $$;
-- The words a tap removes, as one text (the contract does not say whether it is a text or a list of words).
CREATE FUNCTION pg_temp.ss_replaces(name jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT CASE jsonb_typeof(name->'replaces') WHEN 'array'
    THEN (SELECT string_agg(w,' ' ORDER BY i) FROM jsonb_array_elements_text(name->'replaces') WITH ORDINALITY e(w,i))
    ELSE name->>'replaces' END $$;
-- "tier:words a tap removes" of each name, in the answer's order.
CREATE FUNCTION pg_temp.ss_tiers(data jsonb) RETURNS text[] LANGUAGE sql AS $$
  SELECT ARRAY(SELECT concat(e.n->>'tier',':',pg_temp.ss_replaces(e.n)) FROM jsonb_array_elements(data->'names') WITH ORDINALITY e(n,i) ORDER BY e.i) $$;
CREATE FUNCTION pg_temp.ss_none(who text, typed text, label text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE d jsonb := pg_temp.ss_data(who,typed,'correct');
BEGIN
  PERFORM pg_temp.ss_assert(d->>'outcome'='none' AND d->'names'='[]'::jsonb AND d->>'corrected_search' IS NULL,
    format('%s: "%s" must be none: %s',label,typed,d));
END $$;
CREATE FUNCTION pg_temp.ss_one(who text, typed text, name text, corrected text, label text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE d jsonb := pg_temp.ss_data(who,typed,'correct');
BEGIN
  PERFORM pg_temp.ss_assert(d->>'outcome'='one' AND pg_temp.ss_names(d)=ARRAY[name] AND d->>'corrected_search'=corrected,
    format('%s: "%s" must be one "%s", corrected "%s": %s',label,typed,name,corrected,d));
END $$;
CREATE FUNCTION pg_temp.ss_several(who text, typed text, expected text[], label text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE d jsonb := pg_temp.ss_data(who,typed,'correct');
BEGIN
  PERFORM pg_temp.ss_assert(d->>'outcome'='several' AND pg_temp.ss_names(d)=expected AND d->>'corrected_search' IS NULL,
    format('%s: "%s" must be several %s: %s',label,typed,expected,d));
END $$;
-- The dropdown with names of one tier (NULL: nothing offered), in this order; the answer and each name say the tier.
CREATE FUNCTION pg_temp.ss_suggest(who text, typed text, tier text, expected text[], label text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE d jsonb := pg_temp.ss_data(who,typed,'suggest');
BEGIN
  PERFORM pg_temp.ss_assert((d->>'tier') IS NOT DISTINCT FROM tier AND pg_temp.ss_names(d)=expected
    AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(d->'names') n WHERE (n->>'tier') IS DISTINCT FROM tier),
    format('%s: "%s" must suggest %s %s: %s',label,typed,tier,expected,d));
END $$;

INSERT INTO warehouse_security.auth_config(key,value) VALUES
 ('jwt_secret','isolated-test-secret-not-for-any-deployment-12345'),('auth_mode','operator'),('demo_auth_enabled','false')
 ON CONFLICT(key) DO UPDATE SET value=excluded.value;
UPDATE public.sms_config SET provider='msg91',production_mode=true,msg91_auth_key='isolated-test-key',
 msg91_template_id='000000000000000000000001',msg91_pe_id='0000000000000000001',msg91_sender_id='SCTEST'
 WHERE id=(SELECT id FROM public.sms_config ORDER BY id DESC LIMIT 1);
-- Only this suite's names are visible, whatever an earlier suite left behind (rolled back with the rest).
UPDATE public.customers SET deleted_at=now() WHERE deleted_at IS NULL;
UPDATE public.items SET active=false WHERE active;

SELECT warehouse_security.bootstrap_first_admin('9822500001','SmartSearch Administrator') AS admin_user \gset
INSERT INTO public.user_profiles(auth_user_id,mobile,name,role,active,enrollment_status) VALUES
 (gen_random_uuid(),'919822500002','SmartSearch Supervisor','supervisor',true,'approved'),
 (gen_random_uuid(),'919822500003','SmartSearch Staff','staff',true,'approved'),
 (gen_random_uuid(),'919822500004','SmartSearch Two Customers','customer',true,'approved'),
 (gen_random_uuid(),'919822500005','SmartSearch One Customer','customer',true,'approved'),
 (gen_random_uuid(),'919822500006','SmartSearch Former Staff','staff',true,'approved');
SELECT set_config('ss.admin',pg_temp.ss_login('9822500001')::text,true) AS s1,
       set_config('ss.supervisor',pg_temp.ss_login('9822500002')::text,true) AS s2,
       set_config('ss.staff',pg_temp.ss_login('9822500003')::text,true) AS s3,
       set_config('ss.two',pg_temp.ss_login('9822500004')::text,true) AS s4,
       set_config('ss.one',pg_temp.ss_login('9822500005')::text,true) AS s5,
       set_config('ss.former',pg_temp.ss_login('9822500006')::text,true) AS s6 \gset
UPDATE public.user_profiles SET active=false, enrollment_status='disabled' WHERE mobile='919822500006';

-- ---------------------------------------------------------------------------
-- 1. Access
-- ---------------------------------------------------------------------------
SAVEPOINT access;
INSERT INTO public.customers(name,mobile,city,active)
SELECT n, (9822510000 + i)::text, 'Deesa', true FROM unnest(ARRAY[
  'Zorvi Anandpal','Zorvi Belwadkar','Zorvi Chandorkar','Zorvi Dilipwala','Zorvi Eshwaran','Zorvi Harmonic','Zorvi Revoked']) WITH ORDINALITY f(n,i);
INSERT INTO public.items(name,packaging)
SELECT n,'Bag' FROM unnest(ARRAY['Zorvi Jeeravan','Zorvi Methidana','Zorvi Raigoli','Zorvi Tilpapdi','Zorvi Ajmopan',
  'Zorvi Golgappa','Zorvi Kapasiya','Zorvi Uradal','Zorvi Nimbuda','Zorvi Sakaria']) f(n);
INSERT INTO public.users_customers_new(user_profile_id, customer_id, active)
 SELECT p.id, c.id, v.live
 FROM (VALUES ('919822500004','Zorvi Anandpal',true),('919822500004','Zorvi Belwadkar',true),('919822500004','Zorvi Chandorkar',true),
              ('919822500004','Zorvi Dilipwala',true),('919822500004','Zorvi Revoked',false),('919822500005','Zorvi Harmonic',true)) v(mobile,customer,live)
 JOIN public.user_profiles p ON p.mobile=v.mobile JOIN public.customers c ON c.name=v.customer;

-- One GRN of one line each: which item is in whose GRN. Nimbuda's GRN is deleted below; Ajmopan is in none.
CREATE TEMP TABLE ss_lines(gr_no text, customer text, item text);
INSERT INTO ss_lines VALUES ('SS1','Zorvi Anandpal','Zorvi Jeeravan'),('SS2','Zorvi Belwadkar','Zorvi Methidana'),
 ('SS3','Zorvi Eshwaran','Zorvi Raigoli'),('SS4','Zorvi Anandpal','Zorvi Nimbuda'),('SS5','Zorvi Anandpal','Zorvi Golgappa'),
 ('SS6','Zorvi Chandorkar','Zorvi Kapasiya'),('SS7','Zorvi Harmonic','Zorvi Uradal'),('SS8','Zorvi Dilipwala','Zorvi Tilpapdi'),
 ('SS9','Zorvi Revoked','Zorvi Sakaria');
GRANT SELECT ON ss_lines TO authenticated;
SELECT set_config('request.jwt.claims',current_setting('ss.admin'),true) AS c \gset
SET LOCAL ROLE authenticated;
SELECT pg_temp.ss_assert((public.save_grn(p_sender_name=>'Fixture Sender',
  p_supervisor_id=>(SELECT id FROM public.user_profiles WHERE mobile='919822500002'),p_supervisor_name=>'Fixture Supervisor',
  p_gr_no=>l.gr_no, p_date=>now()-interval '1 day', p_customer_id=>c.id, p_customer_name=>c.name, p_idempotency_key=>'smart-'||l.gr_no,
  p_items=>jsonb_build_array(jsonb_build_object('item_id',i.id,'item_name',i.name,'packaging','Bag','qty',10,'weight',5))))->>'success'='true',
  'fixture '||l.gr_no)
FROM ss_lines l JOIN public.customers c ON c.name=l.customer JOIN public.items i ON i.name=l.item ORDER BY l.gr_no;
RESET ROLE;
UPDATE public.goodsreceived SET deleted_at=now() WHERE gr_no='SS4';
UPDATE public.customers SET active=false WHERE name='Zorvi Chandorkar';
UPDATE public.customers SET deleted_at=now() WHERE name='Zorvi Dilipwala';
UPDATE public.items SET active=false WHERE name='Zorvi Golgappa';

-- Every fixture name, typed in full (dropdown) and with one slip (correction). who_sees: 'w' the warehouse roles, '2' and '1' the accounts.
-- Deactivated customers and inactive items are left out for everyone; a deleted customer never comes up.
CREATE TEMP TABLE ss_probe(name text, kind text, slip text, who_sees text);
INSERT INTO ss_probe VALUES
 ('Zorvi Anandpal','customer','Zorvi Anandpl','w2'),('Zorvi Belwadkar','customer','Zorvi Belwadkr','w2'),
 ('Zorvi Eshwaran','customer','Zorvi Eshwarn','w'),('Zorvi Harmonic','customer','Zorvi Harmonc','w'),
 ('Zorvi Revoked','customer','Zorvi Revokd','w'),
 ('Zorvi Jeeravan','item','Zorvi Jeeravn','w2'),('Zorvi Methidana','item','Zorvi Methidna','w2'),
 ('Zorvi Raigoli','item','Zorvi Raigli','w'),('Zorvi Ajmopan','item','Zorvi Ajmopn','w'),
 ('Zorvi Nimbuda','item','Zorvi Nimbda','w'),('Zorvi Kapasiya','item','Zorvi Kapasya','w'),
 ('Zorvi Tilpapdi','item','Zorvi Tilpapi','w'),('Zorvi Sakaria','item','Zorvi Sakria','w'),
 ('Zorvi Uradal','item','Zorvi Uradl','w1'),
 ('Zorvi Chandorkar','customer','Zorvi Chandorkr',''),('Zorvi Golgappa','item','Zorvi Golgapa',''),
 ('Zorvi Dilipwala','customer','Zorvi Dilipwla','');
DO $$
DECLARE caller record; p record; d jsonb; c jsonb;
BEGIN
  FOR caller IN SELECT * FROM (VALUES ('admin','w'),('supervisor','w'),('staff','w'),('two','2'),('one','1')) v(who,mark) LOOP
    FOR p IN SELECT * FROM ss_probe LOOP
      d := pg_temp.ss_data(caller.who,p.name,'suggest');
      c := pg_temp.ss_data(caller.who,p.slip,'correct');
      IF strpos(p.who_sees,caller.mark) > 0 THEN
        PERFORM pg_temp.ss_assert(pg_temp.ss_names(d)=ARRAY[p.name] AND d#>>'{names,0,kind}'=p.kind,
          format('%s is offered %s: %s',caller.who,p.name,d));
        PERFORM pg_temp.ss_assert(c->>'outcome'='one' AND pg_temp.ss_names(c)=ARRAY[p.name] AND c#>>'{names,0,kind}'=p.kind,
          format('%s: "%s" corrects to %s: %s',caller.who,p.slip,p.name,c));
      ELSE
        PERFORM pg_temp.ss_assert(NOT p.name=ANY(pg_temp.ss_names(d)), format('%s must not be offered %s: %s',caller.who,p.name,d));
        PERFORM pg_temp.ss_assert(c->>'outcome'='none' AND c->'names'='[]'::jsonb AND strpos(c::text,p.name)=0,
          format('%s: "%s" must not correct to %s: %s',caller.who,p.slip,p.name,c));
      END IF;
    END LOOP;
  END LOOP;
END $$;
-- The customer accounts' whole answer for the word every fixture name has: nothing beyond their own.
SELECT pg_temp.ss_assert(pg_temp.ss_sorted(pg_temp.ss_data('two','Zorvi','suggest'))
  = '{"Zorvi Anandpal","Zorvi Belwadkar","Zorvi Jeeravan","Zorvi Methidana"}', 'an account with two customers: its own customers and GRN items only: '
  || pg_temp.ss_data('two','Zorvi','suggest')::text);
SELECT pg_temp.ss_suggest('one','Zorvi','all_words','{Zorvi Uradal}','an account with one customer: item names only, from its own GRNs');
-- The close names keep the same scope.
SELECT pg_temp.ss_assert(pg_temp.ss_data('two','Zorvi Eshwarn','suggest')->'names'='[]'::jsonb
  AND pg_temp.ss_data('one','Zorvi Harmonc','suggest')->'names'='[]'::jsonb
  AND pg_temp.ss_data('two','Zorvi Raigli','suggest')->'names'='[]'::jsonb, 'close names offer nothing outside the account');

-- p_kind 'customer' (WH-671, the Invoices search): the same customers per account, in both modes, and never an item.
DO $$
DECLARE caller record; p record; d jsonb; c jsonb; kind text := $k$,p_kind=>'customer'$k$;
BEGIN
  FOR caller IN SELECT * FROM (VALUES ('admin','w'),('supervisor','w'),('staff','w'),('two','2'),('one','1')) v(who,mark) LOOP
    FOR p IN SELECT * FROM ss_probe LOOP
      d := pg_temp.ss_data(caller.who,p.name,'suggest',kind);
      c := pg_temp.ss_data(caller.who,p.slip,'correct',kind);
      PERFORM pg_temp.ss_assert(NOT EXISTS (SELECT 1 FROM jsonb_array_elements((d->'names')||(c->'names')) n
        WHERE n->>'kind' IS DISTINCT FROM 'customer'), format('%s, customers only, "%s": no item: %s %s',caller.who,p.name,d,c));
      IF p.kind='customer' AND strpos(p.who_sees,caller.mark) > 0 THEN
        PERFORM pg_temp.ss_assert(pg_temp.ss_names(d)=ARRAY[p.name], format('%s, customers only, is offered %s: %s',caller.who,p.name,d));
        PERFORM pg_temp.ss_assert(c->>'outcome'='one' AND pg_temp.ss_names(c)=ARRAY[p.name],
          format('%s, customers only: "%s" corrects to %s: %s',caller.who,p.slip,p.name,c));
      ELSE
        PERFORM pg_temp.ss_assert(NOT p.name=ANY(pg_temp.ss_names(d)),
          format('%s, customers only, must not be offered %s: %s',caller.who,p.name,d));
        PERFORM pg_temp.ss_assert(c->>'outcome'='none' AND c->'names'='[]'::jsonb AND strpos(c::text,p.name)=0,
          format('%s, customers only: "%s" must not correct to %s: %s',caller.who,p.slip,p.name,c));
      END IF;
    END LOOP;
  END LOOP;
END $$;
SELECT pg_temp.ss_assert(pg_temp.ss_names(pg_temp.ss_data('staff','Zorvi','suggest',$k$,p_kind=>'customer'$k$))
  = '{"Zorvi Anandpal","Zorvi Belwadkar","Zorvi Eshwaran","Zorvi Harmonic","Zorvi Revoked"}', 'customers only, staff: the customers');
SELECT pg_temp.ss_assert(pg_temp.ss_names(pg_temp.ss_data('two','Zorvi','suggest',$k$,p_kind=>'customer'$k$))
  = '{"Zorvi Anandpal","Zorvi Belwadkar"}', 'customers only, an account with two customers: its own two');
SELECT pg_temp.ss_assert(d->'names'='[]'::jsonb AND d->>'tier' IS NULL,
  'customers only, an account with one customer: no name, no item either: '||d::text)
FROM (SELECT pg_temp.ss_data('one','Zorvi','suggest',$k$,p_kind=>'customer'$k$) AS d) x;

-- Refusals: anon (no EXECUTE) and a deactivated staff account, in both modes, with no name in the answer. p_kind changes nothing:
-- a refused caller is refused before the kind is looked at.
DO $$
DECLARE caller record; mode text; kind text; answer jsonb;
BEGIN
  FOR caller IN SELECT * FROM (VALUES ('anon','{"role":"anon"}','anon'),
      ('deactivated staff',current_setting('ss.former'),'authenticated')) v(who,claims,db_role) LOOP
    FOREACH mode IN ARRAY ARRAY['correct','suggest'] LOOP
      FOREACH kind IN ARRAY ARRAY['',$k$,p_kind=>'customer'$k$,$k$,p_kind=>'item'$k$] LOOP
        answer := pg_temp.ss_as(caller.claims::jsonb,
          format('SELECT public.search_grn_names(%L,%L%s)','Zorvi Anandpl',mode,kind), caller.db_role);
        PERFORM pg_temp.ss_assert(answer->>'state'='42501' AND strpos(answer::text,'Zorvi Anandpal')=0,
          format('%s is refused in %s%s: %s',caller.who,mode,kind,answer));
      END LOOP;
    END LOOP;
  END LOOP;
END $$;
-- Any other kind is 22023, for every signed-in account, also for a text that would get no name anyway.
DO $$
DECLARE who text; mode text; kind text; typed text; answer jsonb;
BEGIN
  FOREACH who IN ARRAY ARRAY['staff','two','one'] LOOP
    FOREACH mode IN ARRAY ARRAY['correct','suggest'] LOOP
      FOREACH kind IN ARRAY ARRAY['item','','CUSTOMER'] LOOP
        FOREACH typed IN ARRAY ARRAY['Zorvi Anandpl','h',repeat('potatos ',9)] LOOP
          answer := pg_temp.ss_as(current_setting('ss.'||who)::jsonb,
            format('SELECT public.search_grn_names(%L,%L,p_kind=>%L)',typed,mode,kind));
          PERFORM pg_temp.ss_assert(answer->>'state'='22023' AND strpos(answer::text,'Zorvi Anandpal')=0,
            format('%s, %s, kind "%s", "%s" is 22023: %s',who,mode,kind,typed,answer));
        END LOOP;
      END LOOP;
    END LOOP;
  END LOOP;
END $$;
ROLLBACK TO SAVEPOINT access;

-- One function only: a second overload with defaults would make the older app's call ambiguous.
SELECT pg_temp.ss_assert(count(*)=1 AND bool_and(p.oid=to_regprocedure('public.search_grn_names(text,text,integer,uuid[],uuid[],text)')),
  'exactly one search_grn_names, the one with p_kind: '||string_agg(p.oid::regprocedure::text,'; '))
FROM pg_proc p WHERE p.pronamespace='public'::regnamespace AND p.proname='search_grn_names';
SELECT pg_temp.ss_assert(has_function_privilege('authenticated','public.search_grn_names(text,text,integer,uuid[],uuid[],text)','EXECUTE')
  AND has_function_privilege('service_role','public.search_grn_names(text,text,integer,uuid[],uuid[],text)','EXECUTE')
  AND NOT has_function_privilege('anon','public.search_grn_names(text,text,integer,uuid[],uuid[],text)','EXECUTE'),
  'search_grn_names: authenticated and service_role, not anon');
SELECT pg_temp.ss_assert(p.prosecdef AND pg_get_userbyid(p.proowner)='supabase_admin'
  AND pg_get_functiondef(p.oid) ~ $re$authorize_rpc\(\s*'search_grn_names'\s*,\s*('\{\}'(::jsonb)?|jsonb_build_object\(\))\s*\)$re$,
  'SECURITY DEFINER, owned by supabase_admin, and the searched text is not handed to authorize_rpc')
FROM pg_proc p WHERE p.oid='public.search_grn_names(text,text,integer,uuid[],uuid[],text)'::regprocedure;

-- ---------------------------------------------------------------------------
-- 2. correct mode on the contract's examples
-- ---------------------------------------------------------------------------
INSERT INTO public.customers(name,mobile,city,active)
SELECT n, (9822520000 + i)::text, CASE WHEN n='Ari Vasrel' THEN NULL ELSE 'Deesa' END, true FROM unnest(ARRAY[
  'Hari Traders','Ari Vasrel','Gari Motwen','Ramesh Patil','Tilak Nagri','Lakshmi Dorvane','Zed Sha Aqrel','Shat Aqrel',
  'Qhu Vorlag','Achar Mills']) WITH ORDINALITY f(n,i);
INSERT INTO public.items(name,packaging) VALUES ('Potatoes','Bag'),('Jeera Bold','Bag');

SELECT pg_temp.ss_one('staff','jeera bolt','Jeera Bold','Jeera Bold','one wrong letter in an item');
SELECT pg_temp.ss_one('staff','Ramesh Patel','Ramesh Patil','Ramesh Patil','whole names are compared first');
SELECT pg_temp.ss_one('staff','Laxmi Dorvane','Lakshmi Dorvane','Lakshmi Dorvane','sounds the same');
SELECT pg_temp.ss_one('staff','Tilaknagri','Tilak Nagri','Tilak Nagri','joined words');
SELECT pg_temp.ss_one('staff','Shah Aqrel','Zed Sha Aqrel','Zed Sha Aqrel','two close names, exactly one with no difference');
-- Without a second potato item: only the unknown word is corrected.
SELECT pg_temp.ss_one('staff','potatos','Potatoes','Potatoes','one close name');
SELECT pg_temp.ss_one('staff','hari potatos','Potatoes','hari Potatoes','only the unknown word is corrected');
SELECT pg_temp.ss_assert(d->>'typed'='potatos' AND pg_temp.ss_replaces(d#>'{names,0}')='potatos'
  AND d#>>'{names,0,kind}'='item' AND d#>>'{names,0,detail}'='Bag'
  AND (d#>>'{names,0,id}')::uuid=(SELECT id FROM public.items WHERE name='Potatoes' AND active),
  'typed, replaces, kind, detail and id of a corrected item: '||d::text)
FROM (SELECT pg_temp.ss_data('staff','hari potatos','correct') AS d) x;
SELECT pg_temp.ss_assert(d#>>'{names,0,kind}'='customer' AND d#>>'{names,0,detail}'='Deesa'
  AND (d#>>'{names,0,id}')::uuid=(SELECT id FROM public.customers WHERE name='Lakshmi Dorvane' AND deleted_at IS NULL),
  'kind, detail (city) and id of a corrected customer: '||d::text)
FROM (SELECT pg_temp.ss_data('staff','Laxmi Dorvane','correct') AS d) x;
-- A word with a digit is never compared or replaced, and stays (also Gujarati and Devanagari digits).
SELECT pg_temp.ss_one('staff','G1234 potatos','Potatoes','G1234 Potatoes','a digit word is kept');
SELECT pg_temp.ss_one('staff','potatos ૪૮૨','Potatoes','Potatoes ૪૮૨','a word of Gujarati digits is kept');
SELECT pg_temp.ss_one('staff','potatos ४८२','Potatoes','Potatoes ४८२','a word of Devanagari digits is kept');
-- Nothing is corrected unless a typed word is in no visible name: "Hari Patil" and "hari potatoes" have words of different names.
SELECT pg_temp.ss_none('staff',t,'nothing to correct') FROM unnest(ARRAY[
  'G1234','potat0s','hari 48213','po','Hari Traders','traders hari','Hari Patil','hari potatoes','Guq','batata','Qwypt Nomatch','48214']) t;

-- With a second potato item: several, in name order, and no corrected search.
INSERT INTO public.items(name,packaging) VALUES ('Haryali Potato','Bag');
SELECT pg_temp.ss_none('staff','hari potatoes','all words known, with a name that has a word like each');
SELECT pg_temp.ss_several('staff','potatos','{Haryali Potato,Potatoes}','two close items');
SELECT pg_temp.ss_several('staff','hari potatos','{Haryali Potato,Potatoes}','two close items for the unknown word');
SELECT pg_temp.ss_assert((SELECT bool_and(pg_temp.ss_replaces(n)='potatos') FROM jsonb_array_elements(d->'names') n),
  'a tap removes only the corrected word: '||d::text)
FROM (SELECT pg_temp.ss_data('staff','hari potatos','correct') AS d) x;

-- "Hari" and "Gari" never find each other; "Hari" finds "Ari" once no name contains it.
SAVEPOINT letters;
UPDATE public.customers SET deleted_at=now() WHERE name='Hari Traders';
SELECT pg_temp.ss_several('staff','Hari','{Ari Vasrel,Haryali Potato}','Hari finds Ari, not Gari');
SELECT pg_temp.ss_suggest('staff','Hari','similar','{Ari Vasrel,Haryali Potato}','the dropdown: Hari finds Ari, not Gari');
ROLLBACK TO SAVEPOINT letters;
UPDATE public.customers SET deleted_at=now() WHERE name='Gari Motwen';
SELECT pg_temp.ss_one('staff','Gari','Ari Vasrel','Ari Vasrel','Gari finds Ari, not Hari');
ROLLBACK TO SAVEPOINT letters;
-- With 3 letters a typed h is never dropped: "Hon" offers no name starting with "on".
INSERT INTO public.customers(name, mobile, city, active) VALUES ('On Kelvara','9822529999','Deesa',true);
SELECT pg_temp.ss_assert(NOT 'On Kelvara'=ANY(pg_temp.ss_names(pg_temp.ss_data('staff','Hon',m))), 'Hon offers no On name, mode '||m)
FROM unnest(ARRAY['correct','suggest']) m;
ROLLBACK TO SAVEPOINT letters;
-- Over 120 characters or 8 words the lookup answers no name, in both modes (a signed-in caller must not buy unbounded work).
SELECT pg_temp.ss_none('staff','hari potatos'||repeat('.',120),'121 characters and more');
SELECT pg_temp.ss_none('staff',btrim(repeat('potatos ',9)),'9 words');
SELECT pg_temp.ss_suggest('staff','ramesh patel'||repeat('.',120),NULL,'{}','the dropdown, over 120 characters');
SELECT pg_temp.ss_suggest('staff',btrim(repeat('potatos ',9)),NULL,'{}','the dropdown, 9 words');
-- "Hari" is judged against the names the caller sees: this account has Ari and Gari, so for it no name contains "hari".
INSERT INTO public.users_customers_new(user_profile_id, customer_id, active)
 SELECT p.id, c.id, true FROM public.user_profiles p, public.customers c
 WHERE p.mobile='919822500004' AND c.name IN ('Ari Vasrel','Gari Motwen') AND c.deleted_at IS NULL;
SELECT pg_temp.ss_one('two','Hari','Ari Vasrel','Ari Vasrel','judged against the caller''s own names');
SELECT pg_temp.ss_assert(d#>>'{names,0,detail}' IS NULL, 'a customer with no city has no detail: '||d::text)
FROM (SELECT pg_temp.ss_data('two','Hari','correct') AS d) x;
SELECT pg_temp.ss_none('two','Laxmi Dorvane','another account''s customer');
SELECT pg_temp.ss_none('two','potatos','an item outside its GRNs');
ROLLBACK TO SAVEPOINT letters;

-- ---------------------------------------------------------------------------
-- 3. suggest mode
-- ---------------------------------------------------------------------------
SELECT pg_temp.ss_suggest('staff','hari trad','all_words','{Hari Traders}','every word in the name');
-- Names that begin with the typed text first, then by name.
SELECT pg_temp.ss_suggest('staff','har','all_words','{Hari Traders,Haryali Potato,Achar Mills}','begins with first');
-- Which of the two comes first is not asserted: neither begins with the whole text, one begins with the last word.
SELECT pg_temp.ss_assert(d->>'tier'='last_word' AND pg_temp.ss_sorted(d)='{Haryali Potato,Potatoes}'
  AND pg_temp.ss_tiers(d)='{last_word:pot,last_word:pot}', 'no name has both words: names with the last one, which a tap replaces: '||d::text)
FROM (SELECT pg_temp.ss_data('staff','hari pot','suggest') AS d) x;
SELECT pg_temp.ss_assert(pg_temp.ss_tiers(d)='{"all_words:hari trad"}' AND d#>>'{names,0,kind}'='customer',
  'all words: a tap removes all of them: '||d::text)
FROM (SELECT pg_temp.ss_data('staff','hari trad','suggest') AS d) x;
-- No name has all the words: the names close to the whole text; a tap removes all of it.
SELECT pg_temp.ss_suggest('staff','ramesh patel','similar','{Ramesh Patil}','close to the whole text');
SELECT pg_temp.ss_assert(pg_temp.ss_tiers(pg_temp.ss_data('staff','ramesh patel','suggest'))='{"similar:ramesh patel"}',
  'a name close to the whole text removes the whole text');
SELECT pg_temp.ss_suggest('staff','potatos','similar','{Haryali Potato,Potatoes}','close names');
-- Neither the whole text nor the last word gives a name: close names by word; a tap removes the misspelled one.
SELECT pg_temp.ss_suggest('staff','hari potatos','similar','{Haryali Potato,Potatoes}','close to the misspelled word');
SELECT pg_temp.ss_assert(pg_temp.ss_tiers(pg_temp.ss_data('staff','hari potatos','suggest'))='{similar:potatos,similar:potatos}',
  'close by word removes only that word');
SELECT pg_temp.ss_suggest('staff','quu','similar','{Qhu Vorlag}','close names from 3 letters');
SELECT pg_temp.ss_suggest('staff',t,NULL,'{}','nothing offered') FROM unnest(ARRAY['h','qu','hari 4','48213','G1234','Qwypt Nomatch']) t;
-- A name already in its filter is not offered.
SELECT pg_temp.ss_assert(pg_temp.ss_names(pg_temp.ss_data('staff','har','suggest',format(',5,ARRAY[%L]::uuid[]',
  (SELECT id FROM public.customers WHERE name='Hari Traders' AND deleted_at IS NULL))))='{Haryali Potato,Achar Mills}', 'an excluded customer is not offered');
SELECT pg_temp.ss_assert(pg_temp.ss_names(pg_temp.ss_data('staff','har','suggest',format(',5,NULL,ARRAY[%L]::uuid[]',
  (SELECT id FROM public.items WHERE name='Haryali Potato' AND active))))='{Hari Traders,Achar Mills}', 'an excluded item is not offered');
-- Close to the whole text comes before names with the last word, although "Amrit Patel" sorts first by name.
SAVEPOINT grouped;
INSERT INTO public.customers(name,mobile,active) VALUES ('Amrit Patel','9822540001',true),
 ('Nerol Bastin','9822540002',true),('Nerol Bastun','9822540003',true),('Abastani Alpha','9822540004',true),('Abastani Bravo','9822540005',true),
 ('Abastani Carto','9822540006',true),('Abastani Delta','9822540007',true),('Abastani Echo','9822540008',true);
SELECT pg_temp.ss_assert(d->>'tier'='similar' AND pg_temp.ss_names(d)='{Ramesh Patil,Amrit Patel}'
  AND pg_temp.ss_tiers(d)='{"similar:ramesh patel",last_word:patel}', 'whole-text close names, then last-word names: '||d::text)
FROM (SELECT pg_temp.ss_data('staff','ramesh patel','suggest') AS d) x;
SELECT pg_temp.ss_assert(d->>'tier'='similar'
  AND pg_temp.ss_names(d)='{Nerol Bastin,Nerol Bastun,Abastani Alpha,Abastani Bravo,Abastani Carto}'
  AND pg_temp.ss_tiers(d)='{"similar:nerol bastan","similar:nerol bastan",last_word:bastan,last_word:bastan,last_word:bastan}',
  'last-word names fill the places the close names leave, 5 in all: '||d::text)
FROM (SELECT pg_temp.ss_data('staff','nerol bastan','suggest') AS d) x;
ROLLBACK TO SAVEPOINT grouped;

-- An unknown mode.
SELECT pg_temp.ss_assert(answer->>'state'='22023', 'an unknown mode is 22023: '||answer::text)
FROM (SELECT pg_temp.ss_as(current_setting('ss.staff')::jsonb,$q$SELECT public.search_grn_names('hari','guess')$q$) AS answer) x;
-- The defaults: correct mode.
SELECT pg_temp.ss_assert(answer#>>'{data,outcome}'='one', 'the default mode is correct: '||answer::text)
FROM (SELECT pg_temp.ss_as(current_setting('ss.staff')::jsonb,$q$SELECT public.search_grn_names('jeera bolt')$q$) AS answer) x;

-- ---------------------------------------------------------------------------
-- 4. At most 5, and at least 2 of each kind
-- ---------------------------------------------------------------------------
INSERT INTO public.customers(name,mobile,active)
SELECT n, (9822530000 + i)::text, true FROM unnest(ARRAY['Quvex Alpha','Quvex Bravo','Quvex Carto','Quvex Delta','Quvex Echo','Quvex Gamma',
  'Ivelko Alpha Traders','Ivelko Bravo Traders','Ivelko Carto Traders','Ivelko Delta Traders','Ivelko Echo Traders','Ivelko Gamma Traders',
  'Pemdo Alpha','Pemdo Bravo','Pemdo Carto','Pemdo Delta','Pemdo Echo','Pemdo Gamma']) WITH ORDINALITY f(n,i);
INSERT INTO public.items(name,packaging) VALUES ('Yellow Quvex Mung','Bag'),('Yellow Quvex Tal','Bag'),('Yellow Quvex Val','Bag'),('Yellow Pemdo','Bag');
SELECT pg_temp.ss_suggest('staff','quvex','all_words','{Quvex Alpha,Quvex Bravo,Quvex Carto,Yellow Quvex Mung,Yellow Quvex Tal}','at least 2 of each kind');
SELECT pg_temp.ss_suggest('staff','pemdo','all_words','{Pemdo Alpha,Pemdo Bravo,Pemdo Carto,Pemdo Delta,Yellow Pemdo}','all there are of the smaller kind');
SELECT pg_temp.ss_several('staff','Ivelko Tradrs','{Ivelko Alpha Traders,Ivelko Bravo Traders,Ivelko Carto Traders,Ivelko Delta Traders,Ivelko Echo Traders}','five, closest first');
SELECT pg_temp.ss_assert(cardinality(pg_temp.ss_names(pg_temp.ss_data('staff','Ivelko Tradrs','correct',',50')))=5
  AND cardinality(pg_temp.ss_names(pg_temp.ss_data('staff','quvex','suggest',',50')))=5, 'a larger limit still gives 5');
SELECT pg_temp.ss_assert(pg_temp.ss_names(pg_temp.ss_data('staff','Ivelko Tradrs','correct',',2'))='{Ivelko Alpha Traders,Ivelko Bravo Traders}'
  AND cardinality(pg_temp.ss_names(pg_temp.ss_data('staff','quvex','suggest',',2')))=2, 'a smaller limit is kept');

-- ---------------------------------------------------------------------------
-- 5. p_kind (WH-671, topic search_names_by_kind)
-- ---------------------------------------------------------------------------
-- With 'customer' the 5 places are all customers' (without it, 2 go to items: section 4).
SELECT pg_temp.ss_assert(d->>'tier'='all_words'
  AND pg_temp.ss_names(d)='{Quvex Alpha,Quvex Bravo,Quvex Carto,Quvex Delta,Quvex Echo}', 'customers only fill the 5: '||d::text)
FROM (SELECT pg_temp.ss_data('staff','quvex','suggest',$k$,p_kind=>'customer'$k$) AS d) x;
SELECT pg_temp.ss_assert(pg_temp.ss_names(pg_temp.ss_data('staff','quvex','suggest',$k$,2,p_kind=>'customer'$k$))
  = '{Quvex Alpha,Quvex Bravo}', 'customers only, a smaller limit is kept');
-- A word that only an item holds is "in no name" when only customers are asked for, in both modes.
INSERT INTO public.items(name,packaging) VALUES ('Kestavol','Bag');
INSERT INTO public.customers(name,mobile,active) VALUES ('Kestavor','9822540101',true);
SELECT pg_temp.ss_none('staff','Kestavol','premise: the item holds the word');
SELECT pg_temp.ss_suggest('staff','Kestavol','all_words','{Kestavol}','premise: the item holds the word');
SELECT pg_temp.ss_assert(d->>'outcome'='one' AND pg_temp.ss_names(d)='{Kestavor}' AND d->>'corrected_search'='Kestavor',
  'customers only: an item''s word does not stop the correction: '||d::text)
FROM (SELECT pg_temp.ss_data('staff','Kestavol','correct',$k$,p_kind=>'customer'$k$) AS d) x;
SELECT pg_temp.ss_assert(d->>'tier'='similar' AND pg_temp.ss_names(d)='{Kestavor}',
  'customers only: an item does not hold the typed word in the dropdown: '||d::text)
FROM (SELECT pg_temp.ss_data('staff','Kestavol','suggest',$k$,p_kind=>'customer'$k$) AS d) x;
-- NULL is the same as left out.
SELECT pg_temp.ss_assert(pg_temp.ss_data('staff',t,m,',p_kind=>NULL') = pg_temp.ss_data('staff',t,m), format('p_kind NULL, %s "%s"',m,t))
FROM unnest(ARRAY['quvex','Kestavol','hari potatos','jeera bolt']) t, unnest(ARRAY['correct','suggest']) m;
ROLLBACK;
\echo 'Smart search: access by role, correction and dropdown answers, customers only, refusals and limits.'
