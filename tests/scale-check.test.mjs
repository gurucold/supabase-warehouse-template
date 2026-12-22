import assert from 'node:assert/strict';
import { test } from 'node:test';
import {
  ACCOUNTANT_PACK_LIMIT_MS, CUSTOMER_DUES_LIMIT_MS, RPC_P95_LIMITS_MS, SYNC, SYNC_EXCEPTIONS,
  evaluate, evaluateAccountantPack, evaluateCustomerDues, evaluateSyncCalls, partitionSyncFailures,
  percentile, settings, summarise, syncRows, workload,
} from './scale-check.mjs';
import { scaleCounts, scaleSeedSql } from './seed/make-seed.mjs';

test('percentile takes the nearest rank of a sorted list', () => {
  const hundred = Array.from({ length: 100 }, (_, i) => i + 1);
  assert.equal(percentile(hundred, 0.5), 50);
  assert.equal(percentile(hundred, 0.95), 95);
  assert.equal(percentile(hundred, 1), 100);
  assert.equal(percentile([7], 0.95), 7);
  assert.equal(percentile([], 0.95), null);
  assert.equal(percentile([1, 2, 3, 4], 0.95), 4, 'the rank rounds up, so a small sample reports its slowest call');
});

test('summarise gives p50, p95 and max per RPC, sorts its input and counts errors as calls', () => {
  const summary = summarise({ a: { durations: [300, 100, 200, 400], errors: 1 }, b: { durations: [], errors: 3 } });
  assert.deepEqual(summary.a, { calls: 5, errors: 1, p50: 200, p95: 400, max: 400 });
  assert.deepEqual(summary.b, { calls: 3, errors: 3, p50: null, p95: null, max: null });
});

// WH-110: the answers of the failed calls are kept by status, so a gateway refusal (429) is told from a fault of the RPC.
test('summarise keeps the status of failed calls, and evaluate names them in the failure', () => {
  const summary = summarise({ limited: { durations: [10], errors: 3, statuses: { 429: 2, timeout: 1 } }, clean: { durations: [10], errors: 0, statuses: {} } });
  assert.deepEqual(summary.limited, { calls: 4, errors: 3, p50: 10, p95: 10, max: 10, statuses: { 429: 2, timeout: 1 } });
  assert.deepEqual(summary.clean, { calls: 1, errors: 0, p50: 10, p95: 10, max: 10 });
  const verdict = evaluate(summary, { limitMs: 300, enforce: false });
  assert.deepEqual(verdict.failures, ['limited: 3 of 4 calls failed or timed out (answers: 429 x2, timeout x1)']);
});

test('evaluate: a p95 above the limit is a warning unless enforced; an error or no answer always fails; the limit itself passes', () => {
  const summary = { fast: { calls: 10, errors: 0, p50: 10, p95: 300, max: 400 }, slow: { calls: 10, errors: 0, p50: 100, p95: 300.1, max: 900 } };
  assert.deepEqual(evaluate(summary, { limitMs: 300, enforce: false }), { failures: [], warnings: ['slow: p95 300.1 ms is above 300 ms'] });
  assert.deepEqual(evaluate(summary, { limitMs: 300, enforce: true }), { failures: ['slow: p95 300.1 ms is above 300 ms'], warnings: [] });
  const broken = { gone: { calls: 4, errors: 4, p50: null, p95: null, max: null }, some: { calls: 10, errors: 1, p50: 5, p95: 6, max: 7 } };
  for (const enforce of [false, true]) {
    const verdict = evaluate(broken, { limitMs: 300, enforce });
    assert.equal(verdict.failures.length, 2);
    assert.match(verdict.failures[0], /^gone: 4 of 4 calls failed/);
    assert.match(verdict.failures[1], /^some: 1 of 10 calls failed/);
  }
});

test('settings: the defaults are 60 s, 20 workers, 300 ms, not enforced; bad values are refused', () => {
  assert.deepEqual(settings({}), { seconds: 60, workers: 20, limitMs: 300, enforce: false, adminPhone: '919888888871', output: 'scale-check.json' });
  assert.equal(settings({ SCALE_ENFORCE: '1', SCALE_P95_MS: '150' }).enforce, true);
  assert.equal(settings({ SCALE_P95_MS: '150' }).limitMs, 150);
  assert.throws(() => settings({ SCALE_ENFORCE: 'yes' }), /SCALE_ENFORCE/);
  assert.throws(() => settings({ SCALE_P95_MS: '0' }), /SCALE_P95_MS/);
  assert.throws(() => settings({ SCALE_WORKERS: 'many' }), /SCALE_WORKERS/);
});

test('evaluate supports per-RPC p95 limits (WH-758 M28) with fallback to limitMs', () => {
  const summary = {
    get_all_grn_items: { calls: 10, errors: 0, p50: 200, p95: 550, max: 700 },
    get_orders_list: { calls: 10, errors: 0, p50: 400, p95: 1500.1, max: 1800 },
    unknown_rpc: { calls: 10, errors: 0, p50: 100, p95: 300.1, max: 400 },
  };
  const verdict = evaluate(summary, { limitMs: 300, limits: RPC_P95_LIMITS_MS, enforce: true });
  assert.deepEqual(verdict.failures, [
    'get_orders_list: p95 1500.1 ms is above 1500 ms',
    'unknown_rpc: p95 300.1 ms is above 300 ms',
  ]);
  assert.deepEqual(verdict.warnings, []);
});

test('workload: covers WH-730/740/743 lists and reports per role (respecting authorize_rpc)', () => {
  const staff = workload('staff', { big: 'C', sinceIso: 'T' });
  assert.deepEqual(staff.map(call => call[2] ?? call[0]), [
    'get_orders_list',
    'get_dispatch_list_with_items',
    'get_dispatch_list_with_items:search',
    'get_grn_list',
    'get_all_grn_items',
    'get_invoices_list',
    'get_invoiceable_grns',
    'get_stock_aging_report',
    'get_sensor_polling_data',
    'get_customer_invoice_summary',
  ]);
  assert.equal(staff[0][1].p_limit, 20);
  assert.deepEqual(staff[1][1], { p_page: 1, p_limit: 20 });
  assert.deepEqual(staff[2][1], { p_page: 1, p_limit: 20, p_filters: { search: 'Seed Customer 1' }, p_sort_by: 'disp_no', p_sort_order: 'desc' });
  assert.deepEqual(staff[4][1], { p_limit: 20, p_offset: 0 });
  assert.deepEqual(staff[6][1], { p_limit: 20, p_offset: 0 });
  assert.deepEqual(staff[7][1], { p_customer_uuid: 'C' });
  assert.equal(staff[8][1].p_since_timestamp, 'T');
  assert.equal(staff[9][1].p_customer_uuid, 'C');

  const admin = workload('admin', { big: 'C', sinceIso: 'T' });
  assert.deepEqual(admin.slice(0, staff.length), staff);
  assert.deepEqual(admin.slice(staff.length).map(call => [call[2] ?? call[0], call[1]]), [
    ['get_invoices_list:payment_status', { p_limit: 20, p_offset: 0, p_payment_status: 'due' }],
    ['get_customer_statement', { p_customer_id: 'C' }],
  ]);

  const customer = workload('customer', { big: 'C', sinceIso: 'T' });
  assert.deepEqual(customer.map(call => [call[0], call[1].p_customer_id ?? call[1].p_customer_uuid]), [
    ['get_orders_list', 'C'],
    ['get_customer_invoice_summary', 'C'],
    ['get_customer_statement', 'C'],
    ['get_stock_aging_report', 'C'],
  ]);
  // Every sampled workload name has an explicit per-RPC p95 budget.
  for (const role of ['staff', 'admin', 'customer']) {
    for (const [name, , sampleName = name] of workload(role, { big: 'C', sinceIso: 'T' })) {
      assert.ok(Number.isFinite(RPC_P95_LIMITS_MS[sampleName]) && RPC_P95_LIMITS_MS[sampleName] > 0, `budget missing for ${sampleName}`);
    }
  }
});

test('the scale seed: counts for five years, a bounded size, and the default seed untouched', () => {
  const five = scaleCounts(5);
  assert.deepEqual(five, { years: 5, customers: 200, items: 1500, receipts: 60000, receiptLines: 180000, dispatches: 45000, dispatchLines: 135000,
    invoices: 12000, invoiceLines: 36000, orderLines: 9000, sensorReadings: 17280 });
  assert.throws(() => scaleCounts(0), RangeError);
  assert.throws(() => scaleCounts(1.5), RangeError);
  const sql = scaleSeedSql({ years: 5 });
  assert.match(sql, /generate_series\(1, 60000\)/);
  assert.match(sql, /generate_series\(1, 45000\)/);
  assert.match(sql, /SET LOCAL session_replication_role = replica;/);
  assert.match(sql, /\nANALYZE;\n$/, 'statistics are gathered after the load');
  assert.ok(sql.length < 20000, 'the SQL is generated from series, not written row by row');
  // Every dispatch takes 5 bags from a line of 100, so stock never goes below 0; the invoices are over dispatched lines.
  assert.match(sql, /CASE WHEN d\.d IS NULL THEN 100 ELSE 95 END/);
  assert.match(sql, /disp_qty\)\n SELECT [^\n]*, 5\n/);
});

// WH-297, criterion 13: every sync call within 8 s and 2,000 rows.
test('sync limits: 8 s and 2,000 rows per call, named in the check', () => {
  assert.equal(SYNC.limitMs, 8000);
  assert.equal(SYNC.limitRows, 2000);
  assert.ok(SYNC.oversizedLimit > SYNC.limitRows, 'one page asks for more than the limit, to prove the clamp');
  assert.deepEqual(SYNC.pageArgs('goodsreceived', null, 2000), { p_entity: 'goodsreceived', p_after: null, p_limit: 2000 });
  assert.deepEqual(SYNC.changesArgs('123', 'k', 2000), { p_position: '123', p_copy: 'k', p_limit: 2000 });
});

test('syncRows counts the rows of a page, the entries of a change page and the entities of a checksum answer; null without a list', () => {
  assert.equal(syncRows(SYNC.page, { rows: [1, 2, 3] }), 3);
  assert.equal(syncRows(SYNC.changes, { changes: [1, 2] }), 2);
  assert.equal(syncRows(SYNC.checksums, { entities: [1] }), 1);
  assert.equal(syncRows(SYNC.start, { position: '1' }), 0);
  assert.equal(syncRows(SYNC.page, { changes: [1] }), null, 'a page is counted by its rows, not by another list');
  assert.equal(syncRows(SYNC.changes, { rows: [1] }), null);
  assert.equal(syncRows(SYNC.page, null), null);
});

test('evaluateSyncCalls: the limits themselves pass; over a limit, a failed call or an answer without rows fails, named', () => {
  assert.deepEqual(evaluateSyncCalls([{ label: 'admin a', ok: true, ms: 8000, rows: 2000 }, { label: 'admin b', ok: true, ms: 1, rows: 0 }]), []);
  assert.deepEqual(evaluateSyncCalls([{ label: 'admin slow', ok: true, ms: 8000.4, rows: 10 }]), ['admin slow: took 8000.4 ms, above 8000 ms']);
  assert.deepEqual(evaluateSyncCalls([{ label: 'customer big', ok: true, ms: 5, rows: 2001 }]), ['customer big: 2001 rows, above 2000']);
  assert.deepEqual(evaluateSyncCalls([{ label: 'admin broken', ok: false, ms: 10000, rows: null }]), ['admin broken: failed or timed out after 10000 ms']);
  assert.deepEqual(evaluateSyncCalls([{ label: 'admin shapeless', ok: true, ms: 5, rows: null }]), ['admin shapeless: the answer has no list of rows']);
  assert.deepEqual(evaluateSyncCalls([{ label: 'both', ok: true, ms: 9000, rows: 3000 }]), ['both: took 9000 ms, above 8000 ms', 'both: 3000 rows, above 2000']);
  assert.deepEqual(evaluateSyncCalls([]), ['sync: no call was timed'], 'nothing timed is a failure, not a pass');
});

// WH-311: today get_customer_dues takes 82 s on the five-year seed; the bar is 4 s, half the server's 8 s statement timeout.
test('evaluateCustomerDues: every call must answer within 4 s; a slow call and a failed call both fail; the limit itself passes', () => {
  assert.equal(CUSTOMER_DUES_LIMIT_MS, 4000);
  assert.deepEqual(evaluateCustomerDues([{ ok: true, ms: 3200 }, { ok: true, ms: 4000 }]), []);
  assert.deepEqual(evaluateCustomerDues([{ ok: true, ms: 82100 }, { ok: true, ms: 82600 }]),
    ['get_customer_dues: call 1 took 82100 ms, above 4000 ms', 'get_customer_dues: call 2 took 82600 ms, above 4000 ms']);
  assert.deepEqual(evaluateCustomerDues([{ ok: true, ms: 100 }, { ok: true, ms: 4000.1 }]), ['get_customer_dues: call 2 took 4000.1 ms, above 4000 ms']);
  assert.deepEqual(evaluateCustomerDues([{ ok: false, ms: 8012.34 }]), ['get_customer_dues: call 1 failed or timed out after 8012.3 ms']);
  assert.deepEqual(evaluateCustomerDues([]), ['get_customer_dues: not timed'], 'no timing is a failure, not a pass');
});

// WH-758 (M28): named WH-590 exception exempts only admin get_sync_checksums as a warning while keeping all other sync calls hard-failing.
test('partitionSyncFailures: WH-590 exception warns on admin get_sync_checksums timeout without masking other sync failures', () => {
  assert.equal(SYNC_EXCEPTIONS.length, 1);
  assert.equal(SYNC_EXCEPTIONS[0].card, 'WH-590');
  assert.equal(SYNC_EXCEPTIONS[0].label, 'admin get_sync_checksums');

  const onlyExempt = partitionSyncFailures([
    { label: 'admin get_sync_page goodsreceived page 1', ok: true, ms: 400, rows: 2000 },
    { label: 'admin get_sync_checksums', ok: false, ms: 8006.9, rows: null },
  ]);
  assert.deepEqual(onlyExempt.failures, []);
  assert.equal(onlyExempt.warnings.length, 1);
  assert.match(onlyExempt.warnings[0], /^\[WH-590\] admin get_sync_checksums: failed or timed out after 8006\.9 ms/);

  // Another sync call failing still fails hard even when WH-590 warning is present.
  const mixed = partitionSyncFailures([
    { label: 'admin get_sync_page goodsreceived page 1', ok: false, ms: 8010, rows: null },
    { label: 'admin get_sync_checksums', ok: false, ms: 8006.9, rows: null },
  ]);
  assert.deepEqual(mixed.failures, ['admin get_sync_page goodsreceived page 1: failed or timed out after 8010 ms']);
  assert.equal(mixed.warnings.length, 1);

  // When admin get_sync_checksums passes, neither failure nor warning is emitted.
  const allGood = partitionSyncFailures([
    { label: 'admin get_sync_checksums', ok: true, ms: 1200, rows: 12 },
  ]);
  assert.deepEqual(allGood, { failures: [], warnings: [] });
});

// WH-745 / WH-758 (M28): 1-year accountant pack must finish within ACCOUNTANT_PACK_LIMIT_MS (6 s).
test('evaluateAccountantPack: cold and warm 1-year pack must answer within 6 s', () => {
  assert.equal(ACCOUNTANT_PACK_LIMIT_MS, 6000);
  assert.deepEqual(evaluateAccountantPack([{ ok: true, ms: 2800 }, { ok: true, ms: 6000 }]), []);
  assert.deepEqual(evaluateAccountantPack([{ ok: true, ms: 1500 }, { ok: true, ms: 6000.1 }]), ['get_accountant_pack: call 2 took 6000.1 ms, above 6000 ms']);
  assert.deepEqual(evaluateAccountantPack([{ ok: false, ms: 8005.4 }]), ['get_accountant_pack: call 1 failed or timed out after 8005.4 ms']);
  assert.deepEqual(evaluateAccountantPack([]), ['get_accountant_pack: not timed']);
});
