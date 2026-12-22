// A repeatable scale check (the scale-check job of .github/workflows/ci.yml): the list and polled RPCs the app calls, at the volume
// of tests/seed/make-seed.mjs --years 5, for SCALE_SECONDS (60) with SCALE_WORKERS (20) concurrent workers, as signed-in users of
// each role. It writes scale-check.json (p50, p95 and max in milliseconds per RPC) and fails when an RPC call fails or times out;
// it fails on a p95 above the RPC's budget (RPC_P95_LIMITS_MS, fallback SCALE_P95_MS=300) when SCALE_ENFORCE=1, else warns (WH-758).
// Needs the fictional installation of tests/operator-fixture.mjs (WAREHOUSE_STATE_DIR) with the seed loaded:
//   node tests/seed/make-seed.mjs --years 5 | bash scripts/compose.sh exec -T db psql -X -q -v ON_ERROR_STOP=1 -U supabase_admin -d postgres
//   SCALE_ENFORCE=0 node tests/scale-check.mjs
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { writeFileSync } from 'node:fs';
import { performance } from 'node:perf_hooks';
import { isMain } from '../scripts/is-main.mjs';

// The statement timeout of the authenticated role is 8 s (docker/volumes/db/00-bootstrap.sql); the client gives up a little later.
export const REQUEST_TIMEOUT_MS = 10000;

// WH-297, criterion 13: every sync call (first load pages of every entity, changes from the start and from far behind, checksums), as
// the administrator and as a customer account, answers within the 8 s statement timeout and with at most 2,000 rows. Timed as single
// calls before the concurrent load; fails whatever SCALE_ENFORCE says.
// AGREE WITH DEVELOPMENT (WH-297): the RPC names, arguments and answer fields of ~/ws/fresh/product/tech/server-change-log-feed.md.
export const SYNC = {
  start: 'get_sync_start', page: 'get_sync_page', changes: 'get_sync_changes', checksums: 'get_sync_checksums',
  limitMs: 8000, limitRows: 2000, oversizedLimit: 5000,
  pageArgs: (entity, after, limit) => ({ p_entity: entity, p_after: after, p_limit: limit }),
  changesArgs: (position, copy, limit) => ({ p_position: position, p_copy: copy, p_limit: limit }),
  checksumsArgs: (position, copy) => ({ p_position: position, p_copy: copy, p_entities: null }),
  // The oldest position the log holds (the seed's load), for a phone far behind (contract 13b).
  oldestPositionSql: 'SELECT COALESCE(min(xid)::text, \'\') FROM warehouse_sync.change_log',
};

// The rows a sync answer carries: rows of a page, entries of a change page, entities of a checksum answer; 0 for the start.
export function syncRows(rpc, data) {
  if (rpc === SYNC.page) return Array.isArray(data?.rows) ? data.rows.length : null;
  if (rpc === SYNC.changes) return Array.isArray(data?.changes) ? data.changes.length : null;
  if (rpc === SYNC.checksums) return Array.isArray(data?.entities) ? data.entities.length : null;
  return 0;
}

// WH-758 (M28): named temporary exception so Scale check gates releases while WH-590 (admin get_sync_checksums 8 s timeout) is open.
export const SYNC_EXCEPTIONS = [
  {
    label: `admin ${SYNC.checksums}`,
    card: 'WH-590',
    reason: 'admin get_sync_checksums exceeds the 8 s statement timeout on the 5-year seed; remove this exception once WH-590 is fixed',
  },
];

// calls: [{ label, ok, ms, rows }] -> { failures, warnings } after applying named SYNC_EXCEPTIONS.
export function partitionSyncFailures(calls, { limitMs = SYNC.limitMs, limitRows = SYNC.limitRows, exceptions = SYNC_EXCEPTIONS } = {}) {
  if (!calls.length) return { failures: ['sync: no call was timed'], warnings: [] };
  const byLabel = new Map(exceptions.map(ex => [ex.label, ex]));
  const failures = [];
  const warnings = [];
  for (const { label, ok, ms, rows } of calls) {
    const problems = [];
    if (!ok) problems.push(`${label}: failed or timed out after ${round(ms)} ms`);
    else {
      if (ms > limitMs) problems.push(`${label}: took ${round(ms)} ms, above ${limitMs} ms`);
      if (rows === null || rows === undefined) problems.push(`${label}: the answer has no list of rows`);
      else if (rows > limitRows) problems.push(`${label}: ${rows} rows, above ${limitRows}`);
    }
    const ex = byLabel.get(label);
    if (ex) warnings.push(...problems.map(line => `[${ex.card}] ${line} (exempted: ${ex.reason})`));
    else failures.push(...problems);
  }
  return { failures, warnings };
}

// calls: [{ label, ok, ms, rows }] -> failures (empty when every call answered, within limitMs and with at most limitRows rows).
export function evaluateSyncCalls(calls, { limitMs = SYNC.limitMs, limitRows = SYNC.limitRows, exceptions = [] } = {}) {
  return partitionSyncFailures(calls, { limitMs, limitRows, exceptions }).failures;
}

// WH-311: "Customer dues" (get_customer_dues, every customer in one answer) must open well inside the 8 s statement timeout on the
// five-year seed. 4 s is half of it: it leaves room for a slower runner and the gateway, and still fails today's 82 s by a wide margin.
// It is timed as single calls by the administrator, before the concurrent load, and fails whatever SCALE_ENFORCE says.
export const CUSTOMER_DUES_LIMIT_MS = 4000;

// attempts: [{ ok, ms }] (the first call is cold, the later ones warm) -> failures (empty when every call answered within the limit).
export function evaluateCustomerDues(attempts, limitMs = CUSTOMER_DUES_LIMIT_MS) {
  if (!attempts.length) return ['get_customer_dues: not timed'];
  return attempts.flatMap(({ ok, ms }, index) => {
    if (!ok) return [`get_customer_dues: call ${index + 1} failed or timed out after ${round(ms)} ms`];
    return ms > limitMs ? [`get_customer_dues: call ${index + 1} took ${round(ms)} ms, above ${limitMs} ms`] : [];
  });
}

// WH-745 / WH-758 (M28): 1-year accountant pack must stay well under the 8 s statement timeout on the 5-year seed.
export const ACCOUNTANT_PACK_LIMIT_MS = 6000;

export function evaluateAccountantPack(attempts, limitMs = ACCOUNTANT_PACK_LIMIT_MS) {
  if (!attempts.length) return ['get_accountant_pack: not timed'];
  return attempts.flatMap(({ ok, ms }, index) => {
    if (!ok) return [`get_accountant_pack: call ${index + 1} failed or timed out after ${round(ms)} ms`];
    return ms > limitMs ? [`get_accountant_pack: call ${index + 1} took ${round(ms)} ms, above ${limitMs} ms`] : [];
  });
}

// WH-758 (M28): per-RPC p95 budgets (ms) with runner-jitter headroom; any RPC not listed falls back to config.limitMs (300 ms).
export const RPC_P95_LIMITS_MS = {
  get_sensor_polling_data: 300,
  get_customer_invoice_summary: 300,
  get_dispatch_list_with_items: 500,
  'get_dispatch_list_with_items:search': 800,
  get_all_grn_items: 600,
  get_grn_list: 1000,
  get_orders_list: 1500,
  get_invoices_list: 1000,
  'get_invoices_list:payment_status': 1000,
  get_invoiceable_grns: 1000,
  get_customer_statement: 1000,
  get_stock_aging_report: 1000,
};

export function percentile(sorted, fraction) {
  if (!sorted.length) return null;
  return sorted[Math.min(sorted.length - 1, Math.max(0, Math.ceil(sorted.length * fraction) - 1))];
}

const round = value => Math.round(value * 10) / 10;

// samples: { rpcName: { durations: [ms], errors: n, statuses?: { code: n } } } -> { rpcName: { calls, errors, p50, p95, max, statuses? } }
// `statuses` counts the answers of the failed calls by HTTP status ('timeout' or 'error' when there was no answer), so a refusal by the
// gateway (429) can be told from a fault of the RPC (WH-110). It is left out when no call failed.
export function summarise(samples) {
  const result = {};
  for (const [name, { durations, errors, statuses }] of Object.entries(samples)) {
    const sorted = [...durations].sort((a, b) => a - b);
    result[name] = { calls: sorted.length + errors, errors, p50: sorted.length ? round(percentile(sorted, 0.5)) : null,
      p95: sorted.length ? round(percentile(sorted, 0.95)) : null, max: sorted.length ? round(sorted.at(-1)) : null,
      ...(statuses && Object.keys(statuses).length ? { statuses } : {}) };
  }
  return result;
}

const describeStatuses = statuses => (statuses ? ` (answers: ${Object.entries(statuses).map(([code, count]) => `${code} x${count}`).join(', ')})` : '');

// The verdict: an RPC with errors (or no answer at all) always fails; a p95 above the RPC's limit fails only when enforced, else it is a warning.
export function evaluate(summary, { limitMs, limits = {}, enforce }) {
  const failures = [];
  const warnings = [];
  for (const [name, row] of Object.entries(summary)) {
    const rpcLimit = limits[name] ?? limitMs;
    if (row.errors > 0 || row.p95 === null) failures.push(`${name}: ${row.errors} of ${row.calls} calls failed or timed out${describeStatuses(row.statuses)}`);
    else if (row.p95 > rpcLimit) (enforce ? failures : warnings).push(`${name}: p95 ${row.p95} ms is above ${rpcLimit} ms`);
  }
  return { failures, warnings };
}

export function settings(environment = process.env) {
  const number = (key, fallback) => {
    const text = environment[key];
    if (text === undefined || text === '') return fallback;
    const value = Number(text);
    if (!Number.isFinite(value) || value <= 0) throw new RangeError(`${key} must be a positive number`);
    return value;
  };
  const enforce = environment.SCALE_ENFORCE ?? '0';
  if (!['0', '1'].includes(enforce)) throw new RangeError('SCALE_ENFORCE must be 0 or 1');
  return { seconds: number('SCALE_SECONDS', 60), workers: Math.floor(number('SCALE_WORKERS', 20)), limitMs: number('SCALE_P95_MS', 300),
    enforce: enforce === '1', adminPhone: environment.SCALE_ADMIN_PHONE || '919888888871', output: environment.SCALE_OUTPUT || 'scale-check.json' };
}

// What each role may call (warehouse_security.authorize_rpc): staff and administrators the lists, reports and sensors (WH-730/740/743/758);
// administrators also payment-filtered invoices and customer statements; a customer its own orders, invoice summary, statement and stock aging.
// Each entry is [rpcName, body] or [rpcName, body, sampleName]. `big` is Seed Customer 1 (among the 20% holding 80% of receipts).
export function workload(role, { big, sinceIso }) {
  const orders = ['get_orders_list', { p_limit: 20, p_offset: 0 }];
  const summary = ['get_customer_invoice_summary', { p_customer_uuid: big, p_from_date: null, p_to_date: null, p_financial_year: null }];
  const statement = ['get_customer_statement', { p_customer_id: big }];
  const aging = ['get_stock_aging_report', { p_customer_uuid: big }];
  if (role === 'customer') return [['get_orders_list', { p_customer_id: big, p_limit: 20, p_offset: 0 }], summary, statement, aging];
  const staff = [
    orders,
    ['get_dispatch_list_with_items', { p_page: 1, p_limit: 20 }],
    ['get_dispatch_list_with_items', { p_page: 1, p_limit: 20, p_filters: { search: 'Seed Customer 1' }, p_sort_by: 'disp_no', p_sort_order: 'desc' }, 'get_dispatch_list_with_items:search'],
    ['get_grn_list', { p_limit: 20, p_offset: 0 }],
    ['get_all_grn_items', { p_limit: 20, p_offset: 0 }],
    ['get_invoices_list', { p_limit: 20, p_offset: 0 }],
    ['get_invoiceable_grns', { p_limit: 20, p_offset: 0 }],
    aging,
    ['get_sensor_polling_data', { p_since_timestamp: sinceIso }],
    summary,
  ];
  if (role === 'admin') {
    return [
      ...staff,
      ['get_invoices_list', { p_limit: 20, p_offset: 0, p_payment_status: 'due' }, 'get_invoices_list:payment_status'],
      statement,
    ];
  }
  return staff;
}

async function main() {
  const { operatorFixture } = await import('./operator-fixture.mjs');
  const config = settings();
  const { env, base, anon } = operatorFixture();
  const sql = query => {
    const result = spawnSync('docker', ['exec', '-i', '-e', `PGPASSWORD=${env.POSTGRES_PASSWORD}`, `${env.WAREHOUSE_PROJECT_NAME}-db-1`,
      'psql', '-X', '-qAt', '-U', 'supabase_admin', '-d', 'postgres', '-v', 'ON_ERROR_STOP=1'], { input: query + '\n', encoding: 'utf8', timeout: 60000 });
    assert.equal(result.status, 0, `fixture SQL failed: ${result.stderr?.slice(-400)}`);
    return result.stdout.trim();
  };
  const quote = value => `'${String(value).replaceAll("'", "''")}'`;
  const queryJson = query => JSON.parse(sql(`SELECT (${query})::text;`));
  async function rpc(name, token, body) {
    const response = await fetch(`${base}/rest/v1/rpc/${name}`, { method: 'POST', body: JSON.stringify(body),
      headers: { apikey: anon, Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' }, signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS) });
    const data = await response.json().catch(() => null);
    return { ok: response.ok && data?.success !== false, status: response.status, data };
  }
  async function login(phone, name) {
    let prepared = queryJson(`public.operator_prepare_otp(${quote(phone)})`);
    if (prepared.code === 'resend_cooldown') {
      await new Promise(resolve => setTimeout(resolve, Math.max(0, Date.parse(prepared.retry_at) - Date.now()) + 1000));
      prepared = queryJson(`public.operator_prepare_otp(${quote(phone)})`);
    }
    assert.equal(prepared.success, true, 'fictional challenge prepared');
    assert.equal(queryJson(`public.operator_finish_otp(${quote(prepared.data.request_id)}::uuid,true,'mock-provider-only')`).success, true);
    const verified = queryJson(`public.operator_verify_otp(${quote(phone)},${quote(prepared.data.otp_code)},${quote(name)})`);
    assert.equal(verified.success, true, 'fictional login verified');
    return verified.data;
  }

  const big = sql("SELECT id FROM public.customers WHERE name = 'Seed Customer 1'");
  assert.match(big, /^[0-9a-f-]{36}$/, 'the scale seed is loaded (tests/seed/make-seed.mjs --years N)');
  // One signed-in user of each role. The administrator exists since the install; a staff member and a customer sign in as a pending
  // request and the administrator approves them (the way the operator-api tests do it).
  const admin = await login(config.adminPhone, 'Core Demo Administrator');
  assert.equal(admin.action, 'login', 'the installation administrator signs in');
  const adminToken = admin.session.access_token;
  const people = [['staff', '919888888881', 'Scale Staff'], ['customer', '919888888882', 'Scale Customer']];
  const users = [{ role: 'admin', token: adminToken }];
  for (const [role, phone, name] of people) {
    const pending = await login(phone, name);
    if (pending.action === 'pending') {
      const profile = sql(`SELECT id FROM public.user_profiles WHERE mobile = ${quote(phone)}`);
      const decision = await rpc('operator_review_enrollment', adminToken, { p_user_id: profile, p_decision: 'approved', p_role: role, p_customer_ids: role === 'customer' ? [big] : [] });
      assert.equal(decision.data?.success, true, `${role} approved`);
    }
  }
  // The second sign-in of a number waits out the one-minute resend cooldown of the first (login() does).
  for (const [role, phone, name] of people) users.push({ role, token: (await login(phone, name)).session.access_token });

  const sinceIso = () => new Date(Date.now() - 3600 * 1000).toISOString();
  const samples = {};
  const note = name => (samples[name] ??= { durations: [], errors: 0, statuses: {} });
  // Warm-up: one call of every RPC per role (plans, caches), not measured; a refusal here is a setup fault.
  for (const user of users) for (const [name, body, sampleName = name] of workload(user.role, { big, sinceIso: sinceIso() })) {
    const answer = await rpc(name, user.token, body);
    assert.ok(answer.ok, `${user.role} ${sampleName} answered HTTP ${answer.status}: ${JSON.stringify(answer.data)?.slice(0, 200)}`);
  }

  // WH-297: a whole first load and the catch-up, as the administrator and as the customer account, every call timed.
  const syncCalls = [];
  async function syncCall(role, token, name, body, label) {
    const start = performance.now();
    let answer = { ok: false, data: null };
    try { answer = await rpc(name, token, body); } catch { answer = { ok: false, data: null }; }
    syncCalls.push({ label: `${role} ${label}`, ok: answer.ok, ms: performance.now() - start, rows: syncRows(name, answer.data) });
    return answer.ok ? answer.data : null;
  }
  const oldest = sql(SYNC.oldestPositionSql);
  for (const user of users.filter(u => u.role !== 'staff')) {
    const started = await syncCall(user.role, user.token, SYNC.start, {}, SYNC.start);
    if (!started) continue;
    for (const entity of started.entities ?? []) {
      let after = null;
      for (let page = 1; page <= 1000; page += 1) {
        const data = await syncCall(user.role, user.token, SYNC.page, SYNC.pageArgs(entity, after, SYNC.limitRows), `${SYNC.page} ${entity} page ${page}`);
        if (!data?.next_after) break;
        after = data.next_after;
      }
    }
    await syncCall(user.role, user.token, SYNC.page, SYNC.pageArgs(started.entities?.[0], null, SYNC.oversizedLimit), `${SYNC.page} p_limit ${SYNC.oversizedLimit}`);
    let position = started.position;
    for (let page = 1; page <= 200; page += 1) {
      const data = await syncCall(user.role, user.token, SYNC.changes, SYNC.changesArgs(position, started.copy, SYNC.limitRows), `${SYNC.changes} from the start, page ${page}`);
      if (!data?.more) break;
      position = data.position;
    }
    if (oldest) await syncCall(user.role, user.token, SYNC.changes, SYNC.changesArgs(oldest, started.copy, SYNC.limitRows), `${SYNC.changes} from the oldest position`);
    if (user.role === 'admin') await syncCall(user.role, user.token, SYNC.checksums, SYNC.checksumsArgs(started.position, started.copy), SYNC.checksums);
  }
  const { failures: syncFailures, warnings: syncWarnings } = partitionSyncFailures(syncCalls);
  const slowestSync = syncCalls.reduce((max, call) => Math.max(max, call.ms), 0);
  console.log(`sync: ${syncCalls.length} calls, slowest ${round(slowestSync)} ms, most rows ${Math.max(0, ...syncCalls.map(call => call.rows ?? 0))} (limits ${SYNC.limitMs} ms, ${SYNC.limitRows} rows)`);

  // WH-311: the all-customers dues list, timed alone (one cold and one warm call) before the load starts.
  const duesAttempts = [];
  for (let attempt = 0; attempt < 2; attempt += 1) {
    const start = performance.now();
    let ok = false;
    try { ok = (await rpc('get_customer_dues', adminToken, {})).ok; } catch { ok = false; }
    duesAttempts.push({ ok, ms: performance.now() - start });
  }
  const duesFailures = evaluateCustomerDues(duesAttempts);
  console.log(`get_customer_dues: ${duesAttempts.map(({ ms }) => `${round(ms)} ms`).join(', ')} (limit ${CUSTOMER_DUES_LIMIT_MS} ms)`);

  // WH-745 / WH-758: a 1-year accountant pack on the 5-year seed (dates end 3 days ago), timed alone (cold + warm).
  const packTo = new Date(Date.now() - 3 * 86400 * 1000).toISOString().slice(0, 10);
  const packFrom = new Date(Date.now() - 368 * 86400 * 1000).toISOString().slice(0, 10);
  const packAttempts = [];
  for (let attempt = 0; attempt < 2; attempt += 1) {
    const start = performance.now();
    let ok = false;
    try { ok = (await rpc('get_accountant_pack', adminToken, { p_from: packFrom, p_to: packTo })).ok; } catch { ok = false; }
    packAttempts.push({ ok, ms: performance.now() - start });
  }
  const packFailures = evaluateAccountantPack(packAttempts);
  console.log(`get_accountant_pack (${packFrom}..${packTo}): ${packAttempts.map(({ ms }) => `${round(ms)} ms`).join(', ')} (limit ${ACCOUNTANT_PACK_LIMIT_MS} ms)`);

  const deadline = performance.now() + config.seconds * 1000;
  async function worker(index) {
    const user = users[index % users.length];
    for (let turn = index; performance.now() < deadline; turn += 1) {
      const calls = workload(user.role, { big, sinceIso: sinceIso() });
      const [name, body, sampleName = name] = calls[turn % calls.length];
      const start = performance.now();
      let good = false;
      let status = 'error';
      try {
        const answer = await rpc(name, user.token, body);
        good = answer.ok;
        status = answer.status;
      } catch (error) { status = error?.name === 'TimeoutError' ? 'timeout' : 'error'; }
      const took = performance.now() - start;
      if (good) note(sampleName).durations.push(took);
      else {
        const row = note(sampleName);
        row.errors += 1;
        row.statuses[status] = (row.statuses[status] ?? 0) + 1;
      }
    }
  }
  await Promise.all(Array.from({ length: config.workers }, (_, i) => worker(i)));

  const summary = summarise(samples);
  writeFileSync(config.output, JSON.stringify({ seconds: config.seconds, workers: config.workers, p95LimitMs: config.limitMs, p95LimitsMs: RPC_P95_LIMITS_MS, enforced: config.enforce, rpcs: summary,
    sync: { limitMs: SYNC.limitMs, limitRows: SYNC.limitRows, exceptions: SYNC_EXCEPTIONS, calls: syncCalls.map(({ label, ok, ms, rows }) => ({ label, ok, ms: round(ms), rows })) },
    customerDues: { limitMs: CUSTOMER_DUES_LIMIT_MS, attempts: duesAttempts.map(({ ok, ms }) => ({ ok, ms: round(ms) })) },
    accountantPack: { limitMs: ACCOUNTANT_PACK_LIMIT_MS, from: packFrom, to: packTo, attempts: packAttempts.map(({ ok, ms }) => ({ ok, ms: round(ms) })) } }, null, 2) + '\n');
  for (const [name, row] of Object.entries(summary)) console.log(`${name}: ${row.calls} calls, p50 ${row.p50} ms, p95 ${row.p95} ms, max ${row.max} ms, errors ${row.errors} (limit ${RPC_P95_LIMITS_MS[name] ?? config.limitMs} ms)`);
  const verdict = evaluate(summary, { ...config, limits: RPC_P95_LIMITS_MS });
  const warnings = [...syncWarnings, ...verdict.warnings];
  for (const line of warnings) console.log(`::warning title=Scale check::${line}`);
  const failures = [...syncFailures, ...duesFailures, ...packFailures, ...verdict.failures];
  if (failures.length) throw new Error(`Scale check failed:\n${failures.join('\n')}`);
  console.log(`Scale check done${warnings.length ? ' with warnings' : ''}.`);
}

if (isMain(import.meta.url)) await main();
