import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, writeFileSync, rmSync, readFileSync, statSync, openSync, writeSync, fsyncSync, closeSync, renameSync, unlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import * as W from '../scripts/watch.mjs';
import {
  DEFAULT_OUT_OF_RANGE_MINUTES, DEFAULT_SILENT_MINUTES, ENDED_MAX_AGE_MS, ENDED_PER_POST, ENDED_SINCE_SQL,
  SENSOR_ALERTS_SQL, droppedFromLog, droppedSummary, endedExcursions, rangeState, readingsGap, sensorAlertMinutes, sensorAlerts, settledThrough,
} from '../scripts/sensor-alerts.mjs';

// WH-118: per-sensor alerts (outside its limits for 15 minutes, silent for 30 minutes while its hub is up) and the daily alert for readings
// the sensor bridge dropped. Pure functions first, then the two checks of scripts/watch.mjs against a fake compose.
const NOW = Date.parse('2026-11-07T10:00:00Z');
// Readings every 5 minutes, newest first, from a list of temperatures oldest first: the newest is age 0.
const series = temps => temps.map((t, i) => ({ t, age_s: (temps.length - 1 - i) * 300 })).reverse();
const MIN = 60;

test('the settings: 15 and 30 minutes unless a whole number from 1 to 1440 is set', () => {
  assert.deepEqual([DEFAULT_OUT_OF_RANGE_MINUTES, DEFAULT_SILENT_MINUTES], [15, 30]);
  assert.deepEqual(sensorAlertMinutes({}), { outMinutes: 15, silentMinutes: 30 });
  assert.deepEqual(sensorAlertMinutes({ WAREHOUSE_SENSOR_OUT_OF_RANGE_MINUTES: '10', WAREHOUSE_SENSOR_SILENT_MINUTES: ' 45 ' }), { outMinutes: 10, silentMinutes: 45 });
  for (const bad of ['0', '1441', '-5', '1.5', 'abc', '', '99999', '1e2']) {
    assert.deepEqual(sensorAlertMinutes({ WAREHOUSE_SENSOR_OUT_OF_RANGE_MINUTES: bad, WAREHOUSE_SENSOR_SILENT_MINUTES: bad }), { outMinutes: 15, silentMinutes: 30 }, bad);
  }
  assert.equal(sensorAlertMinutes({ WAREHOUSE_SENSOR_OUT_OF_RANGE_MINUTES: '1440' }).outMinutes, 1440);
});

test('rangeState: raised after 15 minutes outside, not before; a short stretch outside never raises', () => {
  const inside = Array(6).fill(4);
  assert.equal(rangeState(series(inside), 2, 8, 900).raised, false);
  // 4 readings outside (15 minutes from first to last): raised
  assert.equal(rangeState(series([4, 4, 9, 9, 9, 9]), 2, 8, 900).raised, true);
  // 3 readings outside (10 minutes): not yet
  assert.equal(rangeState(series([4, 4, 4, 9, 9, 9]), 2, 8, 900).raised, false);
  // a spike that ends: never raised
  assert.equal(rangeState(series([4, 9, 9, 4, 4, 4]), 2, 8, 900).raised, false);
  const raised = rangeState(series([4, 4, 9, 9, 9, 9, 9]), 2, 8, 900);
  assert.equal(raised.raised, true);
  assert.equal(raised.outSinceAge, 1200, 'the stretch started at the first reading outside');
  assert.equal(raised.newest.t, 9);
});

test('rangeState: clears after 15 minutes inside again; a short return inside does not clear it; either limit alone works', () => {
  assert.equal(rangeState(series([9, 9, 9, 9, 4, 4]), 2, 8, 900).raised, true, '5 minutes back inside: still raised');
  assert.equal(rangeState(series([9, 9, 9, 9, 4, 4, 4, 4]), 2, 8, 900).raised, false, '15 minutes back inside: cleared');
  assert.equal(rangeState(series([4, 4, 1, 1, 1, 1]), 2, null, 900).raised, true, 'only a lowest limit');
  assert.equal(rangeState(series([4, 4, 1, 1, 1, 1]), null, 8, 900).raised, false, 'only a highest limit: 1 is inside');
  assert.deepEqual(rangeState([], 2, 8, 900), { raised: false, outSinceAge: null, newest: null });
});

const device = (extra = {}) => ({ id: 'd1', name: 'Chamber 1 sensor', location: 'Chamber 1', lo: 2, hi: 8, reading_age_s: 60, hub_online: true, hub_age_s: 30, readings: series([4, 4, 4, 4]), ...extra });
const alertsOf = (devices, extra = {}) => sensorAlerts({ devices, nowMs: NOW, outMinutes: 15, silentMinutes: 30, limitSeconds: 600, ...extra });

test('sensorAlerts: a sensor that is fine raises nothing; one outside its limits for 15 minutes raises sensor_range:<id> naming the limit', () => {
  assert.deepEqual(alertsOf([device()]), []);
  const [alert] = alertsOf([device({ readings: series([4, 4, 9.5, 9.5, 9.5, 9.5]) })]);
  assert.equal(alert.id, 'sensor_range:d1');
  assert.match(alert.summary, /^Temperature alarm: Chamber 1 sensor \(Chamber 1\) reads 9\.5 C, above its highest limit 8 C$/);
  assert.equal(alert.detail, 'Outside its limits since 07-11-2026 15:15 India time; newest reading 9.5 C at 07-11-2026 15:30 India time. Limits 2 to 8 C; alerts after 15 minutes outside, clears after 15 minutes inside.');
  assert.equal(alert.repeatHours, 24 * 365, 'posted once');
  const [low] = alertsOf([device({ lo: 2, hi: null, readings: series([4, 4, 1, 1, 1, 1]) })]);
  assert.match(low.summary, /below its lowest limit 2 C/);
  assert.equal(alertsOf([device({ lo: null, hi: null, readings: series([99, 99, 99, 99, 99, 99]) })]).length, 0, 'a sensor with no limits has no range alert');
  assert.equal(alertsOf([device({ readings: series([4, 4, 9, 9, 9, 9]) })], { outMinutes: 20 }).length, 0, 'the setting moves the threshold');
});

test('sensorAlerts: silent for 30 minutes while its hub is up; a down hub is the sensors_stale alert\'s business', () => {
  assert.equal(alertsOf([device({ reading_age_s: 29 * MIN + 59 })]).length, 0);
  const [alert] = alertsOf([device({ reading_age_s: 30 * MIN })]);
  assert.equal(alert.id, 'sensor_silent:d1');
  assert.match(alert.summary, /^Sensor silent: Chamber 1 sensor \(Chamber 1\) sent no reading for 30 minutes$/);
  assert.match(alert.detail, /^Last reading at 07-11-2026 15:00 India time; its hub is online\. /);
  assert.equal(alertsOf([device({ reading_age_s: 3600, hub_online: false })]).length, 0, 'hub offline');
  assert.equal(alertsOf([device({ reading_age_s: 3600, hub_age_s: 601 })]).length, 0, 'hub not heard from within the limit');
  assert.equal(alertsOf([device({ reading_age_s: 3600, hub_online: null })]).length, 0, 'unknown hub state');
  assert.equal(alertsOf([device({ reading_age_s: 20 * MIN })], { silentMinutes: 10 }).length, 1, 'the setting moves the threshold');
});

test('sensorAlerts: one alert id per sensor and kind', () => {
  const alerts = alertsOf([device({ id: 'a', reading_age_s: 4000 }), device({ id: 'b', reading_age_s: 4000, readings: series([9, 9, 9, 9, 9, 9]) }), device({ id: 'c' })]);
  assert.deepEqual(alerts.map(a => a.id).sort(), ['sensor_range:b', 'sensor_silent:a', 'sensor_silent:b']);
});

test('droppedFromLog and droppedSummary read the bridge\'s readings_dropped lines', () => {
  assert.deepEqual(droppedFromLog(''), { total: 0, byReason: {} });
  assert.deepEqual(droppedFromLog(undefined), { total: 0, byReason: {} });
  const log = ['event=started', 'event=readings_dropped reason=queue_full hub=h1 dropped=3', 'x event=readings_dropped reason=too_old hub=h2 dropped=2',
    'event=readings_dropped reason=queue_full hub=h1 dropped=4', 'event=readings_dropped reason=bad hub=h1 dropped=abc'].join('\n');
  const found = droppedFromLog(log);
  assert.deepEqual(found, { total: 9, byReason: { queue_full: 7, too_old: 2 } });
  assert.equal(droppedSummary(found), 'Sensor bridge dropped 9 readings in the last 24 hours (7 queue full; 2 too old)');
  assert.equal(droppedSummary({ total: 1, byReason: { too_old: 1 } }), 'Sensor bridge dropped 1 reading in the last 24 hours (1 too old)');
});

// ---- the checks of watch.mjs ----
function world({ sensors = true, hubs = 'h1', db = 0, query = { status: 0, stdout: '[]' }, logs = { status: 0, stdout: '' } } = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'warehouse-sensor-alerts-'));
  const state = join(dir, 'state');
  mkdirSync(join(state, 'public'), { recursive: true });
  mkdirSync(join(state, 'config'), { recursive: true });
  writeFileSync(join(state, 'public/instance.json'), JSON.stringify({ capabilities: { sensors, printing: false, payments: false } }));
  writeFileSync(join(state, 'config/compose.env'), `GATEWAY_HTTP_PORT=18000\nSENSOR_BRIDGE_HUBS=${hubs}\n`);
  const calls = [];
  const deps = {
    state, root: dir, env: {}, now: () => NOW,
    readText: path => { try { return readFileSync(path, 'utf8'); } catch { return null; } },
    run: (command, args) => {
      const line = `${command} ${args.join(' ')}`;
      calls.push(line);
      if (line.includes('pg_isready')) return { status: db, stdout: '', stderr: '' };
      if (line.includes('psql')) return { stderr: '', ...query };
      if (line.includes('logs')) return { stderr: '', ...logs };
      return { status: 1, stdout: '', stderr: 'unexpected' };
    },
  };
  return { calls, ctx: W.makeContext(deps, W.freshState(NOW)), clean: () => rmSync(dir, { recursive: true, force: true }) };
}

test('checkSensorAlerts: off without the sensors capability; not judged when the database is down or unreadable; failing alerts are immediate', () => {
  for (const options of [{ sensors: false }]) {
    const w = world(options);
    try { assert.deepEqual(W.checkSensorAlerts(w.ctx), []); assert.equal(w.calls.length, 0); } finally { w.clean(); }
  }
  for (const options of [{ db: 1 }, { query: { status: 1, stdout: '' } }, { query: { status: 0, stdout: 'not json' } }, { query: { status: 0, stdout: '{"a":1}' } }]) {
    const w = world(options);
    try { assert.equal(W.checkSensorAlerts(w.ctx), null, JSON.stringify(options)); } finally { w.clean(); }
  }
  const w = world({ query: { status: 0, stdout: JSON.stringify([device({ reading_age_s: 4000 })]) } });
  try {
    const results = W.checkSensorAlerts(w.ctx);
    assert.deepEqual(results.map(r => [r.check, r.id, r.ok, r.immediate, r.repeatHours]), [['sensor_alerts', 'sensor_silent:d1', false, true, 24 * 365]]);
    const none = world({ query: { status: 0, stdout: '[]' } });
    try { assert.deepEqual(W.checkSensorAlerts(none.ctx), []); } finally { none.clean(); }
  } finally { w.clean(); }
});

test('checkSensorDrops: only with sensors on and a bridge of this project; the last 24 hours of its log; a daily immediate alert', () => {
  for (const options of [{ sensors: false }, { hubs: '' }, { hubs: '   ' }]) {
    const w = world(options);
    try { assert.deepEqual(W.checkSensorDrops(w.ctx), [], JSON.stringify(options)); assert.equal(w.calls.length, 0); } finally { w.clean(); }
  }
  const unreadable = world({ logs: { status: 1, stdout: '' } });
  try { assert.equal(W.checkSensorDrops(unreadable.ctx), null); } finally { unreadable.clean(); }
  const clean = world({ logs: { status: 0, stdout: 'event=posted ok\n' } });
  try {
    assert.deepEqual(W.checkSensorDrops(clean.ctx).map(r => [r.id, r.ok]), [['sensor_dropped', true]]);
    assert.match(clean.calls.at(-1), /--profile sensors logs --since 24h --no-color --no-log-prefix sensor-bridge$/);
  } finally { clean.clean(); }
  const dropped = world({ logs: { status: 0, stdout: 'event=readings_dropped reason=queue_full hub=h1 dropped=5\n' } });
  try {
    const [r] = W.checkSensorDrops(dropped.ctx);
    assert.deepEqual([r.id, r.ok, r.immediate, r.repeatHours], ['sensor_dropped', false, true, 24]);
    assert.equal(r.summary, 'Sensor bridge dropped 5 readings in the last 24 hours (5 queue full)');
  } finally { dropped.clean(); }
});

test('both checks are registered, and their alerts go to the sensor webhook', () => {
  assert.ok(W.CHECKS.some(([name, fn]) => name === 'sensor_alerts' && fn === W.checkSensorAlerts));
  assert.ok(W.CHECKS.some(([name, fn]) => name === 'sensor_dropped' && fn === W.checkSensorDrops));
  for (const id of ['sensor_range:d1', 'sensor_silent:abc', 'sensor_dropped', 'check_error:sensor_alerts', 'check_error:sensor_dropped']) assert.equal(W.isSensorAlert(id), true, id);
  for (const id of ['sensor_range', 'sensor_silent', 'sensor_dropped_x', 'service_down:db']) assert.equal(W.isSensorAlert(id), false, id);
});

test('a new episode after a recovery whose clear was never posted starts at once (the old repeat time does not hold it back)', () => {
  const data = W.freshState(NOW);
  const failing = [{ check: 'c', id: 'x_bad', ok: false, summary: 'bad', detail: '', immediate: true, repeatHours: 8760 }];
  const ran = new Set(['c']);
  assert.deepEqual(W.evaluate(data, failing, ran, NOW).start.map(l => l.id), ['x_bad']);
  data.alerts.x_bad.lastSent = NOW;                        // posted
  assert.deepEqual(W.evaluate(data, failing, ran, NOW + 60000).start, [], 'not posted again within its repeat time');
  W.evaluate(data, [{ ...failing[0], ok: true }], ran, NOW + 120000);   // recovered; the clear is pending (not yet posted)
  assert.equal(data.alerts.x_bad.clearPending, true);
  const again = W.evaluate(data, failing, ran, NOW + 180000);           // fails again before the clear was posted
  assert.deepEqual(again.start.map(l => l.id), ['x_bad'], 'a new episode posts at once');
  assert.equal(data.alerts.x_bad.clearPending, false);
});

// ---- WH-713: cold room alerts during the nightly backup & ended excursions ----

test('WH-713: PASS_SAFE_CHECKS includes both sensors_stale and sensor_alerts', () => {
  assert.equal(W.PASS_SAFE_CHECKS.includes('sensors_stale'), true);
  assert.equal(W.PASS_SAFE_CHECKS.includes('sensor_alerts'), true);
});

test('WH-713: evaluate honours hold (standing alert kept, nothing cleared or started)', () => {
  const data = W.freshState(NOW);
  const ran = new Set(['sensor_alerts']);
  // First raise a standing range alert
  const raise = W.evaluate(data, [{ check: 'sensor_alerts', id: 'sensor_range:d1', ok: false, summary: 'warm', detail: '', immediate: true, repeatHours: 8760 }], ran, NOW);
  assert.deepEqual(raise.start.map(a => a.id), ['sensor_range:d1']);
  data.alerts['sensor_range:d1'].lastSent = NOW;
  data.alerts['sensor_range:d1'].via = 'sensors';
  const before = structuredClone(data.alerts['sensor_range:d1']);

  // Hold leaves standing alert untouched and does not emit start, repeat, or clear
  const held = W.evaluate(data, [{ check: 'sensor_alerts', id: 'sensor_range:d1', ok: true, summary: '', detail: '', hold: true }], ran, NOW + 10 * 60000);
  assert.deepEqual([held.start, held.repeat, held.clear], [[], [], []]);
  assert.deepEqual(data.alerts['sensor_range:d1'], before);

  // Hold on an unknown sensor does not create an alert entry either
  W.evaluate(data, [{ check: 'sensor_alerts', id: 'sensor_silent:d2', ok: true, summary: '', detail: '', hold: true }], ran, NOW + 10 * 60000);
  assert.equal(data.alerts['sensor_silent:d2'], undefined);
});

test('WH-713: readingsGap detects stopped backup, recent service restart, and arriving batches', () => {
  const limitSeconds = 960; // 16 min
  const base = { reading_age_s: 2000, hub_age_s: 1200, batch_age_s: null };
  // Backup holds the feed stopped
  assert.equal(readingsGap(base, { nowMs: NOW, feed: { held: true, sinceMs: null }, limitSeconds }), 'stopped');
  // Services restarted 5 min ago, hub has not reported since (20 min ago)
  assert.equal(readingsGap(base, { nowMs: NOW, feed: { held: false, sinceMs: NOW - 5 * 60000 }, limitSeconds }), 'stopped');
  // Services restarted 5 min ago, hub HAS reported since (2 min ago) -> not stopped
  assert.equal(readingsGap({ ...base, hub_age_s: 120 }, { nowMs: NOW, feed: { held: false, sinceMs: NOW - 5 * 60000 }, limitSeconds }), null);
  // Services restarted 20 min ago (>= limitSeconds) -> grace window over
  assert.equal(readingsGap(base, { nowMs: NOW, feed: { held: false, sinceMs: NOW - 20 * 60000 }, limitSeconds }), null);
  // Arriving batch: reading older than limit and stored just now (< 120 s)
  assert.equal(readingsGap({ ...base, batch_age_s: 30 }, { nowMs: NOW, feed: null, limitSeconds }), 'arriving');
  // Boundary: batch_age_s === 120 is not "just stored"
  assert.equal(readingsGap({ ...base, batch_age_s: 120 }, { nowMs: NOW, feed: null, limitSeconds }), null);
  // Reading newer than limit is never 'arriving'
  assert.equal(readingsGap({ ...base, reading_age_s: 900, batch_age_s: 10 }, { nowMs: NOW, feed: null, limitSeconds }), null);
});

test('WH-713: sensorAlerts during backup stop / bridge catch-up holds silence and keeps standing range, but still posts out-of-range and pre-stop silence', () => {
  const limitSeconds = 960;
  // During backup stop: quiet sensor (40 min, hub seen 25 min ago so gap 15 min <= 16 min limit) is held, not posted as silent
  const quietDuringStop = alertsOf(
    [device({ reading_age_s: 40 * MIN, hub_age_s: 25 * MIN, readings: series([4, 4, 4, 4]) })],
    { limitSeconds, feed: { held: true, sinceMs: null } },
  );
  assert.deepEqual(quietDuringStop, [{ id: 'sensor_silent:d1', hold: true }]);

  // During bridge catch-up ('arriving'): quiet sensor is held
  const quietArriving = alertsOf(
    [device({ reading_age_s: 40 * MIN, hub_age_s: 60, batch_age_s: 15, readings: series([4, 4, 4, 4]) })],
    { limitSeconds, feed: null },
  );
  assert.deepEqual(quietArriving, [{ id: 'sensor_silent:d1', hold: true }]);

  // During backup stop: room whose readings were outside for >=15 min IS still posted
  const warmDuringStop = alertsOf(
    [device({ reading_age_s: 20 * MIN, hub_age_s: 10 * MIN, readings: [{ t: 10, age_s: 20 * MIN }, { t: 10, age_s: 25 * MIN }, { t: 10, age_s: 30 * MIN }, { t: 10, age_s: 35 * MIN }] })],
    { limitSeconds, feed: { held: true, sinceMs: null } },
  );
  assert.equal(warmDuringStop.length, 1);
  assert.equal(warmDuringStop[0].id, 'sensor_range:d1');
  assert.equal(warmDuringStop[0].hold, undefined);
  assert.match(warmDuringStop[0].summary, /reads 10 C, above its highest limit 8 C/);

  // During arriving batch: a range alert only raised by elapsed clock (single old warm reading) is held, not fired
  const singleOldWarm = alertsOf(
    [device({ reading_age_s: 25 * MIN, hub_age_s: 60, batch_age_s: 10, readings: [{ t: 10, age_s: 25 * MIN }, { t: 4, age_s: 30 * MIN }] })],
    { limitSeconds, feed: null },
  );
  assert.deepEqual(singleOldWarm, [{ id: 'sensor_range:d1', hold: true }]);

  // Already quiet > 16 min before hub last reported (reading_age_s - hub_age_s = 1200 > 960): STILL alerted even during backup stop
  const quietBefore = alertsOf(
    [device({ reading_age_s: 35 * MIN, hub_age_s: 15 * MIN, readings: series([4, 4, 4, 4]) })],
    { limitSeconds, feed: { held: true, sinceMs: null } },
  );
  assert.equal(quietBefore.length, 1);
  assert.equal(quietBefore[0].id, 'sensor_silent:d1');
  assert.equal(quietBefore[0].hold, undefined);

  // Dead hub: no silence alert of its own (sensors_stale handles it)
  const deadHub = alertsOf(
    [device({ reading_age_s: 45 * MIN, hub_online: false, hub_age_s: 45 * MIN, readings: series([4, 4, 4, 4]) })],
    { limitSeconds, feed: null },
  );
  assert.deepEqual(deadHub, []);
});

test('WH-713: readingsFeed checks passHolds, stopped services, backup owner liveness, and container starts', () => {
  const bootId = '11111111-2222-3333-4444-555555555555';
  const makeFeedCtx = ({ passHolds = true, containers = [], maintenance = false, pidRunning = false, throws = false } = {}) => {
    const dir = mkdtempSync(join(tmpdir(), 'warehouse-feed-'));
    const state = join(dir, 'state');
    const proc = join(dir, 'proc');
    mkdirSync(join(state, 'config'), { recursive: true });
    mkdirSync(join(proc, 'sys/kernel/random'), { recursive: true });
    writeFileSync(join(proc, 'sys/kernel/random/boot_id'), `${bootId}\n`);
    if (maintenance) {
      writeFileSync(join(state, 'config/maintenance'), 'backup\n');
      writeFileSync(join(state, 'config/maintenance-owner'), `backup 4242 2026-11-07T09:50:00Z ${bootId}\n`);
    }
    if (pidRunning) {
      mkdirSync(join(proc, '4242'), { recursive: true });
      writeFileSync(join(proc, '4242/cmdline'), 'bash\0/opt/warehouse/scripts/backup.sh\0');
    }
    const deps = {
      state, root: dir, proc, env: {}, now: () => NOW,
      readText: path => { try { return readFileSync(path, 'utf8'); } catch { return null; } },
      run: () => {
        if (throws) throw new Error('docker unavailable');
        return { status: 0, stdout: '', stderr: '' };
      },
    };
    const ctx = W.makeContext(deps, W.freshState(NOW));
    ctx.passHolds = passHolds;
    ctx.containers = () => { if (throws) throw new Error('docker unavailable'); return containers; };
    return { ctx, clean: () => rmSync(dir, { recursive: true, force: true }) };
  };

  const tOld = new Date(NOW - 3600000).toISOString();
  const tNew = new Date(NOW - 120000).toISOString();
  const tFuture = new Date(NOW + 120000).toISOString();

  // Not held when passHolds is false
  const f1 = makeFeedCtx({ passHolds: false, maintenance: true, pidRunning: true, containers: [{ service: 'gateway', status: 'exited', restartCount: 0, startedAt: tOld }] });
  try { assert.equal(W.readingsFeed(f1.ctx).held, false); } finally { f1.clean(); }

  // Held when passHolds is true, gateway exited, and backup owner alive
  const f2 = makeFeedCtx({ passHolds: true, maintenance: true, pidRunning: true, containers: [{ service: 'gateway', status: 'exited', restartCount: 0, startedAt: tOld }, { service: 'db', status: 'running', restartCount: 0, startedAt: tOld }] });
  try { assert.deepEqual(W.readingsFeed(f2.ctx), { held: true, sinceMs: Date.parse(tOld) }); } finally { f2.clean(); }

  // NOT held when backup process is gone (services stuck down must be alerted)
  const f3 = makeFeedCtx({ passHolds: true, maintenance: true, pidRunning: false, containers: [{ service: 'gateway', status: 'exited', restartCount: 0, startedAt: tOld }] });
  try { assert.equal(W.readingsFeed(f3.ctx).held, false); } finally { f3.clean(); }

  // sinceMs ignores restarted containers (restartCount > 0) and future start times (> 1 min ahead)
  const f4 = makeFeedCtx({
    passHolds: false,
    containers: [
      { service: 'gateway', status: 'running', restartCount: 0, startedAt: tOld },
      { service: 'rest', status: 'running', restartCount: 0, startedAt: tNew },
      { service: 'functions', status: 'running', restartCount: 2, startedAt: new Date(NOW - 10000).toISOString() },
      { service: 'db', status: 'running', restartCount: 0, startedAt: tFuture },
    ],
  });
  try { assert.deepEqual(W.readingsFeed(f4.ctx), { held: false, sinceMs: Date.parse(tNew) }); } finally { f4.clean(); }

  // Docker listing failure returns { held: false, sinceMs: null }
  const f5 = makeFeedCtx({ throws: true });
  try { assert.deepEqual(W.readingsFeed(f5.ctx), { held: false, sinceMs: null }); } finally { f5.clean(); }
});

test('WH-713: endedExcursions posts >=15 min excursion with worst reading and times; merges short inside gaps; skips 10 min, old, muted/inactive, already told', () => {
  const iso = min => new Date(NOW + min * 60000).toISOString();
  const baseSensor = (stretches, extra = {}) => ({ id: 's1', name: 'Room A', location: 'Chamber 1', active: true, stretches, ...extra });
  const stretch = (fromMin, toMin, extra = {}) => ({
    kind: 'too_warm', from: iso(fromMin), to: toMin === null ? null : iso(toMin),
    worst: 11.5, limit: 8, beyond: 3.5, alert: null,
    last_out: iso(toMin === null ? fromMin + 20 : toMin - 1),
    inside_to: toMin === null ? null : iso(toMin + 20),
    ...extra,
  });

  // 20-minute warm excursion that started and ended before this check
  const [res1] = endedExcursions({
    sensors: [baseSensor([stretch(-60, -40)])],
    nowMs: NOW, since: NOW - 120 * 60000, outMinutes: 15,
  });
  assert.equal(res1.ended.length, 1);
  assert.equal(res1.ended[0].id, 'sensor_range:s1');
  assert.equal(res1.ended[0].sensor, 's1');
  assert.equal(res1.ended[0].from, Date.parse(iso(-60)));
  assert.match(res1.ended[0].summary, /Room A/);
  assert.match(res1.ended[0].summary, /Chamber 1/);
  assert.match(res1.ended[0].summary, /11\.5/);
  assert.match(res1.ended[0].summary, /8/);
  assert.equal(res1.ended[0].detail, 'Outside its limits from 07-11-2026 14:30 to 07-11-2026 14:50 India time. No alert could be sent at the time.');

  // Cold excursion picks lowest reading and limit
  const [cold] = endedExcursions({
    sensors: [baseSensor([stretch(-60, -40, { kind: 'too_cold', worst: -1.5, limit: 2, beyond: 3.5 })])],
    nowMs: NOW, since: NOW - 120 * 60000, outMinutes: 15,
  });
  assert.match(cold.ended[0].summary, /-1\.5/);
  assert.match(cold.ended[0].summary, /2/);

  // Two parts with only a 5-min gap inside merge into one excursion keeping the worst `beyond`
  const [merged] = endedExcursions({
    sensors: [baseSensor([
      stretch(-90, -70, { worst: 10, beyond: 2, inside_to: iso(-65) }),
      stretch(-64, -44, { worst: 13.2, beyond: 5.2, inside_to: iso(-20) }),
    ])],
    nowMs: NOW, since: NOW - 120 * 60000, outMinutes: 15,
  });
  assert.equal(merged.ended.length, 1);
  assert.equal(merged.ended[0].parts.length, 2);
  assert.match(merged.ended[0].summary, /13\.2/);
  assert.equal(merged.ended[0].detail, 'Outside its limits from 07-11-2026 14:00 to 07-11-2026 14:46 India time. No alert could be sent at the time.');

  // 10-minute excursion (last_out - from < 15 min): NOT posted
  const [short] = endedExcursions({
    sensors: [baseSensor([stretch(-60, -50, { last_out: iso(-50) })])],
    nowMs: NOW, since: NOW - 120 * 60000, outMinutes: 15,
  });
  assert.equal(short.ended.length, 0);

  // Inactive sensor: NOT posted
  const [inactive] = endedExcursions({
    sensors: [baseSensor([stretch(-60, -40)], { active: false })],
    nowMs: NOW, since: NOW - 120 * 60000, outMinutes: 15,
  });
  assert.equal(inactive.ended.length, 0);

  // Stretch already marked 'posted' or 'no_channel' (e.g. lost state file): NOT posted again
  for (const state of ['posted', 'no_channel']) {
    const [already] = endedExcursions({
      sensors: [baseSensor([stretch(-60, -40, { alert: state })])],
      nowMs: NOW, since: NOW - 120 * 60000, outMinutes: 15,
    });
    assert.equal(already.ended.length, 0, `alert=${state}`);
  }

  // Ended at or before `since`: NOT posted
  const [old] = endedExcursions({
    sensors: [baseSensor([stretch(-60, -40)])],
    nowMs: NOW, since: Date.parse(iso(-40)), outMinutes: 15,
  });
  assert.equal(old.ended.length, 0);
});

test('WH-713: settledThrough holds back through before pending/open untold excursions and advances to last when settled', () => {
  // Pending ended excursion stops through at pending.from - 1
  assert.equal(settledThrough({ last: 5000, open: null, live: [], ended: [{ from: 2000, done: true }, { from: 3000, done: false }] }, false), 2999);
  // All ended done, untold open excursion without standing live alert stops at open - 1
  assert.equal(settledThrough({ last: 5000, open: 4000, live: [], ended: [{ from: 2000, done: true }] }, false), 3999);
  // Open excursion covered by standing live alert advances to last
  assert.equal(settledThrough({ last: 5000, open: 4000, live: [{ device_id: 's1' }], ended: [] }, true), 5000);
  // Nothing pending or open advances to last
  assert.equal(settledThrough({ last: 5000, open: null, live: [], ended: [{ from: 2000, done: true }] }, false), 5000);
});

test('WH-713: normalizeState validates sensorsEnded and keeps valid timestamps', () => {
  const fresh = W.normalizeState({}, NOW, () => {});
  assert.equal(fresh.sensorsEnded, null);

  const valid = { since: NOW - 3600000, through: { s1: NOW - 1800000 }, named: { s1: NOW - 900000 } };
  assert.deepEqual(W.normalizeState({ sensorsEnded: valid }, NOW, () => {}).sensorsEnded, valid);
  assert.equal(W.normalizeState({ sensorsEnded: null }, NOW, () => {}).sensorsEnded, null);

  for (const bad of [
    'nope',
    { since: 'bad', through: {}, named: {} },
    { since: NOW, through: [], named: {} },
    { since: NOW, through: { s1: 'not-a-number' }, named: {} },
    { since: NOW, through: {}, named: { s1: NaN } },
  ]) {
    const logs = [];
    const out = W.normalizeState({ sensorsEnded: bad }, NOW, msg => logs.push(msg));
    assert.equal(out.sensorsEnded, null, JSON.stringify(bad));
    assert.ok(logs.some(m => m.includes('sensorsEnded')), JSON.stringify(bad));
  }
});

test('WH-713: ENDED_SINCE_SQL caps first-run lookback at 24 hours; formatAlerts puts ended excursions under CLEARED with detail', () => {
  assert.match(ENDED_SINCE_SQL, /greatest\(s\.recorded_through,\s*now\(\)\s*-\s*interval '24 hours'\)/);
  assert.equal(ENDED_MAX_AGE_MS, 31 * 24 * 60 * 60 * 1000);
  assert.equal(ENDED_PER_POST, 20);

  const msg = W.formatAlerts({
    start: [], repeat: [], clear: [{ summary: 'Regular clear' }],
    ended: [{ summary: 'Temperature alarm: Room A reads 12 C, above its highest limit 8 C', detail: 'Outside its limits since 2026-11-07 09:00 UTC; back inside its limits since 2026-11-07 09:20 UTC.' }],
  }, 'Test Cold Store', {}, [], 'sensors');
  assert.equal(msg.sections.length, 1);
  assert.equal(msg.sections[0].heading, 'CLEARED');
  assert.equal(msg.sections[0].lines[0], '- Regular clear');
  assert.match(msg.sections[0].lines[1], /09:00 UTC/);
  assert.match(msg.sections[0].lines[1], /09:20 UTC/);
});

test('WH-713: runOnce caps ended excursions at 20 per message, skips muted sensors, prevents double-post across concurrent runs, and releases claim on Slack failure', async () => {
  const sensorId = '11111111-1111-4111-8111-111111111111';
  const iso = min => new Date(NOW + min * 60000).toISOString();
  const makeEndedWorld = ({ stretches, mutes = {}, initialState = null, slackFn = async () => 200 } = {}) => {
    const dir = mkdtempSync(join(tmpdir(), 'warehouse-wh713-run-'));
    const state = join(dir, 'state');
    const proc = join(dir, 'proc');
    mkdirSync(join(state, 'public'), { recursive: true });
    mkdirSync(join(state, 'config'), { recursive: true });
    mkdirSync(proc, { recursive: true });
    writeFileSync(join(state, 'public/instance.json'), JSON.stringify({ capabilities: { sensors: true, printing: false, payments: false } }));
    writeFileSync(join(state, 'config/compose.env'), 'GATEWAY_HTTP_PORT=18000\nSENSOR_BRIDGE_HUBS=h1\n');
    writeFileSync(join(state, 'config/slack-webhook-url'), 'https://hooks.slack.com/services/T00000000/B00000000/TESTTOKEN\n', { mode: 0o600 });
    if (Object.keys(mutes).length) writeFileSync(join(state, 'config/watch-mutes.json'), JSON.stringify({ all: null, ids: mutes }));
    if (initialState) writeFileSync(join(state, 'config/watch-state.json'), JSON.stringify(initialState));
    const posted = [];
    const deps = {
      state, root: dir, proc, env: {}, now: () => NOW,
      readText: path => { try { return readFileSync(path, 'utf8'); } catch { return null; } },
      post: async (_url, text) => {
        const status = await slackFn(text);
        if (status >= 200 && status < 300) posted.push(text);
        return status;
      },
      run: (_cmd, args, opts) => {
        const line = args.join(' ');
        if (line.includes('pg_isready')) return { status: 0, stdout: '', stderr: '' };
        if (line.includes('refresh_sensor_stretches')) return { status: 0, stdout: '', stderr: '' };
        if (line.includes('recorded_through')) return { status: 0, stdout: `${NOW - 3600000}\n`, stderr: '' };
        if ((opts?.input ?? '').includes('sensor_stretches')) {
          return {
            status: 0,
            stdout: JSON.stringify({
              now: iso(0),
              sensors: [{ id: sensorId, name: 'Chamber 2 sensor', location: 'Chamber 2', active: true, stretches }],
            }),
            stderr: '',
          };
        }
        return { status: 0, stdout: '[]', stderr: '' };
      },
    };
    const readState = () => JSON.parse(readFileSync(join(state, 'config/watch-state.json'), 'utf8'));
    return { deps, posted, readState, clean: () => rmSync(dir, { recursive: true, force: true }) };
  };

  // 22 ended excursions: run 1 posts oldest 20, run 2 posts remaining 2
  const many = Array.from({ length: 22 }, (_, i) => {
    const start = -2000 + i * 60;
    return { kind: 'too_warm', from: iso(start), to: iso(start + 20), worst: 10 + i * 0.1, limit: 8, beyond: 2 + i * 0.1, alert: null, last_out: iso(start + 19), inside_to: iso(start + 40) };
  });
  const baseEndedState = () => ({ ...W.freshState(NOW), lastHeartbeat: NOW, sensorsEnded: { since: NOW - 3000 * 60000, through: {}, named: {} } });
  const wCap = makeEndedWorld({ stretches: many, initialState: baseEndedState() });
  try {
    await W.runOnce(wCap.deps, { checks: [['sensor_alerts', W.checkSensorAlerts]], heal: false });
    const cleared1 = wCap.posted.filter(t => t.includes('CLEARED'));
    assert.equal(cleared1.length, 1);
    const lines1 = cleared1[0].split('\n').filter(l => l.startsWith('- ') && l.includes('Chamber 2 sensor'));
    assert.equal(lines1.length, 20, 'first message capped at 20');
    assert.equal(wCap.readState().sensorsEnded.through[sensorId], Date.parse(many[20].from) - 1, 'through stops just before excursion #21');

    // Run 2 with the already-posted 20 marked as settled by `through` posts the remaining 2
    await W.runOnce(wCap.deps, { checks: [['sensor_alerts', W.checkSensorAlerts]], heal: false });
    const cleared2 = wCap.posted.filter(t => t.includes('CLEARED'));
    assert.equal(cleared2.length, 2);
    const lines2 = cleared2[1].split('\n').filter(l => l.startsWith('- ') && l.includes('Chamber 2 sensor'));
    assert.equal(lines2.length, 2, 'second message posts the remaining 2');
    assert.equal(wCap.readState().sensorsEnded.through[sensorId], Date.parse(many[21].from));
  } finally { wCap.clean(); }

  // Muted sensor is NOT posted
  const one = [{ kind: 'too_warm', from: iso(-60), to: iso(-40), worst: 12, limit: 8, beyond: 4, alert: null, last_out: iso(-41), inside_to: iso(-10) }];
  const wMute = makeEndedWorld({ stretches: one, mutes: { [`sensor_range:${sensorId}`]: NOW + 3600000 }, initialState: baseEndedState() });
  try {
    await W.runOnce(wMute.deps, { checks: [['sensor_alerts', W.checkSensorAlerts]], heal: false });
    assert.equal(wMute.posted.filter(t => t.includes('CLEARED')).length, 0);
  } finally { wMute.clean(); }

  // Concurrent runs: run A claims before Slack responds; run B sees the claim and does NOT double-post
  let releaseA;
  let aHitSlack;
  const aStarted = new Promise(resolve => { aHitSlack = resolve; });
  const aGate = new Promise(resolve => { releaseA = resolve; });
  let callCount = 0;
  const wRace = makeEndedWorld({
    stretches: one,
    initialState: baseEndedState(),
    slackFn: async () => {
      callCount += 1;
      if (callCount === 1) { aHitSlack(); await aGate; }
      return 200;
    },
  });
  try {
    const runA = W.runOnce(wRace.deps, { checks: [['sensor_alerts', W.checkSensorAlerts]], heal: false });
    await aStarted;
    // Claim must already be persisted on disk before Slack returns
    assert.equal(wRace.readState().sensorsEnded.through[sensorId], Date.parse(one[0].from));
    await W.runOnce(wRace.deps, { checks: [['sensor_alerts', W.checkSensorAlerts]], heal: false });
    releaseA();
    await runA;
    assert.equal(callCount, 1, 'second concurrent run must not post the claimed excursion');
  } finally { wRace.clean(); }

  // Slack failure gives back the claim so the next run retries
  let attempts = 0;
  const wFail = makeEndedWorld({
    stretches: one,
    initialState: baseEndedState(),
    slackFn: async () => {
      attempts += 1;
      return attempts === 1 ? 500 : 200;
    },
  });
  try {
    await W.runOnce(wFail.deps, { checks: [['sensor_alerts', W.checkSensorAlerts]], heal: false });
    assert.equal(attempts, 1);
    assert.equal(wFail.posted.filter(t => t.includes('CLEARED')).length, 0);
    assert.equal(wFail.readState().sensorsEnded.through[sensorId], Date.parse(one[0].from) - 1, 'claim released back before excursion on Slack failure');

    await W.runOnce(wFail.deps, { checks: [['sensor_alerts', W.checkSensorAlerts]], heal: false });
    assert.equal(attempts, 2);
    assert.equal(wFail.posted.filter(t => t.includes('CLEARED')).length, 1, 'next run retries and posts');
  } finally { wFail.clean(); }
});

test('WH-713: docs/MONITORING.md documents sensor checks during the nightly run and ended excursions', () => {
  const doc = readFileSync(new URL('../docs/MONITORING.md', import.meta.url), 'utf8');
  assert.match(doc, /During the nightly run the cold rooms are watched as at any other hour\./);
  assert.match(doc, /`sensor_range`, `sensor_silent` and `sensors_stale`/);
  assert.match(doc, /An excursion nobody was told of\./);
  assert.match(doc, /At most 20 go into one message/);
  assert.match(doc, /more than 31 days ago/);
});

// ---- WH-713 rework 1 + WH-724 + WH-770 regression tests ----

test('WH-713r1: readingsFeed returns held=false when owner file missing, marker missing, PID dead, wrong boot_id, or service crashes post-backup', () => {
  const bootId = '11111111-2222-3333-4444-555555555555';
  const otherBootId = '99999999-8888-7777-6666-555555555555';
  const tOld = new Date(NOW - 3600000).toISOString();
  const makeCase = ({ hasMarker = true, hasOwner = true, ownerBoot = bootId, pidAlive = true, passHolds = true, containers = [] } = {}) => {
    const dir = mkdtempSync(join(tmpdir(), 'warehouse-feed-r1-'));
    const state = join(dir, 'state');
    const proc = join(dir, 'proc');
    mkdirSync(join(state, 'config'), { recursive: true });
    mkdirSync(join(proc, 'sys/kernel/random'), { recursive: true });
    writeFileSync(join(proc, 'sys/kernel/random/boot_id'), `${bootId}\n`);
    if (hasMarker) writeFileSync(join(state, 'config/maintenance'), 'backup\n');
    if (hasOwner) writeFileSync(join(state, 'config/maintenance-owner'), `backup 4242 2026-11-07T09:50:00Z ${ownerBoot}\n`);
    if (pidAlive) {
      mkdirSync(join(proc, '4242'), { recursive: true });
      writeFileSync(join(proc, '4242/cmdline'), 'bash\0/opt/warehouse/scripts/backup.sh\0');
    }
    const deps = {
      state, root: dir, proc, env: {}, now: () => NOW,
      readText: path => { try { return readFileSync(path, 'utf8'); } catch { return null; } },
      run: () => ({ status: 0, stdout: '', stderr: '' }),
    };
    const ctx = W.makeContext(deps, W.freshState(NOW));
    ctx.passHolds = passHolds;
    ctx.containers = () => containers;
    return { ctx, clean: () => rmSync(dir, { recursive: true, force: true }) };
  };
  const stoppedGateway = [{ service: 'gateway', status: 'exited', restartCount: 0, startedAt: tOld }, { service: 'db', status: 'running', restartCount: 0, startedAt: tOld }];

  // (a) absent config/maintenance-owner
  const noOwner = makeCase({ hasMarker: true, hasOwner: false, pidAlive: true, containers: stoppedGateway });
  try { assert.equal(W.readingsFeed(noOwner.ctx).held, false, 'absent maintenance-owner must not hold'); } finally { noOwner.clean(); }

  // (b) absent config/maintenance marker
  const noMarker = makeCase({ hasMarker: false, hasOwner: true, pidAlive: true, containers: stoppedGateway });
  try { assert.equal(W.readingsFeed(noMarker.ctx).held, false, 'absent maintenance marker must not hold'); } finally { noMarker.clean(); }

  // (c) dead backup PID
  const deadPid = makeCase({ hasMarker: true, hasOwner: true, pidAlive: false, containers: stoppedGateway });
  try { assert.equal(W.readingsFeed(deadPid.ctx).held, false, 'dead backup PID must not hold'); } finally { deadPid.clean(); }

  // (d) owner from another boot_id
  const wrongBoot = makeCase({ hasMarker: true, hasOwner: true, ownerBoot: otherBootId, pidAlive: true, containers: stoppedGateway });
  try { assert.equal(W.readingsFeed(wrongBoot.ctx).held, false, 'foreign boot_id must not hold'); } finally { wrongBoot.clean(); }

  // (e) service crashing later during verify-restore / post-backup (passHolds=true, no maintenance/owner, gateway down)
  const postBackupCrash = makeCase({ hasMarker: false, hasOwner: false, pidAlive: false, passHolds: true, containers: stoppedGateway });
  try { assert.equal(W.readingsFeed(postBackupCrash.ctx).held, false, 'post-backup service crash must not hold'); } finally { postBackupCrash.clean(); }
});

test('WH-713r1: pins exact Design wording for warm and cold ended excursions under [CLEARED]', () => {
  const fromIso = '2026-12-22T21:10:00Z';
  const toIso = '2026-12-22T21:50:00Z';
  const nowMs = Date.parse('2026-12-22T22:15:00Z');
  const sensor = (kind, worst, limit, beyond) => ({
    id: 's1', name: 'X', location: 'Room', active: true,
    stretches: [{
      kind, from: fromIso, to: toIso, worst, limit, beyond, alert: null,
      last_out: '2026-12-22T21:49:00Z', inside_to: '2026-12-22T22:10:00Z',
    }],
  });

  const [warm] = endedExcursions({ sensors: [sensor('too_warm', 9.5, 8, 1.5)], nowMs, since: Date.parse('2026-12-22T20:00:00Z'), outMinutes: 15 });
  assert.equal(warm.ended[0].summary, 'Past temperature alarm: X (Room) reached 9.5 C, above its highest limit 8 C');
  assert.equal(warm.ended[0].detail, 'Outside its limits from 23-12-2026 02:40 to 23-12-2026 03:20 India time. No alert could be sent at the time.');

  const [cold] = endedExcursions({ sensors: [sensor('too_cold', 0.5, 2, 1.5)], nowMs, since: Date.parse('2026-12-22T20:00:00Z'), outMinutes: 15 });
  assert.equal(cold.ended[0].summary, 'Past temperature alarm: X (Room) reached 0.5 C, below its lowest limit 2 C');
  assert.equal(cold.ended[0].detail, 'Outside its limits from 23-12-2026 02:40 to 23-12-2026 03:20 India time. No alert could be sent at the time.');

  const msg = W.formatAlerts({ start: [], repeat: [], clear: [], ended: [...warm.ended, ...cold.ended] }, 'Test Cold Store', {}, [], 'sensors');
  assert.equal(msg.sections.length, 1);
  assert.equal(msg.sections[0].heading, 'CLEARED');
  assert.equal(
    msg.sections[0].lines[0],
    '- Past temperature alarm: X (Room) reached 9.5 C, above its highest limit 8 C: Outside its limits from 23-12-2026 02:40 to 23-12-2026 03:20 India time. No alert could be sent at the time.',
  );
  assert.equal(
    msg.sections[0].lines[1],
    '- Past temperature alarm: X (Room) reached 0.5 C, below its lowest limit 2 C: Outside its limits from 23-12-2026 02:40 to 23-12-2026 03:20 India time. No alert could be sent at the time.',
  );
});

test('WH-713r1: normalizeState validates sensorsEnded.posting', () => {
  const valid = { since: NOW - 3600000, through: { s1: NOW - 1800000 }, named: {}, posting: { s1: { by: 'run-1', at: NOW - 1000 } } };
  assert.deepEqual(W.normalizeState({ sensorsEnded: valid }, NOW, () => {}).sensorsEnded, valid);

  // posting omitted is also valid (older state file)
  const noPosting = { since: NOW - 3600000, through: { s1: NOW - 1800000 }, named: {} };
  assert.deepEqual(W.normalizeState({ sensorsEnded: noPosting }, NOW, () => {}).sensorsEnded, noPosting);

  for (const badPosting of [
    'nope',
    [],
    { s1: 'not-an-object' },
    { s1: { by: 123, at: NOW } },
    { s1: { by: 'run-1', at: 'not-a-number' } },
    { s1: { by: 'run-1', at: NaN } },
  ]) {
    const logs = [];
    const out = W.normalizeState({ sensorsEnded: { ...noPosting, posting: badPosting } }, NOW, msg => logs.push(msg));
    assert.equal(out.sensorsEnded, null, JSON.stringify(badPosting));
    assert.ok(logs.some(m => m.includes('sensorsEnded')), JSON.stringify(badPosting));
  }
});

test('WH-770 + WH-713r1 + WH-724: operator-lock early exit, normal end, overlap in both orders, stale posting hold, and failing pre-send save', async () => {
  const sensorId = '11111111-1111-4111-8111-111111111111';
  const iso = min => new Date(NOW + min * 60000).toISOString();
  const makeWorld = ({ stretches = [], initialState = null, slackFn = async () => 200, fsApi = undefined, lockHeld = false, onLockRead = null } = {}) => {
    const dir = mkdtempSync(join(tmpdir(), 'warehouse-wh770-'));
    const state = join(dir, 'state');
    const proc = join(dir, 'proc');
    mkdirSync(join(state, 'public'), { recursive: true });
    mkdirSync(join(state, 'config'), { recursive: true });
    mkdirSync(proc, { recursive: true });
    writeFileSync(join(state, 'public/instance.json'), JSON.stringify({ capabilities: { sensors: true, printing: false, payments: false } }));
    writeFileSync(join(state, 'config/compose.env'), 'GATEWAY_HTTP_PORT=18000\nSENSOR_BRIDGE_HUBS=h1\n');
    writeFileSync(join(state, 'config/slack-webhook-url'), 'https://hooks.slack.com/services/T00000000/B00000000/TESTTOKEN\n', { mode: 0o600 });
    if (lockHeld) {
      const lockFile = join(state, 'config/operator.lock');
      writeFileSync(lockFile, '');
      const ino = statSync(lockFile).ino;
      writeFileSync(join(proc, 'locks'), `1: FLOCK ADVISORY WRITE 1234 fd:01:${ino} 0 EOF\n`);
    }
    if (initialState) writeFileSync(join(state, 'config/watch-state.json'), JSON.stringify(initialState));
    const posted = [];
    const readState = () => JSON.parse(readFileSync(join(state, 'config/watch-state.json'), 'utf8'));
    const writeState = data => writeFileSync(join(state, 'config/watch-state.json'), JSON.stringify(data));
    let lockReadFired = false;
    const deps = {
      state, root: dir, proc, env: {}, now: () => NOW, fsApi,
      readText: path => {
        if (onLockRead && !lockReadFired && path === join(proc, 'locks')) {
          lockReadFired = true;
          onLockRead({ readState, writeState });
        }
        try { return readFileSync(path, 'utf8'); } catch { return null; }
      },
      post: async (_url, text) => {
        const status = await slackFn(text);
        if (status >= 200 && status < 300) posted.push(text);
        return status;
      },
      run: (cmd, args, opts) => {
        const line = `${cmd} ${args.join(' ')}`;
        if (line.includes('pg_isready')) return { status: 0, stdout: '', stderr: '' };
        if (line.includes('refresh_sensor_stretches')) return { status: 0, stdout: '', stderr: '' };
        if (line.includes('recorded_through')) return { status: 0, stdout: `${NOW - 3600000}\n`, stderr: '' };
        if ((opts?.input ?? '').includes('sensor_stretches')) {
          return { status: 0, stdout: JSON.stringify({ now: iso(0), sensors: [{ id: sensorId, name: 'Chamber 2', location: 'Room 2', active: true, stretches }] }), stderr: '' };
        }
        return { status: 0, stdout: '[]', stderr: '' };
      },
    };
    return { deps, posted, readState, writeState, state, clean: () => rmSync(dir, { recursive: true, force: true }) };
  };

  const one = [{ kind: 'too_warm', from: iso(-60), to: iso(-40), worst: 12, limit: 8, beyond: 4, alert: null, last_out: iso(-41), inside_to: iso(-10) }];
  const base = { ...W.freshState(NOW), lastHeartbeat: NOW, sensorsEnded: { since: NOW - 3000 * 60000, through: { [sensorId]: 1000 }, named: {}, posting: {} } };
  const newerDisk = { since: NOW - 3000 * 60000, through: { [sensorId]: 9999 }, named: {}, posting: { [sensorId]: { by: 'other-run', at: NOW - 1000 } } };

  // 1a. WH-770: non-passHolds operator-lock early exit preserves disk sensorsEnded (newer through + active posting)
  const wEarlyNewer = makeWorld({
    initialState: base,
    lockHeld: true,
    onLockRead: ({ readState, writeState }) => {
      // Simulate another run advancing disk state after this run loaded `base`
      writeState({ ...readState(), sensorsEnded: newerDisk });
    },
  });
  try {
    const out = await W.runOnce(wEarlyNewer.deps, { checks: [['noop', () => []]], heal: false });
    assert.equal(out.skipped, 'operator lock is held');
    assert.deepEqual(wEarlyNewer.readState().sensorsEnded, newerDisk);
  } finally { wEarlyNewer.clean(); }

  // 1b. WH-770: non-passHolds operator-lock early exit when saving run started with sensorsEnded === null preserves disk record
  const wEarlyNull = makeWorld({
    initialState: { ...W.freshState(NOW), lastHeartbeat: NOW, sensorsEnded: null },
    lockHeld: true,
    onLockRead: ({ readState, writeState }) => {
      writeState({ ...readState(), sensorsEnded: newerDisk });
    },
  });
  try {
    const out = await W.runOnce(wEarlyNull.deps, { checks: [['noop', () => []]], heal: false });
    assert.equal(out.skipped, 'operator lock is held');
    assert.deepEqual(wEarlyNull.readState().sensorsEnded, newerDisk);
  } finally { wEarlyNull.clean(); }

  // 1c. WH-770: normal end when saving run started with sensorsEnded === null preserves disk record
  const wEndNull = makeWorld({ initialState: { ...W.freshState(NOW), lastHeartbeat: NOW, sensorsEnded: null } });
  try {
    await W.runOnce(wEndNull.deps, {
      checks: [['noop', () => {
        wEndNull.writeState({ ...wEndNull.readState(), sensorsEnded: newerDisk });
        return [];
      }]],
      heal: false,
    });
    assert.deepEqual(wEndNull.readState().sensorsEnded, newerDisk);
  } finally { wEndNull.clean(); }

  // 2a. Overlap order 1: Run 1 claims excursion and its Slack post FAILS while Run 2 sees the active posting hold and advances nothing;
  //     Run 1 releases `through` back before excursion so it is NOT skipped.
  let release1;
  let run1InSlack;
  const r1AtSlack = new Promise(r => { run1InSlack = r; });
  const r1Gate = new Promise(r => { release1 = r; });
  let calls1 = 0;
  const wOrder1 = makeWorld({
    stretches: one,
    initialState: { ...W.freshState(NOW), lastHeartbeat: NOW, sensorsEnded: { since: NOW - 3000 * 60000, through: { [sensorId]: 1000 }, named: {} } },
    slackFn: async () => {
      calls1 += 1;
      if (calls1 === 1) { run1InSlack(); await r1Gate; return 500; }
      return 200;
    },
  });
  try {
    const p1 = W.runOnce(wOrder1.deps, { checks: [['sensor_alerts', W.checkSensorAlerts]], heal: false });
    await r1AtSlack;
    // Active posting hold must be present on disk
    assert.ok(wOrder1.readState().sensorsEnded.posting[sensorId]?.by);
    // Run 2 overlaps while Run 1 holds the sensor -> Run 2 must NOT post and must NOT clobber Run 1's hold
    await W.runOnce(wOrder1.deps, { checks: [['sensor_alerts', W.checkSensorAlerts]], heal: false });
    assert.equal(calls1, 1);
    assert.ok(wOrder1.readState().sensorsEnded.posting[sensorId]?.by);
    release1();
    await p1;
    // Run 1 failed Slack so through is NOT past the excursion (settled just before it) and hold is cleared
    assert.equal(wOrder1.readState().sensorsEnded.through[sensorId], Date.parse(one[0].from) - 1);
    assert.equal(wOrder1.readState().sensorsEnded.posting[sensorId], undefined);
    // Run 3 retries and posts once
    await W.runOnce(wOrder1.deps, { checks: [['sensor_alerts', W.checkSensorAlerts]], heal: false });
    assert.equal(calls1, 2);
    assert.equal(wOrder1.posted.filter(t => t.includes('CLEARED')).length, 1);
  } finally { wOrder1.clean(); }

  // 2b. Overlap order 2: Run 1 posts successfully while Run 2 started with older `through` and later fails Slack;
  //     Run 2 MUST NOT roll back `through` behind Run 1's post.
  const two = [
    { kind: 'too_warm', from: iso(-120), to: iso(-100), worst: 12, limit: 8, beyond: 4, alert: null, last_out: iso(-101), inside_to: iso(-80) },
    { kind: 'too_warm', from: iso(-60), to: iso(-40), worst: 13, limit: 8, beyond: 5, alert: null, last_out: iso(-41), inside_to: iso(-10) },
  ];
  const postedAt = Date.parse(two[0].from);
  const wOrder2 = makeWorld({
    stretches: two,
    initialState: { ...W.freshState(NOW), lastHeartbeat: NOW, sensorsEnded: { since: NOW - 3000 * 60000, through: { [sensorId]: 1000 }, named: {} } },
    slackFn: async () => 500,
  });
  try {
    await W.runOnce(wOrder2.deps, {
      checks: [['sensor_alerts', ctx => {
        // Simulate Run 1 finishing and advancing through[sensorId] to `postedAt` after Run 2 loaded `1000`
        wOrder2.writeState({ ...wOrder2.readState(), sensorsEnded: { since: NOW - 3000 * 60000, through: { [sensorId]: postedAt }, named: {}, posting: {} } });
        return W.checkSensorAlerts(ctx);
      }]],
      heal: false,
    });
    assert.equal(wOrder2.readState().sensorsEnded.through[sensorId], postedAt, 'Run 2 must not roll back through behind Run 1');
  } finally { wOrder2.clean(); }

  // 3. WH-724 #1: failing state write before posting -> Slack NOT called for the excursion, nothing stranded on disk
  let excursionSlackCalls = 0;
  let threw = false;
  const wThrow = makeWorld({
    stretches: one,
    initialState: { ...W.freshState(NOW), lastHeartbeat: NOW, sensorsEnded: { since: NOW - 3000 * 60000, through: { [sensorId]: 1000 }, named: {} } },
    slackFn: async text => { if (text.includes('Past temperature alarm') || text.includes('CLEARED')) excursionSlackCalls += 1; return 200; },
    fsApi: {
      openSync, fsyncSync, closeSync, renameSync, unlinkSync,
      writeSync: () => { threw = true; throw new Error('disk full'); },
    },
  });
  try {
    await assert.rejects(() => W.runOnce(wThrow.deps, { checks: [['sensor_alerts', W.checkSensorAlerts]], heal: false }), /disk full/);
    assert.equal(threw, true, 'pre-send writeSync failure must be hit');
    assert.equal(excursionSlackCalls, 0, 'Slack must not be called when pre-send state write fails');
    assert.equal(wThrow.readState().sensorsEnded.through[sensorId], 1000, 'through must not advance on failed pre-send write');
    assert.equal(wThrow.readState().sensorsEnded.posting, undefined);
  } finally { wThrow.clean(); }

  // 4. Stale posting hold older than POSTING_MS (10 min) is expired/ignored while `through` stays
  const staleAt = NOW - 11 * 60000;
  const wStale = makeWorld({
    stretches: one,
    initialState: {
      ...W.freshState(NOW), lastHeartbeat: NOW,
      sensorsEnded: { since: NOW - 3000 * 60000, through: { [sensorId]: 1000 }, named: {}, posting: { [sensorId]: { by: 'dead-run', at: staleAt } } },
    },
  });
  try {
    await W.runOnce(wStale.deps, { checks: [['sensor_alerts', W.checkSensorAlerts]], heal: false });
    assert.equal(wStale.posted.filter(t => t.includes('CLEARED')).length, 1, 'stale posting hold must be ignored so excursion is handled');
    assert.equal(wStale.readState().sensorsEnded.posting[sensorId], undefined, 'stale hold cleared after run');
  } finally { wStale.clean(); }
});

// ---- WH-723: cold room and silent sensor alerts use India time ----

test('WH-723: midnight boundary (23:50 and 00:10 India time), year rollover, and leap day formatting', () => {
  // 2026-12-22 18:20Z = 22-12-2026 23:50 India time
  // 2026-12-22 18:40Z = 23-12-2026 00:10 India time (UTC still on 22nd, India rolls to 23rd)
  const at2350 = Date.parse('2026-12-22T18:20:00Z');
  const at0010 = Date.parse('2026-12-22T18:40:00Z');
  const [liveAcrossMidnight] = sensorAlerts({
    devices: [device({
      reading_age_s: 60,
      readings: [
        { t: 9.5, age_s: 0 },
        { t: 9.5, age_s: 300 },
        { t: 9.5, age_s: 600 },
        { t: 9.5, age_s: 900 },
        { t: 9.5, age_s: 1200 },
      ],
    })],
    nowMs: at0010,
    outMinutes: 15,
    silentMinutes: 30,
    limitSeconds: 600,
  });
  assert.equal(liveAcrossMidnight.id, 'sensor_range:d1');
  assert.equal(
    liveAcrossMidnight.detail,
    'Outside its limits since 22-12-2026 23:50 India time; newest reading 9.5 C at 23-12-2026 00:10 India time. Limits 2 to 8 C; alerts after 15 minutes outside, clears after 15 minutes inside.',
  );

  // Live range alert starting at 00:10 India time (18:40Z previous day)
  const at0025 = Date.parse('2026-12-22T18:55:00Z');
  const [liveAfterMidnight] = sensorAlerts({
    devices: [device({
      reading_age_s: 60,
      readings: [
        { t: 9.8, age_s: 0 },
        { t: 9.8, age_s: 300 },
        { t: 9.8, age_s: 600 },
        { t: 9.8, age_s: 900 },
      ],
    })],
    nowMs: at0025,
    outMinutes: 15,
    silentMinutes: 30,
    limitSeconds: 600,
  });
  assert.equal(
    liveAfterMidnight.detail,
    'Outside its limits since 23-12-2026 00:10 India time; newest reading 9.8 C at 23-12-2026 00:25 India time. Limits 2 to 8 C; alerts after 15 minutes outside, clears after 15 minutes inside.',
  );

  // Silent sensor last seen at 23:50 India time and at 00:10 India time
  const [silent2350] = sensorAlerts({
    devices: [device({ reading_age_s: 30 * MIN, readings: [] })],
    nowMs: at2350 + 30 * MIN * 1000,
    outMinutes: 15,
    silentMinutes: 30,
    limitSeconds: 600,
  });
  assert.equal(
    silent2350.detail,
    'Last reading at 22-12-2026 23:50 India time; its hub is online. Alerts after 30 minutes; check the sensor\'s battery and distance from the hub, or set it inactive in the app if it was removed.',
  );
  const [silent0010] = sensorAlerts({
    devices: [device({ reading_age_s: 30 * MIN, readings: [] })],
    nowMs: at0010 + 30 * MIN * 1000,
    outMinutes: 15,
    silentMinutes: 30,
    limitSeconds: 600,
  });
  assert.equal(
    silent0010.detail,
    'Last reading at 23-12-2026 00:10 India time; its hub is online. Alerts after 30 minutes; check the sensor\'s battery and distance from the hub, or set it inactive in the app if it was removed.',
  );

  // Ended excursion spanning midnight: 22-12-2026 23:50 to 23-12-2026 00:10 India time
  const makeEnded = (fromIso, toIso, lastOutIso, insideToIso) => endedExcursions({
    sensors: [{
      id: 's1', name: 'Room A', location: 'Chamber 1', active: true,
      stretches: [{ kind: 'too_warm', from: fromIso, to: toIso, worst: 10.5, limit: 8, beyond: 2.5, alert: null, last_out: lastOutIso, inside_to: insideToIso }],
    }],
    nowMs: Date.parse(insideToIso) + 60000,
    since: Date.parse(fromIso) - 3600000,
    outMinutes: 15,
  })[0].ended[0];

  const midnightEnded = makeEnded('2026-12-22T18:20:00Z', '2026-12-22T18:40:00Z', '2026-12-22T18:39:00Z', '2026-12-22T19:00:00Z');
  assert.equal(midnightEnded.detail, 'Outside its limits from 22-12-2026 23:50 to 23-12-2026 00:10 India time. No alert could be sent at the time.');

  // Year rollover: 31-12-2026 23:50 to 01-01-2027 00:10 India time
  const yearEnded = makeEnded('2026-12-31T18:20:00Z', '2026-12-31T18:40:00Z', '2026-12-31T18:39:00Z', '2026-12-31T19:00:00Z');
  assert.equal(yearEnded.detail, 'Outside its limits from 31-12-2026 23:50 to 01-01-2027 00:10 India time. No alert could be sent at the time.');

  // Leap day: 29-02-2028 00:10 India time (2028-02-28T18:40:00Z)
  const leapEnded = makeEnded('2028-02-28T18:20:00Z', '2028-02-28T18:40:00Z', '2028-02-28T18:39:00Z', '2028-02-28T19:00:00Z');
  assert.equal(leapEnded.detail, 'Outside its limits from 28-02-2028 23:50 to 29-02-2028 00:10 India time. No alert could be sent at the time.');
});

test('WH-723: exact Design wording rules and [CLEARED] recovery post has no time', () => {
  const [range] = sensorAlerts({
    devices: [device({ readings: [{ t: 9.5, age_s: 0 }, { t: 9.5, age_s: 900 }] })],
    nowMs: Date.parse('2026-12-22T21:25:00Z'),
    outMinutes: 15,
    silentMinutes: 30,
    limitSeconds: 600,
  });
  // Live alert has "India time" after BOTH times; no forbidden tokens.
  assert.equal((range.detail.match(/India time/g) ?? []).length, 2);
  for (const text of [range.summary, range.detail]) {
    assert.doesNotMatch(text, /\b(IST|UTC|AM|PM)\b|\+05:30/);
  }
  assert.doesNotMatch(range.summary, /\d{2}-\d{2}-\d{4}/);

  const [ended] = endedExcursions({
    sensors: [{
      id: 's1', name: 'X', location: 'Room', active: true,
      stretches: [{
        kind: 'too_warm', from: '2026-12-22T21:10:00Z', to: '2026-12-22T21:50:00Z',
        worst: 9.5, limit: 8, beyond: 1.5, alert: null,
        last_out: '2026-12-22T21:49:00Z', inside_to: '2026-12-22T22:10:00Z',
      }],
    }],
    nowMs: Date.parse('2026-12-22T22:15:00Z'),
    since: Date.parse('2026-12-22T20:00:00Z'),
    outMinutes: 15,
  });
  // Ended excursion has "India time" exactly once at the end; no forbidden tokens.
  assert.equal((ended.ended[0].detail.match(/India time/g) ?? []).length, 1);
  assert.match(ended.ended[0].detail, /India time\. No alert could be sent at the time\.$/);
  for (const text of [ended.ended[0].summary, ended.ended[0].detail]) {
    assert.doesNotMatch(text, /\b(IST|UTC|AM|PM)\b|\+05:30/);
  }

  // [CLEARED] recovery post repeats summary (which holds no time) unchanged.
  const clearMsg = W.formatAlerts({ start: [], repeat: [], clear: [{ summary: range.summary }], ended: [] }, 'Test Cold Store', {}, [], 'sensors');
  assert.equal(clearMsg.sections.length, 1);
  assert.equal(clearMsg.sections[0].heading, 'CLEARED');
  assert.equal(clearMsg.sections[0].lines[0], `- ${range.summary}`);
  assert.doesNotMatch(clearMsg.sections[0].lines[0], /India time|UTC|IST|\+05:30|\bAM\b|\bPM\b/);
});

test('WH-723: parity with temperature-report-pdf.ts timeText formatting across midnight, year rollover, and leap day', () => {
  const reportClock = new Intl.DateTimeFormat('en-GB', {
    timeZone: 'Asia/Kolkata', year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', hourCycle: 'h23',
  });
  const timeText = iso => {
    const p = Object.fromEntries(reportClock.formatToParts(new Date(iso)).map(part => [part.type, part.value]));
    return `${p.day}-${p.month}-${p.year} ${p.hour}:${p.minute}`;
  };
  const stamps = [
    '2026-11-07T09:45:00Z',
    '2026-12-22T18:20:00Z',
    '2026-12-22T18:30:00Z',
    '2026-12-22T18:40:00Z',
    '2026-12-22T21:10:00Z',
    '2026-12-31T18:30:00Z',
    '2028-02-28T18:40:00Z',
    '2026-06-15T00:00:00Z',
  ];
  for (const iso of stamps) {
    const ms = Date.parse(iso);
    const [silent] = sensorAlerts({
      devices: [device({ reading_age_s: 30 * MIN, now_ms: ms + 30 * MIN * 1000, readings: [] })],
      nowMs: ms + 30 * MIN * 1000,
      outMinutes: 15,
      silentMinutes: 30,
      limitSeconds: 600,
    });
    assert.equal(
      silent.detail,
      `Last reading at ${timeText(iso)} India time; its hub is online. Alerts after 30 minutes; check the sensor's battery and distance from the hub, or set it inactive in the app if it was removed.`,
      iso,
    );
  }
});

test('WH-723: sensorAlerts and endedExcursions produce identical output under TZ=UTC, TZ=Asia/Kolkata, and TZ=America/New_York', () => {
  const moduleUrl = new URL('../scripts/sensor-alerts.mjs', import.meta.url).href;
  const script = `
    import { sensorAlerts, endedExcursions } from ${JSON.stringify(moduleUrl)};
    const nowMs = Date.parse('2026-12-22T18:40:00Z');
    const alerts = sensorAlerts({
      devices: [
        { id: 'd1', name: 'Chamber 1', location: 'Room 1', lo: 2, hi: 8, now_ms: nowMs, reading_age_s: 60, hub_online: true, hub_age_s: 30,
          readings: [{ t: 9.5, age_s: 0 }, { t: 9.5, age_s: 1200 }] },
        { id: 'd2', name: 'Chamber 2', location: 'Room 2', lo: 2, hi: 8, now_ms: nowMs, reading_age_s: 2400, hub_online: true, hub_age_s: 30, readings: [] },
      ],
      nowMs, outMinutes: 15, silentMinutes: 30, limitSeconds: 600,
    });
    const ended = endedExcursions({
      sensors: [{ id: 's1', name: 'Chamber 1', location: 'Room 1', active: true, stretches: [
        { kind: 'too_warm', from: '2026-12-22T18:20:00Z', to: '2026-12-22T18:40:00Z', worst: 10.5, limit: 8, beyond: 2.5, alert: null,
          last_out: '2026-12-22T18:39:00Z', inside_to: '2026-12-22T19:00:00Z' },
      ] }],
      nowMs: Date.parse('2026-12-22T19:05:00Z'), since: Date.parse('2026-12-22T17:00:00Z'), outMinutes: 15,
    });
    console.log(JSON.stringify({ alerts, ended }));
  `;
  const outputs = ['UTC', 'Asia/Kolkata', 'America/New_York'].map(TZ =>
    execFileSync(process.execPath, ['--input-type=module', '-e', script], {
      env: { ...process.env, TZ },
      encoding: 'utf8',
    }),
  );
  assert.equal(outputs[0], outputs[1], 'UTC vs Asia/Kolkata must be byte-for-byte identical');
  assert.equal(outputs[0], outputs[2], 'UTC vs America/New_York must be byte-for-byte identical');
  const parsed = JSON.parse(outputs[0]);
  assert.equal(
    parsed.alerts[0].detail,
    'Outside its limits since 22-12-2026 23:50 India time; newest reading 9.5 C at 23-12-2026 00:10 India time. Limits 2 to 8 C; alerts after 15 minutes outside, clears after 15 minutes inside.',
  );
  assert.equal(
    parsed.ended[0].ended[0].detail,
    'Outside its limits from 22-12-2026 23:50 to 23-12-2026 00:10 India time. No alert could be sent at the time.',
  );
});

test('WH-723: uses DB now_ms over skewed host clock, falls back to nowMs when absent, and rounds sub-second ages to reading minute', () => {
  const dbNowMs = Date.parse('2026-12-22T18:40:00.400Z'); // 23-12-2026 00:10:00.400 India time
  const skewedHostMs = dbNowMs + 2 * 3600 * 1000; // host clock 2 hours ahead

  const [withDbClock] = sensorAlerts({
    devices: [device({
      now_ms: dbNowMs,
      reading_age_s: 30 * MIN,
      readings: [{ t: 9.5, age_s: 0 }, { t: 9.5, age_s: 1200 }],
    })],
    nowMs: skewedHostMs,
    outMinutes: 15,
    silentMinutes: 30,
    limitSeconds: 600,
  });
  assert.equal(
    withDbClock.detail,
    'Outside its limits since 22-12-2026 23:50 India time; newest reading 9.5 C at 23-12-2026 00:10 India time. Limits 2 to 8 C; alerts after 15 minutes outside, clears after 15 minutes inside.',
  );

  // Without now_ms, falls back to host nowMs.
  const [withoutDbClock] = sensorAlerts({
    devices: [device({
      reading_age_s: 30 * MIN,
      readings: [{ t: 9.5, age_s: 0 }, { t: 9.5, age_s: 1200 }],
    })],
    nowMs: skewedHostMs,
    outMinutes: 15,
    silentMinutes: 30,
    limitSeconds: 600,
  });
  assert.equal(
    withoutDbClock.detail,
    'Outside its limits since 23-12-2026 01:50 India time; newest reading 9.5 C at 23-12-2026 02:10 India time. Limits 2 to 8 C; alerts after 15 minutes outside, clears after 15 minutes inside.',
  );

  // Sub-second rounding: dbNowMs ends at .200s, age_s=1500 rounds cleanly to exact reading minute (not -1 min).
  const dbSubSecond = Date.parse('2026-12-22T18:40:00.200Z');
  const [rounded] = sensorAlerts({
    devices: [device({ now_ms: dbSubSecond, reading_age_s: 1800, readings: [] })],
    nowMs: skewedHostMs,
    outMinutes: 15,
    silentMinutes: 30,
    limitSeconds: 600,
  });
  assert.match(rounded.detail, /^Last reading at 22-12-2026 23:40 India time;/);
});

test('WH-723: standing UTC-era range and silent alerts do not re-post on upgrade and clear cleanly on recovery', async () => {
  const d1 = '11111111-1111-4111-8111-111111111101';
  const d2 = '22222222-2222-4222-8222-222222222202';
  const nowMs = Date.parse('2026-12-22T18:40:00Z'); // 23-12-2026 00:10 India time
  const dir = mkdtempSync(join(tmpdir(), 'warehouse-wh723-upgrade-'));
  const state = join(dir, 'state');
  const proc = join(dir, 'proc');
  mkdirSync(join(state, 'public'), { recursive: true });
  mkdirSync(join(state, 'config'), { recursive: true });
  mkdirSync(proc, { recursive: true });
  writeFileSync(join(state, 'public/instance.json'), JSON.stringify({ capabilities: { sensors: true, printing: false, payments: false } }));
  writeFileSync(join(state, 'config/compose.env'), 'GATEWAY_HTTP_PORT=18000\nSENSOR_BRIDGE_HUBS=h1\n');
  writeFileSync(join(state, 'config/slack-webhook-url'), 'https://hooks.slack.com/services/T00000000/B00000000/TESTTOKEN\n', { mode: 0o600 });

  const oldRangeSummary = 'Temperature alarm: Chamber 1 (Room 1) reads 9.5 C, above its highest limit 8 C';
  const oldRangeDetail = 'Outside its limits since 2026-12-22 18:20 UTC; newest reading 9.5 C at 2026-12-22 18:40 UTC. Limits 2 to 8 C; alerts after 15 minutes outside, clears after 15 minutes inside.';
  const oldSilentSummary = 'Sensor silent: Chamber 2 (Room 2) sent no reading for 30 minutes';
  const oldSilentDetail = 'Last reading at 2026-12-22 18:10 UTC; its hub is online. Alerts after 30 minutes; check the sensor\'s battery and distance from the hub, or set it inactive in the app if it was removed.';

  const initialState = {
    ...W.freshState(nowMs),
    lastHeartbeat: nowMs,
    alerts: {
      [`sensor_range:${d1}`]: { firingSince: nowMs - 1200 * 1000, lastSent: nowMs - 900 * 1000, summary: oldRangeSummary, detail: oldRangeDetail, clearPending: false, via: 'sensors' },
      [`sensor_silent:${d2}`]: { firingSince: nowMs - 1800 * 1000, lastSent: nowMs - 900 * 1000, summary: oldSilentSummary, detail: oldSilentDetail, clearPending: false, via: 'sensors' },
    },
  };
  writeFileSync(join(state, 'config/watch-state.json'), JSON.stringify(initialState));

  let queryRows = [
    { id: d1, name: 'Chamber 1', location: 'Room 1', lo: 2, hi: 8, now_ms: nowMs, reading_age_s: 60, hub_online: true, hub_age_s: 30, readings: [{ t: 9.5, age_s: 0 }, { t: 9.5, age_s: 1200 }] },
    { id: d2, name: 'Chamber 2', location: 'Room 2', lo: 2, hi: 8, now_ms: nowMs, reading_age_s: 1800, hub_online: true, hub_age_s: 30, readings: [] },
  ];
  const posted = [];
  const deps = {
    state, root: dir, proc, env: {}, now: () => nowMs,
    readText: path => { try { return readFileSync(path, 'utf8'); } catch { return null; } },
    post: async (_url, text) => { posted.push(text); return 200; },
    run: (_cmd, args, opts) => {
      const line = args.join(' ');
      if (line.includes('pg_isready')) return { status: 0, stdout: '', stderr: '' };
      if (line.includes('refresh_sensor_stretches')) return { status: 0, stdout: '', stderr: '' };
      if (line.includes('recorded_through')) return { status: 0, stdout: `${nowMs - 3600000}\n`, stderr: '' };
      if (line.includes('sensor_devices') || (opts?.input ?? '').includes('sensor_devices')) {
        return { status: 0, stdout: JSON.stringify(queryRows), stderr: '' };
      }
      return { status: 0, stdout: '[]', stderr: '' };
    },
  };
  const readState = () => JSON.parse(readFileSync(join(state, 'config/watch-state.json'), 'utf8'));

  try {
    // Upgrade run with standing alerts: must NOT re-post despite text changing from UTC to India time.
    await W.runOnce(deps, { checks: [['sensor_alerts', W.checkSensorAlerts]], heal: false });
    assert.equal(posted.length, 0, 'standing alerts must not re-post on UTC -> India time text change');
    assert.equal(readState().alerts[`sensor_range:${d1}`].firingSince, nowMs - 1200 * 1000);
    assert.equal(readState().alerts[`sensor_range:${d1}`].clearPending, false);
    assert.equal(readState().alerts[`sensor_silent:${d2}`].firingSince, nowMs - 1800 * 1000);
    assert.equal(readState().alerts[`sensor_silent:${d2}`].clearPending, false);

    // Recovery run: both sensors recover -> [CLEARED] posts cleanly with no time string.
    queryRows = [
      { id: d1, name: 'Chamber 1', location: 'Room 1', lo: 2, hi: 8, now_ms: nowMs, reading_age_s: 60, hub_online: true, hub_age_s: 30, readings: [{ t: 4, age_s: 0 }, { t: 4, age_s: 1200 }] },
      { id: d2, name: 'Chamber 2', location: 'Room 2', lo: 2, hi: 8, now_ms: nowMs, reading_age_s: 60, hub_online: true, hub_age_s: 30, readings: [{ t: 4, age_s: 0 }] },
    ];
    await W.runOnce(deps, { checks: [['sensor_alerts', W.checkSensorAlerts]], heal: false });
    assert.equal(posted.length, 1);
    assert.match(posted[0], /CLEARED/);
    assert.ok(posted[0].includes(oldRangeSummary), 'cleared message repeats range summary verbatim');
    assert.ok(posted[0].includes(oldSilentSummary), 'cleared message repeats silent summary verbatim');
    assert.doesNotMatch(posted[0], /India time|UTC|IST|\+05:30/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('WH-723: tests/wh723_sensor_alerts_sql.sql holds exact SENSOR_ALERTS_SQL and is registered in tests/migrations.sh', () => {
  const sqlPath = fileURLToPath(new URL('./wh723_sensor_alerts_sql.sql', import.meta.url));
  const sql = readFileSync(sqlPath, 'utf8');
  assert.ok(sql.includes(`\n${SENSOR_ALERTS_SQL}\n`), 'tests/wh723_sensor_alerts_sql.sql must contain exact SENSOR_ALERTS_SQL verbatim');
  const migrationsSh = readFileSync(new URL('./migrations.sh', import.meta.url), 'utf8');
  assert.match(migrationsSh, /tests\/wh723_sensor_alerts_sql\.sql/);
});
