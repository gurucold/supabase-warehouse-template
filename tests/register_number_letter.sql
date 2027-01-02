-- WH-809, migration "register_number_letter" (spec product register-number-letter.md, criteria 1 to 6, the server side of 8 and 12):
-- a facility whose paper GRN register prints one letter more than the app's number (AA283 on the paper, A0283 in the app) stores that
-- letter once in the GRN rule (paper_letter); register_photo_check then answers `fill`, the app's own number for what was read.
--   0. Rights: warehouse_security.grn_number_from_paper is closed to PUBLIC, anon, authenticated and service_role; register_photo_check keeps
--      its one signature and grants.
--   1. No letter: register_photo_check answers exactly as before (no `fill`), for all four schemes; so does a letter with another scheme.
--   2. The table of the spec with letter A, 4 digits, 1000 per letter, and again with letter X, 5 digits, 200 per letter.
--   3. The current letter and "full" agree with the number offered next, also for books that run W, X, Y, Z, A.
--   5. number_used of `fill` is about the number filled in, deleted GRNs included; the old number_used stays about the number sent.
--   6. The setting: administrators only; one capital letter, null or ''; 22023 for anything else and for another scheme or document type;
--      a change of the letter alone is saved, in the history and in the phones' feed; left out it stays, also across a change of scheme.
-- Fictional data. Runs only in migrations.sh's disposable database. Rolled back.
\set ON_ERROR_STOP on
BEGIN;
CREATE FUNCTION pg_temp.nl_assert(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT COALESCE(ok, false) THEN RAISE EXCEPTION 'register number letter: %', label; END IF; END $$;
CREATE FUNCTION pg_temp.nl_login(phone text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; l jsonb; claims jsonb;
BEGIN
  c := public.operator_prepare_otp(phone);
  PERFORM pg_temp.nl_assert(c->>'success' = 'true', 'challenge prepared for ' || phone);
  PERFORM public.operator_finish_otp((c#>>'{data,request_id}')::uuid, true, 'mock-provider-only');
  l := public.operator_verify_otp(phone, c#>>'{data,otp_code}');
  PERFORM pg_temp.nl_assert(l#>>'{data,action}' = 'login', 'login for ' || phone);
  SELECT jsonb_build_object('role', 'authenticated', 'sub', p.auth_user_id, 'session_id', r.id) INTO claims
    FROM public.user_profiles p JOIN warehouse_security.refresh_sessions r ON r.user_id = p.auth_user_id
   WHERE p.mobile = warehouse_security.normalize_phone(phone) ORDER BY r.created_at DESC LIMIT 1;
  RETURN claims;
END $$;
-- The jsonb answer of a statement run as the signed-in caller, or {"raised": message, "state": sqlstate}.
CREATE FUNCTION pg_temp.nl_as(claims jsonb, statement text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
  PERFORM set_config('request.jwt.claims', claims::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN EXECUTE statement INTO answer;
  EXCEPTION WHEN OTHERS THEN answer := jsonb_build_object('raised', SQLERRM, 'state', SQLSTATE); END;
  EXECUTE 'RESET ROLE';
  RETURN answer;
END $$;
CREATE TEMP TABLE nl_people(name text PRIMARY KEY, value text);
CREATE FUNCTION pg_temp.nl_claims(who text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT value::jsonb FROM pg_temp.nl_people WHERE name = who $$;
-- set_document_numbering as `who`.
CREATE FUNCTION pg_temp.nl_set(who text, doc text, rule jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.nl_as(pg_temp.nl_claims(who), format('SELECT public.set_document_numbering(%L, %L::jsonb)', doc, rule)) $$;
-- What register_photo_check answers a staff member for a number read.
CREATE FUNCTION pg_temp.nl_check(p_read text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.nl_as(pg_temp.nl_claims('staff'), format('SELECT public.register_photo_check(%L)', p_read))->'data' $$;
-- One row of the spec's table: what is filled in for what was read, and whether it is marked.
CREATE FUNCTION pg_temp.nl_case(p_read text, p_number text, p_mark boolean) RETURNS void LANGUAGE plpgsql AS $$
DECLARE d jsonb := pg_temp.nl_check(p_read);
BEGIN
  -- number_used is about the number filled in (spec 5): true exactly when a GRN with that number exists.
  PERFORM pg_temp.nl_assert(d->'fill' = jsonb_build_object('number', p_number, 'mark', p_mark,
      'number_used', EXISTS (SELECT 1 FROM public.goodsreceived g WHERE g.gr_no = p_number)),
    format('%s gives %s%s: %s', p_read, p_number, CASE WHEN p_mark THEN ' with a mark' ELSE ' without a mark' END, COALESCE(d::text, 'NULL')));
END $$;
CREATE FUNCTION pg_temp.nl_grn(no text, deleted boolean DEFAULT false) RETURNS void LANGUAGE sql AS $$
  INSERT INTO public.goodsreceived(gr_no, date, customer_id, customer_name, deleted_at)
  SELECT no, current_date, c.id, c.name, CASE WHEN deleted THEN now() END FROM public.customers c WHERE c.mobile = '9000080910' $$;
CREATE FUNCTION pg_temp.nl_rule() RETURNS jsonb LANGUAGE sql AS $$
  SELECT warehouse_security.document_rule_json(n) FROM warehouse_security.document_numbering n WHERE n.document_type = 'grn' $$;
CREATE FUNCTION pg_temp.nl_history() RETURNS bigint LANGUAGE sql AS $$
  SELECT count(*) FROM warehouse_security.document_numbering_history WHERE document_type = 'grn' $$;
-- Sets the GRN rule as the operator's setup does (no caller), so the cases below can change it freely.
CREATE FUNCTION pg_temp.nl_rule_is(rule jsonb) RETURNS void LANGUAGE sql AS $$
  SELECT warehouse_security.apply_document_numbering('grn', rule, NULL) $$;

-- ===== fixtures =====
INSERT INTO warehouse_security.auth_config(key, value) VALUES
  ('jwt_secret', 'isolated-test-secret-not-for-any-deployment-80901'), ('auth_mode', 'operator'), ('demo_auth_enabled', 'false')
  ON CONFLICT (key) DO UPDATE SET value = excluded.value;
UPDATE public.sms_config SET provider = 'msg91', production_mode = true, msg91_auth_key = 'isolated-test-key',
  msg91_template_id = '000000000000000000000001', msg91_pe_id = '0000000000000000001', msg91_sender_id = 'CITEST'
  WHERE id = (SELECT id FROM public.sms_config ORDER BY id DESC LIMIT 1);
INSERT INTO public.user_profiles(id, auth_user_id, name, display_name, mobile, role, active, enrollment_status) VALUES
  ('80900000-0000-4000-8000-000000000001', '80900000-0000-4000-9000-000000000001', 'Letter Admin', 'Letter Admin', '919000080901', 'admin', true, 'approved'),
  ('80900000-0000-4000-8000-000000000002', '80900000-0000-4000-9000-000000000002', 'Letter Supervisor', 'Letter Supervisor', '919000080902', 'supervisor', true, 'approved'),
  ('80900000-0000-4000-8000-000000000003', '80900000-0000-4000-9000-000000000003', 'Letter Staff', 'Letter Staff', '919000080903', 'staff', true, 'approved'),
  ('80900000-0000-4000-8000-000000000004', '80900000-0000-4000-9000-000000000004', 'Letter Customer', 'Letter Customer', '919000080904', 'customer', true, 'approved');
INSERT INTO public.customers(id, name, mobile) VALUES ('80900000-0000-4000-7000-000000000001', 'Letter Farms', '9000080910');
INSERT INTO nl_people VALUES ('admin', pg_temp.nl_login('9000080901')::text), ('supervisor', pg_temp.nl_login('9000080902')::text),
  ('staff', pg_temp.nl_login('9000080903')::text), ('customer', pg_temp.nl_login('9000080904')::text);
SELECT pg_temp.nl_assert((SELECT count(*) FROM public.goodsreceived) = 0, 'the suite starts with no GRN');
-- migrations.sh switches the GRN rule to free before the suites run; every part below sets the rule it needs itself.
SELECT pg_temp.nl_assert(pg_temp.nl_rule() = '{"scheme":"free","prefix":"","width":4,"start":1,"first_letter":null,"per_letter":null,"check":true}'::jsonb,
  'the GRN rule the suites start with, without paper_letter: ' || pg_temp.nl_rule()::text);
SELECT pg_temp.nl_assert((SELECT paper_letter IS NULL FROM warehouse_security.document_numbering WHERE document_type = 'grn'), 'no facility starts with a letter');

-- ===== 0. rights =====
SELECT pg_temp.nl_assert(NOT has_function_privilege(r, 'warehouse_security.grn_number_from_paper(text)', 'EXECUTE'), r || ' may not call grn_number_from_paper')
FROM unnest(ARRAY['anon', 'authenticated', 'service_role']) r;
SELECT pg_temp.nl_assert(NOT EXISTS (SELECT 1 FROM aclexplode((SELECT proacl FROM pg_proc WHERE oid = 'warehouse_security.grn_number_from_paper(text)'::regprocedure)) a
    WHERE a.grantee = 0), 'PUBLIC may not call grn_number_from_paper');
SELECT pg_temp.nl_assert((SELECT pg_get_userbyid(proowner) = 'supabase_admin' AND NOT prosecdef AND provolatile = 's'
    FROM pg_proc WHERE oid = 'warehouse_security.grn_number_from_paper(text)'::regprocedure), 'grn_number_from_paper: owner, invoker rights, stable');
SELECT pg_temp.nl_assert((SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'register_photo_check') = 1
    AND has_function_privilege('authenticated', 'public.register_photo_check(text)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.register_photo_check(text)', 'EXECUTE')
    AND NOT has_function_privilege('service_role', 'public.register_photo_check(text)', 'EXECUTE'),
  'register_photo_check keeps its one signature and its grants');
SELECT pg_temp.nl_assert(pg_temp.nl_as(pg_temp.nl_claims('customer'), 'SELECT public.register_photo_check(''AA283'')')->>'state' = '42501',
  'a customer is still refused register_photo_check');

-- ===== 6. the setting =====
SELECT pg_temp.nl_rule_is('{"scheme":"letters","first_letter":"A","width":4,"per_letter":1000,"check":true}');
SELECT pg_temp.nl_assert(pg_temp.nl_rule() = '{"scheme":"letters","prefix":"","width":4,"start":1,"first_letter":"A","per_letter":1000,"check":true}'::jsonb,
  'the letters rule this part starts from: ' || pg_temp.nl_rule()::text);
-- The feed keeps one entry per transaction and row: the one of the rule change just made is removed (all of it rolls back), so the entry
-- found below is the one of the letter alone.
DELETE FROM warehouse_sync.change_log WHERE xid = pg_current_xact_id() AND tbl = 'settings' AND row_key = 'numbering';
SELECT pg_temp.nl_assert((SELECT count(*) FROM warehouse_sync.change_log WHERE xid = pg_current_xact_id() AND tbl = 'settings' AND row_key = 'numbering') = 0,
  'no feed entry of the numbering in this transaction before the letter is set');
SELECT 0 AS feed_before \gset
SELECT pg_temp.nl_history() AS h0 \gset
-- Who may set it.
SELECT pg_temp.nl_assert(pg_temp.nl_set(who, 'grn', '{"scheme":"letters","paper_letter":"A"}')->>'state' = '42501', who || ' may not set the letter')
FROM unnest(ARRAY['supervisor', 'staff', 'customer']) who;
SELECT pg_temp.nl_assert(NOT (pg_temp.nl_rule() ? 'paper_letter') AND pg_temp.nl_history() = :h0, 'a refused caller changed nothing');
-- The letter alone: saved, in the history, on the phones, no other number changes.
SELECT pg_temp.nl_set('admin', 'grn', '{"scheme":"letters","first_letter":"A","width":4,"per_letter":1000,"check":true,"paper_letter":"A"}') AS set_a \gset
SELECT pg_temp.nl_assert((:'set_a'::jsonb)->>'changed' = 'true' AND (:'set_a'::jsonb)#>>'{rule,paper_letter}' = 'A'
    AND NOT ((:'set_a'::jsonb)->'previous_rule' ? 'paper_letter') AND (:'set_a'::jsonb)->>'next_number' = 'A0001',
  'a change of the letter alone is a change, and the number offered next stays: ' || :'set_a');
SELECT pg_temp.nl_assert(pg_temp.nl_history() = :h0 + 1
    AND (SELECT new_rule->>'paper_letter' = 'A' AND NOT (old_rule ? 'paper_letter') FROM warehouse_security.document_numbering_history
          WHERE document_type = 'grn' ORDER BY id DESC LIMIT 1),
  'the change of the letter stands in the history');
SELECT pg_temp.nl_assert((SELECT count(*) FROM warehouse_sync.change_log WHERE xid = pg_current_xact_id() AND tbl = 'settings' AND row_key = 'numbering') = :feed_before + 1,
  'the phones are told: one feed entry of the numbering setting');
SELECT pg_temp.nl_assert((SELECT body->'grn'->>'paper_letter' FROM warehouse_sync.settings_rows(r) WHERE id = 'numbering') = 'A', r || '''s phone copy has the letter')
FROM unnest(ARRAY['admin', 'supervisor', 'staff']) r;
SELECT pg_temp.nl_assert((SELECT x->>'paper_letter' FROM jsonb_array_elements(pg_temp.nl_as(pg_temp.nl_claims('admin'), 'SELECT public.get_document_numbering()')->'rules') x
    WHERE x->>'document_type' = 'grn') = 'A', 'get_document_numbering has the letter');
-- The same again: nothing written.
SELECT pg_temp.nl_assert(pg_temp.nl_set('admin', 'grn', '{"scheme":"letters","paper_letter":"A"}')->>'changed' = 'false' AND pg_temp.nl_history() = :h0 + 1,
  'the same letter again changes nothing');
-- An app that does not know the letter (its rule as it sends it today) and setup.sh keep it.
SELECT pg_temp.nl_assert(pg_temp.nl_set('admin', 'grn', '{"scheme":"letters","first_letter":"A","width":4,"per_letter":1000,"check":true}')->>'changed' = 'false'
    AND pg_temp.nl_rule()->>'paper_letter' = 'A', 'an old app''s save keeps the letter');
SELECT pg_temp.nl_set('admin', 'grn', '{"scheme":"letters","first_letter":"A","width":5,"per_letter":1000,"check":false}');
SELECT pg_temp.nl_assert(pg_temp.nl_rule() = '{"scheme":"letters","prefix":"","width":5,"start":1,"first_letter":"A","per_letter":1000,"check":false,"paper_letter":"A"}'::jsonb,
  'an old app''s change of the rule keeps the letter: ' || pg_temp.nl_rule()::text);
SELECT pg_temp.nl_rule_is('{"scheme":"letters"}');
SELECT pg_temp.nl_assert(pg_temp.nl_rule()->>'paper_letter' = 'A', 'the operator''s setup without the key keeps the letter');
-- Across another scheme: kept, shown, without effect, and there again when letters comes back.
SELECT pg_temp.nl_set('admin', 'grn', '{"scheme":"year","prefix":"GRN/"}');
SELECT pg_temp.nl_assert(pg_temp.nl_rule()->>'scheme' = 'year' AND pg_temp.nl_rule()->>'paper_letter' = 'A', 'a year rule keeps the stored letter and shows it');
SELECT pg_temp.nl_assert(NOT (pg_temp.nl_check('AA283') ? 'fill'), 'a stored letter with the year scheme has no effect (criterion 4)');
SELECT pg_temp.nl_assert(pg_temp.nl_set('admin', 'grn', '{"scheme":"year","prefix":"GRN/","paper_letter":"B"}')
    = jsonb_build_object('raised', 'paper_letter does not belong to a year rule for grn.', 'state', '22023'), 'the key in a year rule is refused');
SELECT pg_temp.nl_set('admin', 'grn', '{"scheme":"free"}');
SELECT pg_temp.nl_assert(NOT (pg_temp.nl_check('AA283') ? 'fill') AND pg_temp.nl_rule()->>'paper_letter' = 'A', 'free: kept, no effect');
SELECT pg_temp.nl_set('admin', 'grn', '{"scheme":"letters"}');
SELECT pg_temp.nl_assert(pg_temp.nl_rule()->>'paper_letter' = 'A' AND pg_temp.nl_check('AA283') ? 'fill', 'letters again: the letter is there and works');
-- Values.
SELECT pg_temp.nl_assert(pg_temp.nl_set('admin', 'grn', jsonb_build_object('scheme', 'letters', 'paper_letter', v))
    = jsonb_build_object('raised', 'The extra letter on the paper must be one capital letter, or empty.', 'state', '22023')
    AND pg_temp.nl_rule()->>'paper_letter' = 'A', 'refused: ' || v::text)
FROM unnest(ARRAY['"a"', '"AB"', '"5"', '" A"', '"A "', '"Ä"', '"-"', '1', 'true', '["A"]', '{"l":"A"}']::jsonb[]) v;
SELECT pg_temp.nl_assert(pg_temp.nl_set('admin', 'grn', '{"scheme":"letters","paper_letter":"Z"}')->>'changed' = 'true' AND pg_temp.nl_rule()->>'paper_letter' = 'Z', 'Z is a letter');
SELECT pg_temp.nl_set('admin', 'grn', '{"scheme":"letters","paper_letter":null}');
SELECT pg_temp.nl_assert(NOT (pg_temp.nl_rule() ? 'paper_letter') AND (SELECT paper_letter IS NULL FROM warehouse_security.document_numbering WHERE document_type = 'grn'),
  'null empties the letter');
SELECT pg_temp.nl_set('admin', 'grn', '{"scheme":"letters","paper_letter":"B"}');
SELECT pg_temp.nl_set('admin', 'grn', '{"scheme":"letters","paper_letter":""}');
SELECT pg_temp.nl_assert(NOT (pg_temp.nl_rule() ? 'paper_letter'), 'an empty text empties the letter');
SELECT pg_temp.nl_assert(NOT (pg_temp.nl_check('AA283') ? 'fill'), 'an emptied letter: no fill');
-- No letter for dispatch or invoice numbers.
SELECT pg_temp.nl_assert(pg_temp.nl_set('admin', 'dispatch', '{"scheme":"letters","paper_letter":"A"}')
    = jsonb_build_object('raised', 'paper_letter does not belong to a letters rule for dispatch.', 'state', '22023'), 'dispatch refused');
SELECT pg_temp.nl_assert(pg_temp.nl_set('admin', 'invoice', '{"scheme":"year","paper_letter":"A"}')
    = jsonb_build_object('raised', 'paper_letter does not belong to a year rule for invoice.', 'state', '22023'), 'invoice refused');
DO $$ BEGIN
  UPDATE warehouse_security.document_numbering SET paper_letter = 'A' WHERE document_type = 'dispatch';
  RAISE EXCEPTION 'register number letter: the table took a letter for dispatch';
EXCEPTION WHEN check_violation THEN NULL; END $$;
DO $$ BEGIN
  UPDATE warehouse_security.document_numbering SET paper_letter = 'a' WHERE document_type = 'grn';
  RAISE EXCEPTION 'register number letter: the table took a small letter';
EXCEPTION WHEN check_violation THEN NULL; END $$;

-- ===== 1. no letter: as before, for every scheme =====
SELECT pg_temp.nl_grn('AA283');
SELECT pg_temp.nl_assert(pg_temp.nl_check('AA283') = '{"limit":60,"used":0,"reached":false,"number_used":true}'::jsonb,
  'no letter: the answer of before: ' || pg_temp.nl_check('AA283')::text);
SELECT pg_temp.nl_assert(pg_temp.nl_check(NULL) = '{"limit":60,"used":0,"reached":false,"number_used":null}'::jsonb, 'no number: the answer of before');
SELECT pg_temp.nl_assert(NOT (pg_temp.nl_check(x) ? 'fill'), 'no letter, ' || x) FROM unnest(ARRAY['AA283', 'A283', '283', 'AB1']) x;
SELECT pg_temp.nl_rule_is('{"scheme":"year","prefix":"GRN/"}');
SELECT pg_temp.nl_assert(NOT (pg_temp.nl_check('AA283') ? 'fill') AND pg_temp.nl_check('AA283')->>'number_used' = 'true', 'no letter with year');
SELECT pg_temp.nl_rule_is('{"scheme":"sequence","prefix":"G"}');
SELECT pg_temp.nl_assert(NOT (pg_temp.nl_check('AA283') ? 'fill') AND pg_temp.nl_check('AA283')->>'number_used' = 'true', 'no letter with sequence');
SELECT pg_temp.nl_rule_is('{"scheme":"free"}');
SELECT pg_temp.nl_assert(NOT (pg_temp.nl_check('AA283') ? 'fill') AND pg_temp.nl_check('AA283')->>'number_used' = 'true', 'no letter with free');
SELECT pg_temp.nl_rule_is('{"scheme":"letters"}');
DELETE FROM public.goodsreceived;

-- ===== 2. the table: letter A, 4 digits, 1000 per letter; A in use (A0273), not full =====
SELECT pg_temp.nl_rule_is('{"scheme":"letters","first_letter":"A","width":4,"per_letter":1000,"paper_letter":"A"}');
SELECT pg_temp.nl_grn('A0273');
SELECT pg_temp.nl_case(r, n, m) FROM (VALUES
  ('AA283', 'A0283', false), ('AA-283', 'A0283', false), ('AA28-3', 'A0283', false), ('AA1', 'A0001', false), ('AA1000', 'A1000', false),
  ('AA0283', 'A0283', false),
  ('AB283', 'B0283', true), ('AZ1', 'Z0001', true),
  ('AA0', 'A0000', true), ('AA4283', 'A4283', true), ('AA1001', 'A1001', true),
  ('A283', 'A0283', true), ('A4283', 'A4283', true), ('B283', 'B0283', true),
  ('283', '283', true), ('BA283', 'BA283', true), ('AAB283', 'AAB283', true), ('AA12345678', 'AA12345678', true), ('A-B283', 'B0283', true)
) AS t(r, n, m);
-- A full (A1000): its next one, B, fits; A itself still is the letter in use.
SELECT pg_temp.nl_grn('A1000');
SELECT pg_temp.nl_assert(warehouse_security.document_number_suggestion('grn', NULL, NULL)->>'number' = 'B0001', 'the number offered next is B0001');
SELECT pg_temp.nl_case(r, n, m) FROM (VALUES ('AB1', 'B0001', false), ('AB999', 'B0999', false), ('AA500', 'A0500', false), ('AA1000', 'A1000', false),
  ('AC1', 'C0001', true)) AS t(r, n, m);
-- B begun: A no longer fits.
SELECT pg_temp.nl_grn('B0001');
SELECT pg_temp.nl_case(r, n, m) FROM (VALUES ('AB2', 'B0002', false), ('AB1000', 'B1000', false), ('AA500', 'A0500', true), ('AA1000', 'A1000', true),
  ('AC1', 'C0001', true)) AS t(r, n, m);
-- No GRN at all: the rule's first letter.
DELETE FROM public.goodsreceived;
SELECT pg_temp.nl_case(r, n, m) FROM (VALUES ('AA1', 'A0001', false), ('AB1', 'B0001', true)) AS t(r, n, m);

-- ===== 2b. another letter, 5 digits, 200 per letter =====
SELECT pg_temp.nl_rule_is('{"scheme":"letters","first_letter":"A","width":5,"per_letter":200,"paper_letter":"X"}');
SELECT pg_temp.nl_grn('B00150');
SELECT pg_temp.nl_case(r, n, m) FROM (VALUES
  ('XB283', 'B00283', true), ('XB151', 'B00151', false), ('XB200', 'B00200', false), ('XB201', 'B00201', true), ('XB0', 'B00000', true),
  ('XA5', 'A00005', true), ('XC1', 'C00001', true), ('B5', 'B00005', true), ('AB5', 'AB5', true), ('XB-1-5', 'B00015', false)
) AS t(r, n, m);
SELECT pg_temp.nl_grn('B00200');
SELECT pg_temp.nl_case(r, n, m) FROM (VALUES ('XC1', 'C00001', false), ('XB7', 'B00007', false), ('XD1', 'D00001', true)) AS t(r, n, m);
DELETE FROM public.goodsreceived;

-- ===== 3. books that run W, X, Y, Z, A =====
SELECT pg_temp.nl_rule_is('{"scheme":"letters","first_letter":"W","width":4,"per_letter":1000,"paper_letter":"A"}');
SELECT pg_temp.nl_grn(n) FROM unnest(ARRAY['W1000', 'X1000', 'Y1000', 'Z1000']) n;
SELECT pg_temp.nl_assert(warehouse_security.document_number_suggestion('grn', NULL, NULL)->>'number' = 'A0001', 'after Z the number offered next is A0001');
SELECT pg_temp.nl_case(r, n, m) FROM (VALUES ('AA1', 'A0001', false), ('AZ999', 'Z0999', false), ('AY5', 'Y0005', true), ('AW5', 'W0005', true)) AS t(r, n, m);
SELECT pg_temp.nl_grn('A0005');
SELECT pg_temp.nl_assert(warehouse_security.document_number_suggestion('grn', NULL, NULL)->>'number' = 'A0006', 'the number offered next is A0006');
SELECT pg_temp.nl_case(r, n, m) FROM (VALUES ('AA6', 'A0006', false), ('AA1000', 'A1000', false), ('AZ6', 'Z0006', true), ('AB1', 'B0001', true)) AS t(r, n, m);
DELETE FROM public.goodsreceived;

-- ===== 5. "already used": the number filled in, deleted GRNs too; the old key stays about the number sent =====
SELECT pg_temp.nl_rule_is('{"scheme":"letters","first_letter":"A","width":4,"per_letter":1000,"paper_letter":"A"}');
SELECT pg_temp.nl_grn('A0283');
SELECT pg_temp.nl_grn('A0284', true);
SELECT pg_temp.nl_grn('AA290');
SELECT pg_temp.nl_assert(pg_temp.nl_check('AA283') = '{"limit":60,"used":0,"reached":false,"number_used":false,"fill":{"number":"A0283","mark":false,"number_used":true}}'::jsonb,
  'AA283 with A0283 saved: fill says used, the old key (about AA283) does not: ' || pg_temp.nl_check('AA283')::text);
SELECT pg_temp.nl_assert(pg_temp.nl_check('AA284')->'fill' = '{"number":"A0284","mark":false,"number_used":true}'::jsonb, 'a deleted GRN counts as used');
SELECT pg_temp.nl_assert(pg_temp.nl_check('AA290')->>'number_used' = 'true' AND pg_temp.nl_check('AA290')->'fill' = '{"number":"A0290","mark":false,"number_used":false}'::jsonb,
  'an old function reads number_used about the number as read, as before');
SELECT pg_temp.nl_assert(pg_temp.nl_check('A284')->'fill' = '{"number":"A0284","mark":true,"number_used":true}'::jsonb, 'a marked fill is checked too');
SELECT pg_temp.nl_assert(pg_temp.nl_check(NULL) = '{"limit":60,"used":0,"reached":false,"number_used":null}'::jsonb, 'no number read: no fill, as before');

ROLLBACK;
