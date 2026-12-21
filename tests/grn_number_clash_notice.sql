-- WH-693, topic "grn_number_clash_notice" (spec grn-number-offline-clash-draft, acceptance 2 to 9 and 11 to 14, the server's part):
-- a queued new GRN whose number is used is refused and recorded as a clash notice when the app says it keeps drafts (save_grn
-- p_keeps_draft), is answered the same way again, never reaches the holding list (hold_items), is read by administrators and
-- supervisors only (get_grn_number_clashes), and staff phones receive the GRN numbering rule (sync 'settings' row 'numbering').
-- An app without the marker, and every other refusal, behave as before.
-- Fictional data; runs only in migrations.sh's disposable, network-disabled database. Everything rolls back at the end.
\set ON_ERROR_STOP on
BEGIN;
CREATE FUNCTION pg_temp.gc_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'grn number clash: %', label; END IF; END $$;
CREATE FUNCTION pg_temp.gc_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.gc_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.gc_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
    WHERE p.mobile = warehouse_security.normalize_phone(phone) ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
END $$;
-- The jsonb answer of a statement run as the signed-in caller, or {"raised": message, "state": sqlstate}.
CREATE FUNCTION pg_temp.gc_as(claims jsonb, statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  PERFORM set_config('request.jwt.claims', claims::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN answer := jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE); END;
  EXECUTE 'RESET ROLE';
  RETURN answer;
END $$;
-- A queued new GRN as the app that keeps drafts sends it: its own number, recorded time, request key and the marker. rec NULL is
-- the call of a connected phone (no recorded time, so not an offline send).
CREATE FUNCTION pg_temp.gc_save(claims jsonb, no text, cust uuid, key text, keeps boolean DEFAULT true, replaces text DEFAULT NULL,
    rec timestamptz DEFAULT now() - interval '5 minutes', device text DEFAULT 'Clash Phone', qty integer DEFAULT 10,
    issue boolean DEFAULT false, sender text DEFAULT 'Fixture Sender', day timestamptz DEFAULT '2026-04-01T12:00:00Z') RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE sup uuid; item uuid;
BEGIN
  SELECT id INTO sup FROM public.user_profiles WHERE mobile = '919888889302';
  SELECT id INTO item FROM public.items WHERE name = 'Clash Potatoes';
  RETURN pg_temp.gc_as(claims, format(
    'SELECT public.save_grn(p_gr_no=>%L, p_date=>%L::timestamptz, p_customer_id=>%L::uuid, p_customer_name=>%L, p_sender_name=>%L, '
    || 'p_supervisor_id=>%L::uuid, p_supervisor_name=>%L, p_pricing_mode=>%L, p_items=>%L::jsonb, p_idempotency_key=>%L, '
    || 'p_issue_number=>%L::boolean, p_recorded_at=>%L::timestamptz, p_keeps_draft=>%L::boolean, p_device_name=>%L, p_replaces_request_key=>%L)',
    no, day, cust, 'Typed Customer Name', sender, sup, 'Clash Supervisor', 'MONTHLY',
    jsonb_build_array(jsonb_build_object('item_id', item, 'item_name', 'Clash Potatoes', 'packaging', 'Bag', 'qty', qty, 'weight', 50)),
    key, issue, rec, keeps, device, replaces));
END $$;
-- What a refused send may have written.
CREATE FUNCTION pg_temp.gc_counts() RETURNS text LANGUAGE sql AS $$
  SELECT (SELECT count(*) FROM public.goodsreceived) || '/' || (SELECT count(*) FROM public.goodsreceived_trl) || '/'
    || (SELECT count(*) FROM public.grn_images) || '/' || (SELECT count(*) FROM public.stock_movements) || '/'
    || (SELECT count(*) FROM public.idempotency_keys) || '/' || (SELECT count(*) FROM public.held_items) $$;
CREATE FUNCTION pg_temp.gc_notices() RETURNS bigint LANGUAGE sql AS $$ SELECT count(*) FROM public.grn_number_clash_notices $$;
CREATE FUNCTION pg_temp.gc_list(claims jsonb, args text DEFAULT '') RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.gc_as(claims, 'SELECT public.get_grn_number_clashes(' || args || ')') $$;
-- One item of a hand-over to the holding list.
CREATE FUNCTION pg_temp.gc_item(key text, kind text, seq int) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('request_key', key, 'kind', kind, 'body', jsonb_build_object('note', 'frozen ' || key), 'seq', seq,
    'recorded_at', now() - interval '1 hour', 'what', jsonb_build_object('number', key),
    'refusal', jsonb_build_object('code', 'NUMBER_TAKEN', 'reason', 'GRN number already exists', 'data', '{}'::jsonb)) $$;
CREATE FUNCTION pg_temp.gc_hold(claims jsonb, items jsonb, recorder uuid DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.gc_as(claims, format('SELECT public.hold_items(%L::jsonb, %L::uuid)', items, recorder)) $$;
-- The 'numbering' row of the settings page a phone of this role loads.
CREATE FUNCTION pg_temp.gc_numbering(claims jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT x->'row' FROM jsonb_array_elements(pg_temp.gc_as(claims, 'SELECT public.get_sync_page(p_entity=>''settings'')')->'rows') x
   WHERE x->>'id' = 'numbering' $$;
CREATE FUNCTION pg_temp.gc_keys(j jsonb) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT string_agg(k, ',' ORDER BY k COLLATE "C") FROM jsonb_object_keys(j) k $$;

-- ===== people, customers, the item, the numbering =====
INSERT INTO warehouse_security.auth_config(key, value) VALUES
 ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-12345'), ('auth_mode', 'operator'), ('demo_auth_enabled', 'false')
 ON CONFLICT(key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
 msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST'
 WHERE id = (SELECT id FROM public.sms_config ORDER BY id DESC LIMIT 1);
SELECT warehouse_security.bootstrap_first_admin('9888889301', 'Clash Administrator') AS admin_user \gset
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
 (gen_random_uuid(), '919888889302', 'Clash Supervisor', 'supervisor', true, 'approved'),
 (gen_random_uuid(), '919888889303', 'Clash Staff', 'staff', true, 'approved'),
 (gen_random_uuid(), '919888889304', 'Clash Other Staff', 'staff', true, 'approved'),
 (gen_random_uuid(), '919888889305', 'Clash Customer Account', 'customer', true, 'approved');
SELECT pg_temp.gc_login('9888889301') AS admin_claims \gset
SELECT pg_temp.gc_login('9888889302') AS supervisor_claims \gset
SELECT pg_temp.gc_login('9888889303') AS staff_claims \gset
SELECT pg_temp.gc_login('9888889304') AS other_claims \gset
SELECT pg_temp.gc_login('9888889305') AS customer_claims \gset
SELECT id AS staff_profile, auth_user_id AS staff_auth FROM public.user_profiles WHERE mobile = '919888889303' \gset
SELECT id AS supervisor_profile FROM public.user_profiles WHERE mobile = '919888889302' \gset
INSERT INTO public.customers(name, mobile) VALUES ('Clash Customer A', '9888889311'), ('Clash Customer B', '9888889312');
SELECT id AS ca FROM public.customers WHERE name = 'Clash Customer A' \gset
SELECT id AS cb FROM public.customers WHERE name = 'Clash Customer B' \gset
INSERT INTO public.items(name, packaging) VALUES ('Clash Potatoes', 'Bag');
SELECT warehouse_security.apply_document_numbering('grn', '{"scheme":"letters","first_letter":"A","width":4,"per_letter":1000}', NULL) AS _ \gset
SELECT pg_temp.gc_assert(pg_temp.gc_notices() = 0, 'premise: no clash notice yet');

-- ===== S0. The surface: the table is closed to every app role, holds notice fields only, and save_grn has one signature =====
SELECT pg_temp.gc_assert((SELECT relrowsecurity FROM pg_class WHERE oid = 'public.grn_number_clash_notices'::regclass)
  AND NOT EXISTS (SELECT 1 FROM pg_policy WHERE polrelid = 'public.grn_number_clash_notices'::regclass),
  'S0: row level security is on and there is no policy');
SELECT pg_temp.gc_assert(NOT EXISTS (SELECT 1 FROM unnest(ARRAY['anon', 'authenticated', 'service_role']) r, unnest(ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE']) p
    WHERE has_table_privilege(r, 'public.grn_number_clash_notices', p))
  AND NOT EXISTS (SELECT 1 FROM unnest(ARRAY['anon', 'authenticated', 'service_role']) r, unnest(ARRAY['SELECT', 'INSERT', 'UPDATE']) p
    WHERE has_any_column_privilege(r, 'public.grn_number_clash_notices', p)),
  'S0: no app role holds any privilege on the notices table');
SELECT pg_temp.gc_assert(pg_temp.gc_as(:'admin_claims'::jsonb, 'SELECT to_jsonb(count(*)) FROM public.grn_number_clash_notices')->>'state' = '42501',
  'S0: an administrator cannot read the table directly');
-- A notice never holds the refused GRN's lines, photos or other values (spec step 12, acceptance 14): the columns are exactly these.
SELECT pg_temp.gc_assert((SELECT string_agg(attname, ',' ORDER BY attnum) FROM pg_attribute
    WHERE attrelid = 'public.grn_number_clash_notices'::regclass AND attnum > 0 AND NOT attisdropped)
  = 'id,request_key,request_digest,first_notice_id,refused_number,holder_grn_id,holder_grn_date,holder_customer_id,holder_customer_name,recorded_by,customer_id,customer_name,recorded_at,refused_at,device_name,saved_grn_id,saved_grn_number,saved_at',
  'S0: the notice holds its own fields only');
SELECT pg_temp.gc_assert((SELECT count(*) = 1 AND bool_and(pronargs = 23 AND pg_get_function_arguments(oid) LIKE
    '%p_recorded_at timestamp with time zone DEFAULT NULL::timestamp with time zone, p_keeps_draft boolean DEFAULT false, p_device_name text DEFAULT NULL::text, p_replaces_request_key text DEFAULT NULL::text')
    FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'save_grn'),
  'S0: one save_grn, the three new parameters trailing with their defaults');
SELECT pg_temp.gc_assert((SELECT NOT has_function_privilege('anon', oid, 'EXECUTE') AND has_function_privilege('authenticated', oid, 'EXECUTE')
    AND has_function_privilege('service_role', oid, 'EXECUTE') FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'save_grn'),
  'S0: save_grn is granted as before: signed-in and service callers, not anonymous');
SELECT pg_temp.gc_assert((SELECT prosecdef AND proconfig = ARRAY['search_path=pg_catalog, public, pg_temp']
    AND NOT has_function_privilege('anon', oid, 'EXECUTE') AND has_function_privilege('authenticated', oid, 'EXECUTE')
    AND has_function_privilege('service_role', oid, 'EXECUTE')
    FROM pg_proc WHERE oid = 'public.get_grn_number_clashes(integer, integer)'::regprocedure),
  'S0: get_grn_number_clashes is security definer with a fixed search_path, not for anonymous callers');
SELECT pg_temp.gc_assert(NOT EXISTS (SELECT 1 FROM unnest(ARRAY['anon', 'authenticated', 'service_role']) r
    WHERE has_function_privilege(r, 'warehouse_security.grn_clash_answer(uuid)', 'EXECUTE')),
  'S0: no app role may call grn_clash_answer itself');

-- ===== S1. The GRNs on the server: A0236 of customer A (another phone saved it) =====
SELECT pg_temp.gc_save(:'supervisor_claims'::jsonb, 'A0236', :'ca'::uuid, 'gc-holder', false, NULL, NULL) AS s1 \gset
SELECT pg_temp.gc_assert(:'s1'::jsonb->>'success' = 'true', 'S1 fixture: A0236 saved: ' || :'s1');
SELECT :'s1'::jsonb#>>'{data,grn_id}' AS holder_id \gset

-- ===== S2. An app without the marker (acceptance 13) =====
-- The previous argument list, every one of its 20 names, still resolves and saves (a released app and fas-sync call by name).
SELECT pg_temp.gc_as(:'staff_claims'::jsonb, format(
  'SELECT public.save_grn(p_gr_no=>''A0300'', p_date=>''2026-04-01T12:00:00Z'', p_customer_id=>%L::uuid, p_customer_name=>''Clash Customer B'', '
  || 'p_sender_id=>NULL, p_sender_name=>''Fixture Sender'', p_supervisor_id=>%L::uuid, p_supervisor_name=>''Clash Supervisor'', p_registration=>NULL, '
  || 'p_note=>NULL, p_leon=>false, p_pricing_mode=>''MONTHLY'', p_items=>%L::jsonb, '
  || 'p_images=>''[]''::jsonb, p_idempotency_key=>''gc-old-ok'', p_duration_mode=>''legacy'', p_rates=>NULL, p_warn_duplicate=>false, '
  || 'p_issue_number=>false, p_recorded_at=>now())', :'cb', :'supervisor_profile',
  (SELECT jsonb_build_array(jsonb_build_object('item_id', id, 'item_name', name, 'qty', 5, 'weight', 50))
     FROM public.items WHERE name = 'Clash Potatoes'))) AS s2ok \gset
SELECT pg_temp.gc_assert(:'s2ok'::jsonb->>'success' = 'true' AND :'s2ok'::jsonb#>>'{data,gr_no}' = 'A0300',
  'S2: the previous argument list still saves: ' || :'s2ok');
SELECT pg_temp.gc_counts() AS s2c \gset
-- A used number: the plain answer of before, for the marker left out, false, and on a connected save (not an offline send).
SELECT pg_temp.gc_save(:'staff_claims'::jsonb, 'A0236', :'cb'::uuid, 'gc-nomark', false) AS s2a \gset
SELECT pg_temp.gc_as(:'staff_claims'::jsonb, format(
  'SELECT public.save_grn(p_gr_no=>''A0236'', p_date=>''2026-04-01T12:00:00Z'', p_customer_id=>%L::uuid, p_customer_name=>''Clash Customer B'', '
  || 'p_sender_name=>''Fixture Sender'', p_supervisor_id=>%L::uuid, p_supervisor_name=>''Clash Supervisor'', p_idempotency_key=>''gc-oldlist'', '
  || 'p_recorded_at=>now())', :'cb', :'supervisor_profile')) AS s2b \gset
SELECT pg_temp.gc_save(:'staff_claims'::jsonb, 'A0236', :'cb'::uuid, 'gc-online', true, NULL, NULL) AS s2c_online \gset
SELECT pg_temp.gc_assert(a->>'success' = 'false' AND a->>'reason' = 'NUMBER_TAKEN' AND a->>'number' = 'A0236'
    AND NOT a ?| ARRAY['draft', 'notice_id', 'holder', 'refused_at'], 'S2: ' || label || ' gets the plain answer: ' || a)
  FROM (VALUES ('the marker false', :'s2a'::jsonb), ('the previous argument list', :'s2b'::jsonb),
               ('a connected save with the marker', :'s2c_online'::jsonb)) v(label, a);
SELECT pg_temp.gc_assert(pg_temp.gc_notices() = 0 AND pg_temp.gc_counts() = :'s2c', 'S2: no notice and nothing written without a queued send that keeps drafts');
-- A server-issued number is still issued, marker or not: it cannot clash, so no notice.
SELECT pg_temp.gc_save(:'staff_claims'::jsonb, '', :'cb'::uuid, 'gc-issue', true, NULL, now(), 'Clash Phone', 10, true) AS s2i \gset
SELECT pg_temp.gc_assert(:'s2i'::jsonb->>'success' = 'true' AND :'s2i'::jsonb#>>'{data,gr_no}' <> 'A0236' AND pg_temp.gc_notices() = 0,
  'S2: an untouched suggestion of an app that asks the server for the number is still numbered by the server: ' || :'s2i');

-- ===== S3. The queued A0236 is refused and recorded (acceptance 3, 4, 14) =====
SELECT pg_temp.gc_counts() AS s3c \gset
SELECT pg_temp.gc_save(:'staff_claims'::jsonb, 'A0236', :'cb'::uuid, 'gc-k1', true, NULL, now() - interval '5 minutes', '  Clash Phone  ') AS s3 \gset
SELECT id AS n1 FROM public.grn_number_clash_notices WHERE request_key = 'gc-k1' \gset
SELECT pg_temp.gc_assert(pg_temp.gc_notices() = 1 AND pg_temp.gc_counts() = :'s3c', 'S3: one notice, and no GRN, line, photo, movement or saved answer');
SELECT pg_temp.gc_assert(a->>'success' = 'false' AND a->>'reason' = 'NUMBER_TAKEN' AND a->>'error_code' = 'WH409' AND a->>'number' = 'A0236'
    AND a->'draft' = 'true'::jsonb AND a->>'notice_id' = :'n1' AND a->>'first_notice_id' = :'n1'
    AND (a->>'refused_at')::timestamptz = now() AND (a->>'first_refused_at')::timestamptz = now()
    AND a#>>'{holder,grn_id}' = :'holder_id' AND a#>>'{holder,gr_no}' = 'A0236'
    AND (a#>>'{holder,date}')::timestamptz = '2026-04-01T12:00:00Z' AND a#>>'{holder,customer_name}' = 'Clash Customer A'
    AND NOT (a ? 'idempotent'), 'S3: the answer names the notice and the GRN that holds the number: ' || a::text)
  FROM (SELECT :'s3'::jsonb AS a) x;
SELECT pg_temp.gc_assert((SELECT refused_number = 'A0236' AND holder_grn_id = :'holder_id'::uuid AND holder_customer_id = :'ca'::uuid
    AND holder_customer_name = 'Clash Customer A' AND recorded_by = :'staff_profile'::uuid AND customer_id = :'cb'::uuid
    AND customer_name = 'Clash Customer B' AND recorded_at = now() - interval '5 minutes' AND device_name = 'Clash Phone'
    AND first_notice_id IS NULL AND saved_at IS NULL AND saved_grn_id IS NULL
    AND request_digest ~ '^[0-9a-f]{64}$' FROM public.grn_number_clash_notices WHERE id = :'n1'::uuid),
  'S3: the notice holds the customer of the record (not the typed name), the recorder, the holder and the trimmed phone name');

-- ===== S4. The same request again (acceptance 7; the refused request stays refused) =====
-- The new parameters are not part of the request: a repeat without the marker or with another phone name is the same request.
SELECT pg_temp.gc_save(:'staff_claims'::jsonb, 'A0236', :'cb'::uuid, 'gc-k1', false, NULL, now(), 'Another Phone Name') AS s4 \gset
SELECT pg_temp.gc_assert(:'s4'::jsonb = :'s3'::jsonb || '{"idempotent": true}'::jsonb, 'S4: the repeat gets the first answer: ' || :'s4');
SELECT pg_temp.gc_save(:'staff_claims'::jsonb, 'A0236', :'cb'::uuid, 'gc-k1', true, NULL, now(), 'Clash Phone', 11) AS s4q \gset
SELECT pg_temp.gc_save(:'other_claims'::jsonb, 'A0236', :'cb'::uuid, 'gc-k1') AS s4o \gset
SELECT pg_temp.gc_assert(:'s4q'::jsonb->>'reason' = 'REQUEST_KEY_REUSED' AND :'s4o'::jsonb->>'reason' = 'REQUEST_KEY_REUSED',
  'S4: the key with other contents, or from another person, is refused as reused: ' || :'s4q' || :'s4o');
SELECT pg_temp.gc_assert(pg_temp.gc_notices() = 1 AND pg_temp.gc_counts() = :'s3c', 'S4: no second notice and nothing written');

-- ===== S5. The next queued GRN passes on its own (acceptance 3); a draft refused again is linked to the first notice (acceptance 8) =====
SELECT pg_temp.gc_save(:'staff_claims'::jsonb, 'A0237', :'cb'::uuid, 'gc-next') AS s5a \gset
SELECT pg_temp.gc_assert(:'s5a'::jsonb->>'success' = 'true' AND :'s5a'::jsonb#>>'{data,gr_no}' = 'A0237' AND pg_temp.gc_notices() = 1,
  'S5: A0237 is saved with its own number after A0236 was refused: ' || :'s5a');
UPDATE public.grn_number_clash_notices SET refused_at = now() - interval '3 days' WHERE id = :'n1'::uuid;
SELECT pg_temp.gc_save(:'staff_claims'::jsonb, 'A0237', :'cb'::uuid, 'gc-k2', true, 'gc-k1') AS s5b \gset
SELECT id AS n2 FROM public.grn_number_clash_notices WHERE request_key = 'gc-k2' \gset
SELECT pg_temp.gc_assert(:'s5b'::jsonb->>'notice_id' = :'n2' AND :'s5b'::jsonb->>'first_notice_id' = :'n1'
    AND (:'s5b'::jsonb->>'refused_at')::timestamptz = now() AND (:'s5b'::jsonb->>'first_refused_at')::timestamptz = now() - interval '3 days'
    AND (SELECT first_notice_id = :'n1'::uuid FROM public.grn_number_clash_notices WHERE id = :'n2'::uuid),
  'S5: the second refusal of the draft keeps the first refusal''s time: ' || :'s5b');
-- A third refusal that names the second request still links to the first, not to the second. A long phone name is cut to 100.
SELECT pg_temp.gc_save(:'staff_claims'::jsonb, 'A0236', :'cb'::uuid, 'gc-k3', true, 'gc-k2', now(), repeat('d', 150)) AS s5c \gset
SELECT id AS n3 FROM public.grn_number_clash_notices WHERE request_key = 'gc-k3' \gset
SELECT pg_temp.gc_assert(:'s5c'::jsonb->>'first_notice_id' = :'n1' AND (SELECT device_name = repeat('d', 100) FROM public.grn_number_clash_notices WHERE id = :'n3'::uuid),
  'S5: the third refusal links to the first notice and the phone name has at most 100 characters: ' || :'s5c');
-- Another person naming this person's key starts a draft of their own.
SELECT pg_temp.gc_save(:'supervisor_claims'::jsonb, 'A0236', :'ca'::uuid, 'gc-sup', true, 'gc-k1') AS s5d \gset
SELECT id AS nsup FROM public.grn_number_clash_notices WHERE request_key = 'gc-sup' \gset
SELECT pg_temp.gc_assert(:'s5d'::jsonb->>'first_notice_id' = :'nsup' AND pg_temp.gc_notices() = 4,
  'S5: another person''s request key links nothing: ' || :'s5d');

-- ===== S6. Administrators and supervisors read the notices; staff and customers do not (acceptance 5) =====
UPDATE public.grn_number_clash_notices SET refused_at = now() - interval '2 days' WHERE id = :'n2'::uuid;
UPDATE public.grn_number_clash_notices SET refused_at = now() - interval '1 day' WHERE id = :'n3'::uuid;
UPDATE public.grn_number_clash_notices SET refused_at = now() - interval '2 hours' WHERE id = :'nsup'::uuid;
SELECT pg_temp.gc_list(:'admin_claims'::jsonb) AS s6 \gset
SELECT pg_temp.gc_assert(:'s6'::jsonb->>'success' = 'true' AND (:'s6'::jsonb->>'total')::int = 2 AND jsonb_array_length(:'s6'::jsonb->'rows') = 2
    AND :'s6'::jsonb#>>'{rows,0,id}' = :'nsup' AND :'s6'::jsonb#>>'{rows,1,id}' = :'n1',
  'S6: one row per draft, the newest first refusal first: ' || :'s6');
SELECT pg_temp.gc_assert(pg_temp.gc_keys(r) = 'customer_id,customer_name,device_name,first_refused_at,holder,id,number,recorded_at,recorded_by,refused_at,saved'
    AND r->>'number' = 'A0236' AND (r->>'first_refused_at')::timestamptz = now() - interval '3 days'
    AND (r->>'refused_at')::timestamptz = now() - interval '1 day' AND r->>'device_name' = repeat('d', 100)
    AND r#>>'{holder,grn_id}' = :'holder_id' AND r#>>'{holder,gr_no}' = 'A0236' AND r#>>'{holder,customer_name}' = 'Clash Customer A'
    AND r#>>'{recorded_by,id}' = :'staff_profile' AND r#>>'{recorded_by,name}' = 'Clash Staff' AND r->>'customer_id' = :'cb'
    AND r->>'customer_name' = 'Clash Customer B' AND (r->>'recorded_at')::timestamptz = now() AND r->'saved' = 'null'::jsonb,
  'S6: the draft''s row carries the latest refusal and the first refusal''s date: ' || r::text)
  FROM (SELECT :'s6'::jsonb#>'{rows,1}' AS r) x;
SELECT pg_temp.gc_assert(pg_temp.gc_list(:'supervisor_claims'::jsonb) = :'s6'::jsonb, 'S6: a supervisor reads the same list');
SELECT pg_temp.gc_assert(a->>'state' = '42501' AND a->>'raised' = 'Staff access required', 'S6: ' || label || ' is refused: ' || a)
  FROM (VALUES ('staff', pg_temp.gc_list(:'staff_claims'::jsonb)), ('a customer account', pg_temp.gc_list(:'customer_claims'::jsonb))) v(label, a);
-- Pages and their limits.
SELECT pg_temp.gc_assert((p->>'total')::int = 2 AND jsonb_array_length(p->'rows') = 1 AND p#>>'{rows,0,id}' = :'n1', 'S6: offset 1, limit 1 is the second draft: ' || p::text)
  FROM (SELECT pg_temp.gc_list(:'admin_claims'::jsonb, '1, 1') AS p) x;
SELECT pg_temp.gc_assert(jsonb_array_length(p->'rows') = 1 AND p#>>'{rows,0,id}' = :'nsup', 'S6: a limit below 1 is 1 and an offset below 0 is 0: ' || p::text)
  FROM (SELECT pg_temp.gc_list(:'admin_claims'::jsonb, '0, -5') AS p) x;
SAVEPOINT bulk;
INSERT INTO public.grn_number_clash_notices(request_key, request_digest, refused_number, recorded_by)
  SELECT 'gc-bulk-' || n, 'bulk', 'Z' || n, :'staff_profile'::uuid FROM generate_series(1, 201) n;
SELECT pg_temp.gc_assert((p->>'total')::int = 203 AND jsonb_array_length(p->'rows') = 200, 'S6: a limit above 200 is 200 and total counts every draft')
  FROM (SELECT pg_temp.gc_list(:'admin_claims'::jsonb, '1000') AS p) x;
ROLLBACK TO SAVEPOINT bulk;
-- 14 days from the FIRST refusal, although the draft was refused again yesterday.
SAVEPOINT age;
UPDATE public.grn_number_clash_notices SET refused_at = now() - interval '14 days' WHERE id = :'n1'::uuid;
SELECT pg_temp.gc_assert((p->>'total')::int = 1 AND jsonb_array_length(p->'rows') = 1 AND p#>>'{rows,0,id}' = :'nsup',
    'S6: a draft first refused 14 days ago leaves the list: ' || p::text)
  FROM (SELECT pg_temp.gc_list(:'admin_claims'::jsonb) AS p) x;
UPDATE public.grn_number_clash_notices SET refused_at = now() - interval '14 days' + interval '1 second' WHERE id = :'n1'::uuid;
SELECT pg_temp.gc_assert((p->>'total')::int = 2 AND jsonb_array_length(p->'rows') = 2, 'S6: one second younger than 14 days is still listed: ' || p::text)
  FROM (SELECT pg_temp.gc_list(:'admin_claims'::jsonb) AS p) x;
ROLLBACK TO SAVEPOINT age;
SELECT pg_temp.gc_assert(pg_temp.gc_notices() = 4, 'S6: reading never deletes a notice');

-- ===== S7. The draft saved with another number (acceptance 6), from a connected phone =====
SELECT pg_temp.gc_save(:'staff_claims'::jsonb, 'A0240', :'cb'::uuid, 'gc-d1', false, 'gc-k3', NULL) AS s7 \gset
SELECT pg_temp.gc_assert(:'s7'::jsonb->>'success' = 'true' AND (SELECT count(*) = 1 FROM public.goodsreceived WHERE gr_no = 'A0240'),
  'S7: the draft becomes a GRN once: ' || :'s7');
SELECT :'s7'::jsonb#>>'{data,grn_id}' AS d1_id \gset
SELECT pg_temp.gc_assert((SELECT bool_and(saved_grn_id = :'d1_id'::uuid AND saved_grn_number = 'A0240' AND saved_at = now())
    FROM public.grn_number_clash_notices WHERE id IN (:'n1'::uuid, :'n3'::uuid))
  AND (SELECT saved_at IS NULL FROM public.grn_number_clash_notices WHERE id = :'nsup'::uuid),
  'S7: the named notice and the draft''s first notice record the saved GRN, another draft does not');
SELECT pg_temp.gc_assert(r#>>'{saved,grn_id}' = :'d1_id' AND r#>>'{saved,gr_no}' = 'A0240' AND (r#>>'{saved,at}')::timestamptz = now()
    AND r->>'number' = 'A0236', 'S7: the administrator''s row shows the number it was saved under: ' || r::text)
  FROM (SELECT pg_temp.gc_list(:'admin_claims'::jsonb)#>'{rows,1}' AS r) x;
-- A second save that names the same draft does not rewrite what it was saved as.
SELECT pg_temp.gc_save(:'staff_claims'::jsonb, 'A0241', :'cb'::uuid, 'gc-d1b', false, 'gc-k1', NULL) AS s7b \gset
SELECT pg_temp.gc_assert(:'s7b'::jsonb->>'success' = 'true'
  AND (SELECT saved_grn_number = 'A0240' FROM public.grn_number_clash_notices WHERE id = :'n1'::uuid),
  'S7: the first saved number stays: ' || :'s7b');
-- Naming another person's refused request marks nothing.
SELECT pg_temp.gc_save(:'staff_claims'::jsonb, 'A0242', :'cb'::uuid, 'gc-d2', false, 'gc-sup', NULL) AS s7c \gset
SELECT pg_temp.gc_assert(:'s7c'::jsonb->>'success' = 'true' AND (SELECT saved_at IS NULL FROM public.grn_number_clash_notices WHERE id = :'nsup'::uuid),
  'S7: another person''s notice is not marked: ' || :'s7c');
-- The recorder's own queued resend marks it.
SELECT pg_temp.gc_save(:'supervisor_claims'::jsonb, 'A0243', :'ca'::uuid, 'gc-d3', true, 'gc-sup') AS s7d \gset
SELECT pg_temp.gc_assert(:'s7d'::jsonb->>'success' = 'true' AND (SELECT saved_grn_number = 'A0243' FROM public.grn_number_clash_notices WHERE id = :'nsup'::uuid),
  'S7: a queued resend of a draft marks its notice: ' || :'s7d');

-- ===== S8. The other GRN is deleted: the old request stays refused, the same number is accepted from the draft (acceptance 6) =====
SELECT pg_temp.gc_as(:'admin_claims'::jsonb, format('SELECT public.delete_grn_safe(%L::uuid)', :'holder_id')) AS s8del \gset
SELECT pg_temp.gc_assert(:'s8del'::jsonb->>'success' = 'true' AND NOT EXISTS (SELECT 1 FROM public.goodsreceived WHERE gr_no = 'A0236'),
  'S8 fixture: A0236 is deleted: ' || :'s8del');
SELECT pg_temp.gc_counts() AS s8c \gset
SELECT pg_temp.gc_save(:'staff_claims'::jsonb, 'A0236', :'cb'::uuid, 'gc-k1') AS s8 \gset
SELECT pg_temp.gc_assert(a->>'success' = 'false' AND a->>'reason' = 'NUMBER_TAKEN' AND a->>'notice_id' = :'n1' AND a->'idempotent' = 'true'::jsonb
    AND a#>'{holder,grn_id}' = 'null'::jsonb AND a#>>'{holder,gr_no}' = 'A0236' AND a#>>'{holder,customer_name}' = 'Clash Customer A',
  'S8: the refused request is not saved by sending it again: ' || a::text)
  FROM (SELECT :'s8'::jsonb AS a) x;
SELECT pg_temp.gc_assert(pg_temp.gc_counts() = :'s8c' AND pg_temp.gc_notices() = 4, 'S8: and nothing is written');
SELECT pg_temp.gc_save(:'staff_claims'::jsonb, 'A0236', :'cb'::uuid, 'gc-d4', true, 'gc-k1') AS s8n \gset
SELECT pg_temp.gc_assert(:'s8n'::jsonb->>'success' = 'true' AND :'s8n'::jsonb#>>'{data,gr_no}' = 'A0236',
  'S8: the draft sent as a new request takes the freed number: ' || :'s8n');

-- ===== S9. Every other refusal is as before, marker or not (acceptance 12); customers cannot send =====
SELECT pg_temp.gc_counts() AS s9c \gset
SELECT pg_temp.gc_save(:'staff_claims'::jsonb, 'A0250', :'cb'::uuid, 'gc-nosender', true, NULL, now(), 'Clash Phone', 10, false, '') AS s9a \gset
SELECT pg_temp.gc_save(:'staff_claims'::jsonb, 'A0251', :'cb'::uuid, 'gc-future', true, NULL, now(), 'Clash Phone', 10, false, 'Fixture Sender',
  now() + interval '10 days') AS s9b \gset
SELECT pg_temp.gc_save(:'customer_claims'::jsonb, 'A0237', :'cb'::uuid, 'gc-cust') AS s9c_answer \gset
SELECT pg_temp.gc_assert(:'s9a'::jsonb->>'reason' = 'SENDER_REQUIRED' AND :'s9b'::jsonb->>'reason' = 'GRN_DATE_FUTURE'
  AND NOT :'s9a'::jsonb ? 'draft' AND NOT :'s9b'::jsonb ? 'draft', 'S9: other refusals are not drafts: ' || :'s9a' || :'s9b');
SELECT pg_temp.gc_assert(:'s9c_answer'::jsonb->>'success' IS DISTINCT FROM 'true' AND pg_temp.gc_notices() = 4 AND pg_temp.gc_counts() = :'s9c',
  'S9: a customer account sends nothing and leaves no notice: ' || :'s9c_answer');

-- ===== S10. The holding list never gets a second copy =====
SELECT count(*) AS held_before FROM public.held_items \gset
SELECT pg_temp.gc_hold(:'staff_claims'::jsonb, jsonb_build_array(pg_temp.gc_item('gc-k2', 'newGrn', 1), pg_temp.gc_item('gc-plain', 'newGrn', 2))) AS s10 \gset
SELECT pg_temp.gc_assert(:'s10'::jsonb->>'success' = 'true' AND :'s10'::jsonb#>'{held,0}' = '{"request_key":"gc-k2","reason":"CLASH_KEPT_AS_DRAFT"}'::jsonb
    AND :'s10'::jsonb#>>'{held,1,state}' = 'held',
  'S10: the clash is kept as a draft, the other item of the call is held: ' || :'s10');
SELECT pg_temp.gc_assert((SELECT count(*) FROM public.held_items) = :held_before + 1
  AND NOT EXISTS (SELECT 1 FROM public.held_items WHERE request_key = 'gc-k2'), 'S10: nothing is written for the clash');
SELECT pg_temp.gc_hold(:'other_claims'::jsonb, jsonb_build_array(pg_temp.gc_item('gc-k2', 'newGrn', 1))) AS s10o \gset
SELECT pg_temp.gc_assert(:'s10o'::jsonb#>>'{held,0,reason}' = 'REQUEST_KEY_REUSED', 'S10: another person''s notice key is a reused key: ' || :'s10o');
SELECT pg_temp.gc_hold(:'admin_claims'::jsonb, jsonb_build_array(pg_temp.gc_item('gc-k2', 'newGrn', 1)), :'staff_auth'::uuid) AS s10a \gset
SELECT pg_temp.gc_assert(:'s10a'::jsonb#>>'{held,0,reason}' = 'CLASH_KEPT_AS_DRAFT'
  AND NOT EXISTS (SELECT 1 FROM public.held_items WHERE request_key = 'gc-k2'),
  'S10: handed over by an administrator for its recorder, it is still the recorder''s draft: ' || :'s10a');
-- Only a new GRN is a draft: another kind with the same key is held as before.
SELECT pg_temp.gc_hold(:'staff_claims'::jsonb, jsonb_build_array(pg_temp.gc_item('gc-k3', 'lotChange', 3))) AS s10k \gset
SELECT pg_temp.gc_assert(:'s10k'::jsonb#>>'{held,0,state}' = 'held', 'S10: another kind of item is held: ' || :'s10k');

-- ===== S11. The other GRN's customer only for a caller who may open it =====
SELECT pg_temp.gc_save(:'staff_claims'::jsonb, 'A0300', :'cb'::uuid, 'gc-k5') AS s11 \gset
SELECT pg_temp.gc_assert(:'s11'::jsonb#>>'{holder,customer_name}' = 'Clash Customer B', 'S11 premise: an open customer is named: ' || :'s11');
UPDATE public.customers SET active = false WHERE id = :'cb'::uuid;
SELECT pg_temp.gc_save(:'staff_claims'::jsonb, 'A0300', :'cb'::uuid, 'gc-k5') AS s11b \gset
SELECT pg_temp.gc_assert(:'s11b'::jsonb->>'notice_id' = :'s11'::jsonb->>'notice_id' AND :'s11b'::jsonb#>'{holder,customer_name}' = 'null'::jsonb
    AND :'s11b'::jsonb#>>'{holder,gr_no}' = 'A0300',
  'S11: a customer the caller cannot open is not named, the number is: ' || :'s11b');
UPDATE public.customers SET active = true WHERE id = :'cb'::uuid;

-- ===== S12. The numbering rule on a phone: staff get the GRN rule and nothing more =====
SELECT warehouse_security.apply_document_numbering('dispatch', '{"scheme":"sequence","prefix":"I","width":4,"start":1}', NULL) AS _ \gset
SELECT pg_temp.gc_numbering(:'staff_claims'::jsonb) AS st, pg_temp.gc_numbering(:'admin_claims'::jsonb) AS ad,
       pg_temp.gc_numbering(:'supervisor_claims'::jsonb) AS su \gset
SELECT pg_temp.gc_assert(pg_temp.gc_keys(:'st'::jsonb->'grn') = 'check,first_letter,fy_reset,per_letter,prefix,scheme,server_issues,start,width'
    AND :'st'::jsonb->'grn' = (:'ad'::jsonb->'grn') - 'updated_at' - 'updated_by'
    AND :'st'::jsonb#>>'{grn,scheme}' = 'letters' AND :'st'::jsonb#>>'{grn,first_letter}' = 'A' AND :'st'::jsonb#>'{grn,width}' = '4'::jsonb
    AND :'st'::jsonb#>'{grn,per_letter}' = '1000'::jsonb AND :'st'::jsonb#>'{grn,server_issues}' = 'true'::jsonb,
  'S12: staff receive the GRN rule the suggestion reads, without who changed it: ' || :'st');
SELECT pg_temp.gc_assert(:'st'::jsonb->'dispatch' = '{"server_issues": true}'::jsonb AND pg_temp.gc_keys(:'st'::jsonb->'invoice') = 'server_issues'
    AND pg_temp.gc_keys(:'st'::jsonb) = 'dispatch,grn,invoice',
  'S12: of dispatch and invoice numbering staff receive only whether the server issues the number: ' || :'st');
SELECT pg_temp.gc_assert(a = :'ad'::jsonb AND a->'grn' ?& ARRAY['updated_at', 'updated_by', 'first_letter']
    AND a->'dispatch' ?& ARRAY['prefix', 'width', 'start', 'updated_at'], 'S12: administrators and supervisors receive every rule: ' || a::text)
  FROM (SELECT :'su'::jsonb AS a) x;
SELECT pg_temp.gc_assert(NOT EXISTS (SELECT 1 FROM warehouse_sync.settings_rows('customer') r WHERE r.id = 'numbering'),
  'S12: a customer account receives no numbering');
SELECT pg_temp.gc_assert(pg_temp.gc_as(:'staff_claims'::jsonb, 'SELECT public.get_document_numbering()')::text LIKE '%Staff access required%'
    AND pg_temp.gc_as(:'staff_claims'::jsonb, 'SELECT public.set_document_numbering(p_document_type=>''grn'', p_rule=>''{"scheme":"free"}''::jsonb)')::text
      ~ '(Staff access required|Administrator required)'
    AND (SELECT scheme = 'letters' FROM warehouse_security.document_numbering WHERE document_type = 'grn'),
  'S12: receiving the rule gives staff no right to read the rules screen or to set one');

ROLLBACK;
