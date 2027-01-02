import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, writeFileSync, rmSync, readFileSync, existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import * as W from '../scripts/watch.mjs';
import { endedExcursions } from '../scripts/sensor-alerts.mjs';

const NOW = Date.parse('2026-12-23T06:00:00Z');
const iso = min => new Date(NOW + min * 60000).toISOString();
const SENSOR_ID = '80000000-0000-4000-8000-000000000001';

function makeWatchWorld({ stretches, initialState = undefined, recordedThrough = NOW - 3600000 } = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'warehouse-wh800-watch-'));
  const state = join(dir, 'state');
  const proc = join(dir, 'proc');
  mkdirSync(join(state, 'public'), { recursive: true });
  mkdirSync(join(state, 'config'), { recursive: true });
  mkdirSync(proc, { recursive: true });
  writeFileSync(join(state, 'public/instance.json'), JSON.stringify({ capabilities: { sensors: true, printing: false, payments: false } }));
  writeFileSync(join(state, 'config/compose.env'), 'GATEWAY_HTTP_PORT=18000\nSENSOR_BRIDGE_HUBS=h1\n');
  writeFileSync(join(state, 'config/slack-webhook-url'), 'https://hooks.slack.com/services/T00000000/B00000000/TESTTOKEN\n', { mode: 0o600 });
  if (initialState !== undefined) {
    writeFileSync(join(state, 'config/watch-state.json'), JSON.stringify(initialState));
  }
  const posted = [];
  const deps = {
    state, root: dir, proc, env: {}, now: () => NOW,
    readText: path => { try { return readFileSync(path, 'utf8'); } catch { return null; } },
    post: async (_url, text) => { posted.push(text); return 200; },
    run: (_cmd, args, opts) => {
      const line = args.join(' ');
      if (line.includes('pg_isready')) return { status: 0, stdout: '', stderr: '' };
      if (line.includes('refresh_sensor_stretches')) return { status: 0, stdout: '', stderr: '' };
      if (line.includes('recorded_through')) return { status: 0, stdout: `${recordedThrough}\n`, stderr: '' };
      if ((opts?.input ?? '').includes('sensor_stretches')) {
        return {
          status: 0,
          stdout: JSON.stringify({
            now: iso(0),
            sensors: [{ id: SENSOR_ID, name: 'Chamber W800', location: 'Room 1', active: true, stretches }],
          }),
          stderr: '',
        };
      }
      return { status: 0, stdout: '[]', stderr: '' };
    },
  };
  const statePath = join(state, 'config/watch-state.json');
  const readState = () => (existsSync(statePath) ? JSON.parse(readFileSync(statePath, 'utf8')) : null);
  return { deps, posted, readState, clean: () => rmSync(dir, { recursive: true, force: true }) };
}

test('WH-800: endedExcursions treats sentinel alert="posted" (without posting time) as already told', () => {
  const stretches = [{
    kind: 'too_warm', from: iso(-120), to: iso(-90),
    worst: 11.5, limit: 8, beyond: 3.5, alert: 'posted',
    last_out: iso(-91), inside_to: iso(-60),
  }];
  const [res] = endedExcursions({
    sensors: [{ id: SENSOR_ID, name: 'Chamber W800', location: 'Room 1', active: true, stretches }],
    nowMs: NOW,
    since: NOW - 24 * 3600000,
    outMinutes: 15,
  });
  assert.deepEqual(res.ended, []);
  assert.equal(res.open, null);
});

test('WH-800: runOnce posts nothing old for sentinel alert="posted" with existing, missing, or old watch-state.json', async () => {
  const sentinelStretch = [{
    kind: 'too_warm', from: iso(-180), to: iso(-140),
    worst: 12.2, limit: 8, beyond: 4.2, alert: 'posted',
    last_out: iso(-141), inside_to: iso(-100),
  }];

  const cases = [
    {
      name: 'existing watch-state.json',
      initialState: {
        ...W.freshState(NOW),
        lastHeartbeat: NOW,
        sensorsEnded: { since: NOW - 300 * 60000, through: { [SENSOR_ID]: NOW - 200 * 60000 }, named: {}, posting: {} },
      },
    },
    {
      name: 'missing watch-state.json',
      initialState: undefined,
    },
    {
      name: 'old watch-state.json (since & through older than stretch)',
      initialState: {
        ...W.freshState(NOW - 7 * 24 * 3600000),
        lastHeartbeat: NOW - 7 * 24 * 3600000,
        sensorsEnded: { since: NOW - 7 * 24 * 3600000, through: { [SENSOR_ID]: NOW - 7 * 24 * 3600000 }, named: {}, posting: {} },
      },
    },
  ];

  for (const c of cases) {
    const w = makeWatchWorld({ stretches: sentinelStretch, initialState: c.initialState, recordedThrough: NOW - 24 * 3600000 });
    try {
      await W.runOnce(w.deps, { checks: [['sensor_alerts', W.checkSensorAlerts]], heal: false });
      const alertPosts = w.posted.filter(t => !t.startsWith('Monitoring is alive'));
      assert.deepEqual(alertPosts, [], `${c.name}: must post nothing old for sentinel alert='posted'`);
      assert.equal(
        w.readState().sensorsEnded.through[SENSOR_ID],
        Date.parse(sentinelStretch[0].from),
        `${c.name}: through advances past sentinel stretch`,
      );
    } finally {
      w.clean();
    }
  }
});

test('WH-800: unalerted ended stretch after an earlier alerted stretch that has cleared IS posted once as "Past temperature alarm"', async () => {
  const stretches = [
    {
      kind: 'too_warm', from: iso(-180), to: iso(-150),
      worst: 10.5, limit: 8, beyond: 2.5, alert: 'posted',
      last_out: iso(-151), inside_to: iso(-120),
    },
    {
      kind: 'too_warm', from: iso(-100), to: iso(-70),
      worst: 12.8, limit: 8, beyond: 4.8, alert: null,
      last_out: iso(-71), inside_to: iso(-30),
    },
  ];
  const initialState = {
    ...W.freshState(NOW),
    lastHeartbeat: NOW,
    sensorsEnded: { since: NOW - 240 * 60000, through: { [SENSOR_ID]: NOW - 200 * 60000 }, named: {}, posting: {} },
  };
  const w = makeWatchWorld({ stretches, initialState });
  try {
    await W.runOnce(w.deps, { checks: [['sensor_alerts', W.checkSensorAlerts]], heal: false });
    assert.equal(w.posted.length, 1, 'must post exactly one Slack message');
    assert.match(w.posted[0], /Past temperature alarm: Chamber W800 \(Room 1\) reached 12\.8 C, above its highest limit 8 C/);
    assert.doesNotMatch(w.posted[0], /10\.5 C/, 'earlier alerted stretch must not be reposted');
    assert.equal(w.readState().sensorsEnded.through[SENSOR_ID], Date.parse(stretches[1].from));

    // Second run must not repost it
    await W.runOnce(w.deps, { checks: [['sensor_alerts', W.checkSensorAlerts]], heal: false });
    assert.equal(w.posted.length, 1, 'second run must not repost already posted excursion');
  } finally {
    w.clean();
  }
});
