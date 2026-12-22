// WH-762 (W11, W12, L13, L35), WH-776, WH-777:
//  - W12: alert repeatHours survives saveState/loadState and normalizeState without collapsing to 4h.
//  - W11: db_cache_hit_low holds until cacheWindowMs (58 min) AND >= 10,000 blocks elapse, then fires;
//         resets cleanly across DB restart.
//  - L35: support-link appendLog prunes back to 12 months only once oldest entry is older than 13 months.
//  - WH-776 + L13: interpretDaily / settleCutPass / recordOffsiteCut for passes cut during backup, verify,
//         after verify (marked done, no second backup), and during offsite (without overwriting an ok run).
//  - WH-777: usbBackupWarning reads WAREHOUSE_USB_BACKUP_MAX_AGE_DAYS from config/compose.env (quoted,
//         inline comment, shorter/longer, non-numeric ignored -> falls back to 2d daily / 7d non-daily).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import {
  LIMITS, PASS_SAFE_CHECKS, checkDatabase, dailyResultPath, freshState,
  interpretDaily, loadState, normalizeState, runDaily, saveState,
} from '../scripts/watch.mjs';
import { appendLog, LOG_FILE } from '../scripts/support-link.mjs';
import {
  ATTACHED_MAX_AGE_DAYS, DAILY_MAX_AGE_DAYS, usbBackupWarning,
} from '../scripts/usb-backup-status.mjs';

const MIN = 60 * 1000;
const HOUR = 60 * MIN;
const DAY = 24 * HOUR;

function makeTempState(prefix) {
  const state = mkdtempSync(join(tmpdir(), prefix));
  mkdirSync(join(state, 'config'), { recursive: true });
  mkdirSync(join(state, 'backups'), { recursive: true });
  mkdirSync(join(state, 'logs'), { recursive: true });
  return {
    state,
    cleanup: () => rmSync(state, { recursive: true, force: true }),
  };
}

function makeWatchCtx(state, data, { now = Date.now(), dbReply, run } = {}) {
  return {
    state,
    root: state,
    proc: '/proc',
    data,
    memo: {},
    dailyAt: '02:00',
    now: () => now,
    setNow: (t) => { now = t; },
    readText: (path) => {
      try { return readFileSync(path, 'utf8'); } catch { return null; }
    },
    env_: () => ({}),
    compose: (args) => {
      if (args.includes('pg_isready')) return { status: 0, stdout: 'accepting connections\n', stderr: '' };
      if (args.includes('psql')) return { status: 0, stdout: `${dbReply()}\n`, stderr: '' };
      return { status: 0, stdout: '', stderr: '' };
    },
    run: run ?? (() => ({ status: 0, stdout: '', stderr: '' })),
    log: () => {},
  };
}

test('WH-762 W12: alert repeatHours survives saveState/loadState and normalizeState without collapsing to 4h', () => {
  const fx = makeTempState('wh762-w12-');
  try {
    const now = Date.UTC(2026, 11, 22, 10, 0, 0);
    const data = freshState(now);
    data.alerts.release_update = {
      status: 'open',
      since: now - 2 * HOUR,
      lastNotified: now - 2 * HOUR,
      failingRuns: 2,
      okRuns: 0,
      repeatHours: 24,
      check: 'release',
      summary: 'A newer release is available',
      detail: 'v2.0.0',
    };
    assert.equal(PASS_SAFE_CHECKS.includes('release'), false, 'release check is skipped during partial daily pass');

    saveState(fx.state, data);
    const loaded = loadState(fx.state, now + HOUR);
    assert.equal(loaded.alerts.release_update.repeatHours, 24, 'repeatHours must persist across saveState/loadState');

    // Invalid repeatHours is dropped and logged instead of corrupting state
    const logs = [];
    const normalized = normalizeState({
      ...loaded,
      alerts: {
        ...loaded.alerts,
        bad_repeat: { ...loaded.alerts.release_update, repeatHours: 'twenty-four' },
      },
    }, now + HOUR, (msg) => logs.push(msg));
    assert.equal(normalized.alerts.release_update.repeatHours, 24);
    assert.equal('repeatHours' in normalized.alerts.bad_repeat, false);
    assert.ok(logs.some(m => m.includes('repeatHours')));
  } finally {
    fx.cleanup();
  }
});

test('WH-762 W11: db_cache_hit_low holds until cacheWindowMs (58 min) and >= 10,000 blocks, fires, and resets on DB restart', () => {
  const fx = makeTempState('wh762-w11-');
  try {
    assert.equal(LIMITS.cacheWindowMs, 58 * MIN);
    assert.equal(LIMITS.cacheMinBlocks, 10000);

    let t = Date.UTC(2026, 11, 22, 6, 0, 0);
    let hit = 100000;
    let read = 10000;
    const data = freshState(t);
    data.containers.db = { startedAt: new Date(t - HOUR).toISOString() };
    const ctx = makeWatchCtx(fx.state, data, {
      now: t,
      dbReply: () => `5|0|${hit}|${read}|0|0`,
    });
    const getCache = (results) => results.find(r => r.id === 'db_cache_hit_low');

    // 1. First run: baseline captured, held
    const r1 = getCache(checkDatabase(ctx));
    assert.equal(r1.ok, true);
    assert.equal(r1.hold, true);

    // 2. 57 minutes later (< 58 min) with 20,000 blocks at 50% hit ratio: still held
    t += 57 * MIN; ctx.setNow(t);
    hit += 10000; read += 10000;
    const r2 = getCache(checkDatabase(ctx));
    assert.equal(r2.hold, true, 'must hold before cacheWindowMs (58 min) elapses');

    // 3. 58 minutes elapsed but only 9,000 total blocks (< 10,000): still held
    t = Date.UTC(2026, 11, 22, 6, 0, 0) + 58 * MIN; ctx.setNow(t);
    hit = 100000 + 4500; read = 10000 + 4500;
    const r3 = getCache(checkDatabase(ctx));
    assert.equal(r3.hold, true, 'must hold when fewer than 10,000 blocks elapsed');

    // 4. 58 minutes elapsed AND 20,000 blocks at 50% hit ratio (< 90%): fires!
    hit = 100000 + 10000; read = 10000 + 10000;
    const r4 = getCache(checkDatabase(ctx));
    assert.equal(r4.ok, false, 'must fire db_cache_hit_low when window & block minimums met and ratio < 90%');
    assert.equal(r4.hold, undefined);
    assert.match(r4.summary, /50\.0%/);

    // 5. DB restart after baseline: resets cleanly and holds again
    t += 60 * MIN; ctx.setNow(t);
    data.containers.db.startedAt = new Date(t - 5 * MIN).toISOString();
    hit += 1000; read += 19000;
    const r5 = getCache(checkDatabase(ctx));
    assert.equal(r5.ok, true);
    assert.equal(r5.hold, true, 'must reset and hold after DB restart');
    assert.equal(data.dbCache.hit, hit);
    assert.equal(data.dbCache.read, read);
  } finally {
    fx.cleanup();
  }
});

test('WH-762 L35: support-link appendLog prunes back to 12 months only once oldest line passes 13 months', () => {
  const fx = makeTempState('wh762-l35-');
  try {
    const now = Date.UTC(2026, 11, 22, 12, 0, 0);
    const logPath = join(fx.state, LOG_FILE);

    // Seed with entries: 12.5 months old (under 13m) and 1 month old
    const t125m = new Date(now - 380 * DAY).toISOString();
    const t1m = new Date(now - 30 * DAY).toISOString();
    writeFileSync(logPath, `${JSON.stringify({ t: t125m, id: 'keep-until-13m' })}\n${JSON.stringify({ t: t1m, id: 'recent' })}\n`, { mode: 0o600 });
    const inoBefore = statSync(logPath).ino;

    appendLog(fx.state, { t: new Date(now).toISOString(), id: 'new-1' }, now);
    const inoAfterNoPrune = statSync(logPath).ino;
    assert.equal(inoAfterNoPrune, inoBefore, 'must append in place without rewriting when oldest entry is under 13 months');
    assert.equal(readFileSync(logPath, 'utf8').trim().split('\n').length, 3);

    // Seed with oldest entry > 13 months (400 days), one at 12.5 months (380 days), one recent
    const t131m = new Date(now - 400 * DAY).toISOString();
    writeFileSync(logPath, [
      JSON.stringify({ t: t131m, id: 'drop-13m' }),
      JSON.stringify({ t: t125m, id: 'drop-12.5m' }),
      JSON.stringify({ t: t1m, id: 'keep-1m' }),
    ].join('\n') + '\n', { mode: 0o600 });
    const inoBeforePrune = statSync(logPath).ino;

    appendLog(fx.state, { t: new Date(now).toISOString(), id: 'new-2' }, now);
    const inoAfterPrune = statSync(logPath).ino;
    assert.notEqual(inoAfterPrune, inoBeforePrune, 'must atomically replace log file when pruning');
    const kept = readFileSync(logPath, 'utf8').trim().split('\n').map(l => JSON.parse(l).id);
    assert.deepEqual(kept, ['keep-1m', 'new-2'], 'must prune back to 12 months once oldest exceeds 13 months');
  } finally {
    fx.cleanup();
  }
});

test('WH-776 + WH-762 L13: interpretDaily, settleCutPass, and recordOffsiteCut handle cut passes cleanly', async () => {
  const fx = makeTempState('wh776-cut-');
  try {
    const startMs = Date.UTC(2026, 11, 22, 2, 0, 0);
    const stamp = 'warehouse-20261222T020005Z';
    const backupDir = join(fx.state, 'backups', stamp);
    mkdirSync(backupDir, { recursive: true });
    writeFileSync(join(backupDir, 'metadata.txt'), 'ok\n');

    // Enable offsite so interpretDaily tracks a cut offsite step
    writeFileSync(join(fx.state, 'config/offsite.conf'), 'ENABLED=yes\nBUCKET=fictional\n', { mode: 0o600 });
    writeFileSync(join(fx.state, 'config/compose.env'), 'WAREHOUSE_OFFSITE_ENABLED=yes\n', { mode: 0o600 });

    const data = freshState(startMs);
    const ctx = makeWatchCtx(fx.state, data, { now: startMs + 5 * HOUR });

    // Case 1: cut during backup -> backup failed
    const cutBackup = interpretDaily(ctx, { status: null, stderr: '', interrupted: true }, {});
    assert.equal(cutBackup.backup.result, 'failed');
    assert.match(cutBackup.backup.message, /cut short/);

    // Case 2: cut during verify -> backup ok preserved, verify marked failed
    const cutVerify = interpretDaily(ctx, { status: null, stderr: '', interrupted: true }, {
      backup: 'ok',
      backup_dir: backupDir,
    });
    assert.equal(cutVerify.backup.result, 'ok');
    assert.equal(cutVerify.verify.result, 'failed');
    assert.match(cutVerify.verify.message, /cut short/);

    // Case 3: settleCutPass with backup=ok + verify=ok (cut during prune) -> marked done, no second backup runner call
    const dateKey = new Date(startMs).getFullYear() + '-' +
      String(new Date(startMs).getMonth() + 1).padStart(2, '0') + '-' +
      String(new Date(startMs).getDate()).padStart(2, '0');
    writeFileSync(dailyResultPath(fx.state), [
      'backup=ok',
      `backup_dir=${backupDir}`,
      'verify=ok',
    ].join('\n') + '\n');

    const nowLocal = new Date(2026, 11, 22, 3, 0, 0).getTime();
    const localStart = new Date(2026, 11, 22, 2, 0, 0).getTime();
    const localStamp = 'warehouse-20261222T020005Z';
    const localBackupDir = join(fx.state, 'backups', localStamp);
    mkdirSync(localBackupDir, { recursive: true });
    writeFileSync(join(localBackupDir, 'metadata.txt'), 'ok\n');
    writeFileSync(dailyResultPath(fx.state), `backup=ok\nbackup_dir=${localBackupDir}\nverify=ok\n`);

    const offsiteCalls = [];
    let runnerCalls = 0;
    const d3 = freshState(localStart);
    d3.dailyRunning = { startedAt: localStart };
    d3.dailyAttempt = { date: '2026-12-22', count: 0, lastAt: null, done: false };
    const ctx3 = makeWatchCtx(fx.state, d3, {
      now: nowLocal + 5 * HOUR, // past jobStaleMs (4h) so settleCutPass triggers
      run: (cmd, args) => {
        if (args.includes('mark-failed')) offsiteCalls.push(args);
        return { status: 0, stdout: '', stderr: '' };
      },
    });
    // Keep daily window open: set dailyAt to match localStart + 5h
    const nowDate = new Date(nowLocal + 5 * HOUR);
    ctx3.dailyAt = `${String(nowDate.getHours()).padStart(2, '0')}:00`;
    d3.dailyAttempt.date = '2026-12-22';

    await runDaily(ctx3, d3, async () => true, async () => { runnerCalls += 1; return { backup: { result: 'ok' }, verify: { result: 'ok' }, prune: { result: 'ok' }, retention: { result: 'ok' } }; });
    assert.equal(d3.dailyAttempt.done, true, 'pass with verified backup must be marked done without running a second backup');
    assert.equal(runnerCalls, 0, 'must not launch a second full backup when verify=ok was already proved');
    assert.equal(d3.lastDailyRun.retention.result, 'failed', 'cut step (prune) must be reported failed as retention');
    assert.match(d3.lastDailyRun.retention.message, /removing old backups failed.*cut short/);

    // Case 4: cut during offsite when offsite.last is from an earlier run -> mark-failed IS called
    writeFileSync(join(fx.state, 'config/offsite.last'), `status=ok\nfinished_epoch=${Math.floor((localStart - HOUR) / 1000)}\n`);
    writeFileSync(dailyResultPath(fx.state), [
      'backup=ok',
      `backup_dir=${localBackupDir}`,
      'verify=ok',
      'prune=ok',
      'retention=ok',
    ].join('\n') + '\n');
    const offCallsOld = [];
    const d4 = freshState(localStart);
    d4.dailyRunning = { startedAt: localStart };
    d4.dailyAttempt = { date: '2026-12-22', count: 0, lastAt: null, done: false };
    const ctx4 = makeWatchCtx(fx.state, d4, {
      now: nowLocal + 5 * HOUR,
      run: (cmd, args) => {
        if (args.includes('mark-failed')) offCallsOld.push(args);
        return { status: 0, stdout: '', stderr: '' };
      },
    });
    ctx4.dailyAt = ctx3.dailyAt;
    await runDaily(ctx4, d4, async () => true, async () => { throw new Error('should not rerun'); });
    assert.equal(offCallsOld.length, 1, 'must mark offsite failed when cut before offsite recorded its own end');

    // Case 5: cut right after offsite already recorded ok for THIS pass -> must NOT overwrite offsite.last
    writeFileSync(join(fx.state, 'config/offsite.last'), `status=ok\nfinished_epoch=${Math.floor((localStart + 10 * MIN) / 1000)}\n`);
    const offCallsFresh = [];
    const d5 = freshState(localStart);
    d5.dailyRunning = { startedAt: localStart };
    d5.dailyAttempt = { date: '2026-12-22', count: 0, lastAt: null, done: false };
    const ctx5 = makeWatchCtx(fx.state, d5, {
      now: nowLocal + 5 * HOUR,
      run: (cmd, args) => {
        if (args.includes('mark-failed')) offCallsFresh.push(args);
        return { status: 0, stdout: '', stderr: '' };
      },
    });
    ctx5.dailyAt = ctx3.dailyAt;
    await runDaily(ctx5, d5, async () => true, async () => { throw new Error('should not rerun'); });
    assert.equal(offCallsFresh.length, 0, 'must not overwrite an already-ok offsite.last from this pass');
  } finally {
    fx.cleanup();
  }
});

test('WH-777: usbBackupWarning reads WAREHOUSE_USB_BACKUP_MAX_AGE_DAYS from config/compose.env', () => {
  const fx = makeTempState('wh777-usb-');
  const prevEnv = process.env.WAREHOUSE_USB_BACKUP_MAX_AGE_DAYS;
  delete process.env.WAREHOUSE_USB_BACKUP_MAX_AGE_DAYS;
  try {
    assert.equal(DAILY_MAX_AGE_DAYS, 2);
    assert.equal(ATTACHED_MAX_AGE_DAYS, 7);

    const now = Date.UTC(2026, 11, 22, 12, 0, 0);
    const etcDir = join(fx.state, 'etc');
    mkdirSync(etcDir, { recursive: true });
    const writeLastCopy = (daysAgo) => {
      const epoch = Math.floor((now - daysAgo * DAY) / 1000);
      writeFileSync(join(fx.state, 'config/usb-backup.last'), `result=ok\nlast_success_epoch=${epoch}\n`);
    };
    const setDaily = (daily) => {
      writeFileSync(
        join(etcDir, 'warehouse-usb-backup.conf'),
        `STATE=${fx.state}\nENCRYPT=no\nENCRYPT_SET=typed\nDAILY=${daily ? 'yes' : 'no'}\n`,
      );
    };
    const setComposeEnv = (line) => {
      writeFileSync(join(fx.state, 'config/compose.env'), `${line}\n`, { mode: 0o600 });
    };

    // Shorter than default (1 day, daily copy on): 1 day old is stale (days >= 1)
    setDaily(true);
    writeLastCopy(1);
    setComposeEnv('WAREHOUSE_USB_BACKUP_MAX_AGE_DAYS=1');
    assert.match(usbBackupWarning(fx.state, { now, etc: etcDir }) ?? '', /1 days? old/i);

    // Longer than default (5 days, daily copy on): 3 days old is NOT stale
    writeLastCopy(3);
    setComposeEnv('WAREHOUSE_USB_BACKUP_MAX_AGE_DAYS=5');
    assert.equal(usbBackupWarning(fx.state, { now, etc: etcDir }), null);

    // Quoted value with inline # comment
    writeLastCopy(1);
    setComposeEnv('WAREHOUSE_USB_BACKUP_MAX_AGE_DAYS="1" # operator limit');
    assert.match(usbBackupWarning(fx.state, { now, etc: etcDir }) ?? '', /1 days? old/i, 'quoted + inline comment value must be parsed');

    // Non-numeric ignored -> falls back to 2d daily
    setComposeEnv('WAREHOUSE_USB_BACKUP_MAX_AGE_DAYS=three');
    writeLastCopy(1);
    assert.equal(usbBackupWarning(fx.state, { now, etc: etcDir }), null, '1d is within 2d daily default');
    writeLastCopy(2);
    assert.match(usbBackupWarning(fx.state, { now, etc: etcDir }) ?? '', /2 days old/, '2d reaches 2d daily default');

    // Non-daily (DAILY=no) fallback -> 7d
    setDaily(false);
    setComposeEnv('WAREHOUSE_USB_BACKUP_MAX_AGE_DAYS=bad');
    writeLastCopy(6);
    assert.equal(usbBackupWarning(fx.state, { now, etc: etcDir }), null, '6d is within 7d attached default');
    writeLastCopy(7);
    assert.match(usbBackupWarning(fx.state, { now, etc: etcDir }) ?? '', /7 days old/, '7d reaches 7d attached default');
  } finally {
    if (prevEnv === undefined) delete process.env.WAREHOUSE_USB_BACKUP_MAX_AGE_DAYS;
    else process.env.WAREHOUSE_USB_BACKUP_MAX_AGE_DAYS = prevEnv;
    fx.cleanup();
  }
});
