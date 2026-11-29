#!/usr/bin/env bash
# WH-297, criterion 1 with real concurrent sessions (contract ~/ws/fresh/product/tech/server-change-log-feed.md, cases 1a, 1b, 1f).
# Runs only against migrations.sh's disposable container, in the sync feed database that tests/sync_feed_changes.sql and
# tests/sync_feed_deletes_scope.sql used before it. Every session starts with tests/sync_feed_contract.sql (its marked block holds
# every feed name; this script adds none).
#   1b. A transaction held open (a customer row changed, then waiting on a gate) while another session commits a GRN: while it is
#       open, nothing after it is delivered and as_of stays at its start; once it commits, both arrive and the copy equals a fresh load.
#   1a, 1f. Four sessions save GRNs, edit one GRN again and again ("Edit GRN") and dispatch from one lot, while a phone stand-in
#       first loads during the saves and then polls; after the writers end, one more pull and the copy equals a fresh load.
# Usage: bash tests/sync_feed_concurrency.sh <container> <database> <tests/sync_feed_contract.sql>
set -euo pipefail
container="${1:?disposable test container name required}"
db="${2:?sync feed database name required}"
contract="${3:?path of tests/sync_feed_contract.sql required}"
export PGPASSWORD=disposable-test-database-only
psql_db() { docker exec -i -e PGPASSWORD "$container" psql -X -q -U supabase_admin -d "$db" -v ON_ERROR_STOP=1 "$@"; }
# A session: the contract (helpers only, the setup already ran) followed by the SQL on stdin.
session() { { cat "$contract"; cat; } | psql_db -v sf_no_setup=1 "$@"; }
gate=public.sync_feed_gate
scratch=$(mktemp -d "${TMPDIR:-/tmp}/sync-feed.XXXXXX")
pids=()
cleanup() {
  psql_db -At -c "INSERT INTO $gate VALUES ('release'), ('writers_done'), ('start_418_1'), ('release_418_1'), ('start_418_2'), ('release_418_2'), ('start_418_3'), ('release_418_3') ON CONFLICT DO NOTHING" >/dev/null 2>&1 || true
  for pid in "${pids[@]}"; do wait "$pid" 2>/dev/null || true; done
  psql_db -At -c "DROP TABLE IF EXISTS $gate" >/dev/null 2>&1 || true
  rm -rf "$scratch"
}
trap cleanup EXIT
# The SQL that waits (at most 60 s) for a gate row.
wait_gate_sql() {
  cat <<SQL
DO \$\$
BEGIN
  FOR i IN 1..600 LOOP
    IF EXISTS (SELECT 1 FROM $gate WHERE name = '$1') THEN RETURN; END IF;
    PERFORM pg_sleep(0.1);
  END LOOP;
  RAISE EXCEPTION 'sync feed concurrency: the gate $1 was not opened within 60 seconds';
END \$\$;
SQL
}

# Fixture (one session, committed): the gate, a customer for the held transaction, a customer and item for the saves, a GRN to edit,
# a GRN to dispatch from, and a staff member.
{ cat "$contract"; cat <<SQL; } | psql_db >/dev/null
DROP TABLE IF EXISTS $gate;
CREATE TABLE $gate (name text PRIMARY KEY);
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status)
  VALUES (gen_random_uuid(), '919888897202', 'Sync Race Staff', 'staff', true, 'approved');
SELECT pg_temp.sf_login('9888897202');
SELECT pg_temp.sf_assert(pg_temp.sf_as(:'sf_admin_claims'::jsonb, 'SELECT public.create_customer(''Sync Race North'', ''9888897221'')')->>'success' = 'true'
  AND pg_temp.sf_as(:'sf_admin_claims'::jsonb, 'SELECT public.create_customer(''Sync Race Hold'', ''9888897222'')')->>'success' = 'true'
  AND pg_temp.sf_as(:'sf_admin_claims'::jsonb, 'SELECT public.create_item(''Sync Race Potatoes'', ''Bag'')')->>'success' = 'true', 'race fixture');
SELECT pg_temp.sf_save_grn(:'sf_admin_claims'::jsonb, 'SRE0', (SELECT id FROM public.customers WHERE name = 'Sync Race North'),
  pg_temp.sf_lines((SELECT id FROM public.items WHERE name = 'Sync Race Potatoes'), 3, 'E'));
SELECT pg_temp.sf_save_grn(:'sf_admin_claims'::jsonb, 'SRD0', (SELECT id FROM public.customers WHERE name = 'Sync Race North'),
  pg_temp.sf_lines((SELECT id FROM public.items WHERE name = 'Sync Race Potatoes'), 1, 'D', 1000));
SQL

# ---------------------------------------------------------------------------------------------------------------------------------
# 1b. The long transaction.
# ---------------------------------------------------------------------------------------------------------------------------------
{ echo "SET application_name = 'sync_feed_holder';"; echo 'BEGIN;'
  echo "UPDATE public.customers SET city = 'Holdtown' WHERE name = 'Sync Race Hold';"
  wait_gate_sql release; echo 'COMMIT;'; } | session -At >"$scratch/holder" 2>&1 &
holder=$!; pids+=("$holder")
session -At <<SQL || { cat "$scratch/holder" >&2; echo 'The long-transaction check failed.' >&2; exit 1; }
SELECT pg_temp.sf_phone('obs', :'sf_admin_claims'::jsonb);
SELECT pg_temp.sf_first_load('obs');
DO \$\$
BEGIN
  FOR i IN 1..300 LOOP
    PERFORM pg_stat_clear_snapshot();
    IF EXISTS (SELECT 1 FROM pg_stat_activity WHERE application_name = 'sync_feed_holder' AND backend_xid IS NOT NULL AND query LIKE '%$gate%') THEN RETURN; END IF;
    PERFORM pg_sleep(0.1);
  END LOOP;
  RAISE EXCEPTION 'sync feed concurrency: the held transaction never reached its gate';
END \$\$;
SELECT xact_start AS holder_start FROM pg_stat_activity WHERE application_name = 'sync_feed_holder' \gset
SELECT id AS hold_customer FROM public.customers WHERE name = 'Sync Race Hold' \gset
SELECT pg_temp.sf_save_grn(:'sf_admin_claims'::jsonb, 'SRL2', (SELECT id FROM public.customers WHERE name = 'Sync Race North'),
  pg_temp.sf_lines((SELECT id FROM public.items WHERE name = 'Sync Race Potatoes'), 2, 'L')) AS grn_l2 \gset
SELECT pg_temp.sf_pull('obs');
SELECT pg_temp.sf_assert(NOT (:'grn_l2' = ANY (pg_temp.sf_held('obs', 'goodsreceived'))),
  '1b: a GRN committed after the open transaction began is not delivered while it is open (contract 7)');
SELECT pg_temp.sf_assert((SELECT abs(extract(epoch FROM as_of::timestamptz - :'holder_start'::timestamptz)) < 0.5 FROM pg_temp.sf_device WHERE phone = 'obs'),
  '1b: as_of stays at the start of the open transaction: ' || (SELECT as_of FROM pg_temp.sf_device WHERE phone = 'obs') || ' vs ' || :'holder_start');
INSERT INTO $gate VALUES ('release');
DO \$\$
BEGIN
  FOR i IN 1..300 LOOP
    PERFORM pg_stat_clear_snapshot();
    IF NOT EXISTS (SELECT 1 FROM pg_stat_activity WHERE application_name = 'sync_feed_holder' AND backend_xid IS NOT NULL) THEN RETURN; END IF;
    PERFORM pg_sleep(0.1);
  END LOOP;
  RAISE EXCEPTION 'sync feed concurrency: the held transaction did not end';
END \$\$;
SELECT pg_temp.sf_assert((SELECT city FROM public.customers WHERE name = 'Sync Race Hold') = 'Holdtown', 'premise: the held transaction committed');
SELECT pg_temp.sf_pull('obs');
SELECT pg_temp.sf_assert(:'grn_l2' = ANY (pg_temp.sf_held('obs', 'goodsreceived'))
  AND (SELECT row->>'city' FROM pg_temp.sf_copy WHERE slot = 'obs' AND e = 'customers' AND id = :'hold_customer') = 'Holdtown',
  '1b: once it committed, its change and the later GRN both arrived');
SELECT pg_temp.sf_assert(pg_temp.sf_diff('obs') = '', '1b: the copy equals a fresh load: ' || pg_temp.sf_diff('obs'));
SELECT pg_temp.sf_assert((SELECT as_of::timestamptz > :'holder_start'::timestamptz FROM pg_temp.sf_device WHERE phone = 'obs'), '1b: as_of moved on after the commit');
SQL
wait "$holder" || { cat "$scratch/holder" >&2; echo 'The held transaction failed.' >&2; exit 1; }
echo 'Sync feed: a long transaction delays the feed and loses nothing (1b).'

# ---------------------------------------------------------------------------------------------------------------------------------
# 1a, 1f. Four writers and a polling phone.
# ---------------------------------------------------------------------------------------------------------------------------------
rounds=20
writer() { # name, SQL of one round (with ROUND in place of the round number)
  local name="$1" round_sql="$2" i
  { echo "SELECT id AS north FROM public.customers WHERE name = 'Sync Race North' \\gset"
    echo "SELECT id AS potatoes FROM public.items WHERE name = 'Sync Race Potatoes' \\gset"
    echo "SELECT pg_temp.sf_login('9888897202') AS staff_claims \\gset"
    for ((i=1; i<=rounds; i++)); do echo "${round_sql//ROUND/$i}"; echo 'SELECT pg_sleep(0.05);'; done
  } | session -At >"$scratch/$name" 2>&1
}
writer w1 "SELECT pg_temp.sf_save_grn(:'staff_claims'::jsonb, 'SRW1-ROUND', :'north'::uuid, pg_temp.sf_lines(:'potatoes'::uuid, 2, 'A'));" & pids+=($!); w1=$!
writer w2 "SELECT pg_temp.sf_save_grn(:'sf_admin_claims'::jsonb, 'SRW2-ROUND', :'north'::uuid, pg_temp.sf_lines(:'potatoes'::uuid, 3, 'B'));" & pids+=($!); w2=$!
writer w3 "SELECT pg_temp.sf_update_grn(:'sf_admin_claims'::jsonb, (SELECT id FROM public.goodsreceived WHERE gr_no = 'SRE0'), (SELECT jsonb_agg(l || jsonb_build_object('rack', 'E' || ROUND)) FROM jsonb_array_elements(pg_temp.sf_current_lines((SELECT id FROM public.goodsreceived WHERE gr_no = 'SRE0'))) l));" & pids+=($!); w3=$!
writer w4 "SELECT pg_temp.sf_dispatch(:'staff_claims'::jsonb, 'SRX-ROUND', (SELECT t.id FROM public.goodsreceived_trl t JOIN public.goodsreceived g ON g.id = t.gr_id WHERE g.gr_no = 'SRD0'), 1);" & pids+=($!); w4=$!
sleep 1
{ echo "SELECT pg_temp.sf_phone('poll', :'sf_admin_claims'::jsonb);"
  echo "SELECT pg_temp.sf_first_load('poll');"
  echo "SELECT 'SELECT pg_temp.sf_pull(''poll''); SELECT pg_sleep(0.1);' FROM generate_series(1, 60) \\gexec"
  wait_gate_sql writers_done
  cat <<SQL
SELECT pg_temp.sf_pull('poll');
SELECT pg_temp.sf_assert(pg_temp.sf_diff('poll') = '', '1a: after concurrent saves, edits and dispatches the copy equals a fresh load: ' || pg_temp.sf_diff('poll'));
SELECT pg_temp.sf_assert((SELECT count(*) FROM pg_temp.sf_copy WHERE slot = 'poll' AND e = 'goodsreceived' AND row->>'gr_no' LIKE 'SRW_-%') = 2 * $rounds,
  '1a: every GRN the writers saved is in the copy');
SELECT pg_temp.sf_assert((SELECT bool_and(row->>'rack' = 'E$rounds') FROM pg_temp.sf_copy c JOIN public.goodsreceived g ON g.gr_no = 'SRE0'
    WHERE c.slot = 'poll' AND c.e = 'goodsreceived_trl' AND c.row->>'gr_id' = g.id::text), '1a: the copy has the last rack of every edited lot');
SELECT pg_temp.sf_assert((SELECT (c.row->>'stock')::int FROM pg_temp.sf_copy c JOIN public.goodsreceived g ON g.gr_no = 'SRD0'
    WHERE c.slot = 'poll' AND c.e = 'goodsreceived_trl' AND c.row->>'gr_id' = g.id::text) = 1000 - $rounds, '1a: the copy has the stock after every dispatch');
SQL
} | session -At >"$scratch/poller" 2>&1 &
poller=$!; pids+=("$poller")
for name in w1 w2 w3 w4; do
  pid=${!name}
  wait "$pid" || { cat "$scratch/$name" >&2; echo "Writer $name failed." >&2; exit 1; }
done
psql_db -At -c "INSERT INTO $gate VALUES ('writers_done')" >/dev/null
wait "$poller" || { cat "$scratch/poller" >&2; echo 'The polling phone found a missed change.' >&2; exit 1; }
echo "Sync feed: $((4 * rounds)) concurrent saves, edits and dispatches, first load during them, nothing missed (1a, 1f)."

# ---------------------------------------------------------------------------------------------------------------------------------
# WH-418: Atomic GRN delivery across overlapping server transactions (contract product/tech/sync-grn-atomic-closure.md).
# Fictional data only (phone range 988888419x).
# ---------------------------------------------------------------------------------------------------------------------------------
session -At >/dev/null <<'SQL'
INSERT INTO public.user_profiles(auth_user_id, mobile, name, role, active, enrollment_status) VALUES
 (gen_random_uuid(), '919888884192', 'Sync Race418 Staff', 'staff', true, 'approved'),
 (gen_random_uuid(), '919888884194', 'Sync Race418 C1', 'customer', true, 'approved'),
 (gen_random_uuid(), '919888884195', 'Sync Race418 C2', 'customer', true, 'approved');
SELECT pg_temp.sf_login('9888884192') AS staff_claims \gset
SELECT pg_temp.sf_login('9888884194') AS c1_claims \gset
SELECT pg_temp.sf_login('9888884195') AS c2_claims \gset
SELECT pg_temp.sf_assert(
  pg_temp.sf_as(:'sf_admin_claims'::jsonb, 'SELECT public.create_customer(''Sync Race418 North'', ''9888884196'')')->>'success' = 'true'
  AND pg_temp.sf_as(:'sf_admin_claims'::jsonb, 'SELECT public.create_customer(''Sync Race418 South'', ''9888884197'')')->>'success' = 'true'
  AND pg_temp.sf_as(:'sf_admin_claims'::jsonb, 'SELECT public.create_item(''Sync Race418 Turmeric'', ''Bag'')')->>'success' = 'true',
  'WH-418 race fixture customers/item');
SELECT id AS n418 FROM public.customers WHERE name = 'Sync Race418 North' \gset
SELECT id AS s418 FROM public.customers WHERE name = 'Sync Race418 South' \gset
SELECT id AS t418 FROM public.items WHERE name = 'Sync Race418 Turmeric' \gset
SELECT pg_temp.sf_assert(
  pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT to_jsonb(public.assign_customer_to_user(%L, %L::uuid, %L))', '919888884194', :'n418', 'WH-418 race'))::text = 'true'
  AND pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT to_jsonb(public.assign_customer_to_user(%L, %L::uuid, %L))', '919888884195', :'s418', 'WH-418 race'))::text = 'true',
  'WH-418 customer assignments');

SELECT jsonb_build_array(jsonb_build_object('scope', 'grn', 'item_id', :'t418', 'weight_min', 0, 'weight_max', 100, 'unit_price', 5, 'labour_rate', 2, 'tax_percent', 5)) AS r418 \gset

-- GRN for Case 418-1 (overlapping saves): 2 lines, 2 confirmed photos, 1 GRN rate, initial admin note mark.
INSERT INTO storage.buckets(id, name, public) VALUES ('grn-images', 'grn-images', false) ON CONFLICT (id) DO NOTHING;
SELECT pg_temp.sf_save_grn(:'sf_admin_claims'::jsonb, 'SR418A', :'n418'::uuid, pg_temp.sf_lines(:'t418'::uuid, 2, 'R418A', 10), :'r418'::jsonb) AS g_a \gset
SELECT pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.register_grn_image_upload(%L::uuid, %L, %L, 32, %L)', :'g_a', 'header', 'r418-keep.webp', 'image/webp')) AS rk \gset
INSERT INTO storage.objects(bucket_id, name) VALUES ('grn-images', :'rk'::jsonb->>'storage_path');
SELECT pg_temp.sf_assert(pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.confirm_grn_image_upload(%L::uuid, %L::uuid)', :'rk'::jsonb->>'image_id', :'rk'::jsonb->>'upload_token'))->>'success' = 'true', 'confirm r418-keep');
SELECT pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.register_grn_image_upload(%L::uuid, %L, %L, 32, %L)', :'g_a', 'header', 'r418-del.webp', 'image/webp')) AS rd \gset
INSERT INTO storage.objects(bucket_id, name) VALUES ('grn-images', :'rd'::jsonb->>'storage_path');
SELECT pg_temp.sf_assert(pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.confirm_grn_image_upload(%L::uuid, %L::uuid)', :'rd'::jsonb->>'image_id', :'rd'::jsonb->>'upload_token'))->>'success' = 'true', 'confirm r418-del');
SELECT updated_at AS load_a FROM public.goodsreceived WHERE id = :'g_a' \gset
SELECT pg_temp.sf_assert(pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.apply_grn_changes(%L::uuid, %L::jsonb, %L)', :'g_a',
  jsonb_build_object('v', 1, 'grnId', :'g_a', 'loadedAt', :'load_a', 'recordedAt', now(),
    'header', jsonb_build_object('note', jsonb_build_object('from', NULL, 'to', '418 initial admin note'))), 'r418-rep-init'))->>'success' = 'true',
  'WH-418 initial note mark');

-- GRN for Case 418-2 (customer transfer): 2 lines, 1 confirmed photo, 1 GRN rate.
SELECT pg_temp.sf_save_grn(:'sf_admin_claims'::jsonb, 'SR418X', :'n418'::uuid, pg_temp.sf_lines(:'t418'::uuid, 2, 'R418X', 10), :'r418'::jsonb) AS g_x \gset
SELECT pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.register_grn_image_upload(%L::uuid, %L, %L, 32, %L)', :'g_x', 'header', 'r418-xfer.webp', 'image/webp')) AS rx \gset
INSERT INTO storage.objects(bucket_id, name) VALUES ('grn-images', :'rx'::jsonb->>'storage_path');
SELECT pg_temp.sf_assert(pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.confirm_grn_image_upload(%L::uuid, %L::uuid)', :'rx'::jsonb->>'image_id', :'rx'::jsonb->>'upload_token'))->>'success' = 'true', 'confirm r418-xfer');

-- GRN for Case 418-3 (post-reload p_after_reload = true): 1 line.
SELECT pg_temp.sf_save_grn(:'sf_admin_claims'::jsonb, 'SR418R', :'n418'::uuid, pg_temp.sf_lines(:'t418'::uuid, 1, 'R418R', 10)) AS g_r \gset
SQL

# ---------------------------------------------------------------------------------------------------------------------------------
# Case 418-1: Overlapping saves on one GRN (T1 < v_safe, T_open open, T2 > v_safe committed) for admin, staff, and customer.
# ---------------------------------------------------------------------------------------------------------------------------------
{ echo "SET application_name = 'sync_feed_holder_418_1';"
  wait_gate_sql start_418_1
  echo 'BEGIN;'
  echo "UPDATE public.customers SET city = 'Hold418_1' WHERE name = 'Sync Race Hold';"
  wait_gate_sql release_418_1
  echo 'COMMIT;'; } | session -At >"$scratch/holder_418_1" 2>&1 &
holder_418_1=$!; pids+=("$holder_418_1")

session -At <<SQL || { cat "$scratch/holder_418_1" >&2; echo 'WH-418 overlapping-save concurrency check failed.' >&2; exit 1; }
SELECT pg_temp.sf_login('9888884192') AS staff_claims \gset
SELECT pg_temp.sf_login('9888884194') AS c1_claims \gset
SELECT id AS n418 FROM public.customers WHERE name = 'Sync Race418 North' \gset
SELECT id AS t418 FROM public.items WHERE name = 'Sync Race418 Turmeric' \gset
SELECT id AS g_a, created_at AS g_a_created FROM public.goodsreceived WHERE gr_no = 'SR418A' \gset
SELECT id AS lot_1 FROM public.goodsreceived_trl WHERE gr_id = :'g_a' AND package_mark = 'R418A1' \gset
SELECT id AS lot_3 FROM public.goodsreceived_trl WHERE gr_id = :'g_a' AND package_mark = 'R418A2' \gset
SELECT id AS img_del FROM public.grn_images WHERE grn_id = :'g_a' AND original_filename = 'r418-del.webp' \gset
SELECT id AS rate_1 FROM public.grn_rates WHERE gr_id = :'g_a' AND item_id = :'t418' \gset

SELECT pg_temp.sf_phone('admin', :'sf_admin_claims'::jsonb);
SELECT pg_temp.sf_phone('staff', :'staff_claims'::jsonb);
SELECT pg_temp.sf_phone('c1', :'c1_claims'::jsonb);
SELECT pg_temp.sf_first_load(p) FROM unnest(ARRAY['admin', 'staff', 'c1']) p;

-- T1 (< v_safe): touches SR418A before T_open begins.
UPDATE public.goodsreceived SET sender_name = '418 T1 Sender' WHERE id = :'g_a'::uuid;

-- Start T_open on an unrelated customer row and wait until it holds backend_xid at release_418_1.
INSERT INTO $gate VALUES ('start_418_1');
DO \$\$
BEGIN
  FOR i IN 1..300 LOOP
    PERFORM pg_stat_clear_snapshot();
    IF EXISTS (
      SELECT 1 FROM pg_stat_activity
      WHERE application_name = 'sync_feed_holder_418_1' AND backend_xid IS NOT NULL
        AND query LIKE '%$gate%' AND query LIKE '%release_418_1%'
    ) THEN RETURN; END IF;
    PERFORM pg_sleep(0.1);
  END LOOP;
  RAISE EXCEPTION 'WH-418: holder_418_1 never reached release_418_1';
END \$\$;
SELECT backend_xid::text AS holder_xid, xact_start AS holder_start FROM pg_stat_activity WHERE application_name = 'sync_feed_holder_418_1' \gset

-- T2 (> v_safe): commits header update + rack edit on L1 + add L2 + delete L3 + add/confirm photo + delete photo + update rate + replacement.
BEGIN;
SELECT pg_temp.sf_assert(pg_temp.sf_as(:'staff_claims'::jsonb, format('SELECT public.apply_grn_changes(%L::uuid, %L::jsonb, %L)', :'g_a',
  jsonb_build_object('v', 1, 'grnId', :'g_a', 'loadedAt', :'g_a_created', 'recordedAt', now(),
    'header', jsonb_build_object('note', jsonb_build_object('from', NULL, 'to', '418 staff replacement note'))), 'r418-rep-t2'))->>'success' = 'true',
  '418-1 T2 replacement');
SELECT pg_temp.sf_update_grn(:'sf_admin_claims'::jsonb, :'g_a'::uuid,
  (SELECT jsonb_agg(CASE l->>'package_mark' WHEN 'R418A1' THEN l || '{"rack":"R418"}' ELSE l END)
   FROM jsonb_array_elements(pg_temp.sf_current_lines(:'g_a'::uuid)) l WHERE l->>'package_mark' <> 'R418A2')
  || jsonb_build_array(jsonb_build_object('item_id', :'t418', 'item_name', 'Sync Race418 Turmeric', 'packaging', 'Bag', 'qty', 5, 'weight', 5, 'rack', 'R9', 'package_mark', 'R418A_NEW')),
  :'n418'::uuid);
UPDATE public.goodsreceived SET sender_name = '418 T2 Sender' WHERE id = :'g_a'::uuid;
SELECT pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.register_grn_image_upload(%L::uuid, %L, %L, 32, %L)', :'g_a', 'header', 'r418-add.webp', 'image/webp')) AS r_add \gset
INSERT INTO storage.objects(bucket_id, name) VALUES ('grn-images', :'r_add'::jsonb->>'storage_path');
SELECT pg_temp.sf_assert(pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.confirm_grn_image_upload(%L::uuid, %L::uuid)',
  :'r_add'::jsonb->>'image_id', :'r_add'::jsonb->>'upload_token'))->>'success' = 'true', '418-1 T2 confirm photo');
SELECT pg_temp.sf_assert(pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.delete_grn_image(%L::uuid)', :'img_del'))->>'success' = 'true', '418-1 T2 delete photo');
UPDATE public.grn_rates SET unit_price = 15 WHERE id = :'rate_1'::uuid;
COMMIT;

SELECT (:'r_add'::jsonb->>'image_id') AS img_add \gset
SELECT id AS lot_2 FROM public.goodsreceived_trl WHERE gr_id = :'g_a' AND package_mark = 'R418A_NEW' \gset
SELECT id AS rep_2 FROM warehouse_security.grn_replacements WHERE request_key = 'r418-rep-t2' \gset

-- Brand-new unrelated GRN committed after T_open (Contract 7 1b must still withhold it while T_open is open).
SELECT pg_temp.sf_save_grn(:'sf_admin_claims'::jsonb, 'SR418_NEW', :'n418'::uuid, pg_temp.sf_lines(:'t418'::uuid, 1, 'R418N', 10)) AS g_new \gset

-- While T_open is STILL OPEN: admin, staff, and customer receive all of SR418A's T2 state in ONE page,
-- while v_end/as_of stay <= v_safe and SR418_NEW stays withheld.
SELECT pg_temp.sf_pull('admin') AS p_admin \gset
SELECT pg_temp.sf_pull('staff') AS p_staff \gset
SELECT pg_temp.sf_pull('c1') AS p_c1 \gset

SELECT pg_temp.sf_assert(
  (:'p_admin'::jsonb->>'pages')::int = 1 AND (:'p_staff'::jsonb->>'pages')::int = 1 AND (:'p_c1'::jsonb->>'pages')::int = 1,
  '418-1: all three roles receive SR418A closure in one page');

SELECT pg_temp.sf_assert(
  (SELECT position::xid8 <= :'holder_xid'::xid8 AND abs(extract(epoch FROM as_of::timestamptz - :'holder_start'::timestamptz)) < 0.5
     FROM pg_temp.sf_device WHERE phone = p)
  AND NOT (:'g_new' = ANY (pg_temp.sf_held(p, 'goodsreceived')))
  AND (SELECT row->>'sender_name' = '418 T2 Sender' FROM pg_temp.sf_copy WHERE slot = p AND e = 'goodsreceived' AND id = :'g_a')
  AND (SELECT row->>'rack' = 'R418' FROM pg_temp.sf_copy WHERE slot = p AND e = 'goodsreceived_trl' AND id = :'lot_1')
  AND :'lot_2' = ANY (pg_temp.sf_held(p, 'goodsreceived_trl'))
  AND NOT (:'lot_3' = ANY (pg_temp.sf_held(p, 'goodsreceived_trl')))
  AND pg_temp.sf_ops(p, 'goodsreceived_trl', :'lot_3', pg_temp.sf_last_pull(p)) = 'delete'
  AND :'img_add' = ANY (pg_temp.sf_held(p, 'grn_images'))
  AND NOT (:'img_del' = ANY (pg_temp.sf_held(p, 'grn_images')))
  AND pg_temp.sf_ops(p, 'grn_images', :'img_del', pg_temp.sf_last_pull(p)) = 'delete',
  '418-1: while T_open is open, ' || p || ' sees SR418A completely at T2 without advancing past v_safe or receiving SR418_NEW')
  FROM unnest(ARRAY['admin', 'staff', 'c1']) p;

SELECT pg_temp.sf_assert(
  (SELECT (row->>'unit_price')::numeric = 15 FROM pg_temp.sf_copy WHERE slot = 'admin' AND e = 'grn_rates' AND id = :'rate_1')
  AND (SELECT (row->>'unit_price')::numeric = 15 FROM pg_temp.sf_copy WHERE slot = 'c1' AND e = 'grn_rates' AND id = :'rate_1')
  AND :'rep_2' = ANY (pg_temp.sf_held('admin', 'grn_replacements'))
  AND :'rep_2' = ANY (pg_temp.sf_held('staff', 'grn_replacements'))
  AND :'g_a' = ANY (pg_temp.sf_held('admin', 'grn_lock'))
  AND :'g_a' = ANY (pg_temp.sf_held('staff', 'grn_lock')),
  '418-1: rate, replacement, and grn_lock also arrive atomically per role while T_open is open');

-- Release T_open and verify clean convergence.
INSERT INTO $gate VALUES ('release_418_1');
DO \$\$
BEGIN
  FOR i IN 1..300 LOOP
    PERFORM pg_stat_clear_snapshot();
    IF NOT EXISTS (SELECT 1 FROM pg_stat_activity WHERE application_name = 'sync_feed_holder_418_1' AND backend_xid IS NOT NULL) THEN RETURN; END IF;
    PERFORM pg_sleep(0.1);
  END LOOP;
  RAISE EXCEPTION 'WH-418: holder_418_1 did not commit';
END \$\$;

SELECT pg_temp.sf_pull(p) FROM unnest(ARRAY['admin', 'staff', 'c1']) p;
SELECT pg_temp.sf_assert(
  :'g_new' = ANY (pg_temp.sf_held(p, 'goodsreceived'))
  AND pg_temp.sf_diff(p) = ''
  AND (SELECT as_of::timestamptz > :'holder_start'::timestamptz FROM pg_temp.sf_device WHERE phone = p),
  '418-1: after T_open commits, ' || p || ' receives SR418_NEW and converges (sf_diff=''''): ' || pg_temp.sf_diff(p))
  FROM unnest(ARRAY['admin', 'staff', 'c1']) p;
SQL
wait "$holder_418_1" || { cat "$scratch/holder_418_1" >&2; echo 'holder_418_1 failed.' >&2; exit 1; }
echo 'Sync feed WH-418 (418-1): overlapping GRN save delivers complete T2 state while T_open holds v_safe.'

# ---------------------------------------------------------------------------------------------------------------------------------
# Case 418-2: Customer transfer in T2 while T_open holds v_safe.
# ---------------------------------------------------------------------------------------------------------------------------------
{ echo "SET application_name = 'sync_feed_holder_418_2';"
  wait_gate_sql start_418_2
  echo 'BEGIN;'
  echo "UPDATE public.customers SET city = 'Hold418_2' WHERE name = 'Sync Race Hold';"
  wait_gate_sql release_418_2
  echo 'COMMIT;'; } | session -At >"$scratch/holder_418_2" 2>&1 &
holder_418_2=$!; pids+=("$holder_418_2")

session -At <<SQL || { cat "$scratch/holder_418_2" >&2; echo 'WH-418 customer-transfer concurrency check failed.' >&2; exit 1; }
SELECT pg_temp.sf_login('9888884194') AS c1_claims \gset
SELECT pg_temp.sf_login('9888884195') AS c2_claims \gset
SELECT id AS s418 FROM public.customers WHERE name = 'Sync Race418 South' \gset
SELECT id AS t418 FROM public.items WHERE name = 'Sync Race418 Turmeric' \gset
SELECT id AS g_x FROM public.goodsreceived WHERE gr_no = 'SR418X' \gset
SELECT id AS lx1 FROM public.goodsreceived_trl WHERE gr_id = :'g_x' AND package_mark = 'R418X1' \gset
SELECT id AS lx2 FROM public.goodsreceived_trl WHERE gr_id = :'g_x' AND package_mark = 'R418X2' \gset
SELECT id AS img_x FROM public.grn_images WHERE grn_id = :'g_x' AND original_filename = 'r418-xfer.webp' \gset
SELECT id AS rate_x FROM public.grn_rates WHERE gr_id = :'g_x' AND item_id = :'t418' \gset

SELECT pg_temp.sf_phone('c1_t', :'c1_claims'::jsonb);
SELECT pg_temp.sf_phone('c2_t', :'c2_claims'::jsonb);
SELECT pg_temp.sf_first_load('c1_t');
SELECT pg_temp.sf_first_load('c2_t');
SELECT pg_temp.sf_assert(
  :'g_x' = ANY (pg_temp.sf_held('c1_t', 'goodsreceived'))
  AND :'img_x' = ANY (pg_temp.sf_held('c1_t', 'grn_images'))
  AND :'rate_x' = ANY (pg_temp.sf_held('c1_t', 'grn_rates'))
  AND NOT (:'g_x' = ANY (pg_temp.sf_held('c2_t', 'goodsreceived'))),
  '418-2 premise: c1_t holds SR418X and its family; c2_t does not');

-- T1 (< v_safe): touches SR418X while still belonging to North (c1_t).
UPDATE public.goodsreceived SET sender_name = 'Xfer T1 Sender' WHERE id = :'g_x'::uuid;

INSERT INTO $gate VALUES ('start_418_2');
DO \$\$
BEGIN
  FOR i IN 1..300 LOOP
    PERFORM pg_stat_clear_snapshot();
    IF EXISTS (
      SELECT 1 FROM pg_stat_activity
      WHERE application_name = 'sync_feed_holder_418_2' AND backend_xid IS NOT NULL
        AND query LIKE '%$gate%' AND query LIKE '%release_418_2%'
    ) THEN RETURN; END IF;
    PERFORM pg_sleep(0.1);
  END LOOP;
  RAISE EXCEPTION 'WH-418: holder_418_2 never reached release_418_2';
END \$\$;
SELECT backend_xid::text AS holder_xid FROM pg_stat_activity WHERE application_name = 'sync_feed_holder_418_2' \gset

-- T2 (> v_safe): reassigns SR418X to South (c2_t).
SELECT pg_temp.sf_update_grn(:'sf_admin_claims'::jsonb, :'g_x'::uuid, pg_temp.sf_current_lines(:'g_x'::uuid), :'s418'::uuid);

-- While T_open is STILL OPEN: c1_t deletes SR418X AND all its lines/photo/rate together in one page.
SELECT pg_temp.sf_pull('c1_t') AS p_c1_t \gset
SELECT pg_temp.sf_pull('c2_t') AS p_c2_t \gset
SELECT pg_temp.sf_assert(
  (:'p_c1_t'::jsonb->>'pages')::int = 1
  AND (SELECT position::xid8 <= :'holder_xid'::xid8 FROM pg_temp.sf_device WHERE phone = 'c1_t')
  AND pg_temp.sf_ops('c1_t', 'goodsreceived', :'g_x', pg_temp.sf_last_pull('c1_t')) = 'delete'
  AND pg_temp.sf_ops('c1_t', 'goodsreceived_trl', :'lx1', pg_temp.sf_last_pull('c1_t')) = 'delete'
  AND pg_temp.sf_ops('c1_t', 'goodsreceived_trl', :'lx2', pg_temp.sf_last_pull('c1_t')) = 'delete'
  AND pg_temp.sf_ops('c1_t', 'grn_images', :'img_x', pg_temp.sf_last_pull('c1_t')) = 'delete'
  AND pg_temp.sf_ops('c1_t', 'grn_rates', :'rate_x', pg_temp.sf_last_pull('c1_t')) = 'delete'
  AND NOT (:'g_x' = ANY (pg_temp.sf_held('c1_t', 'goodsreceived')))
  AND NOT (:'lx1' = ANY (pg_temp.sf_held('c1_t', 'goodsreceived_trl')))
  AND NOT (:'lx2' = ANY (pg_temp.sf_held('c1_t', 'goodsreceived_trl')))
  AND NOT (:'img_x' = ANY (pg_temp.sf_held('c1_t', 'grn_images')))
  AND NOT (:'rate_x' = ANY (pg_temp.sf_held('c1_t', 'grn_rates')))
  AND pg_temp.sf_diff('c1_t') = '',
  '418-2: while T_open is open, c1_t deletes SR418X and all its lines/photo/rate together in one page');
SELECT pg_temp.sf_assert(
  NOT (:'g_x' = ANY (pg_temp.sf_held('c2_t', 'goodsreceived')))
  AND (SELECT position::xid8 <= :'holder_xid'::xid8 FROM pg_temp.sf_device WHERE phone = 'c2_t'),
  '418-2: c2_t does not receive SR418X before T_open commits');

INSERT INTO $gate VALUES ('release_418_2');
DO \$\$
BEGIN
  FOR i IN 1..300 LOOP
    PERFORM pg_stat_clear_snapshot();
    IF NOT EXISTS (SELECT 1 FROM pg_stat_activity WHERE application_name = 'sync_feed_holder_418_2' AND backend_xid IS NOT NULL) THEN RETURN; END IF;
    PERFORM pg_sleep(0.1);
  END LOOP;
  RAISE EXCEPTION 'WH-418: holder_418_2 did not commit';
END \$\$;

SELECT pg_temp.sf_pull('c1_t');
SELECT pg_temp.sf_pull('c2_t');
SELECT pg_temp.sf_assert(
  :'g_x' = ANY (pg_temp.sf_held('c2_t', 'goodsreceived'))
  AND :'img_x' = ANY (pg_temp.sf_held('c2_t', 'grn_images'))
  AND :'rate_x' = ANY (pg_temp.sf_held('c2_t', 'grn_rates'))
  AND pg_temp.sf_diff('c1_t') = '' AND pg_temp.sf_diff('c2_t') = '',
  '418-2: after T_open commits, c2_t receives SR418X and both copies converge');
SQL
wait "$holder_418_2" || { cat "$scratch/holder_418_2" >&2; echo 'holder_418_2 failed.' >&2; exit 1; }
echo 'Sync feed WH-418 (418-2): customer transfer in T2 deletes GRN and siblings atomically for C1 while T_open holds v_safe.'

# ---------------------------------------------------------------------------------------------------------------------------------
# Case 418-3: Post-reload (p_after_reload = true, Path 2) reconciles a GRN split across get_sync_page snapshots while T_open holds v_safe.
# ---------------------------------------------------------------------------------------------------------------------------------
{ echo "SET application_name = 'sync_feed_holder_418_3';"
  echo 'BEGIN;'
  echo "UPDATE public.customers SET city = 'Hold418_3' WHERE name = 'Sync Race Hold';"
  wait_gate_sql release_418_3
  echo 'COMMIT;'; } | session -At >"$scratch/holder_418_3" 2>&1 &
holder_418_3=$!; pids+=("$holder_418_3")

session -At <<SQL || { cat "$scratch/holder_418_3" >&2; echo 'WH-418 post-reload concurrency check failed.' >&2; exit 1; }
SELECT id AS n418 FROM public.customers WHERE name = 'Sync Race418 North' \gset
SELECT id AS t418 FROM public.items WHERE name = 'Sync Race418 Turmeric' \gset
SELECT id AS g_r FROM public.goodsreceived WHERE gr_no = 'SR418R' \gset

DO \$\$
BEGIN
  FOR i IN 1..300 LOOP
    PERFORM pg_stat_clear_snapshot();
    IF EXISTS (
      SELECT 1 FROM pg_stat_activity
      WHERE application_name = 'sync_feed_holder_418_3' AND backend_xid IS NOT NULL
        AND query LIKE '%$gate%' AND query LIKE '%release_418_3%'
    ) THEN RETURN; END IF;
    PERFORM pg_sleep(0.1);
  END LOOP;
  RAISE EXCEPTION 'WH-418: holder_418_3 never reached release_418_3';
END \$\$;
SELECT backend_xid::text AS holder_xid, xact_start AS holder_start FROM pg_stat_activity WHERE application_name = 'sync_feed_holder_418_3' \gset

-- Start reload while T_open holds v_safe; load goodsreceived (and non-GRN entities) BEFORE T2.
SELECT pg_temp.sf_phone('reload_obs', :'sf_admin_claims'::jsonb);
SELECT pg_temp.sf_rpc('reload_obs', 'start', pg_temp.sf('call_start')) AS start_ans \gset
UPDATE pg_temp.sf_device
  SET position = :'start_ans'::jsonb->>'position', copy = :'start_ans'::jsonb->>'copy',
      as_of = :'start_ans'::jsonb->>'as_of', entities = ARRAY(SELECT jsonb_array_elements_text(:'start_ans'::jsonb->'entities'))
  WHERE phone = 'reload_obs';
DO \$\$
DECLARE d record; ent text;
BEGIN
  SELECT * INTO d FROM pg_temp.sf_device WHERE phone = 'reload_obs';
  FOREACH ent IN ARRAY d.entities LOOP
    CONTINUE WHEN ent IN ('goodsreceived_trl', 'grn_lock');
    PERFORM pg_temp.sf_load('reload_obs', 'reload_obs', ent, d.copy);
  END LOOP;
END \$\$;

-- T2 (> v_safe): commits header change + added line on SR418R between get_sync_page('goodsreceived') and get_sync_page('goodsreceived_trl').
BEGIN;
SELECT pg_temp.sf_update_grn(:'sf_admin_claims'::jsonb, :'g_r'::uuid,
  pg_temp.sf_current_lines(:'g_r'::uuid)
  || jsonb_build_array(jsonb_build_object('item_id', :'t418', 'item_name', 'Sync Race418 Turmeric', 'packaging', 'Bag', 'qty', 4, 'weight', 5, 'rack', 'R8', 'package_mark', 'R418R2')),
  :'n418'::uuid);
UPDATE public.goodsreceived SET sender_name = 'Reload T2 Sender' WHERE id = :'g_r'::uuid;
COMMIT;
SELECT id AS lr1 FROM public.goodsreceived_trl WHERE gr_id = :'g_r' AND package_mark = 'R418R1' \gset
SELECT id AS lr2 FROM public.goodsreceived_trl WHERE gr_id = :'g_r' AND package_mark = 'R418R2' \gset

-- Finish loading goodsreceived_trl and grn_lock AFTER T2.
SELECT pg_temp.sf_load('reload_obs', 'reload_obs', 'goodsreceived_trl', (SELECT copy FROM pg_temp.sf_device WHERE phone = 'reload_obs'));
SELECT pg_temp.sf_load('reload_obs', 'reload_obs', 'grn_lock', (SELECT copy FROM pg_temp.sf_device WHERE phone = 'reload_obs'));
SELECT pg_temp.sf_assert(pg_temp.sf_diff('reload_obs') <> '', '418-3 premise: reload_obs holds pre-T2 goodsreceived with post-T2 lines');

-- Without p_after_reload, get_sync_changes scans [v_safe, v_safe) and returns empty.
SELECT position AS r_pos, copy AS r_copy FROM pg_temp.sf_device WHERE phone = 'reload_obs' \gset
SELECT pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.get_sync_changes(%L, %L, 2000, false)', :'r_pos', :'r_copy')) AS without_flag \gset
SELECT pg_temp.sf_assert(jsonb_array_length(:'without_flag'::jsonb->'changes') = 0 AND NOT (:'without_flag'::jsonb->>'more')::boolean,
  '418-3 premise: p_after_reload=false returns empty while T_open holds v_safe: ' || left(:'without_flag', 300));

-- With p_after_reload = true, Path 2 reconciles SR418R's GRN family WITHOUT advancing position past v_safe.
SELECT pg_temp.sf_as(:'sf_admin_claims'::jsonb, format('SELECT public.get_sync_changes(%L, %L, 2000, true)', :'r_pos', :'r_copy')) AS after_reload \gset
SELECT pg_temp.sf_assert(
  :'after_reload'::jsonb->>'success' = 'true'
  AND NOT (:'after_reload'::jsonb->>'more')::boolean
  AND (:'after_reload'::jsonb->>'position')::xid8 <= :'holder_xid'::xid8
  AND EXISTS (SELECT 1 FROM jsonb_array_elements(:'after_reload'::jsonb->'changes') c WHERE c->>'e' = 'goodsreceived' AND c->>'id' = :'g_r' AND c->'row'->>'sender_name' = 'Reload T2 Sender')
  AND EXISTS (SELECT 1 FROM jsonb_array_elements(:'after_reload'::jsonb->'changes') c WHERE c->>'e' = 'goodsreceived_trl' AND c->>'id' = :'lr1')
  AND EXISTS (SELECT 1 FROM jsonb_array_elements(:'after_reload'::jsonb->'changes') c WHERE c->>'e' = 'goodsreceived_trl' AND c->>'id' = :'lr2')
  AND EXISTS (SELECT 1 FROM jsonb_array_elements(:'after_reload'::jsonb->'changes') c WHERE c->>'e' = 'grn_lock' AND c->>'id' = :'g_r')
  AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(:'after_reload'::jsonb->'changes') c WHERE c->>'e' = 'money'),
  '418-3: p_after_reload=true returns T2 GRN family without advancing past v_safe or emitting money: ' || left(:'after_reload', 400));

-- Apply those entries and verify sf_diff = '' IMMEDIATELY while T_open is still open.
CREATE FUNCTION pg_temp.apply_reload_ans(ans jsonb) RETURNS void LANGUAGE plpgsql AS \$\$
DECLARE x jsonb; op text; ent text;
BEGIN
  FOR x IN SELECT c FROM jsonb_array_elements(ans->'changes') c LOOP
    op := x->>'op'; ent := x->>'e';
    IF op = 'upsert' THEN
      INSERT INTO pg_temp.sf_copy(slot, e, id, v, row) VALUES ('reload_obs', ent, x->>'id', x->>'v', x->'row')
        ON CONFLICT ON CONSTRAINT sf_copy_pkey DO UPDATE SET v = excluded.v, row = excluded.row;
    ELSIF op = 'delete' THEN
      PERFORM pg_temp.sf_remove('reload_obs', ent, x->>'id');
    ELSE
      RAISE EXCEPTION '418-3 unexpected op %', x;
    END IF;
  END LOOP;
  UPDATE pg_temp.sf_device SET position = ans->>'position', as_of = ans->>'as_of' WHERE phone = 'reload_obs';
END \$\$;
SELECT pg_temp.apply_reload_ans(:'after_reload'::jsonb);
SELECT pg_temp.sf_assert(pg_temp.sf_diff('reload_obs') = '', '418-3: sf_diff = '''' immediately while T_open is still open: ' || pg_temp.sf_diff('reload_obs'));

INSERT INTO $gate VALUES ('release_418_3');
DO \$\$
BEGIN
  FOR i IN 1..300 LOOP
    PERFORM pg_stat_clear_snapshot();
    IF NOT EXISTS (SELECT 1 FROM pg_stat_activity WHERE application_name = 'sync_feed_holder_418_3' AND backend_xid IS NOT NULL) THEN RETURN; END IF;
    PERFORM pg_sleep(0.1);
  END LOOP;
  RAISE EXCEPTION 'WH-418: holder_418_3 did not commit';
END \$\$;

SELECT pg_temp.sf_pull('reload_obs');
SELECT pg_temp.sf_assert(
  pg_temp.sf_diff('reload_obs') = ''
  AND (SELECT as_of::timestamptz > :'holder_start'::timestamptz FROM pg_temp.sf_device WHERE phone = 'reload_obs'),
  '418-3: after T_open commits, next pull converges cleanly: ' || pg_temp.sf_diff('reload_obs'));
SQL
wait "$holder_418_3" || { cat "$scratch/holder_418_3" >&2; echo 'holder_418_3 failed.' >&2; exit 1; }
echo 'Sync feed WH-418 (418-3): p_after_reload=true reconciles split firstLoad while T_open holds v_safe.'
