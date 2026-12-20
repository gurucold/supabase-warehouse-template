-- WH-647, topic similar_customer_names: search_similar_customers, expected answers from the screen design (similar-customer-names, 2 and 3).
--   * only when search_customers answers no row; at least 3 letters or digits and one letter; at most 5, closest first;
--   * WH-652 (topic smart_search), 3- and 4-letter words: the first letter may be missing or extra (3 letters: only an h), never different;
--   * a missing, extra, wrong or swapped letter, sounds-alike spellings, joined or split words, words in any order;
--   * only the customers search_customers gives the caller; customer accounts, deactivated accounts and anon are refused;
--   * the utils.similar_name_* helpers are not callable by anon or authenticated.
-- Fictional data; runs only in migrations.sh's disposable, network-disabled database; rolls back.
\set ON_ERROR_STOP on
BEGIN;
CREATE FUNCTION pg_temp.sn_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok,false) THEN RAISE EXCEPTION 'similar customer names: %',label; END IF; END $$;
CREATE FUNCTION pg_temp.sn_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
 DECLARE c jsonb; l jsonb; claims jsonb;
 BEGIN
  c:=public.operator_prepare_otp(phone);
  PERFORM pg_temp.sn_assert(c->>'success'='true','challenge prepared for '||phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid,true,'mock-provider-only');
  l:=public.operator_verify_otp(phone,c#>>'{data,otp_code}');
  PERFORM pg_temp.sn_assert(l#>>'{data,action}'='login','login for '||phone);
  SELECT jsonb_build_object('role','authenticated','sub',p.auth_user_id,'session_id',r.id) INTO claims
   FROM public.user_profiles p JOIN warehouse_security.refresh_sessions r ON r.user_id=p.auth_user_id
   WHERE p.mobile=warehouse_security.normalize_phone(phone) ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
 END $$;
-- The statement's jsonb answer under these claims, or {"raised": message, "state": sqlstate}.
CREATE FUNCTION pg_temp.sn_as(claims jsonb, statement text, db_role text DEFAULT 'authenticated') RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  PERFORM set_config('request.jwt.claims',claims::text,true);
  EXECUTE format('SET LOCAL ROLE %I',db_role);
  BEGIN EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN answer := jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE); END;
  EXECUTE 'RESET ROLE';
  RETURN answer;
END $$;
-- The names of a successful answer, in its order.
CREATE FUNCTION pg_temp.sn_names(answer jsonb) RETURNS text[] LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.sn_assert(answer->>'success'='true' AND jsonb_typeof(answer->'data')='array','a successful answer with a list: '||answer::text);
  RETURN ARRAY(SELECT e.item->>'name' FROM jsonb_array_elements(answer->'data') WITH ORDINALITY e(item,n) ORDER BY e.n);
END $$;
-- As staff: the exact search finds nothing (so an empty answer below is the similar-names rule's own), and the similar names are these.
CREATE FUNCTION pg_temp.sn_expect(typed text, expected text[], label text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE staff jsonb := current_setting('sn.staff')::jsonb; got text[];
BEGIN
  PERFORM pg_temp.sn_assert(pg_temp.sn_names(pg_temp.sn_as(staff,format('SELECT public.search_customers(%L)',typed)))='{}',
    label||': the exact search for "'||typed||'" must find nothing');
  got := pg_temp.sn_names(pg_temp.sn_as(staff,format('SELECT public.search_similar_customers(%L)',typed)));
  PERFORM pg_temp.sn_assert(got=expected,label||': "'||typed||'" gave '||got::text||', expected '||expected::text);
END $$;
INSERT INTO warehouse_security.auth_config(key,value) VALUES
 ('jwt_secret','isolated-test-secret-not-for-any-deployment-12345'),('auth_mode','operator'),('demo_auth_enabled','false')
 ON CONFLICT(key) DO UPDATE SET value=excluded.value;
UPDATE public.sms_config SET provider='msg91',production_mode=true,msg91_auth_key='isolated-test-key',
 msg91_template_id='000000000000000000000001',msg91_pe_id='0000000000000000001',msg91_sender_id='SCTEST'
 WHERE id=(SELECT id FROM public.sms_config ORDER BY id DESC LIMIT 1);
SELECT warehouse_security.bootstrap_first_admin('9811300001','SimilarNames Administrator') AS admin_user \gset
INSERT INTO public.user_profiles(auth_user_id,mobile,name,role,active,enrollment_status) VALUES
 (gen_random_uuid(),'919811300002','SimilarNames Supervisor','supervisor',true,'approved'),
 (gen_random_uuid(),'919811300003','SimilarNames Staff','staff',true,'approved'),
 (gen_random_uuid(),'919811300004','SimilarNames Customer Account','customer',true,'approved'),
 (gen_random_uuid(),'919811300005','SimilarNames Former Staff','staff',true,'approved');
SELECT pg_temp.sn_login('9811300001') AS admin_claims \gset
SELECT pg_temp.sn_login('9811300002') AS supervisor_claims \gset
SELECT pg_temp.sn_login('9811300003') AS staff_claims \gset
SELECT pg_temp.sn_login('9811300004') AS customer_claims \gset
SELECT pg_temp.sn_login('9811300005') AS former_staff_claims \gset
UPDATE public.user_profiles SET active=false, enrollment_status='disabled' WHERE mobile='919811300005';
SELECT set_config('sn.staff',:'staff_claims',true) AS staff_setting \gset

INSERT INTO public.customers(name,mobile,active)
SELECT n, (9811310000 + i)::text, true FROM unnest(ARRAY[
  -- letters, with names that must not come up beside them
  'Bhavin Torvalia','Bhavin Ostwal','Torvalia Cement','Marutika','Devrapi','Kedmor',
  -- sounds the same, one name per rule
  'Lakshmi Dorvane','Laxmi Pevrol','Jorvik Sha','Shat Aqrel','Zed Sha Aqrel',
  'Zobat','Wenuk','Phumar','Deegan','Boomat','Shorem','Roxen','Kallum','Dhorak','Morvah',
  -- joined and split words, word order
  'Sarvodev Agro','Tilak Nagri','Dinkar Ovalset',
  -- short searches, numbers
  'Vuq Traders','Qhu Vorlag','Depot 48213',
  -- the first letter of 3 and 4 letters (WH-652)
  'Ari Vasrel','Gari Motwen','On Kelvara',
  -- the exact search has a row
  'Pravin Oltek','Pravin Oltec',
  -- Gujarati script
  'ઝવેરચંદ મોરબીવાલા',
  -- at most five
  'Aaron Ivelko Traders','Ivelko Alpha Traders','Ivelko Bravo Traders','Ivelko Carto Traders',
  'Ivelko Delta Traders','Ivelko Echo Traders','Ivelko Gamma Traders']) WITH ORDINALITY AS f(n,i);

-- 1. One letter missing, extra, wrong or a swapped pair; the decoys sharing one word never come up.
SELECT pg_temp.sn_expect('Bhavin Torvlia','{Bhavin Torvalia}','a missing letter');
SELECT pg_temp.sn_expect('Bhavin Torvanlia','{Bhavin Torvalia}','an extra letter');
SELECT pg_temp.sn_expect('Bhavin Torvelia','{Bhavin Torvalia}','a wrong letter');
SELECT pg_temp.sn_expect('Bhavin Torvaila','{Bhavin Torvalia}','a swapped pair');
SELECT pg_temp.sn_expect('BHAVIN. TORVLIA','{Bhavin Torvalia}','capitals and punctuation do not count');
-- How many differences: 1 up to 6 letters, 2 from 7.
SELECT pg_temp.sn_expect('Kidmor','{Kedmor}','one difference in 6 letters');
SELECT pg_temp.sn_expect('Kidmur','{}','two differences in 6 letters are too many');
SELECT pg_temp.sn_expect('Divrapo','{Devrapi}','two differences in 7 letters');
SELECT pg_temp.sn_expect('Marotiko','{Marutika}','two differences in 8 letters');
SELECT pg_temp.sn_expect('Morotiko','{}','three differences are too many');
SELECT pg_temp.sn_expect('Qwypt Nomatch','{}','a nonsense search');
-- WH-652 (migration 283): over 120 characters or 8 words no similar name is looked for; at 120 it still is.
SELECT pg_temp.sn_expect('Bhavn Torv'||repeat('.',110),'{Bhavin Torvalia}','exactly 120 characters');
SELECT pg_temp.sn_expect('Bhavn Torv'||repeat('.',111),'{}','121 characters');
SELECT pg_temp.sn_assert(NOT utils.similar_name_over_limit(btrim(repeat('potatos ',8))) AND utils.similar_name_over_limit(btrim(repeat('potatos ',9)))
  AND utils.similar_name_over_limit('a.b.c.d.e.f.g.h.i'), 'the limit is 8 words, as typed or as compared');
-- The last word may be the beginning of a longer one; an earlier word may not.
SELECT pg_temp.sn_expect('Bhavn Torv','{Bhavin Torvalia}','the last word still being typed');
SELECT pg_temp.sn_expect('Torv Bhavn','{}','only the last word may be a beginning');

-- 2. Sounds the same: no difference. In the one-word rows there is also one wrong letter, so the name is found only if the sound rule costs nothing.
SELECT pg_temp.sn_expect('Laxmi Dorvane','{Lakshmi Dorvane}','Laxmi finds Lakshmi');
SELECT pg_temp.sn_expect('Lakshmi Pevrol','{Laxmi Pevrol}','Lakshmi finds Laxmi');
SELECT pg_temp.sn_expect('Jorvik Shah','{Jorvik Sha}','Shah finds Sha');
SELECT pg_temp.sn_expect('Shah Aqrel','{Zed Sha Aqrel,Shat Aqrel}','Sha is no difference from Shah: ahead of a one-letter miss');
SELECT pg_temp.sn_expect('Jobet','{Zobat}','z = j');
SELECT pg_temp.sn_expect('Venok','{Wenuk}','w = v');
SELECT pg_temp.sn_expect('Fumer','{Phumar}','ph = f');
SELECT pg_temp.sn_expect('Digon','{Deegan}','ee = i');
SELECT pg_temp.sn_expect('Bumet','{Boomat}','oo = u');
SELECT pg_temp.sn_expect('Sorim','{Shorem}','sh = s');
SELECT pg_temp.sn_expect('Roksan','{Roxen}','x = ks');
SELECT pg_temp.sn_expect('Kalom','{Kallum}','a double letter = a single one');
SELECT pg_temp.sn_expect('Dorek','{Dhorak}','an h after a consonant is ignored');
SELECT pg_temp.sn_expect('Murva','{Morvah}','an h at the end of a word is ignored');
SELECT pg_temp.sn_expect('ઝવરચંદ મોરબીવાલા','{ઝવેરચંદ મોરબીવાલા}','Gujarati script, the letter rule');

-- 3. Joined or split words, and words in another order.
SELECT pg_temp.sn_expect('Sarvo Dav','{Sarvodev Agro}','two typed words are one word of the name');
SELECT pg_temp.sn_expect('Tilaknagri','{Tilak Nagri}','one typed word is two words of the name');
SELECT pg_temp.sn_expect('Ovalsat Dinkar','{Dinkar Ovalset}','words in another order');

-- 4. At least 3 letters or digits, and at least one letter.
SELECT pg_temp.sn_expect('Quu','{Qhu Vorlag}','3 letters');
SELECT pg_temp.sn_expect('Qu','{}','2 letters, although they sound like a name');
SELECT pg_temp.sn_expect(' Q-u. ','{}','spaces and punctuation are not counted');
SELECT pg_temp.sn_expect('Vuc','{Vuq Traders}','3 letters, one wrong, same first letter');
SELECT pg_temp.sn_expect('Guq','{}','with 3 letters the first letter must be the same');
SELECT pg_temp.sn_expect('Borv','{}','with 4 letters the first letter must be the same');
-- WH-652: a first letter may be missing or extra (with 3 letters only an h), never a different one.
SELECT pg_temp.sn_expect('Hari','{Ari Vasrel}','4 letters, an extra first letter: Ari, not Gari');
SELECT pg_temp.sn_expect('Hon','{}','3 letters: a typed h is never dropped');
SELECT pg_temp.sn_expect('Bon','{}','3 letters, an extra first letter that is not h');
-- The rule on its own (the exact search would find most of these): differences, or NULL when not similar.
SELECT pg_temp.sn_assert(utils.similar_name_differences(typed,name) IS NOT DISTINCT FROM expected,
  format('first letter: "%s" against "%s" gave %s, expected %s',typed,name,utils.similar_name_differences(typed,name),expected))
FROM (VALUES ('Hari','Ari Vasrel',1), ('Olan','Nolan Mart',1), ('Nola','Ola Mart',1),
  ('Hari','Gari Motwen',NULL), ('Gari','Hari Traders',NULL), ('Olan','Molar Mart',NULL),
  -- the last word may still be a beginning, an earlier one may not
  ('Hari','Ariston Depot',1), ('Hari Depot','Ariston Depot',NULL),
  ('Umi','Humi Stores',1), ('Hon','On Kelvara',NULL), ('Umi','Bumi Stores',NULL), ('Bon','On Kelvara',NULL),
  -- from 5 letters the first letter is an ordinary letter
  ('Pedmor','Kedmor',1)) v(typed,name,expected);
-- The customer pickers keep their digit behaviour.
SELECT pg_temp.sn_expect('Depat 48213','{Depot 48213}','a search with a letter and digits');
SELECT pg_temp.sn_expect('48214','{}','digits only never get similar names, even close to a name');
SELECT pg_temp.sn_expect('+91 (98113) 19002','{}','a mobile number with a wrong digit');
SELECT pg_temp.sn_expect('#+-()','{}','no letter and no digit');

-- 5. search_customers has a row: no similar names, although another name is close.
SELECT pg_temp.sn_assert(pg_temp.sn_names(pg_temp.sn_as(:'staff_claims'::jsonb,$q$SELECT public.search_customers('Pravin Oltek')$q$))='{Pravin Oltek}','premise: one exact row');
SELECT pg_temp.sn_assert(pg_temp.sn_names(pg_temp.sn_as(:'staff_claims'::jsonb,$q$SELECT public.search_similar_customers('Pravin Oltek')$q$))='{}','an exact match gives no similar names');

-- 6. At most 5: here the differences are equal, so the names beginning with the first typed word come first, then by name.
SELECT pg_temp.sn_expect('Ivelko Tradrs','{Ivelko Alpha Traders,Ivelko Bravo Traders,Ivelko Carto Traders,Ivelko Delta Traders,Ivelko Echo Traders}','five, closest first');
SELECT pg_temp.sn_assert(cardinality(pg_temp.sn_names(pg_temp.sn_as(:'staff_claims'::jsonb,$q$SELECT public.search_similar_customers('Ivelko Tradrs',50)$q$)))=5,'a larger limit still gives 5');
SELECT pg_temp.sn_assert(pg_temp.sn_names(pg_temp.sn_as(:'staff_claims'::jsonb,$q$SELECT public.search_similar_customers('Ivelko Tradrs',2)$q$))='{Ivelko Alpha Traders,Ivelko Bravo Traders}','a smaller limit is kept');

-- 7. Visibility and roles: what search_customers gives the same caller, with and without deactivated customers.
INSERT INTO public.customers(name,mobile,active,deleted_at) VALUES
 ('Olvari Blue','9811320001',true,NULL), ('Olvari Dormant','9811320002',false,NULL),
 ('Olvari Gone','9811320003',true,now()), ('Olvari Past','9811320004',false,now()), ('Olvari Red','9811320005',true,NULL);
SELECT id AS red FROM public.customers WHERE name='Olvari Red' \gset
SELECT pg_temp.sn_as(:'admin_claims'::jsonb,format('SELECT to_jsonb(public.assign_customer_to_user(%L,%L::uuid,%L))','919811300004',:'red','fixture')) AS assigned \gset
SELECT pg_temp.sn_assert(:'assigned'='true','customer account assigned to Olvari Red: '||:'assigned');
CREATE TEMP TABLE sn_callers(who text, claims jsonb);
INSERT INTO sn_callers VALUES ('administrator',:'admin_claims'),('supervisor',:'supervisor_claims'),('staff',:'staff_claims');
DO $$
DECLARE caller record; similar_answer jsonb; exact_answer jsonb; flag text; expected text[];
BEGIN
  FOR caller IN SELECT * FROM sn_callers LOOP
    FOREACH flag IN ARRAY ARRAY['','false','true'] LOOP
      expected := CASE WHEN flag='true' THEN ARRAY['Olvari Blue','Olvari Dormant','Olvari Red'] ELSE ARRAY['Olvari Blue','Olvari Red'] END;
      similar_answer := pg_temp.sn_as(caller.claims, CASE WHEN flag='' THEN $q$SELECT public.search_similar_customers('Olvqri')$q$
        ELSE format($q$SELECT public.search_similar_customers('Olvqri',p_include_inactive=>%s)$q$,flag) END);
      exact_answer := pg_temp.sn_as(caller.claims, CASE WHEN flag='' THEN $q$SELECT public.search_customers('Olvari')$q$
        ELSE format($q$SELECT public.search_customers('Olvari',p_include_inactive=>%s)$q$,flag) END);
      PERFORM pg_temp.sn_assert(pg_temp.sn_names(similar_answer)=expected,
        format('%s, include inactive "%s": %s',caller.who,flag,similar_answer));
      -- The same rows, field for field, as the exact search gives this caller.
      PERFORM pg_temp.sn_assert(similar_answer->'data'=exact_answer->'data',
        format('%s, include inactive "%s": the rows of search_customers: %s / %s',caller.who,flag,similar_answer,exact_answer));
    END LOOP;
  END LOOP;
END $$;
-- A deactivated customer matching exactly is an exact match only when deactivated customers are asked for.
INSERT INTO public.customers(name,mobile,active) VALUES ('Quorin Vastel','9811320011',false), ('Quorin Vostel','9811320012',true);
SELECT pg_temp.sn_expect('Quorin Vastel','{Quorin Vostel}','the exact name is deactivated and not asked for');
SELECT pg_temp.sn_assert(pg_temp.sn_names(pg_temp.sn_as(:'staff_claims'::jsonb,$q$SELECT public.search_similar_customers('Quorin Vastel',p_include_inactive=>true)$q$))='{}','an exact deactivated match gives no similar names when asked for');

-- A customer account (even for its own customer), a deactivated account and anon get nothing, as from search_customers.
CREATE TEMP TABLE sn_refused(who text, claims jsonb, db_role text);
INSERT INTO sn_refused VALUES ('customer account',:'customer_claims','authenticated'),
 ('deactivated staff account',:'former_staff_claims','authenticated'),('anon','{"role":"anon"}','anon');
DO $$
DECLARE caller record; statement text; answer jsonb;
BEGIN
  FOR caller IN SELECT * FROM sn_refused LOOP
    FOREACH statement IN ARRAY ARRAY[$q$SELECT public.search_similar_customers('Olvqri')$q$,
        $q$SELECT public.search_similar_customers('Olvqri',p_include_inactive=>true)$q$,
        $q$SELECT public.search_customers('Olvari')$q$] LOOP
      answer := pg_temp.sn_as(caller.claims,statement,caller.db_role);
      PERFORM pg_temp.sn_assert(answer->>'state'='42501' AND answer::text NOT LIKE '%Olvari%',
        format('%s is refused: %s gave %s',caller.who,statement,answer));
    END LOOP;
  END LOOP;
END $$;

-- WH-652 (migration 284): a refused caller or a text over the limits has nothing worked out from it. Counted, not read from the
-- source: how often each utils.similar_name_* function that reads the text or the names ran during one call, in this order:
-- form, query, match, tokens, hits. utils.similar_name_over_limit itself may read the form of a text within 120 characters and
-- 8 typed words, once. A function that raises is not counted; the helpers that ran before it are.
SET LOCAL track_functions = 'all';
CREATE FUNCTION pg_temp.sn_helper_calls() RETURNS bigint[] LANGUAGE sql AS $$
  SELECT ARRAY(SELECT COALESCE(s.calls,0)::bigint
    FROM unnest(ARRAY['utils.similar_name_form(text)','utils.similar_name_query(text)','utils.similar_name_match(text[],text)',
      'utils.similar_name_tokens(text)','utils.similar_name_hits(text[],text[],boolean[])']) WITH ORDINALITY f(sig,n)
    LEFT JOIN pg_stat_xact_user_functions s ON s.funcid = f.sig::regprocedure
    ORDER BY f.n) $$;
CREATE FUNCTION pg_temp.sn_work(claims jsonb, statement text, OUT answer jsonb, OUT ran bigint[]) LANGUAGE plpgsql AS $$
DECLARE before bigint[] := pg_temp.sn_helper_calls();
BEGIN
  answer := pg_temp.sn_as(claims,statement);
  ran := ARRAY(SELECT a.calls - before[a.n] FROM unnest(pg_temp.sn_helper_calls()) WITH ORDINALITY a(calls,n) ORDER BY a.n);
END $$;
-- The counting sees the helpers: an allowed short text does reach them.
SELECT pg_temp.sn_assert(w.ran[1]>0 AND w.ran[2]>0 AND w.ran[3]>0, 'premise: search_similar_customers reaches form, query and match: '||w.ran::text)
FROM pg_temp.sn_work(:'staff_claims'::jsonb,$q$SELECT public.search_similar_customers('Bhavn Torv')$q$) w;
SELECT pg_temp.sn_assert(w.ran[1]>0 AND w.ran[4]>0 AND w.ran[5]>0, 'premise: search_grn_names reaches form, tokens and hits: '||w.ran::text)
FROM pg_temp.sn_work(:'staff_claims'::jsonb,$q$SELECT public.search_grn_names('Bhavn Torv')$q$) w;
DO $$
DECLARE
  staff jsonb := current_setting('sn.staff')::jsonb;
  t record; statement text; w record;
BEGIN
  -- A refused caller, whatever the length of the text: refused, and no helper has run.
  FOR t IN SELECT * FROM sn_refused r, unnest(ARRAY['Bhavn Torv', repeat('potatos ',5000)]) x(typed) WHERE r.db_role='authenticated' LOOP
    FOREACH statement IN ARRAY ARRAY['SELECT public.search_similar_customers(%L)',
        'SELECT public.search_grn_names(%L)', 'SELECT public.search_grn_names(%L,''suggest'')'] LOOP
      -- A customer account may use search_grn_names, for its own names.
      CONTINUE WHEN t.who='customer account' AND statement LIKE '%search_grn_names%';
      w := pg_temp.sn_work(t.claims,format(statement,t.typed));
      PERFORM pg_temp.sn_assert(w.answer->>'state'='42501' AND w.ran='{0,0,0,0,0}',
        format('%s, %s characters, %s: refused before any work: %s ran %s',t.who,length(t.typed),left(statement,40),w.answer,w.ran));
    END LOOP;
  END LOOP;
  -- An allowed caller, a text over a limit: no name, and only the limit check has looked at the text.
  FOR t IN SELECT * FROM (VALUES
      ('121 characters', 'Bhavn Torv'||repeat('.',111), '{0,0,0,0,0}'::bigint[]),
      ('a very long text', repeat('potatos ',5000), '{0,0,0,0,0}'),
      ('9 typed words', btrim(repeat('potatos ',9)), '{0,0,0,0,0}'),
      ('9 compared words', 'a.b.c.d.e.f.g.h.i', '{1,0,0,0,0}')) v(label,typed,may_run) LOOP
    FOREACH statement IN ARRAY ARRAY['SELECT public.search_similar_customers(%L)',
        'SELECT public.search_grn_names(%L)', 'SELECT public.search_grn_names(%L,''suggest'')'] LOOP
      w := pg_temp.sn_work(staff,format(statement,t.typed));
      PERFORM pg_temp.sn_assert(w.answer->>'success'='true' AND w.ran=t.may_run,
        format('%s, %s: nothing is prepared: %s ran %s, expected %s',t.label,statement,w.answer,w.ran,t.may_run));
    END LOOP;
  END LOOP;
END $$;

-- 8. Grants: the read is for signed-in accounts; the helpers are for no app role.
SELECT pg_temp.sn_assert(has_function_privilege('authenticated','public.search_similar_customers(text,integer,boolean)','EXECUTE')
 AND NOT has_function_privilege('anon','public.search_similar_customers(text,integer,boolean)','EXECUTE'),'search_similar_customers: authenticated, not anon');
SELECT pg_temp.sn_assert((SELECT count(*)>0 AND NOT bool_or(has_function_privilege('anon',p.oid,'EXECUTE') OR has_function_privilege('authenticated',p.oid,'EXECUTE'))
 FROM pg_proc p WHERE p.pronamespace='utils'::regnamespace AND p.proname LIKE 'similar\_name\_%'),'no similar_name helper is callable by anon or authenticated');
ROLLBACK;
\echo 'Similar customer names: typing slips and sounds-alike found; numbers, exact matches and unrelated names not; at most 5; search_customers access.'
