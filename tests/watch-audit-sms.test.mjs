import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, existsSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import * as W from '../scripts/watch.mjs';
import { repo } from './backup-test-helpers.mjs';

// WH-115 (audit_write_failed) and WH-119 (sms_ceiling_reached): the two read-only database checks of scripts/watch.mjs against a fake compose.
const NOW = Date.parse('2026-11-07T10:00:00Z');
function world({ db = 0, psql = { status: 0, stdout: '' } } = {}) {
  const calls = [];
  const deps = {
    state: '/nonexistent-state', root: '/nonexistent-root', env: {}, now: () => NOW, readText: () => null,
    run: (command, args) => {
      const line = `${command} ${args.join(' ')}`;
      calls.push(line);
      if (line.includes('pg_isready')) return { status: db, stdout: '', stderr: '' };
      if (line.includes('psql')) return { stderr: '', ...psql };
      return { status: 1, stdout: '', stderr: 'unexpected' };
    },
  };
  return { calls, ctx: W.makeContext(deps, W.freshState(NOW)) };
}
const query = calls => calls.find(line => line.includes('psql'));

test('both checks are registered', () => {
  assert.ok(W.CHECKS.some(([name, fn]) => name === 'audit_writes' && fn === W.checkAuditWrites));
  assert.ok(W.CHECKS.some(([name, fn]) => name === 'sms_ceiling' && fn === W.checkSmsCeiling));
});

test('audit_write_failed: no failure in 24 hours passes; failures fail with the count, the tables and the latest time, repeated daily', () => {
  const clean = world({ psql: { status: 0, stdout: '0||\n' } });
  assert.deepEqual(W.checkAuditWrites(clean.ctx).map(r => [r.check, r.id, r.ok, r.summary]), [['audit_writes', 'audit_write_failed', true, 'Every audit row of the last 24 hours was written']]);
  assert.match(query(clean.calls), /audit_write_failures WHERE created_at > now\(\) - interval '24 hours'/);
  assert.match(query(clean.calls), /-U supabase_admin -d postgres/);
  const one = world({ psql: { status: 0, stdout: '1|grn|2026-11-07 09:00:00+00\n' } });
  const [single] = W.checkAuditWrites(one.ctx);
  assert.equal(single.ok, false);
  assert.equal(single.summary, '1 audit row could not be written in the last 24 hours (tables: grn; latest 2026-11-07 09:00:00+00). The saves went through.');
  assert.equal(single.repeatHours, 24);
  const many = world({ psql: { status: 0, stdout: '7|invoice,grn|2026-11-07 09:30:00+00\n' } });
  assert.match(W.checkAuditWrites(many.ctx)[0].summary, /^7 audit rows could not be written in the last 24 hours \(tables: invoice, grn; latest/);
  assert.match(W.checkAuditWrites(many.ctx)[0].detail, /audit_write_failures/);
});

test('audit_write_failed: not judged when the database is down; a query that fails or answers nonsense is an error of the check', () => {
  const down = world({ db: 1 });
  assert.equal(W.checkAuditWrites(down.ctx), null);
  assert.throws(() => W.checkAuditWrites(world({ psql: { status: 1, stdout: '', stderr: 'boom' } }).ctx), /audit failure query failed: boom/);
  assert.throws(() => W.checkAuditWrites(world({ psql: { status: 0, stdout: 'x|y|z\n' } }).ctx), /unexpected audit failure query output/);
});

// "hour used | hourly cap | day used | daily cap" as the query prints them.
const ceiling = out => W.checkSmsCeiling(world({ psql: { status: 0, stdout: `${out}\n` } }).ctx);

test('sms_ceiling_reached: below both ceilings passes; the hourly ceiling is 300 when unset and the daily one has none when unset', () => {
  assert.deepEqual(ceiling('10|60|20|300').map(r => [r.id, r.ok, r.summary]), [['sms_ceiling_reached', true, 'The SMS spending ceilings are not reached']]);
  assert.equal(ceiling('299||5000000|')[0].ok, true, 'unset hourly = 300, no daily ceiling');
  assert.equal(ceiling('300||0|')[0].ok, false, 'unset hourly = 300 reached at 300');
  assert.equal(ceiling('10|abc|0|xyz')[0].ok, true, 'values that are not whole numbers mean the default / none');
});

test('sms_ceiling_reached: reaching the hourly or the daily ceiling (>=) fails, naming each, repeated daily', () => {
  const [hour] = ceiling('60|60|3|300');
  assert.equal(hour.ok, false);
  assert.equal(hour.summary, 'The SMS spending ceiling is reached: 60 of 60 SMS sends this hour. Sign-in code requests are refused until it frees up.');
  assert.equal(hour.repeatHours, 24);
  const [day] = ceiling('1|60|300|300');
  assert.equal(day.summary, 'The SMS spending ceiling is reached: 300 of 300 SMS sends in 24 hours. Sign-in code requests are refused until it frees up.');
  const [both] = ceiling('61|60|301|300');
  assert.match(both.summary, /61 of 60 SMS sends this hour; 301 of 300 SMS sends in 24 hours/);
  assert.match(both.detail, /OPERATOR_INSTALL\.md, "SMS spending ceiling"/);
  assert.equal(ceiling('59|60|299|300')[0].ok, true, 'one below is fine');
});

test('sms_ceiling_reached: the query reads the counters of operator_prepare_otp; not judged when the database is down; nonsense is an error', () => {
  const w = world({ psql: { status: 0, stdout: '0||0|\n' } });
  W.checkSmsCeiling(w.ctx);
  assert.match(query(w.calls), /operator_otp_global_limit/);
  assert.match(query(w.calls), /otp_provider_attempts/);
  assert.match(query(w.calls), /otp_global_hourly_cap/);
  assert.match(query(w.calls), /otp_daily_provider_attempt_cap/);
  assert.equal(W.checkSmsCeiling(world({ db: 1 }).ctx), null);
  assert.throws(() => W.checkSmsCeiling(world({ psql: { status: 1, stdout: '', stderr: 'denied' } }).ctx), /SMS ceiling query failed: denied/);
  assert.throws(() => W.checkSmsCeiling(world({ psql: { status: 0, stdout: 'a|b|c|d\n' } }).ctx), /unexpected SMS ceiling query output/);
});

// ---------------------------------------------------------------- WH-771: sms_unknown_share_hour / sms_unknown_share_day
const byId = rows => Object.fromEntries(rows.map(r => [r.id, r]));
const normSql = s => s.replace(/\s+/g, ' ').trim().replace(/;$/, '');
const HOUR_MS = 3600 * 1000;
const MIN_MS = 60 * 1000;

test('WH-771: hour share reached alone, day share reached alone, both reached, and one below', () => {
  // Hour share reached alone (30 of 30; day 30 of 150)
  const hourOnly = ceiling('30|60|30|300|30||30|1');
  assert.equal(hourOnly.length, 3);
  const h = byId(hourOnly);
  assert.equal(h.sms_ceiling_reached.ok, true);
  assert.equal(h.sms_unknown_share_hour.ok, false);
  assert.equal(h.sms_unknown_share_hour.repeatHours, 24);
  assert.equal(
    h.sms_unknown_share_hour.summary,
    'Unknown numbers have used up their share of the sign-in SMS for this hour: 30 of 30 SMS sends',
  );
  assert.match(h.sms_unknown_share_hour.detail, /^People the facility knows can still sign in; new people get no code until the hour passes\./);
  assert.equal(h.sms_unknown_share_day.ok, true);
  assert.equal(h.sms_unknown_share_day.summary, 'Unknown numbers have not used up their share of the sign-in SMS for the last 24 hours');

  // Day share reached alone (hour 0 of 30; day 150 of 150)
  const dayOnly = byId(ceiling('0|60|150|300|0||150|1'));
  assert.equal(dayOnly.sms_ceiling_reached.ok, true);
  assert.equal(dayOnly.sms_unknown_share_hour.ok, true);
  assert.equal(dayOnly.sms_unknown_share_day.ok, false);
  assert.equal(dayOnly.sms_unknown_share_day.repeatHours, 24);
  assert.equal(
    dayOnly.sms_unknown_share_day.summary,
    'Unknown numbers have used up their share of the sign-in SMS for the last 24 hours: 150 of 150 SMS sends',
  );
  assert.match(dayOnly.sms_unknown_share_day.detail, /^People the facility knows can still sign in; new people get no code until older sends leave the 24 hours\./);

  // Both hour and day shares reached together
  const both = byId(ceiling('30|60|150|300|30||150|1'));
  assert.equal(both.sms_ceiling_reached.ok, true);
  assert.equal(both.sms_unknown_share_hour.ok, false);
  assert.equal(both.sms_unknown_share_hour.repeatHours, 24);
  assert.equal(both.sms_unknown_share_day.ok, false);
  assert.equal(both.sms_unknown_share_day.repeatHours, 24);
  assert.notEqual(both.sms_unknown_share_hour.id, both.sms_unknown_share_day.id);

  // One below each share passes cleanly
  const below = byId(ceiling('29|60|149|300|29||149|1'));
  assert.equal(below.sms_ceiling_reached.ok, true);
  assert.equal(below.sms_unknown_share_hour.ok, true);
  assert.equal(below.sms_unknown_share_day.ok, true);
});

test('WH-771: whole ceiling in same window suppresses that share; whole ceiling in other window switches advice text', () => {
  // Same window: hour ceiling reached suppresses sms_unknown_share_hour
  const sameHour = byId(ceiling('60|60|60|300|30||60|1'));
  assert.equal(sameHour.sms_ceiling_reached.ok, false);
  assert.equal(sameHour.sms_unknown_share_hour.ok, true);
  assert.equal(sameHour.sms_unknown_share_day.ok, true);

  // Same window: day ceiling reached suppresses sms_unknown_share_day
  const sameDay = byId(ceiling('10|60|300|300|10||150|1'));
  assert.equal(sameDay.sms_ceiling_reached.ok, false);
  assert.equal(sameDay.sms_unknown_share_hour.ok, true);
  assert.equal(sameDay.sms_unknown_share_day.ok, true);

  // Other window direction 1: hourHit && !dayHit && dayUnknown >= dayShare
  const otherHourHit = byId(ceiling('60|60|200|300|0||150|1'));
  assert.equal(otherHourHit.sms_ceiling_reached.ok, false);
  assert.equal(otherHourHit.sms_unknown_share_hour.ok, true);
  assert.equal(otherHourHit.sms_unknown_share_day.ok, false);
  assert.match(otherHourHit.sms_unknown_share_day.detail, /^The SMS spending ceiling is reached too, so nobody gets a code now\./);
  assert.doesNotMatch(otherHourHit.sms_unknown_share_day.detail, /can still sign in/);

  // Other window direction 2: !hourHit && dayHit && hourUnknown >= hourShare
  const otherDayHit = byId(ceiling('30|60|300|300|30||30|1'));
  assert.equal(otherDayHit.sms_ceiling_reached.ok, false);
  assert.equal(otherDayHit.sms_unknown_share_hour.ok, false);
  assert.equal(otherDayHit.sms_unknown_share_day.ok, true);
  assert.match(otherDayHit.sms_unknown_share_hour.detail, /^The SMS spending ceiling is reached too, so nobody gets a code now\./);
  assert.doesNotMatch(otherDayHit.sms_unknown_share_hour.detail, /can still sign in/);

  // Every generated detail stays within clip(..., 300)
  for (const row of [...Object.values(sameHour), ...Object.values(sameDay), ...Object.values(otherHourHit), ...Object.values(otherDayHit)]) {
    assert.ok(row.detail.length <= 300, `${row.id} detail length ${row.detail.length} exceeds 300`);
  }
});

test('WH-771: stored otp_unknown_hourly_cap, no daily limit, limit 1, odd limits, pre-WH-728 DB, and malformed output', () => {
  // Stored share below hourCap (10 < 60) used verbatim
  assert.equal(byId(ceiling('9|60|9|300|9|10|9|1')).sms_unknown_share_hour.ok, true);
  const storedHit = byId(ceiling('10|60|10|300|10|10|10|1')).sms_unknown_share_hour;
  assert.equal(storedHit.ok, false);
  assert.match(storedHit.summary, /10 of 10 SMS sends/);

  // Stored share equal to hourCap (60 == 60) falls back to half(60) = 30
  assert.equal(byId(ceiling('29|60|29|300|29|60|29|1')).sms_unknown_share_hour.ok, true);
  const eqHit = byId(ceiling('30|60|30|300|30|60|30|1')).sms_unknown_share_hour;
  assert.equal(eqHit.ok, false);
  assert.match(eqHit.summary, /30 of 30 SMS sends/);

  // Stored share above hourCap (90 > 60) falls back to half(60) = 30
  assert.equal(byId(ceiling('29|60|29|300|29|90|29|1')).sms_unknown_share_hour.ok, true);
  const aboveHit = byId(ceiling('30|60|30|300|30|90|30|1')).sms_unknown_share_hour;
  assert.equal(aboveHit.ok, false);
  assert.match(aboveHit.summary, /30 of 30 SMS sends/);

  // Stored share '0': fires at 0 used when hourCap > 0; suppressed when hourCap === 0
  const zeroShare = byId(ceiling('0|60|0|300|0|0|0|1'));
  assert.equal(zeroShare.sms_ceiling_reached.ok, true);
  assert.equal(zeroShare.sms_unknown_share_hour.ok, false);
  assert.match(zeroShare.sms_unknown_share_hour.summary, /0 of 0 SMS sends/);
  const zeroCap = byId(ceiling('0|0|0|300|0|0|0|1'));
  assert.equal(zeroCap.sms_ceiling_reached.ok, false);
  assert.equal(zeroCap.sms_unknown_share_hour.ok, true);

  // Non-numeric stored share falls back to half(60) = 30
  assert.equal(byId(ceiling('29|60|29|300|29|abc|29|1')).sms_unknown_share_hour.ok, true);
  const badStored = byId(ceiling('30|60|30|300|30|abc|30|1')).sms_unknown_share_hour;
  assert.equal(badStored.ok, false);
  assert.match(badStored.summary, /30 of 30 SMS sends/);

  // No daily limit: sms_unknown_share_day stays ok even with huge dayUnknown
  assert.equal(byId(ceiling('0|60|9999999||0||9999999|1')).sms_unknown_share_day.ok, true);

  // Limit 1: half(1) = 1 -> 0 ok, 1 whole ceiling suppresses share; with stored share 0 and hourCap=1 -> share fires at 0
  const oneZero = byId(ceiling('0|1|0|1|0||0|1'));
  assert.equal(oneZero.sms_ceiling_reached.ok, true);
  assert.equal(oneZero.sms_unknown_share_hour.ok, true);
  assert.equal(oneZero.sms_unknown_share_day.ok, true);
  const oneHit = byId(ceiling('1|1|1|1|1||1|1'));
  assert.equal(oneHit.sms_ceiling_reached.ok, false);
  assert.equal(oneHit.sms_unknown_share_hour.ok, true);
  assert.equal(oneHit.sms_unknown_share_day.ok, true);
  const oneStoredZero = byId(ceiling('0|1|0||0|0|0|1'));
  assert.equal(oneStoredZero.sms_ceiling_reached.ok, true);
  assert.equal(oneStoredZero.sms_unknown_share_hour.ok, false);

  // Odd limits: 5 -> 3, 7 -> 4, 301 -> 151
  assert.equal(byId(ceiling('2|5|3|7|2||3|1')).sms_unknown_share_hour.ok, true);
  assert.equal(byId(ceiling('2|5|3|7|2||3|1')).sms_unknown_share_day.ok, true);
  assert.equal(byId(ceiling('3|5|4|7|3||4|1')).sms_unknown_share_hour.ok, false);
  assert.equal(byId(ceiling('3|5|4|7|3||4|1')).sms_unknown_share_day.ok, false);
  assert.equal(byId(ceiling('150|301|0||150||0|1')).sms_unknown_share_hour.ok, true);
  const odd301 = byId(ceiling('151|301|0||151||0|1')).sms_unknown_share_hour;
  assert.equal(odd301.ok, false);
  assert.match(odd301.summary, /151 of 151 SMS sends/);

  // Pre-WH-728 database (hasShare === '0'): only sms_ceiling_reached, no error, no share alert
  const legacy = ceiling('30|60|150|300|30||150|0');
  assert.deepEqual(legacy.map(r => r.id), ['sms_ceiling_reached']);
  assert.equal(legacy[0].ok, true);

  // Malformed hourUnknownText or dayUnknownText when hasShare === '1' throws
  assert.throws(() => ceiling('0|60|0|300|bad||0|1'), /unexpected SMS ceiling query output/);
  assert.throws(() => ceiling('0|60|0|300|0||bad|1'), /unexpected SMS ceiling query output/);
});

test('WH-771: parity guards for operator_prepare_otp.sql, docs, and wh771_sms_unknown_share.sql', () => {
  const fnSql = readFileSync(join(repo, 'migrations/definitions/operator_prepare_otp.sql'), 'utf8');
  assert.match(fnSql, /\bprovider_unknown\b/, 'SMS_CEILING_SQL detects WH-728 by strpos(p.prosrc, provider_unknown) > 0');

  const monitoring = readFileSync(join(repo, 'docs/MONITORING.md'), 'utf8');
  const install = readFileSync(join(repo, 'docs/OPERATOR_INSTALL.md'), 'utf8');
  for (const id of ['sms_unknown_share_hour', 'sms_unknown_share_day']) {
    assert.ok(monitoring.includes(id), `docs/MONITORING.md must document ${id}`);
    assert.ok(install.includes(id), `docs/OPERATOR_INSTALL.md must document ${id}`);
  }

  // Exact SMS_CEILING_SQL match between scripts/watch.mjs and tests/wh771_sms_unknown_share.sql
  const watchSrc = readFileSync(join(repo, 'scripts/watch.mjs'), 'utf8');
  const watchSqlMatch = watchSrc.match(/const SMS_CEILING_SQL = `([\s\S]*?)`;/);
  assert.ok(watchSqlMatch, 'SMS_CEILING_SQL constant must exist in scripts/watch.mjs');

  const sqlTest = readFileSync(join(repo, 'tests/wh771_sms_unknown_share.sql'), 'utf8');
  const testSqlMatch = sqlTest.match(/-- WH771_SMS_CEILING_SQL_START([\s\S]*?)-- WH771_SMS_CEILING_SQL_END/);
  assert.ok(testSqlMatch, 'wh771_sms_unknown_share.sql must mark SMS_CEILING_SQL block');
  assert.equal(normSql(testSqlMatch[1]), normSql(watchSqlMatch[1]), 'SQL suite must run exact SMS_CEILING_SQL from watch.mjs');

  // Exact OPERATOR_INSTALL.md address query match
  const docAddrMatch = install.match(/SELECT warehouse_security\.address_line\(ip_address\)[\s\S]*?LIMIT 20;/);
  assert.ok(docAddrMatch, 'OPERATOR_INSTALL.md must contain the address query');
  const testAddrMatch = sqlTest.match(/-- WH771_ADDRESS_QUERY_START([\s\S]*?)-- WH771_ADDRESS_QUERY_END/);
  assert.ok(testAddrMatch, 'wh771_sms_unknown_share.sql must mark address query block');
  assert.equal(normSql(testAddrMatch[1]), normSql(docAddrMatch[0]), 'SQL suite must run exact OPERATOR_INSTALL.md address query');
});

test('WH-771: end-to-end watch.mjs alert lifecycle (post, 24h repeat, auto-clear, second episode, no phone number)', async () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-wh771-'));
  const state = join(scratch, 'acme');
  const proc = join(scratch, 'proc');
  const cgroup = join(scratch, 'cgroup');
  for (const dir of ['', 'config', 'public', 'backups']) mkdirSync(join(state, dir), { recursive: true, mode: 0o700 });
  mkdirSync(proc);
  mkdirSync(cgroup);
  writeFileSync(join(state, 'config/compose.env'), 'WAREHOUSE_PROJECT_NAME=warehouse-test\nGATEWAY_HTTP_PORT=18000\n', { mode: 0o600 });
  writeFileSync(join(state, 'public/instance.json'), JSON.stringify({ schemaVersion: 1, instanceId: 'iid-wh771', companyName: 'Test Cold', canonicalOrigin: 'https://test.example.invalid' }));
  writeFileSync(join(state, 'config/slack-webhook-url'), 'https://hooks.slack.com/services/T0TEST/B0TEST/fakeWebhookToken123\n', { mode: 0o600 });

  let clock = Date.parse('2026-12-23T06:00:00Z');
  let currentPsql = '30|60|30|300|30||30|1\n';
  const posts = [];
  const alertPosts = () => posts.filter(p => !p.text.startsWith('Monitoring is alive'));
  const logs = [];
  const deps = {
    state, root: repo, env: {}, proc, cgroup, usbEtc: join(scratch, 'etc'), heartbeatAt: '09:00',
    now: () => clock,
    log: msg => logs.push(String(msg)),
    readText: p => { try { return readFileSync(p, 'utf8'); } catch { return null; } },
    statfs: () => ({ bsize: 4096, bavail: 50, blocks: 100 }),
    fetch: async () => { throw new Error('no network'); },
    post: async (url, text) => { posts.push({ url, text, at: clock }); return 200; },
    run: (command, args) => {
      const line = `${command} ${args.join(' ')}`;
      if (line.includes('pg_isready')) return { status: 0, stdout: 'accepting connections', stderr: '' };
      if (line.includes('psql')) return { status: 0, stdout: currentPsql, stderr: '' };
      return { status: 1, stdout: '', stderr: 'unexpected' };
    },
    runGroup: async () => ({ status: 0, stdout: '', stderr: '' }),
  };

  try {
    const run = () => W.runOnce(deps, { checks: [['sms_ceiling', W.checkSmsCeiling]], heal: null, reopen: null, follow: null });

    // Episode 1: 1st failing run holds (failingRuns: 2); 2nd failing run posts sms_unknown_share_hour
    await run();
    assert.equal(alertPosts().length, 0, 'first failing run does not post yet');
    clock += 5 * MIN_MS;
    await run();
    assert.equal(alertPosts().length, 1, 'second failing run posts alert');
    assert.match(alertPosts()[0].text, /Unknown numbers have used up their share of the sign-in SMS for this hour: 30 of 30 SMS sends/);
    assert.match(alertPosts()[0].text, /People the facility knows can still sign in/);

    // Silence within 24h while continuous
    clock += 23 * HOUR_MS + 50 * MIN_MS;
    await run();
    assert.equal(alertPosts().length, 1, 'no repeat before 24 hours');

    // Repeats once after 24h
    clock += 10 * MIN_MS;
    await run();
    assert.equal(alertPosts().length, 2, 'repeats after 24 hours while continuous');
    assert.match(alertPosts()[1].text, /for this hour: 30 of 30 SMS sends/);

    // Auto-clears when count drops below share
    currentPsql = '5|60|30|300|5||30|1\n';
    clock += 5 * MIN_MS;
    await run();
    assert.equal(alertPosts().length, 3, 'posts clear when count drops');
    assert.match(alertPosts()[2].text, /CLEARED/);
    assert.match(alertPosts()[2].text, /for this hour: 30 of 30 SMS sends/);

    // Second episode later the same day (well within 24h of the repeat) posts again after 2 failing runs
    currentPsql = '30|60|35|300|30||35|1\n';
    clock += 2 * HOUR_MS;
    await run();
    assert.equal(alertPosts().length, 3, 'new episode waits for second consecutive failing run');
    clock += 5 * MIN_MS;
    await run();
    assert.equal(alertPosts().length, 4, 'second episode later the same day posts again');
    assert.match(alertPosts()[3].text, /for this hour: 30 of 30 SMS sends/);

    // Also verify sms_unknown_share_day can fire while hour is active
    currentPsql = '30|60|150|300|30||150|1\n';
    clock += 5 * MIN_MS;
    await run();
    clock += 5 * MIN_MS;
    await run();
    assert.equal(alertPosts().length, 5, 'day share alert posts even while hour share alert is already standing');
    assert.match(alertPosts()[4].text, /for the last 24 hours: 150 of 150 SMS sends/);

    // No phone number anywhere in summaries, details, webhook bodies, logs, or alerts.jsonl
    const phonePattern = /(?:\+91[\s-]?)?[6-9]\d{9}\b/;
    for (const p of posts) assert.doesNotMatch(p.text, phonePattern, 'no phone number in webhook body');
    for (const l of logs) assert.doesNotMatch(l, phonePattern, 'no phone number in log output');
    const alertsLog = join(state, 'logs/alerts.jsonl');
    assert.ok(existsSync(alertsLog), 'alerts.jsonl must be written');
    const alertsText = readFileSync(alertsLog, 'utf8');
    assert.match(alertsText, /sms_unknown_share_hour/);
    assert.match(alertsText, /sms_unknown_share_day/);
    assert.doesNotMatch(alertsText, phonePattern, 'no phone number in alerts.jsonl');
  } finally {
    rmSync(scratch, { recursive: true, force: true });
  }
});
