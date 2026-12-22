// WH-760: off-site copy v2 — signed config/offsite.index reuse & tamper rejection,
// concurrent offsite.lock & pruning protection, watch.mjs daily handoff,
// read_back damage detection & read_behind alert, and interrupted/resumed parallel fetch.
import test from 'node:test';
import assert from 'node:assert/strict';
import {
  mkdtempSync, mkdirSync, writeFileSync, readFileSync, existsSync,
  readdirSync, rmSync, statSync, utimesSync, chmodSync, cpSync,
} from 'node:fs';
import { spawn, spawnSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createHash } from 'node:crypto';
import { makeBackup, makeState, writeEscrow, filesUnder, repo } from './backup-test-helpers.mjs';
import { startFakeS3 } from './offsite-fake-s3.mjs';
import { offsiteStatus } from '../scripts/usb-backup-status.mjs';
import * as W from '../scripts/watch.mjs';

const rcloneOk = (() => {
  const r = spawnSync('rclone', ['version'], { encoding: 'utf8' });
  const m = /^rclone v(\d+)\.(\d+)/.exec(r.stdout ?? '');
  return r.status === 0 && m && (Number(m[1]) > 1 || Number(m[2]) >= 60);
})();
const skip = rcloneOk ? false : 'rclone 1.60 or newer is not installed';

const SECRET = 'FAKESecretKeyValue1234567890';
const KEYID = 'FAKEACCESSKEY01';
const BUCKET = 'warehouse-offsite-v2-test';
const SCRIPT = join(repo, 'scripts/offsite.sh');
const HOUR = 3600 * 1000;
const T0 = new Date(2026, 10, 14, 10, 0, 0).getTime();

const run = (args, { env = {}, cmd = 'bash', cwd } = {}) => new Promise(resolve => {
  const child = spawn(cmd, args, { cwd, env: { ...process.env, ...env } });
  let stdout = ''; let stderr = '';
  child.stdout.on('data', d => { stdout += d; });
  child.stderr.on('data', d => { stderr += d; });
  child.on('close', status => resolve({ status, stdout, stderr, all: stdout + stderr }));
});

const day = (n) => `warehouse-202611${String(n).padStart(2, '0')}T010000Z`;
function fixedTimes(dir) {
  const walk = path => {
    for (const entry of readdirSync(path, { withFileTypes: true })) {
      const full = join(path, entry.name);
      if (entry.isDirectory()) walk(full);
      utimesSync(full, 1700000000, 1700000000);
    }
  };
  walk(dir);
}
function night(state, name, extra = []) {
  const dir = makeBackup(join(state, 'backups', name), {
    format: 'warehouse-backup-v6',
    objects: ['documents/a.pdf/v1', 'photos/Sample Party/v2.jpg/v1', ...extra],
  });
  fixedTimes(dir);
  return dir;
}

function makeTarShim(dir) {
  const realTar = spawnSync('which', ['tar'], { encoding: 'utf8' }).stdout.trim();
  const bin = join(dir, 'tarbin');
  const log = join(dir, 'tar.log');
  mkdirSync(bin, { recursive: true });
  writeFileSync(log, '');
  writeFileSync(
    join(bin, 'tar'),
    `#!/usr/bin/env bash
for a in "$@"; do
  if [[ "$a" == "-cf" ]]; then printf '%s\\n' "$*" >> "$TAR_SHIM_LOG"; break; fi
done
exec "${realTar}" "$@"
`,
    { mode: 0o755 },
  );
  const reset = () => writeFileSync(log, '');
  const count = () => readFileSync(log, 'utf8').split('\n').filter(Boolean).length;
  return { bin, log, reset, count };
}

function hmacSign(keyFile, header, body) {
  const script = `set -euo pipefail
source "$1/scripts/backup-key.sh"
backup_key_load "$2"
backup_hmac "$BACKUP_KEY" "$3" < "$4"`;
  const tmp = mkdtempSync(join(tmpdir(), 'wh760-mac-'));
  try {
    const f = join(tmp, 'body');
    writeFileSync(f, body);
    const r = spawnSync('bash', ['-c', script, 'sh', repo, keyFile, header, f], { encoding: 'utf8' });
    assert.equal(r.status, 0, r.stderr);
    return r.stdout.trim();
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
}

async function fixture() {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-wh760-'));
  const state = makeState(scratch);
  writeEscrow(state);
  mkdirSync(join(state, 'backups'), { mode: 0o700 });
  const s3 = await startFakeS3({ accessKey: KEYID, secretKey: SECRET, bucket: BUCKET });
  const cred = join(scratch, 'offsite-credentials');
  writeFileSync(cred, `access_key_id=${KEYID}\nsecret_access_key=${SECRET}\n`, { mode: 0o600 });
  chmodSync(cred, 0o600);
  const env = { WAREHOUSE_STATE_DIR: state };
  const off = (args, extra = {}) => run([SCRIPT, ...args], { env: { ...env, ...extra } });
  const on = (extra = []) => off(['on', '--endpoint', s3.endpoint, '--bucket', BUCKET, '--credentials-file', cred, ...extra]);
  const hashBackups = () => spawnSync(
    'bash',
    ['-c', 'cd "$1/backups" && find . -type f -exec sha256sum {} + | sort -k2 | sha256sum', 'sh', state],
    { encoding: 'utf8' },
  ).stdout;
  const cleanup = async () => { await s3.close(); rmSync(scratch, { recursive: true, force: true }); };
  return { scratch, state, s3, cred, off, on, env, hashBackups, cleanup };
}

function makeWatchHarness() {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-wh760-watch-'));
  const state = join(scratch, 'acme');
  for (const dir of ['', 'config', 'public', 'backups']) mkdirSync(join(state, dir), { recursive: true, mode: 0o700 });
  writeFileSync(join(state, 'config/compose.env'), 'WAREHOUSE_PROJECT_NAME=warehouse-test\nGATEWAY_HTTP_PORT=18000\n', { mode: 0o600 });
  writeFileSync(join(state, 'public/instance.json'), JSON.stringify({ schemaVersion: 1, instanceId: 'iid-wh760', companyName: 'Test Cold', canonicalOrigin: 'https://test.example.invalid' }));
  const proc = join(scratch, 'proc'); mkdirSync(proc);
  const cgroup = join(scratch, 'cgroup'); mkdirSync(cgroup);
  const opLock = join(state, 'config/operator.lock');
  const offLock = join(state, 'config/offsite.lock');
  writeFileSync(opLock, '');
  writeFileSync(offLock, '');
  const locked = new Set();
  const writeLocks = () => {
    const lines = [...locked].map((file, idx) => `${idx + 1}: FLOCK  ADVISORY  WRITE ${4000 + idx} 08:01:${statSync(file).ino} 0 EOF`);
    writeFileSync(join(proc, 'locks'), lines.join('\n') + (lines.length ? '\n' : ''));
  };
  const h = {
    scratch, state, proc, cgroup, clock: { t: T0 }, opLock, offLock,
    lockOp: () => { locked.add(opLock); writeLocks(); },
    unlockOp: () => { locked.delete(opLock); writeLocks(); },
    lockOff: () => { locked.add(offLock); writeLocks(); },
    unlockOff: () => { locked.delete(offLock); writeLocks(); },
    deps: {
      state, root: repo, env: {}, now: () => h.clock.t,
      run: () => ({ status: 0, stdout: '', stderr: '' }),
      runGroup: async () => ({ status: 0, stdout: '', stderr: '' }),
      readText: p => { try { return readFileSync(p, 'utf8'); } catch { return null; } },
      statfs: () => ({ bsize: 4096, bavail: 50, blocks: 100 }),
      fetch: async () => ({ ok: true, status: 200, json: async () => ({}) }),
      post: async () => 200,
      proc, cgroup, usbEtc: join(scratch, 'etc'), dailyAt: '02:30', heartbeatAt: '09:00',
    },
    seedBackup: (name) => {
      const dir = join(state, 'backups', name);
      mkdirSync(dir, { recursive: true, mode: 0o700 });
      writeFileSync(join(dir, 'metadata.txt'), 'format=warehouse-backup-v6\n');
      writeFileSync(join(dir, 'instance.json'), JSON.stringify({ instanceId: 'iid-wh760' }));
      writeFileSync(join(dir, 'integrity.txt'), 'migrations=321\n');
      return dir;
    },
    cleanup: () => rmSync(scratch, { recursive: true, force: true }),
  };
  return h;
}

// ---------------------------------------------------------------- M24 / pt 3 & 7: signed offsite.index
test('offsite.index: night 1 without an index packs all files and writes a signed 0600 index with K states', { skip }, async () => {
  const f = await fixture();
  const tar = makeTarShim(f.scratch);
  try {
    const dir = night(f.state, day(12));
    assert.equal((await f.on()).status, 0);
    const indexPath = join(f.state, 'config/offsite.index');
    assert.equal(existsSync(indexPath), false, 'upgrade path: no index before night 1');

    const r = await f.off(['run', dir], { PATH: `${tar.bin}:${process.env.PATH}`, TAR_SHIM_LOG: tar.log });
    assert.equal(r.status, 0, r.all);
    assert.match(r.stdout, /Off-site copy of warehouse-20261112T010000Z done: 12 files, 12 new/);
    assert.equal(tar.count(), 12, 'night 1 packs all 12 files');

    assert.equal(existsSync(indexPath), true);
    assert.equal(statSync(indexPath).mode & 0o777, 0o600);
    const lines = readFileSync(indexPath, 'utf8').trimEnd().split('\n');
    assert.equal(lines[0], 'warehouse-offsite-index-v1');
    assert.match(lines[1], /^at [0-9a-f]{64}$/);
    assert.match(lines[lines.length - 1], /^mac [0-9a-f]{64}$/);
    const entries = lines.slice(2, -1);
    assert.equal(entries.length, 12);
    for (const entry of entries) {
      assert.match(entry, /^\S+ \S+ [0-7]{3,4} \d+ [0-9a-f]{64} K \d+ \d+ .+$/);
    }
  } finally { await f.cleanup(); }
});

test('offsite.index: night 2 with an unchanged backup skips re-packing and re-uploading unchanged files', { skip }, async () => {
  const f = await fixture();
  const tar = makeTarShim(f.scratch);
  try {
    const dir = night(f.state, day(12));
    assert.equal((await f.on()).status, 0);

    let r = await f.off(['run', dir], { PATH: `${tar.bin}:${process.env.PATH}`, TAR_SHIM_LOG: tar.log });
    assert.equal(r.status, 0, r.all);
    assert.equal(tar.count(), 12);

    tar.reset();
    r = await f.off(['run', dir], { PATH: `${tar.bin}:${process.env.PATH}`, TAR_SHIM_LOG: tar.log });
    assert.equal(r.status, 0, r.all);
    assert.match(r.stdout, /12 files, 0 new/);
    const packed = readFileSync(tar.log, 'utf8').split('\n').filter(Boolean).map(line => line.split(' -- ').at(-1));
    assert.equal(tar.count(), 2, `unchanged backup packs only the 2 unsigned root files (got ${tar.count()}: ${packed.join(', ')})`);
    assert.deepEqual(packed.sort(), ['SHA256SUMS', 'SHA256SUMS.hmac']);
    assert.equal(packed.some(p => p.startsWith('storage/') || p.endsWith('.dump')), false, 'no storage/ or .dump file is re-packed');
  } finally { await f.cleanup(); }
});

test('offsite.index: tampered line, bad HMAC, wrong bucket binding, and changed photo are never trusted as unchanged', { skip }, async () => {
  const f = await fixture();
  const tar = makeTarShim(f.scratch);
  try {
    const dir1 = night(f.state, day(12));
    assert.equal((await f.on()).status, 0);
    const indexPath = join(f.state, 'config/offsite.index');
    const keyPath = join(f.state, 'config/backup.key');

    let r = await f.off(['run', dir1], { PATH: `${tar.bin}:${process.env.PATH}`, TAR_SHIM_LOG: tar.log });
    assert.equal(r.status, 0, r.all);
    const goodIndex = readFileSync(indexPath, 'utf8');

    // 1. Modified line (without re-signing)
    tar.reset();
    writeFileSync(indexPath, goodIndex.replace(' K ', ' F '), { mode: 0o600 });
    r = await f.off(['run', dir1], { PATH: `${tar.bin}:${process.env.PATH}`, TAR_SHIM_LOG: tar.log });
    assert.equal(r.status, 0, r.all);
    assert.equal(tar.count(), 12, 'tampered index line forces full re-pack');

    // 2. Bad HMAC
    tar.reset();
    const badMac = goodIndex.replace(/^mac ([0-9a-f])/m, (_, c) => `mac ${c === '0' ? '1' : '0'}`);
    writeFileSync(indexPath, badMac, { mode: 0o600 });
    r = await f.off(['run', dir1], { PATH: `${tar.bin}:${process.env.PATH}`, TAR_SHIM_LOG: tar.log });
    assert.equal(r.status, 0, r.all);
    assert.equal(tar.count(), 12, 'bad HMAC forces full re-pack');

    // 3. Validly signed index bound to a different bucket/endpoint hash
    tar.reset();
    const lines = goodIndex.trimEnd().split('\n');
    const wrongBody = ['warehouse-offsite-index-v1', `at ${'a'.repeat(64)}`, ...lines.slice(2, -1)].join('\n') + '\n';
    const wrongMac = hmacSign(keyPath, 'warehouse-offsite-index-v1', wrongBody);
    writeFileSync(indexPath, `${wrongBody}mac ${wrongMac}\n`, { mode: 0o600 });
    r = await f.off(['run', dir1], { PATH: `${tar.bin}:${process.env.PATH}`, TAR_SHIM_LOG: tar.log });
    assert.equal(r.status, 0, r.all);
    assert.equal(tar.count(), 12, 'wrong endpoint/bucket binding forces full re-pack');

    // 4. Changed photo content in a new backup
    tar.reset();
    const dir2 = night(f.state, day(13));
    const photo = join(dir2, 'storage/stub/stub/photos/Sample Party/v2.jpg/v1');
    const updated = 'changed photo content bytes';
    writeFileSync(photo, updated);
    const oldSum = createHash('sha256').update('bytes of stub/stub/photos/Sample Party/v2.jpg/v1').digest('hex');
    const newSum = createHash('sha256').update(updated).digest('hex');
    const manifestPath = join(dir2, 'storage.manifest');
    writeFileSync(manifestPath, readFileSync(manifestPath, 'utf8').replace(oldSum, newSum));
    const shaPath = join(dir2, 'SHA256SUMS');
    const newManifestHash = createHash('sha256').update(readFileSync(manifestPath)).digest('hex');
    writeFileSync(shaPath, readFileSync(shaPath, 'utf8').replace(/^([0-9a-f]{64})  storage\.manifest$/m, `${newManifestHash}  storage.manifest`));
    const sigScript = `set -euo pipefail
source "$1/scripts/backup-key.sh"
backup_key_load "$2"
backup_sign_dir "$3" "$BACKUP_KEY"`;
    const sig = spawnSync('bash', ['-c', sigScript, 'sh', repo, keyPath, dir2], { encoding: 'utf8' });
    assert.equal(sig.status, 0, sig.stderr);
    r = await f.off(['run', dir2], { PATH: `${tar.bin}:${process.env.PATH}`, TAR_SHIM_LOG: tar.log });
    assert.equal(r.status, 0, r.all);
    assert.ok(tar.count() > 2, `changed photo forces re-packing more than the 2 unsigned root files (got ${tar.count()})`);
    assert.ok(Number(/files_sent=(\d+)/.exec(readFileSync(join(f.state, 'config/offsite.last'), 'utf8'))[1]) >= 1, 'changed photo is uploaded');
  } finally { await f.cleanup(); }
});

test('WH-760 r1: SIGTERM during upload saves a valid HMAC-signed offsite.index and cleans up marker and work folder', { skip }, async () => {
  const f = await fixture();
  try {
    const dir = night(f.state, day(12));
    assert.equal((await f.on()).status, 0);
    const realTar = spawnSync('which', ['tar'], { encoding: 'utf8' }).stdout.trim();
    const bin = join(f.scratch, 'term-tarbin');
    const countFile = join(f.scratch, 'term-tar.count');
    mkdirSync(bin, { recursive: true });
    writeFileSync(countFile, '0');
    writeFileSync(
      join(bin, 'tar'),
      `#!/usr/bin/env bash
n="$(cat "$TAR_TERM_COUNT")"
n=$((n + 1))
printf '%s' "$n" > "$TAR_TERM_COUNT"
if (( n == 2 )); then
  kill -TERM "$PPID"
  sleep 2
  exit 143
fi
exec "${realTar}" "$@"
`,
      { mode: 0o755 },
    );

    const r = await f.off(['run', dir], { PATH: `${bin}:${process.env.PATH}`, TAR_TERM_COUNT: countFile });
    assert.equal(r.status, 143, `expected exit 143 after SIGTERM (got ${r.status}): ${r.all}`);

    const indexPath = join(f.state, 'config/offsite.index');
    const keyPath = join(f.state, 'config/backup.key');
    assert.equal(existsSync(indexPath), true, 'offsite.index is saved by cleanup trap on SIGTERM');
    assert.equal(statSync(indexPath).mode & 0o777, 0o600);
    const raw = readFileSync(indexPath, 'utf8');
    const lines = raw.trimEnd().split('\n');
    assert.equal(lines[0], 'warehouse-offsite-index-v1');
    assert.match(lines[1], /^at [0-9a-f]{64}$/);
    const macMatch = /^mac ([0-9a-f]{64})$/.exec(lines[lines.length - 1]);
    assert.ok(macMatch, 'offsite.index ends with a valid mac line');
    const body = lines.slice(0, -1).join('\n') + '\n';
    assert.equal(macMatch[1], hmacSign(keyPath, 'warehouse-offsite-index-v1', body), 'saved offsite.index HMAC is valid');

    assert.equal(existsSync(join(f.state, 'config/offsite.uploading')), false, 'MARKER (offsite.uploading) is removed');
    const workDirs = readdirSync(join(f.state, 'backups')).filter(name => name.startsWith('.offsite-work.'));
    assert.deepEqual(workDirs, [], 'temporary .offsite-work.* folder is removed');
  } finally { await f.cleanup(); }
});

// ---------------------------------------------------------------- M26 / pts 1 & 2: lock & pruning protection
test('concurrent offsite.sh run exits 75 while config/offsite.lock is held and touches nothing', { skip }, async () => {
  const f = await fixture();
  let holder;
  try {
    const dir = night(f.state, day(12));
    assert.equal((await f.on()).status, 0);
    const localBefore = f.hashBackups();
    const lockFile = join(f.state, 'config/offsite.lock');
    writeFileSync(join(f.state, 'config/offsite.uploading'), `${day(12)}\n`, { mode: 0o600 });

    holder = spawn('flock', ['-x', lockFile, 'bash', '-c', 'echo ready; cat'], { stdio: ['pipe', 'pipe', 'ignore'] });
    await new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error('flock holder did not acquire lock')), 3000);
      holder.stdout.once('data', () => { clearTimeout(timer); resolve(); });
    });

    const r = await f.off(['run', dir]);
    assert.equal(r.status, 75, r.all);
    assert.match(r.stderr, new RegExp(`An upload \\(${day(12)}\\) is still running; this one was not started\\.`));
    assert.equal(f.s3.objects.size, 0, 'no remote object created');
    assert.equal(f.hashBackups(), localBefore, 'local backups untouched');
  } finally {
    if (holder) {
      const closed = new Promise(resolve => holder.once('close', resolve));
      holder.stdin.end();
      await closed;
    }
    await f.cleanup();
  }
});

test('watch.mjs pruneBackups keeps config/offsite.uploading while locked and prunes it once unlocked', async () => {
  const h = makeWatchHarness();
  try {
    const oldName = day(1);
    const newestName = day(14);
    h.seedBackup(oldName);
    h.seedBackup(day(13));
    h.seedBackup(newestName);
    writeFileSync(join(h.state, 'config/offsite.uploading'), `${oldName}\ndaily\n`, { mode: 0o600 });

    const readText = p => { try { return readFileSync(p, 'utf8'); } catch { return null; } };
    // Locked: offsiteUpload reports active and pruneBackups keeps oldName
    h.lockOff();
    assert.deepEqual(W.offsiteUpload(h.state, { readText, proc: h.proc }), { name: oldName, daily: true });
    // Note: pruneBackups reads real /proc/locks, so we test locked protection via real flock
    const holder = spawn('flock', ['-x', h.offLock, 'bash', '-c', 'echo ready; cat'], { stdio: ['pipe', 'pipe', 'ignore'] });
    try {
      await new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error('flock holder did not acquire lock')), 3000);
        holder.stdout.once('data', () => { clearTimeout(timer); resolve(); });
      });
      const kept = W.pruneBackups(h.state, { keep: 2, now: T0 });
      assert.equal(existsSync(join(h.state, 'backups', oldName)), true, 'uploading backup is kept while locked');
      assert.equal(kept.removed.includes(oldName), false);
      assert.match(kept.note, new RegExp(`kept ${oldName}, which is being sent to the off-site copy`));
    } finally {
      const closed = new Promise(resolve => holder.once('close', resolve));
      holder.stdin.end();
      await closed;
    }

    // Unlocked (stale marker): ignored and pruned normally
    h.unlockOff();
    assert.equal(W.offsiteUpload(h.state, { readText, proc: h.proc }), null);
    const pruned = W.pruneBackups(h.state, { keep: 2, now: T0 });
    assert.deepEqual(pruned.removed, [oldName]);
    assert.equal(existsSync(join(h.state, 'backups', oldName)), false, 'stale uploading backup is pruned');
  } finally { h.cleanup(); }
});

test('watch.mjs runOnce and runDailyCommand respect offsiteUpload().daily handoff', async () => {
  const h = makeWatchHarness();
  try {
    const readText = p => { try { return readFileSync(p, 'utf8'); } catch { return null; } };
    const baseData = {
      ...W.freshState(T0 - 30 * 24 * HOUR),
      dailyRunning: { startedAt: T0 - 30 * 60000, date: '2026-11-14', step: 'offsite' },
    };
    writeFileSync(join(h.state, 'config/watch-state.json'), JSON.stringify(baseData));

    // runOnce: when operator lock is held AND offsiteUpload().daily is true, passHolds is false so it skips as "operator lock is held"
    h.lockOp();
    h.lockOff();
    writeFileSync(join(h.state, 'config/offsite.uploading'), `${day(12)}\ndaily\n`, { mode: 0o600 });
    assert.deepEqual(W.offsiteUpload(h.state, { readText, proc: h.proc }), { name: day(12), daily: true });
    let ranChecks = false;
    const onceDaily = await W.runOnce(h.deps, { checks: [['stub', () => { ranChecks = true; return []; }]] });
    assert.equal(onceDaily.skipped, 'operator lock is held', 'operator lock held during daily offsite upload belongs to another command');
    assert.equal(ranChecks, false);

    // runDailyCommand: when operator lock is NOT held AND offsiteUpload().daily is true, dailyRunning is NOT settled/cleared
    h.unlockOp();
    let dailyCalled = false;
    const afterHandoff = await W.runDailyCommand(h.deps, {
      checks: [['stub', () => [{ check: 'stub', id: 'postgres_down', ok: true, summary: 'ok', detail: '' }]]],
      daily: async () => { dailyCalled = true; },
    });
    assert.ok(afterHandoff.data.dailyRunning, 'dailyRunning is preserved while daily offsite upload holds offsite.lock');
    assert.equal(dailyCalled, false);

    // runDailyCommand: when offsite.lock is NOT held (upload gone), dailyRunning IS settled/cleared
    h.unlockOff();
    const afterGone = await W.runDailyCommand(h.deps, {
      checks: [['stub', () => [{ check: 'stub', id: 'postgres_down', ok: true, summary: 'ok', detail: '' }]]],
      daily: async () => { dailyCalled = true; },
    });
    assert.equal(afterGone.data.dailyRunning, null, 'stale dailyRunning is cleared once offsite.lock is released');
  } finally { h.cleanup(); }
});

// ---------------------------------------------------------------- M24 / pt 4: read_back & read_behind
test('read_back detects a damaged object, records X in offsite.index, fails the run, and next run re-uploads it', { skip }, async () => {
  const f = await fixture();
  try {
    const dir = night(f.state, day(12));
    assert.equal((await f.on()).status, 0);
    const indexPath = join(f.state, 'config/offsite.index');
    const keyPath = join(f.state, 'config/backup.key');

    let r = await f.off(['run', dir]);
    assert.equal(r.status, 0, r.all);

    // Mark one object as state S (needs read_back) in offsite.index and flip a byte in the bucket
    const objKey = [...f.s3.objects.keys()].find(k => k.includes('/objects/'));
    const targetId = objKey.split('/').pop();
    f.s3.objects.get(objKey).body[f.s3.objects.get(objKey).body.length - 1] ^= 1;

    const goodLines = readFileSync(indexPath, 'utf8').trimEnd().split('\n');
    const bodyS = goodLines.slice(0, -1).map(l => (l.includes(` ${targetId} K `) ? l.replace(` ${targetId} K `, ` ${targetId} S `) : l)).join('\n') + '\n';
    writeFileSync(indexPath, `${bodyS}mac ${hmacSign(keyPath, 'warehouse-offsite-index-v1', bodyS)}\n`, { mode: 0o600 });

    r = await f.off(['run', dir]);
    assert.equal(r.status, 1, 'damaged object must fail the run');
    assert.match(r.stderr, /not what its name says|did not check/);
    const afterFail = readFileSync(indexPath, 'utf8');
    assert.match(afterFail, new RegExp(` ${targetId} X `), 'damaged object is marked X in offsite.index');

    // Next run sees X, re-uploads the damaged object from local backup, verifies it, and marks K again
    r = await f.off(['run', dir]);
    assert.equal(r.status, 0, r.all);
    const sent = Number(/files_sent=(\d+)/.exec(readFileSync(join(f.state, 'config/offsite.last'), 'utf8'))[1]);
    assert.ok(sent >= 1, `damaged object was re-uploaded (files_sent=${sent})`);
    assert.match(readFileSync(indexPath, 'utf8'), new RegExp(` ${targetId} K `), 're-uploaded object is verified back to K');
  } finally { await f.cleanup(); }
});

test('offsiteStatus raises offsite_upload_failed when read_behind > 0', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-wh760-status-'));
  try {
    const state = makeState(scratch);
    const now = Date.UTC(2026, 10, 14, 12);
    const recent = Math.floor((now - 3600000) / 1000);
    writeFileSync(join(state, 'config/offsite.conf'), `ENABLED=yes\nENDPOINT=https://x.example.invalid\nBUCKET=b-test\nENABLED_EPOCH=${recent - 86400}\n`, { mode: 0o600 });

    writeFileSync(
      join(state, 'config/offsite.last'),
      `result=ok\nfinished_utc=2026-11-14T11:00:00Z\nfinished_epoch=${recent}\nlast_success_epoch=${recent}\nread_behind=0\nmessage=ok\n`,
      { mode: 0o600 },
    );
    assert.deepEqual(offsiteStatus(state, now), { enabled: true, fresh: true, problem: null });

    writeFileSync(
      join(state, 'config/offsite.last'),
      `result=ok\nfinished_utc=2026-11-14T11:00:00Z\nfinished_epoch=${recent}\nlast_success_epoch=${recent}\nread_behind=3\nmessage=ok\n`,
      { mode: 0o600 },
    );
    const s = offsiteStatus(state, now);
    assert.equal(s.enabled, true);
    assert.equal(s.fresh, true, 'fresh stays true when only read-back is behind');
    assert.match(s.problem, /3 of its files have not been read back and checked in the last 30 days/);
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

// ---------------------------------------------------------------- M25 / pt 5: interrupted & resumed parallel fetch
test('fetch resumes from .offsite-fetch without re-downloading completed files and rejects tampered remote objects', { skip }, async () => {
  const f = await fixture();
  try {
    const original = night(f.state, day(12));
    assert.equal((await f.on()).status, 0);
    assert.equal((await f.off(['run', original])).status, 0);

    const dest = join(f.scratch, 'dest');
    mkdirSync(dest, { mode: 0o700 });
    const key = join(f.state, 'config/backup.key');
    const fetchArgs = ['fetch', '--endpoint', f.s3.endpoint, '--bucket', BUCKET, '--credentials-file', f.cred, '--backup-key', key, '--dest', dest, '--backup', day(12)];

    // First do a complete fetch into a reference dir so we can seed a partial .offsite-fetch with valid files + done.list
    const refDest = join(f.scratch, 'ref');
    mkdirSync(refDest, { mode: 0o700 });
    const refRun = await f.off(['fetch', '--endpoint', f.s3.endpoint, '--bucket', BUCKET, '--credentials-file', f.cred, '--backup-key', key, '--dest', refDest, '--backup', day(12)]);
    assert.equal(refRun.status, 0, refRun.all);

    // Get object ids for the files in the manifest by running fetch through an rclone shim that records requested object ids
    const realRclone = spawnSync('which', ['rclone'], { encoding: 'utf8' }).stdout.trim();
    const rcBin = join(f.scratch, 'rcbin');
    const rcLog = join(f.scratch, 'rclone.log');
    const dropFile = join(f.scratch, 'drop-one');
    mkdirSync(rcBin);
    writeFileSync(rcLog, '');
    writeFileSync(
      join(rcBin, 'rclone'),
      `#!/usr/bin/env bash
if [[ "$1" == "copy" ]]; then
  list=""
  prev=""
  for a in "$@"; do
    if [[ "$prev" == "--files-from-raw" ]]; then list="$a"; break; fi
    prev="$a"
  done
  if [[ -n "$list" && -f "$list" ]]; then
    cat "$list" >> "$RC_SHIM_LOG"
    if [[ -f "$RC_SHIM_DROP" ]]; then
      dropped="$(head -n 1 "$list")"
      sed -i '1d' "$list"
      rm -f "$RC_SHIM_DROP"
    fi
  fi
fi
exec "${realRclone}" "$@"
`,
      { mode: 0o755 },
    );
    writeFileSync(dropFile, '1');

    // Run 1: omits 1 object so fetch fails mid-way leaving 11 completed files in .offsite-fetch
    const r1 = await f.off(fetchArgs, { PATH: `${rcBin}:${process.env.PATH}`, RC_SHIM_LOG: rcLog, RC_SHIM_DROP: dropFile });
    assert.equal(r1.status, 1, 'interrupted fetch fails');
    const part = join(dest, '.offsite-fetch');
    assert.equal(existsSync(part), true, '.offsite-fetch kept after interrupted fetch');
    const doneLines = readFileSync(join(part, 'done.list'), 'utf8').trim().split('\n').filter(Boolean);
    assert.equal(doneLines.length, 11, `11 of 12 files recorded in done.list (got ${doneLines.length})`);
    const completedIds = new Set(doneLines.map(l => l.split(' ')[0]));

    // Run 2: resumes and downloads only the 1 missing object
    writeFileSync(rcLog, '');
    const r2 = await f.off(fetchArgs, { PATH: `${rcBin}:${process.env.PATH}`, RC_SHIM_LOG: rcLog, RC_SHIM_DROP: dropFile });
    assert.equal(r2.status, 0, r2.all);
    assert.match(r2.stderr, /11 of the 12 files of warehouse-20261112T010000Z are here from an earlier fetch/);
    const redownloaded = readFileSync(rcLog, 'utf8').trim().split('\n').filter(Boolean);
    assert.equal(redownloaded.length, 1, `only 1 missing object downloaded on resume (got ${redownloaded.length})`);
    assert.equal(completedIds.has(redownloaded[0]), false, 'completed object was not re-downloaded');
    assert.deepEqual(filesUnder(join(dest, day(12))), filesUnder(original));
    assert.equal(spawnSync('diff', ['-r', original, join(dest, day(12))]).status, 0, 'resumed backup matches original byte for byte');
    assert.equal(existsSync(part), false, '.offsite-fetch removed once complete');

    // Tampered remote object is rejected and drops .offsite-fetch (no poisoned resume dir kept)
    for (const [k, o] of f.s3.objects) if (k.includes('/objects/')) { o.body[o.body.length - 1] ^= 1; break; }
    const destBad = join(f.scratch, 'dest-bad');
    mkdirSync(destBad, { mode: 0o700 });
    const rBad = await f.off(['fetch', '--endpoint', f.s3.endpoint, '--bucket', BUCKET, '--credentials-file', f.cred, '--backup-key', key, '--dest', destBad, '--backup', day(12)]);
    assert.equal(rBad.status, 1, 'tampered remote object rejected');
    assert.match(rBad.stderr, /stopped at|not what its name says|does not decrypt/);
    assert.equal(existsSync(join(destBad, '.offsite-fetch')), false, 'poisoned .offsite-fetch is dropped');
    assert.equal(existsSync(join(destBad, day(12))), false);
  } finally { await f.cleanup(); }
});
