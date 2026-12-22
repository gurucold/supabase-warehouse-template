// scripts/backup-usb.sh against fake device tools on PATH (tests/usb-test-helpers.mjs). No test touches a real device, mount,
// udev rule or systemd unit: /etc, /usr/local/libexec and /run are redirected into a scratch tree. The rules of the drive's
// contents (which backup is copied, what is deleted, the key escrow gate) are in tests/backup-usb-drive.test.mjs.
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, existsSync, readdirSync, rmSync, statSync, chmodSync, copyFileSync, symlinkSync } from 'node:fs';
import { spawn, spawnSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { makeBackup, composeEnv, backupKey, hmacHex, writeKey, writeEscrow, escrowFingerprint, xattrTool, xattrSkip } from './backup-test-helpers.mjs';
import { fixture, UUID, PART, marker, devRow } from './usb-test-helpers.mjs';
import { OFFHOST_DECLINED_SENTENCE } from '../scripts/declined-marker.mjs';
import { usbBackupWarning, escrowProblem, NO_OFFHOST_COPY, usbRotationNote, ROTATION_NOTE, DAILY_MAX_AGE_DAYS, ATTACHED_MAX_AGE_DAYS } from '../scripts/usb-backup-status.mjs';
import * as W from '../scripts/watch.mjs';

const pause = ms => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
const PLAIN = { WAREHOUSE_BACKUP_ENCRYPT: '0' };
// The archive as a tar listing, decrypted with the key when it is an .enc file.
const listing = (f, archive) => {
  const result = archive.endsWith('.enc')
    ? spawnSync('bash', ['-c', 'set -euo pipefail; source "$1"; backup_key_load "$2"; backup_decrypt "$BACKUP_KEY" < "$3" | tar -tvf -', 'sh', join(f.root, 'scripts/backup-key.sh'), join(f.state, 'config/backup.key'), archive], { encoding: 'utf8' })
    : spawnSync('tar', ['-tvf', archive], { encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
  return result.stdout;
};

test('run copies the newest backup as one encrypted, signed, self-contained archive, checks it from the drive and leaves other files alone', () => {
  const f = fixture('warehouse-usb-ok-');
  try {
    f.enroll();
    const [older, newest] = f.backups(2);
    const result = f.run(['run', '--device', 'sdb1'], f.verifyEnv());
    assert.equal(result.status, 0, result.stderr + result.stdout);
    // Encrypted by default (nothing was typed), and only the newest backup is copied: the drive keeps a few archives, not every
    // local backup. The older backup is not on the drive.
    assert.deepEqual(f.archives(), [`${newest}.tar.enc`]);
    assert.ok(!existsSync(join(f.dest, `${older}.tar.enc`)) && !existsSync(join(f.dest, `${older}.tar`)));
    const archive = join(f.dest, `${newest}.tar.enc`);
    assert.equal(spawnSync('sha256sum', ['-c', '--quiet', `${newest}.tar.enc.sha256`], { cwd: f.dest }).status, 0);
    assert.equal(readFileSync(`${archive}.hmac`, 'utf8'), `warehouse-backup-hmac-v1 ${hmacHex(backupKey, 'warehouse-backup-archive-v1', readFileSync(`${archive}.sha256`))}\n`, 'the archive checksum is signed with the backup key');
    const bytes = readFileSync(archive, 'latin1');
    assert.match(bytes, /^Salted__/, 'openssl salted format');
    for (const plain of ['compose.env', 'WAREHOUSE_PROJECT_NAME', 'fake database dump', newest, 'bytes of stub']) assert.ok(!bytes.includes(plain), `${plain} is not readable on the drive`);
    // One self-contained tar of the backup folder: the signed list and the small files first, then the manifest, then the whole tree.
    const text = listing(f, archive);
    assert.match(text, /^-rw------- .*compose\.env$/m, 'file modes are kept inside the archive');
    const names = text.split('\n').filter(Boolean).map(line => line.split(/\s+/).slice(5).join(' '));
    const at = name => names.indexOf(`${newest}/${name}`);
    const tree = names.findIndex(name => name.startsWith(`${newest}/storage/`));
    assert.ok(at('SHA256SUMS') >= 0 && at('SHA256SUMS') < at('SHA256SUMS.hmac') && at('SHA256SUMS.hmac') < at('database.dump'), names.join('\n'));
    assert.ok(at('database.dump') < at('storage.manifest') && at('storage.manifest') < tree, 'small files, then the manifest, then the tree');
    assert.ok(names.includes(`${newest}/storage/stub/stub/documents/a.pdf/v1`), 'the stored files are in the archive');
    assert.deepEqual(readdirSync(f.dest).filter(n => n.endsWith('.partial')), [], 'no partial file left');
    assert.equal(readFileSync(join(f.drive, 'holiday-photos.zip'), 'utf8'), 'not ours');
    assert.match(f.dockerCalls(), /^run -d /m, 'restore verification ran on the copy from the drive');
    assert.match(result.stdout, /copied=1 already-present=0 failed=0 pruned=0/);
    assert.match(result.stdout, /encrypted with the backup key/);
    assert.match(f.last(), /^result=ok$/m);
    assert.match(f.last(), new RegExp(`^drive_uuid=${UUID}$`, 'm'));
    const report = readFileSync(join(f.dest, 'LAST-RESULT.txt'), 'utf8');
    assert.match(report, /result=ok[\s\S]*encrypted with the backup key[\s\S]*keeps the newest 3 valid archives/);
    assert.doesNotMatch(report, /These archives are NOT encrypted/);
    assert.equal(statSync(join(f.state, 'config/usb-backup.last')).mode & 0o077, 0, 'result file is private');
    assert.equal(readdirSync(f.state).filter(n => n.startsWith('.usb-verify')).length, 0, 'verify directory removed');
    assert.doesNotMatch(f.calls(), /^(mount|umount) /m, 'run never mounts or unmounts');

    const before = statSync(archive).mtimeMs;
    const again = f.run(['run', '--device', 'sdb1'], f.verifyEnv());
    assert.equal(again.status, 0, again.stderr);
    assert.match(again.stdout, /copied=0 already-present=1 failed=0/);
    assert.equal(statSync(archive).mtimeMs, before, 'an existing archive is not rewritten');
  } finally { f.cleanup(); }
});

test('run refuses a drive that is not enrolled, not USB, not exFAT, read-only, unmounted or on the data device', () => {
  const cases = [
    ['not enrolled', f => {}, /not enrolled/],
    ['not usb', f => { f.enroll(); f.put('tran.sdb', 'sata\n'); }, /not on a USB drive/],
    ['not exfat', f => { f.enroll(); f.put('dev.sdb1', devRow({ fstype: 'ntfs' })); }, /not exFAT/],
    ['read-only', f => { f.enroll(); f.put('dev.sdb1', devRow({ ro: '1' })); }, /read-only/],
    ['not mounted', f => { f.enroll(); rmSync(join(f.fake, 'target.sdb1')); }, /is not mounted/],
    ['same device', f => { f.enroll(); f.put('majmin.mount', '8:2\n'); }, /same device as the operator data/],
    ['system disk name', f => { f.enroll(); }, /not a USB disk or partition name/, ['run', '--device', 'nvme0n1p1']],
  ];
  for (const [label, arrange, pattern, args = ['run', '--device', 'sdb1']] of cases) {
    const f = fixture('warehouse-usb-refuse-');
    try {
      f.backups();
      arrange(f);
      const result = f.run(args, f.verifyEnv());
      assert.equal(result.status, 1, `${label}: ${result.stdout}`);
      assert.match(result.stderr, pattern, label);
      assert.equal(existsSync(f.dest), false, `${label}: nothing written to the drive`);
      if (label !== 'system disk name') assert.match(f.last(), /^result=failed$/m, `${label}: failure recorded`);
    } finally { f.cleanup(); }
  }
});

test('run refuses to run as root and refuses another instance\'s folder', () => {
  const f = fixture('warehouse-usb-root-');
  try {
    f.enroll(); f.backups();
    const root = f.run(['run', '--device', 'sdb1'], { FAKE_UID: '0' });
    assert.equal(root.status, 1);
    assert.match(root.stderr, /never as root/);
    mkdirSync(f.dest, { recursive: true });
    writeFileSync(join(f.dest, '.instance-id'), 'another-instance\n');
    const other = f.run(['run', '--device', 'sdb1'], f.verifyEnv());
    assert.equal(other.status, 1);
    assert.match(other.stderr, /belongs to a different instance/);
    assert.deepEqual(readdirSync(f.dest).filter(n => n.endsWith('.tar')), []);
  } finally { f.cleanup(); }
});

test('run never overwrites a corrupt archive, skips a tampered source and removes leftover partial files', () => {
  const f = fixture('warehouse-usb-corrupt-');
  try {
    f.enroll();
    const [, second] = f.backups(2);
    assert.equal(f.run(['run', '--device', 'sdb1'], f.verifyEnv()).status, 0);
    const archive = join(f.dest, `${second}.tar.enc`);
    assert.ok(existsSync(archive));
    writeFileSync(archive, 'damaged');
    writeFileSync(join(f.dest, '.warehouse-old.tar.partial'), 'interrupted');
    const tampered = f.bname(9);
    f.localBackup(tampered);
    writeFileSync(join(f.state, 'backups', tampered, 'database.dump'), 'tampered');
    const result = f.run(['run', '--device', 'sdb1'], f.verifyEnv());
    assert.equal(result.status, 1);
    // The newest backup fails its own check, so the next older one is tried: its archive is on the drive and damaged.
    assert.match(result.stderr, new RegExp(`source backup ${tampered} fails its checksums or signature, nothing copied`));
    assert.match(result.stderr, new RegExp(`archive of ${second} on the drive does not match its checksum or signature; it was not overwritten`));
    assert.match(result.stderr, new RegExp(`restore verification of ${second} from the drive failed`));
    assert.equal(readFileSync(archive, 'utf8'), 'damaged');
    assert.equal(existsSync(join(f.dest, `${tampered}.tar.enc`)), false);
    assert.equal(existsSync(join(f.dest, '.warehouse-old.tar.partial')), false, 'leftover removed under the lock');
    assert.match(result.stdout, /already-present=0 failed=3/);
    assert.match(f.last(), /^result=failed$/m);
    assert.match(f.last(), /^last_success_epoch=\d+$/m, 'the earlier success is kept');
  } finally { f.cleanup(); }
});

test('run takes a fresh backup first and still copies the newest existing backup when it fails', () => {
  const f = fixture('warehouse-usb-fresh-');
  try {
    f.enroll();
    const [first] = f.backups(1);
    // Stand-in for scripts/backup.sh: copies the fixture backup under a new name.
    writeFileSync(join(f.root, 'scripts/backup.sh'), `#!/usr/bin/env bash
set -e
[ "$FAKE_BACKUP_FAIL" = yes ] && { echo 'backup failed' >&2; exit 1; }
cp -a "$WAREHOUSE_STATE_DIR/backups/${first}" "$WAREHOUSE_STATE_DIR/backups/${f.bname(2)}"
`, { mode: 0o755 });
    const ok = f.run(['run', '--device', 'sdb1'], { ...f.verifyEnv(), WAREHOUSE_USB_BACKUP_FRESH: 'yes' });
    assert.equal(ok.status, 0, ok.stderr);
    assert.match(ok.stdout, /Taking a fresh backup/);
    assert.deepEqual(f.archives(), [`${f.bname(2)}.tar.enc`], 'the fresh backup was copied, and only it');

    const failed = f.run(['run', '--device', 'sdb1'], { ...f.verifyEnv(), WAREHOUSE_USB_BACKUP_FRESH: 'yes', FAKE_BACKUP_FAIL: 'yes' });
    assert.equal(failed.status, 1);
    assert.match(failed.stderr, /fresh backup failed; existing backups are still copied/);
    assert.match(failed.stdout, /already-present=1 failed=1/);
    assert.match(f.last(), /^result=failed$/m);
  } finally { f.cleanup(); }
});

test('run takes a fresh backup only when the newest verified backup is 20 hours old or more, and copies a verified one, not a newer unverified one', () => {
  const f = fixture('warehouse-usb-freshage-');
  try {
    f.enroll();
    const stamp = hours => new Date(Date.now() - hours * 3600e3).toISOString().replace(/[-:]/g, '').replace(/\.\d+Z$/, 'Z');
    const calls = join(f.scratch, 'backup-calls');
    writeFileSync(join(f.root, 'scripts/backup.sh'), `#!/usr/bin/env bash\necho called >> "${calls}"\n`, { mode: 0o755 });
    const old = `warehouse-${stamp(30)}`, recent = `warehouse-${stamp(5)}`;
    f.localBackup(old); f.localBackup(recent);
    const fresh = { ...f.verifyEnv(), WAREHOUSE_USB_BACKUP_FRESH: 'yes' };
    // Without a verified list the newest signed backup counts as verified: it is 5 hours old, so no stop window is spent.
    let result = f.run(['run', '--device', 'sdb1'], fresh);
    assert.equal(result.status, 0, result.stderr + result.stdout);
    assert.equal(existsSync(calls), false, 'no fresh backup');
    assert.match(result.stdout, /newest verified backup \(warehouse-\d{8}T\d{6}Z\) is 5 hours old; no fresh backup is taken/);
    assert.deepEqual(f.archives(), [`${recent}.tar.enc`]);
    // The daily check verified only the 30-hour-old backup: the newer one is not verified, so a fresh backup is due (the stand-in
    // makes none) and then the newest signed backup, which has not been verified by anyone, is the one copied.
    writeFileSync(join(f.state, 'config/backups-verified.list'), `${old} 1\n`);
    result = f.run(['run', '--device', 'sdb1'], fresh);
    assert.equal(result.status, 0, result.stderr + result.stdout);
    assert.equal(readFileSync(calls, 'utf8'), 'called\n', 'a fresh backup was taken');
    assert.match(result.stdout, /Taking a fresh backup/);
  } finally { f.cleanup(); }
  // Without a fresh backup the verified list decides which backup is copied: the newest verified one, not a newer unverified one.
  const g = fixture('warehouse-usb-verified-');
  try {
    g.enroll();
    const names = g.backups(3);
    writeFileSync(join(g.state, 'config/backups-verified.list'), `${names[0]} 1\n${names[1]} 2\nwarehouse-20250101T000000Z 3\n`);
    const result = g.run(['run', '--device', 'sdb1'], g.verifyEnv());
    assert.equal(result.status, 0, result.stderr + result.stdout);
    assert.deepEqual(g.archives(), [`${names[1]}.tar.enc`], 'the newest verified backup that still exists');
  } finally { g.cleanup(); }
});

test('run waits for the operator lock and records a failure when it stays busy', () => {
  const f = fixture('warehouse-usb-lock-');
  let holder;
  try {
    f.enroll(); f.backups();
    const lockfile = join(f.state, 'config/operator.lock');
    holder = spawn('flock', [lockfile, 'sleep', '30'], { stdio: 'ignore', detached: true });
    for (let i = 0; i < 100 && spawnSync('flock', ['-n', lockfile, 'true']).status === 0; i += 1) pause(50);
    const result = f.run(['run', '--device', 'sdb1'], { ...f.verifyEnv(), WAREHOUSE_USB_BACKUP_FRESH: 'yes' });
    assert.equal(result.status, 1);
    assert.match(result.stderr, /held the lock for 1s; no fresh backup was taken/);
    assert.match(result.stderr, /held the lock for 1s; nothing was copied/);
    assert.equal(existsSync(f.dest), false);
    assert.match(f.last(), /^result=failed$/m);
  } finally {
    if (holder) { try { process.kill(-holder.pid, 'SIGKILL'); } catch { /* already gone */ } }
    f.cleanup();
  }
});

test('setup is root-only through sudo and installs the helper, units, rule and configuration', () => {
  const f = fixture('warehouse-usb-setup-');
  try {
    const user = f.run(['setup', '--state', f.state]);
    assert.equal(user.status, 1);
    assert.match(user.stderr, /needs root/);
    const noSudo = f.asRoot(['setup', '--state', f.state], { SUDO_UID: '' });
    assert.equal(noSudo.status, 1);
    assert.match(noSudo.stderr, /through sudo/);
    const otherOwner = f.asRoot(['setup', '--state', f.state], { SUDO_UID: '54321' });
    assert.equal(otherOwner.status, 1);
    assert.match(otherOwner.stderr, /not owned by/);
    assert.equal(existsSync(join(f.etc, 'warehouse-usb-backup.conf')), false, 'nothing installed by a refused setup');

    const result = f.asRoot(['setup', '--state', f.state, '--enroll', '/dev/sdb1']);
    assert.equal(result.status, 0, result.stderr + result.stdout);
    const helper = join(f.libexec, 'warehouse-usb-backup');
    assert.equal(readFileSync(helper, 'utf8'), readFileSync(join(f.root, 'scripts/backup-usb.sh'), 'utf8'));
    assert.equal(statSync(helper).mode & 0o777, 0o755);
    // Directories setup creates stay world-readable despite umask 077 (a 0700
    // /usr/local/libexec broke every Docker CLI plugin on the host).
    for (const dir of [f.libexec, join(f.etc, 'systemd/system'), join(f.etc, 'udev/rules.d')]) {
      assert.equal(statSync(dir).mode & 0o777, 0o755, dir);
    }
    assert.match(f.calls(), new RegExp(`^chown root:root ${helper}$`, 'm'));
    const conf = readFileSync(join(f.etc, 'warehouse-usb-backup.conf'), 'utf8');
    assert.match(conf, new RegExp(`^STATE=${f.state}$`, 'm'));
    assert.match(conf, /^FRESH_BACKUP=yes$/m);
    const unit = readFileSync(join(f.etc, 'systemd/system/warehouse-usb-backup@.service'), 'utf8');
    assert.match(unit, /^User=installer$/m);
    assert.match(unit, /^After=docker\.service \S+-stack\.service$/m);
    assert.match(unit, new RegExp(`^ExecStartPre=\\+${helper} mount %I$`, 'm'));
    assert.match(unit, new RegExp(`^ExecStart=/bin/bash ${f.root}/scripts/backup-usb.sh run --device %I$`, 'm'));
    assert.match(unit, new RegExp(`^ExecStopPost=\\+${helper} unmount %I$`, 'm'));
    assert.match(unit, new RegExp(`^Environment=WAREHOUSE_STATE_DIR=${f.state}$`, 'm'));
    const rule = readFileSync(join(f.etc, 'udev/rules.d/90-warehouse-usb-backup.rules'), 'utf8');
    assert.match(rule, new RegExp(`ENV\\{ID_FS_UUID\\}=="${UUID}".*SYSTEMD_WANTS\\}\\+="warehouse-usb-backup@%k\\.service"`));
    assert.match(rule, /ENV\{ID_BUS\}=="usb", ENV\{ID_FS_TYPE\}=="exfat"/);
    const drives = join(f.etc, 'warehouse-usb-backup.drives');
    assert.equal(readFileSync(drives, 'utf8'), `${UUID} ${PART}\n`, 'the list binds the filesystem UUID to the partition UUID');
    assert.equal(statSync(drives).mode & 0o777, 0o600, 'the enrolment list is not world-readable');
    assert.match(f.calls(), new RegExp(`^chown root:root ${drives}`, 'm'));
    assert.equal(readFileSync(f.markerPath, 'utf8'), marker(), 'the drive carries the marker signed with the backup key');
    assert.doesNotMatch(f.calls(), /^(mount|umount) /m, 'the existing mount was used to write the marker');
    assert.match(conf, /^ENCRYPT=yes\nENCRYPT_SET=default\nKEEP=3$/m, 'encrypted by default, 3 archives kept');
    assert.match(unit, /^Environment=WAREHOUSE_BACKUP_ENCRYPT=1$/m);
    assert.match(unit, /^Environment=WAREHOUSE_USB_KEEP=3$/m);
    assert.match(result.stdout, /Archives are encrypted with the backup key/);
    assert.doesNotMatch(result.stdout, /NOTICE/, 'a new installation has nothing to be told about');
    assert.match(f.calls(), /^systemctl daemon-reload$/m);
    assert.match(f.calls(), /^udevadm control --reload-rules$/m);
    assert.match(conf, /^DAILY=yes$/m, 'daily copy is on by default');
    assert.match(conf, /^DAILY_SET=default$/m);
    assert.match(result.stdout, /Daily copy: on/);
    assert.match(f.calls(), /^systemctl enable --now warehouse-usb-backup\.timer$/m);
    assert.match(readFileSync(join(f.etc, 'systemd/system/warehouse-usb-backup.timer'), 'utf8'), /^OnCalendar=hourly$/m);

    const daily = f.asRoot(['setup', '--state', f.state, '--daily', '--no-fresh-backup']);
    assert.equal(daily.status, 0, daily.stderr);
    assert.match(f.calls(), /^systemctl enable --now warehouse-usb-backup\.timer$/m);
    assert.match(readFileSync(join(f.etc, 'warehouse-usb-backup.conf'), 'utf8'), /^FRESH_BACKUP=no$/m);
    assert.equal(readFileSync(drives, 'utf8'), `${UUID} ${PART}\n`, 'enrolment survives a rerun');
    const encrypted = f.asRoot(['setup', '--state', f.state, '--encrypt']);
    assert.equal(encrypted.status, 0, encrypted.stderr);
    assert.match(readFileSync(join(f.etc, 'warehouse-usb-backup.conf'), 'utf8'), /^ENCRYPT=yes$/m);
    assert.match(readFileSync(join(f.etc, 'systemd/system/warehouse-usb-backup@.service'), 'utf8'), /^Environment=WAREHOUSE_BACKUP_ENCRYPT=1$/m);
    assert.match(encrypted.stdout, /cannot be restored after the host is lost/);
    assert.match(readFileSync(join(f.etc, 'warehouse-usb-backup.conf'), 'utf8'), /^ENCRYPT_SET=typed$/m);

    const other = f.asRoot(['setup', '--state', f.root]);
    assert.equal(other.status, 1);
    assert.match(other.stderr, /not an installed operator state|already set up/);
  } finally { f.cleanup(); }
});

test('setup refuses a writable script, enroll refuses unsuitable drives and does not duplicate', () => {
  const f = fixture('warehouse-usb-enroll-');
  try {
    chmodSync(join(f.root, 'scripts/backup-usb.sh'), 0o775);
    const writable = f.asRoot(['setup', '--state', f.state]);
    assert.equal(writable.status, 1);
    assert.match(writable.stderr, /group- or world-writable/);
    assert.match(writable.stderr, /checkout-permissions\.sh/);
    chmodSync(join(f.root, 'scripts/backup-usb.sh'), 0o755);
    assert.equal(f.asRoot(['setup', '--state', f.state]).status, 0);
    f.put('tran.sdb', 'sata\n');
    const sata = f.asRoot(['enroll', '--device', '/dev/sdb1']);
    assert.equal(sata.status, 1);
    assert.match(sata.stderr, /not on a USB drive/);
    f.put('tran.sdb', 'usb\n');
    assert.equal(f.asRoot(['enroll', '--device', '/dev/sdb1']).status, 0);
    rmSync(f.markerPath);
    const again = f.asRoot(['enroll', '--device', 'sdb1']);
    assert.equal(again.status, 0);
    assert.equal(readFileSync(join(f.etc, 'warehouse-usb-backup.drives'), 'utf8'), `${UUID} ${PART}\n`, 'one line per drive');
    assert.equal(readFileSync(f.markerPath, 'utf8'), marker(), 'enrolling again rewrites the marker');
    assert.equal(f.run(['enroll', '--device', 'sdb1']).status, 1, 'enroll needs root');
    // A drive that is not mounted is mounted privately for the marker and released again.
    rmSync(join(f.fake, 'target.sdb1'));
    const unmounted = f.asRoot(['enroll', '--device', 'sdb1']);
    assert.equal(unmounted.status, 0, unmounted.stderr);
    assert.match(f.calls(), new RegExp(`^mount -t exfat -o nosuid,nodev,noexec,uid=\\d+,gid=\\d+,fmask=0177,dmask=0077,errors=remount-ro /dev/sdb1 ${f.runDir}/sdb1$`, 'm'));
    assert.match(f.calls(), new RegExp(`^umount -- ${f.runDir}/sdb1$`, 'm'));
    assert.match(readFileSync(join(f.runDir, 'sdb1/warehouse-backups/.drive-enrolment'), 'utf8'), /^hmac=[0-9a-f]{64}$/m);
    // A drive that cannot be written is released again and is not enrolled.
    rmSync(join(f.runDir, 'sdb1/warehouse-backups'), { recursive: true });
    writeFileSync(join(f.runDir, 'sdb1/warehouse-backups'), 'a file where the folder should be');
    writeFileSync(join(f.etc, 'warehouse-usb-backup.drives'), '');
    writeFileSync(join(f.scratch, 'tools.log'), '');
    const unwritable = f.asRoot(['enroll', '--device', 'sdb1']);
    assert.equal(unwritable.status, 1);
    assert.match(unwritable.stderr, /Could not write the enrolment marker onto \/dev\/sdb1; the drive was not enrolled/);
    assert.match(f.calls(), new RegExp(`^umount -- ${f.runDir}/sdb1$`, 'm'), 'the private mount is released');
    assert.equal(readFileSync(join(f.etc, 'warehouse-usb-backup.drives'), 'utf8'), '');
    rmSync(join(f.runDir, 'sdb1'), { recursive: true, force: true });
    // Without the backup key there is nothing to sign the marker with.
    rmSync(join(f.state, 'config/backup.key'));
    const noKey = f.asRoot(['enroll', '--device', 'sdb1']);
    assert.equal(noKey.status, 1);
    assert.match(noKey.stderr, /backup key .* does not exist yet/);
  } finally { f.cleanup(); }
});

test('mount uses an existing desktop mount or mounts privately; unmount releases an enrolled drive', () => {
  const f = fixture('warehouse-usb-mount-');
  try {
    f.enroll();
    writeFileSync(join(f.etc, 'warehouse-usb-backup.conf'), `STATE=${f.state}\nUID=1000\nGID=1000\n`);
    const existing = f.asRoot(['mount', 'sdb1']);
    assert.equal(existing.status, 0, existing.stderr);
    assert.match(existing.stdout, /Using the existing mount/);
    assert.doesNotMatch(f.calls(), /^mount /m);

    rmSync(join(f.fake, 'target.sdb1'));
    const fresh = f.asRoot(['mount', 'sdb1']);
    assert.equal(fresh.status, 0, fresh.stderr);
    assert.match(f.calls(), new RegExp(`^mount -t exfat -o nosuid,nodev,noexec,uid=1000,gid=1000,fmask=0177,dmask=0077,errors=remount-ro /dev/sdb1 ${f.runDir}/sdb1$`, 'm'));

    f.put('target.sdb1', `${f.drive}\n${f.runDir}/sdb1\n`);
    const out = f.asRoot(['unmount', 'sdb1']);
    assert.equal(out.status, 0, out.stderr);
    assert.match(f.calls(), new RegExp(`^umount -- ${f.drive}$`, 'm'));
    assert.match(f.calls(), new RegExp(`^umount -- ${f.runDir}/sdb1$`, 'm'));
    assert.match(out.stdout, /safe to remove the drive/);

    assert.equal(f.run(['mount', 'sdb1']).status, 1, 'mount needs root');
  } finally { f.cleanup(); }
});

test('mount refuses a drive that is not enrolled, and unmount then leaves its other mounts alone', () => {
  const f = fixture('warehouse-usb-stranger-');
  try {
    writeFileSync(join(f.etc, 'warehouse-usb-backup.conf'), `STATE=${f.state}\nUID=1000\nGID=1000\n`);
    rmSync(join(f.fake, 'target.sdb1'));
    const m = f.asRoot(['mount', 'sdb1']);
    assert.equal(m.status, 1);
    assert.match(m.stderr, /not enrolled; nothing mounted/);
    f.put('target.sdb1', `${f.drive}\n`);
    const u = f.asRoot(['unmount', 'sdb1']);
    assert.equal(u.status, 0, u.stderr);
    assert.doesNotMatch(f.calls(), /^(mount|umount) /m);
  } finally { f.cleanup(); }
});

test('scan starts a backup for each attached enrolled drive; uninstall removes everything it installed', () => {
  const f = fixture('warehouse-usb-scan-');
  try {
    assert.equal(f.asRoot(['setup', '--state', f.state, '--enroll', 'sdb1']).status, 0);
    const [nightly] = f.backups(1);
    writeFileSync(join(f.state, 'config/backup-nightly'), `${nightly}\n`);
    const scan = f.asRoot(['scan']);
    assert.equal(scan.status, 0, scan.stderr);
    assert.match(f.calls(), /^systemctl start --no-block warehouse-usb-backup@daily_sdb1\.service$/m);
    f.put('uuids', 'sda2 210f776f\n');
    assert.match(f.asRoot(['scan']).stdout, /No enrolled drive is attached/);

    const status = f.run(['status']);
    assert.equal(status.status, 0, status.stderr);
    assert.match(status.stdout, /Test override in effect/);
    assert.match(status.stdout, new RegExp(`Enrolled drive ${UUID}: not attached`));
    assert.match(status.stdout, /No copy has been made yet/);

    writeFileSync(join(f.state, 'config/usb-backup.last'), 'result=ok\nfinished_utc=x\nlast_success_epoch=1\nmessage=m\n');
    const gone = f.asRoot(['uninstall']);
    assert.equal(gone.status, 0, gone.stderr);
    assert.equal(existsSync(join(f.state, 'config/usb-backup.last')), false, 'the record of a copy does not outlive the automation');
    assert.ok(existsSync(join(f.state, 'config/usb-backup.last.uninstalled')));
    // Uninstalled and not declined: the missing-copy warning is back; uninstalled and declined: silent.
    assert.equal(usbBackupWarning(f.state, { etc: f.etc }), NO_OFFHOST_COPY);
    writeFileSync(join(f.state, 'config/offhost-copy-declined'), OFFHOST_DECLINED_SENTENCE + '\n', { mode: 0o600 });
    assert.equal(usbBackupWarning(f.state, { etc: f.etc }), null);
    for (const path of ['warehouse-usb-backup.conf', 'warehouse-usb-backup.drives', 'udev/rules.d/90-warehouse-usb-backup.rules',
      'systemd/system/warehouse-usb-backup@.service', 'systemd/system/warehouse-usb-backup.timer']) assert.equal(existsSync(join(f.etc, path)), false, path);
    assert.equal(existsSync(join(f.libexec, 'warehouse-usb-backup')), false);
    assert.match(f.run(['status']).stdout, /not set up/);
  } finally { f.cleanup(); }
});

test('doctor warning covers not set up, never copied, failed and stale USB backups', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-usb-doctor-'));
  try {
    const state = join(scratch, 'state'); mkdirSync(join(state, 'config'), { recursive: true });
    const etc = join(scratch, 'etc'); mkdirSync(etc);
    const now = Date.UTC(2026, 9, 9);
    assert.equal(usbBackupWarning(state, { etc, now }), NO_OFFHOST_COPY, 'not set up: the backups and the key sit only on this host, and the warning says so');
    writeFileSync(join(etc, 'warehouse-usb-backup.conf'), `STATE=${state}\n`);
    assert.match(usbBackupWarning(state, { etc, now }), /no copy has been made yet/);
    const last = (result, days) => writeFileSync(join(state, 'config/usb-backup.last'),
      `result=${result}\nfinished_utc=x\nlast_success_epoch=${Math.floor(now / 1000) - days * 86400}\nmessage=disk full\n`);
    last('ok', 1);
    assert.equal(usbBackupWarning(state, { etc, now, maxAgeDays: 7 }), null);
    last('ok', 9);
    assert.match(usbBackupWarning(state, { etc, now, maxAgeDays: 7 }), /9 days old/);
    last('failed', 0);
    assert.match(usbBackupWarning(state, { etc, now }), /failed at x: disk full/);
    // An archive that was copied but whose saved images were not: its own warning, only while the copy is recent and not failed.
    const withImages = (result, days, problem) => writeFileSync(join(state, 'config/usb-backup.last'),
      `result=${result}\nfinished_utc=x\nlast_success_epoch=${Math.floor(now / 1000) - days * 86400}\nimages_problem=${problem}\nmessage=m\n`);
    withImages('ok', 1, '');
    assert.equal(usbBackupWarning(state, { etc, now }), null, 'no image problem: no warning');
    withImages('ok', 1, 'drive too small: they need 70MiB');
    assert.match(usbBackupWarning(state, { etc, now }), /copied the archive but not the saved images: drive too small: they need 70MiB\./);
    withImages('ok', 9, 'drive too small: they need 70MiB');
    assert.match(usbBackupWarning(state, { etc, now }), /9 days old/, 'a stale copy is reported as stale first');
    withImages('failed', 0, 'drive too small: they need 70MiB');
    assert.match(usbBackupWarning(state, { etc, now }), /failed at x/, 'a failed run is reported as failed');
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('run copies nothing to a drive that only imitates an enrolled drive', () => {
  // The exFAT volume serial is 32 bits and can be set when formatting; it no longer enrols a drive.
  const cases = [
    ['same serial, no marker', f => { writeFileSync(join(f.etc, 'warehouse-usb-backup.drives'), `${UUID} ${PART}\n`); }],
    ['marker copied from the enrolled drive onto another partition', f => { f.enroll(); f.put('dev.sdb1', devRow({ part: 'ffffffff-01' })); }],
    ['marker for another filesystem', f => { f.enroll(); f.writeMarker({ uuid: 'AAAA-BBBB' }); }],
    ['marker of another instance', f => { f.enroll(); f.writeMarker({ instance: '11111111-1111-4111-8111-111111111111' }); }],
    ['marker signed with another key', f => { f.enroll(); f.writeMarker({ key: 'd4'.repeat(32) }); }],
    ['marker with the signature cut off', f => { f.enroll(); writeFileSync(f.markerPath, marker().replace(/^hmac=.*$/m, 'hmac=')); }],
    ['installation without a backup key', f => { f.enroll(); rmSync(join(f.state, 'config/backup.key')); }],
  ];
  for (const [label, arrange] of cases) {
    const f = fixture('warehouse-usb-forged-');
    try {
      f.backups();
      writeFileSync(join(f.root, 'scripts/backup.sh'), '#!/usr/bin/env bash\necho called >> "$WAREHOUSE_STATE_DIR/backup-called"\n', { mode: 0o755 });
      arrange(f);
      const result = f.run(['run', '--device', 'sdb1'], { ...f.verifyEnv(), WAREHOUSE_USB_BACKUP_FRESH: 'yes' });
      assert.equal(result.status, 1, `${label}: ${result.stdout}`);
      assert.match(result.stderr, /is not enrolled for this installation \(no valid enrolment marker for this drive\); nothing was copied/, label);
      assert.equal(existsSync(f.dest), false, `${label}: no archive folder was created`);
      assert.equal(existsSync(join(f.state, 'backup-called')), false, `${label}: no backup was taken for it`);
      assert.equal(f.dockerCalls(), '', `${label}: docker was not used`);
      assert.match(f.last(), /^result=failed$/m, label);
    } finally { f.cleanup(); }
  }
});

test('mount refuses a drive enrolled by serial only or with another partition UUID', () => {
  const f = fixture('warehouse-usb-mount-old-');
  try {
    writeFileSync(join(f.etc, 'warehouse-usb-backup.conf'), `STATE=${f.state}\nUID=1000\nGID=1000\n`);
    rmSync(join(f.fake, 'target.sdb1'));
    writeFileSync(join(f.etc, 'warehouse-usb-backup.drives'), `${UUID}\n`);
    const old = f.asRoot(['mount', 'sdb1']);
    assert.equal(old.status, 1);
    assert.match(old.stderr, /enrolled by an earlier release, by its volume serial only\. Enroll it again/);
    writeFileSync(join(f.etc, 'warehouse-usb-backup.drives'), `${UUID} 99999999-01\n`);
    const other = f.asRoot(['mount', 'sdb1']);
    assert.equal(other.status, 1);
    assert.match(other.stderr, /not enrolled; nothing mounted/);
    assert.doesNotMatch(f.calls(), /^mount /m);
    assert.match(f.run(['status']).stdout, /not set up|Enrolled drive/);
  } finally { f.cleanup(); }
});

test('run with --no-encrypt typed (WAREHOUSE_BACKUP_ENCRYPT=0) writes readable signed archives and needs no key copy confirmation', () => {
  const f = fixture('warehouse-usb-plain-', { escrow: false });
  try {
    f.enroll();
    const [, newest] = f.backups(2);
    const result = f.run(['run', '--device', 'sdb1'], { ...f.verifyEnv(), ...PLAIN });
    assert.equal(result.status, 0, result.stderr + result.stdout);
    assert.deepEqual(f.archives(), [`${newest}.tar`]);
    const archive = join(f.dest, `${newest}.tar`);
    assert.equal(spawnSync('sha256sum', ['-c', '--quiet', `${newest}.tar.sha256`], { cwd: f.dest }).status, 0);
    assert.equal(readFileSync(`${archive}.hmac`, 'utf8'), `warehouse-backup-hmac-v1 ${hmacHex(backupKey, 'warehouse-backup-archive-v1', readFileSync(`${archive}.sha256`))}\n`);
    assert.match(listing(f, archive), /^-rw------- .*compose\.env$/m);
    assert.match(result.stdout, /WARNING: the archives are not encrypted and contain every credential/);
    assert.match(readFileSync(join(f.dest, 'LAST-RESULT.txt'), 'utf8'), /result=ok[\s\S]*NOT encrypted/);
    assert.match(f.dockerCalls(), /^run -d /m, 'restore verification ran on the readable copy');
  } finally { f.cleanup(); }
});

test('run copies nothing when no local backup is signed, and says so', () => {
  const f = fixture('warehouse-usb-unsigned-');
  try {
    f.enroll();
    makeBackup(join(f.state, 'backups', 'warehouse-20251201T000000Z'), { env: composeEnv(f.state), key: null });
    const result = f.run(['run', '--device', 'sdb1'], f.verifyEnv());
    assert.equal(result.status, 1);
    assert.deepEqual(f.archives(), []);
    assert.match(result.stderr, /there is no verified or signed backup to copy; take one with npm run db:backup/);
    assert.equal(f.dockerCalls(), '', 'no restore verification ran');
  } finally { f.cleanup(); }
});

test('setup run again without options keeps what was typed, the daily timer and the fresh-backup choice', () => {
  const f = fixture('warehouse-usb-rerun-');
  const conf = () => readFileSync(join(f.etc, 'warehouse-usb-backup.conf'), 'utf8');
  const unit = () => readFileSync(join(f.etc, 'systemd/system/warehouse-usb-backup@.service'), 'utf8');
  try {
    assert.equal(f.asRoot(['setup', '--state', f.state, '--encrypt', '--daily', '--no-fresh-backup']).status, 0);
    assert.match(conf(), /^FRESH_BACKUP=no\nDAILY=yes\nENCRYPT=yes\nENCRYPT_SET=typed\nKEEP=3$/m);
    // The documented upgrade step: setup again with nothing but the state.
    writeFileSync(join(f.scratch, 'tools.log'), '');
    const again = f.asRoot(['setup', '--state', f.state]);
    assert.equal(again.status, 0, again.stderr);
    assert.match(conf(), /^FRESH_BACKUP=no\nDAILY=yes\nENCRYPT=yes\nENCRYPT_SET=typed\nKEEP=3$/m, 'the stored choices survive');
    assert.match(unit(), /^Environment=WAREHOUSE_BACKUP_ENCRYPT=1$/m, 'archives stay encrypted');
    assert.match(unit(), /^Environment=WAREHOUSE_USB_BACKUP_FRESH=no$/m);
    assert.match(f.calls(), /^systemctl enable --now warehouse-usb-backup\.timer$/m);
    assert.doesNotMatch(f.calls(), /^systemctl disable/m, 'the daily timer is not switched off');
    assert.match(again.stdout, /fresh backup on attach: no, daily timer: yes, encrypted archives: yes/);
    // Each choice is switched back only by naming it; a typed --no-encrypt then survives a plain rerun.
    const off = f.asRoot(['setup', '--state', f.state, '--no-encrypt', '--no-daily', '--fresh-backup', '--keep', '5']);
    assert.equal(off.status, 0, off.stderr);
    assert.match(conf(), /^FRESH_BACKUP=yes\nDAILY=no\nENCRYPT=no\nENCRYPT_SET=typed\nKEEP=5$/m);
    assert.match(unit(), /^Environment=WAREHOUSE_BACKUP_ENCRYPT=0$/m);
    assert.match(unit(), /^Environment=WAREHOUSE_USB_KEEP=5$/m);
    assert.match(f.calls(), /^systemctl disable --now warehouse-usb-backup\.timer$/m);
    assert.match(off.stdout, /Archives are NOT encrypted \(you typed --no-encrypt\)/);
    const rerun = f.asRoot(['setup', '--state', f.state]);
    assert.equal(rerun.status, 0, rerun.stderr);
    assert.match(conf(), /^ENCRYPT=no\nENCRYPT_SET=typed\nKEEP=5$/m, 'a typed --no-encrypt is kept');
    assert.doesNotMatch(rerun.stdout, /NOTICE/);
    // A configuration written before the encryption setting existed has no ENCRYPT line: the default, encrypted, applies.
    writeFileSync(join(f.etc, 'warehouse-usb-backup.conf'), `STATE=${f.state}\nFRESH_BACKUP=no\nDAILY=yes\n`);
    assert.equal(f.asRoot(['setup', '--state', f.state]).status, 0);
    assert.match(conf(), /^FRESH_BACKUP=no\nDAILY=yes\nENCRYPT=yes\nENCRYPT_SET=default\nKEEP=3$/m);
  } finally { f.cleanup(); }
});

test('a drive refused at the mount step is recorded as a failed run that status and doctor report at once', () => {
  const f = fixture('warehouse-usb-refusal-');
  try {
    const drives = join(f.etc, 'warehouse-usb-backup.drives');
    const confLine = `STATE=${f.state}\nUID=1000\nGID=1000\n`;
    writeFileSync(join(f.etc, 'warehouse-usb-backup.conf'), confLine);
    // The last run before the upgrade succeeded yesterday.
    const yesterday = Math.floor(Date.now() / 1000) - 86400;
    writeFileSync(join(f.state, 'config/usb-backup.last'), `result=ok\nfinished_utc=2026-01-01T00:00:00Z\nlast_success_epoch=${yesterday}\nmessage=copied 1\n`);
    assert.equal(usbBackupWarning(f.state, { etc: f.etc }), null, 'no warning before the refusal');
    rmSync(join(f.fake, 'target.sdb1'));
    writeFileSync(drives, `${UUID}\n`);
    const old = f.asRoot(['mount', 'sdb1']);
    assert.equal(old.status, 1);
    assert.match(old.stderr, /enrolled by an earlier release/);
    assert.match(f.calls(), /^setpriv reuid=1000$/m, 'the record is written as the installation user, not as root');
    assert.match(f.last(), /^result=failed$/m);
    assert.match(f.last(), new RegExp(`^message=Drive ${UUID} \\(/dev/sdb1\\) was enrolled by an earlier release.*Enroll it again: sudo bash scripts/backup-usb\\.sh enroll --device /dev/sdb1$`, 'm'));
    assert.match(f.last(), new RegExp(`^last_success_epoch=${yesterday}$`, 'm'), 'the earlier success is kept');
    assert.match(f.last(), new RegExp(`^drive_uuid=${UUID}\\ndevice=/dev/sdb1$`, 'm'));
    assert.match(usbBackupWarning(f.state, { etc: f.etc }), /The last USB backup failed at .*enrolled by an earlier release.*Enroll it again/);
    assert.match(f.run(['status']).stdout, /Last run: failed at .*enrolled by an earlier release/);
    assert.doesNotMatch(f.calls(), /^mount /m);
    // The same serial on another partition is refused and recorded too.
    rmSync(join(f.state, 'config/usb-backup.last'));
    writeFileSync(drives, `${UUID} 99999999-01\n`);
    assert.equal(f.asRoot(['mount', 'sdb1']).status, 1);
    assert.match(f.last(), /^message=Drive .* is not enrolled; nothing mounted\..*another partition/m);
    // A drive this installation never heard of leaves no record.
    rmSync(join(f.state, 'config/usb-backup.last'));
    writeFileSync(drives, 'FFFF-0000 a1b2c3d4-01\n');
    assert.equal(f.asRoot(['mount', 'sdb1']).status, 1);
    assert.equal(existsSync(join(f.state, 'config/usb-backup.last')), false);
    // The internal step refuses to write as root.
    const asRoot = f.asRoot(['refused', 'sdb1', UUID, 'text']);
    assert.equal(asRoot.status, 1); assert.match(asRoot.stderr, /never as root/);
  } finally { f.cleanup(); }
});

test('setup after an upgrade says which drives must be enrolled again and records it for doctor', () => {
  const f = fixture('warehouse-usb-upgrade-');
  try {
    assert.equal(f.asRoot(['setup', '--state', f.state]).status, 0);
    assert.equal(existsSync(join(f.state, 'config/usb-backup.last')), false, 'nothing is recorded for an installation without old drives');
    writeFileSync(join(f.etc, 'warehouse-usb-backup.drives'), `${UUID}\n`);
    const result = f.asRoot(['setup', '--state', f.state]);
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, new RegExp(`WARNING: drive ${UUID} was enrolled by an earlier release[\\s\\S]*enroll --device /dev/sdX1`));
    assert.match(f.last(), /^result=failed$/m);
    assert.match(usbBackupWarning(f.state, { etc: f.etc }), /enrolled by an earlier release.*enroll/i);
    // Enrolling replaces the old line, and the next setup has nothing to warn about.
    assert.equal(f.asRoot(['enroll', '--device', 'sdb1']).status, 0);
    assert.doesNotMatch(f.asRoot(['setup', '--state', f.state]).stdout, /earlier release/);
  } finally { f.cleanup(); }
});

test('an archive signed with a replaced backup key is reported as such, apart from a damaged one', () => {
  const f = fixture('warehouse-usb-oldkey-');
  try {
    f.enroll();
    const [first, second] = f.backups(2);
    assert.equal(f.run(['run', '--device', 'sdb1'], f.verifyEnv()).status, 0);
    const archive = join(f.dest, `${second}.tar.enc`);
    // An older archive that carries the signature of the key in use before it was replaced is not this installation's any more:
    // reported, not counted, never deleted, and not a failure of the run.
    const oldArchive = join(f.dest, `${first}.tar.enc`);
    copyFileSync(archive, oldArchive);
    writeFileSync(`${oldArchive}.sha256`, readFileSync(`${archive}.sha256`, 'utf8').replace(second, first));
    const oldSignature = file => writeFileSync(`${file}.hmac`, `warehouse-backup-hmac-v1 ${hmacHex('d4'.repeat(32), 'warehouse-backup-archive-v1', readFileSync(`${file}.sha256`))}\n`);
    oldSignature(oldArchive);
    let result = f.run(['run', '--device', 'sdb1'], f.verifyEnv());
    assert.equal(result.status, 0, result.stderr + result.stdout);
    assert.match(result.stdout, new RegExp(`Not counted and not deleted \\(damaged, unsigned, or signed with another key\\): ${first}\\.tar\\.enc`));
    assert.ok(existsSync(oldArchive) && existsSync(`${oldArchive}.hmac`), 'never deleted');
    // The archive of the backup being copied carries such a signature: it is not overwritten and the run says what to do.
    oldSignature(archive);
    result = f.run(['run', '--device', 'sdb1'], f.verifyEnv());
    assert.equal(result.status, 1);
    assert.match(result.stderr, new RegExp(`archive of ${second} on the drive matches its checksum but was not signed with the current backup key.*move the archives written before`));
    assert.doesNotMatch(result.stderr, /does not match its checksum or signature/);
    assert.match(result.stderr, /carries no valid signature of this installation's backup key; it was not opened/);
  } finally { f.cleanup(); }
});

test('run never opens an archive without a valid signature, and still verifies the newest one it signed', () => {
  const f = fixture('warehouse-usb-planted-');
  try {
    f.enroll();
    const [genuine] = f.backups(1);
    assert.equal(f.run(['run', '--device', 'sdb1'], { ...f.verifyEnv(), ...PLAIN }).status, 0);
    // Someone with the drive adds a later-dated archive with a matching checksum and no signature.
    const planted = 'warehouse-99991231T000000Z';
    const tree = join(f.scratch, 'planted', planted); mkdirSync(tree, { recursive: true });
    writeFileSync(join(tree, 'SHA256SUMS'), 'planted\n');
    assert.equal(spawnSync('tar', ['-C', join(f.scratch, 'planted'), '-cf', join(f.dest, `${planted}.tar`), planted]).status, 0);
    writeFileSync(join(f.dest, `${planted}.tar.sha256`), spawnSync('sha256sum', [`${planted}.tar`], { cwd: f.dest, encoding: 'utf8' }).stdout);
    // The stand-in tar records every archive that is opened for extraction.
    const opened = join(f.scratch, 'tar-extractions.log'); writeFileSync(opened, '');
    const wrap = join(f.scratch, 'tarwrap'); mkdirSync(wrap);
    writeFileSync(join(wrap, 'tar'), `#!/bin/sh\ncase " $* " in *" -xf "*) printf '%s\\n' "$*" >> "${opened}" ;; esac\nexec /usr/bin/tar "$@"\n`, { mode: 0o755 });
    const result = f.run(['run', '--device', 'sdb1'], { ...f.verifyEnv(), ...PLAIN, PATH: `${wrap}:${join(f.scratch, 'shims')}:${join(f.scratch, 'dockerbin')}:${process.env.PATH}` });
    assert.equal(result.status, 1, 'the run reports the foreign archive');
    assert.match(result.stderr, new RegExp(`${planted}\\.tar on the drive carries no valid signature of this installation's backup key; it was not opened`));
    assert.doesNotMatch(readFileSync(opened, 'utf8'), /99991231/, 'the planted archive was never unpacked');
    assert.match(readFileSync(opened, 'utf8'), new RegExp(`${genuine}\\.tar`), 'the genuine archive was');
    assert.match(result.stdout, new RegExp(`Restore verification of the copy on the drive passed: ${genuine}`));
    assert.match(f.last(), /^result=failed$/m);
    assert.ok(existsSync(join(f.dest, `${planted}.tar`)), 'and it was not deleted');
  } finally { f.cleanup(); }
});

test('setup switches an installation set up before encryption became the default to encrypted archives, with a notice, and keeps a typed --no-encrypt', () => {
  const f = fixture('warehouse-usb-flip-');
  const conf = () => readFileSync(join(f.etc, 'warehouse-usb-backup.conf'), 'utf8');
  const unit = () => readFileSync(join(f.etc, 'systemd/system/warehouse-usb-backup@.service'), 'utf8');
  // The configuration the previous release wrote: no ENCRYPT_SET, ENCRYPT=no because that was the default.
  const previous = lines => writeFileSync(join(f.etc, 'warehouse-usb-backup.conf'),
    `STATE=${f.state}\nCHECKOUT=${f.root}\nUSER=installer\nUID=${process.getuid()}\nGID=${process.getgid()}\nFRESH_BACKUP=yes\nDAILY=yes\n${lines}`);
  try {
    previous('ENCRYPT=no\n');
    const before = f.run(['status']);
    assert.match(before.stdout, /WARNING: archives are still written unencrypted, which was the default of earlier releases\. Run setup again/);
    const flipped = f.asRoot(['setup', '--state', f.state]);
    assert.equal(flipped.status, 0, flipped.stderr);
    assert.match(conf(), /^ENCRYPT=yes\nENCRYPT_SET=default$/m);
    assert.match(unit(), /^Environment=WAREHOUSE_BACKUP_ENCRYPT=1$/m);
    assert.match(unit(), /^TimeoutStartSec=6h$/m, 'the rewritten unit has the longer limit of this release');
    assert.match(unit(), /^Environment=WAREHOUSE_USB_KEEP=3$/m, 'and the keep count');
    assert.match(flipped.stdout, /NOTICE: this installation had USB backup set up with unencrypted archives[\s\S]*switched them to encrypted ones[\s\S]*unencrypted archives on enrolled drives are deleted[\s\S]*--no-encrypt/);
    // Deleting is not wiping: the notice says what to do before the drive leaves the operator's hands.
    assert.match(flipped.stdout, /Deleting a file does not wipe it from an exFAT drive[\s\S]*rotate the credentials \(rotate-keys\.sh, the MSG91 key, the tunnel credential\) or retire the drive/);
    assert.doesNotMatch(f.run(['status']).stdout, /still written unencrypted/);
    // The notice is for the switch only.
    assert.doesNotMatch(f.asRoot(['setup', '--state', f.state]).stdout, /NOTICE/);
    // A `no` the operator typed is a choice, and stays.
    previous('ENCRYPT=no\nENCRYPT_SET=typed\n');
    const kept = f.asRoot(['setup', '--state', f.state]);
    assert.equal(kept.status, 0, kept.stderr);
    assert.match(conf(), /^ENCRYPT=no\nENCRYPT_SET=typed$/m);
    assert.match(unit(), /^Environment=WAREHOUSE_BACKUP_ENCRYPT=0$/m);
    assert.doesNotMatch(kept.stdout, /NOTICE/);
    // A typed --encrypt over a typed --no-encrypt starts the same deletion of readable archives, so it says so too, once.
    const typedYes = f.asRoot(['setup', '--state', f.state, '--encrypt']);
    assert.equal(typedYes.status, 0, typedYes.stderr);
    assert.match(conf(), /^ENCRYPT=yes\nENCRYPT_SET=typed$/m);
    assert.match(typedYes.stdout, /NOTICE: this installation wrote unencrypted archives and you typed --encrypt, so they are now encrypted\. From the first encrypted archive that is written and verified, the unencrypted archives on enrolled drives are deleted/);
    assert.match(typedYes.stdout, /Deleting a file does not wipe it from an exFAT drive/);
    assert.doesNotMatch(f.asRoot(['setup', '--state', f.state, '--encrypt']).stdout, /NOTICE/, 'not again once the choice is stored');
    previous('ENCRYPT=no\nENCRYPT_SET=typed\n');
    // A `yes` stays a `yes`, typed or not.
    previous('ENCRYPT=yes\n');
    assert.equal(f.asRoot(['setup', '--state', f.state]).status, 0);
    assert.match(conf(), /^ENCRYPT=yes\nENCRYPT_SET=default$/m);
  } finally { f.cleanup(); }
});

test('the key copy must be confirmed before a drive is enrolled or an encrypted archive is written: refused without a record, with another key\'s record, and after the key changed', () => {
  const f = fixture('warehouse-usb-escrow-', { escrow: false });
  const record = join(f.state, 'config/backup-key.escrow');
  const drives = join(f.etc, 'warehouse-usb-backup.drives');
  const refusal = /backup key copy is not confirmed \(.*\)\. Archives on the drive are encrypted with the backup key[\s\S]*bash scripts\/backup-key-escrow\.sh show/;
  try {
    // setup --enroll stops before it installs anything.
    let result = f.asRoot(['setup', '--state', f.state, '--enroll', '/dev/sdb1']);
    assert.equal(result.status, 1);
    assert.match(result.stderr, refusal);
    assert.match(result.stderr, /there is no key escrow record/);
    assert.equal(existsSync(join(f.etc, 'warehouse-usb-backup.conf')), false, 'nothing installed by a refused setup');
    assert.equal(existsSync(drives), false);
    assert.equal(existsSync(f.markerPath), false, 'no marker on the drive');
    // setup alone installs, and tells what is missing; status says so too.
    result = f.asRoot(['setup', '--state', f.state]);
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /ACTION NEEDED: the backup key copy is not confirmed \(there is no key escrow record\)[\s\S]*backup-key-escrow\.sh show/);
    assert.match(f.run(['status']).stdout, /WARNING: the backup key copy is not confirmed[\s\S]*backup-key-escrow\.sh show/);
    // enroll is refused the same way, and leaves the list empty.
    result = f.asRoot(['enroll', '--device', 'sdb1']);
    assert.equal(result.status, 1);
    assert.match(result.stderr, refusal);
    assert.equal(readFileSync(drives, 'utf8'), '');
    assert.equal(existsSync(f.markerPath), false);
    // A record for another key (the key was replaced, or the record copied from another installation) is no confirmation.
    writeEscrow(f.state, 'd4'.repeat(32));
    result = f.asRoot(['enroll', '--device', 'sdb1']);
    assert.equal(result.status, 1);
    assert.match(result.stderr, /the key escrow record is for another backup key/);
    // A damaged record is not one either.
    writeFileSync(record, 'warehouse-backup-key-escrow-v1\nkey_fingerprint=nothex\n');
    assert.match(f.asRoot(['enroll', '--device', 'sdb1']).stderr, /the key escrow record has no key fingerprint/);
    // The matching record: the drive is enrolled.
    writeEscrow(f.state);
    result = f.asRoot(['enroll', '--device', 'sdb1']);
    assert.equal(result.status, 0, result.stderr);
    assert.match(f.run(['status']).stdout, /Backup key copy: confirmed\./);

    // run: an encrypted write needs the confirmation, and nothing happens before it (no fresh backup, no folder on the drive).
    f.backups(1);
    writeFileSync(join(f.root, 'scripts/backup.sh'), '#!/usr/bin/env bash\necho called >> "$WAREHOUSE_STATE_DIR/backup-called"\n', { mode: 0o755 });
    rmSync(record);
    result = f.run(['run', '--device', 'sdb1'], { ...f.verifyEnv(), WAREHOUSE_USB_BACKUP_FRESH: 'yes' });
    assert.equal(result.status, 1);
    assert.match(result.stderr, refusal);
    assert.match(result.stderr, /Nothing was written to the drive/);
    assert.equal(existsSync(f.dest), false, 'nothing written to the drive');
    assert.equal(existsSync(join(f.state, 'backup-called')), false, 'no fresh backup was taken for a run that cannot write');
    assert.match(f.last(), /^result=failed$/m);
    assert.match(f.last(), /^message=The backup key copy is not confirmed \(there is no key escrow record\)/m);
    assert.match(usbBackupWarning(f.state, { etc: f.etc }), /archives are encrypted but the backup key copy is not confirmed .*backup-key-escrow\.sh show/);
    // A run for readable archives, which the operator typed --no-encrypt for, needs none.
    result = f.run(['run', '--device', 'sdb1'], { ...f.verifyEnv(), ...PLAIN });
    assert.equal(result.status, 0, result.stderr + result.stdout);
    // The key is replaced after the copy was confirmed: the record no longer matches, and the new key needs its own confirmation.
    writeEscrow(f.state);
    assert.equal(f.run(['run', '--device', 'sdb1'], f.verifyEnv()).status, 0, 'confirmed: an encrypted run writes');
    const newKey = 'c3'.repeat(32);
    writeKey(join(f.state, 'config/backup.key'), newKey);
    f.writeMarker({ key: newKey });   // the drive is enrolled again with the new key
    f.localBackup(f.bname(5), { key: newKey });
    result = f.run(['run', '--device', 'sdb1'], f.verifyEnv());
    assert.equal(result.status, 1);
    assert.match(result.stderr, /the key escrow record is for another backup key \(the key was replaced since the copy was confirmed\)/);
    assert.equal(f.archives().includes(`${f.bname(5)}.tar.enc`), false);
    writeEscrow(f.state, newKey);
    result = f.run(['run', '--device', 'sdb1'], f.verifyEnv());
    assert.equal(result.status, 0, result.stderr + result.stdout);
    assert.ok(f.archives().includes(`${f.bname(5)}.tar.enc`));
  } finally { f.cleanup(); }
});

test('the doctor warning asks for the key copy when archives are encrypted and the record is missing or for another key', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-usb-doctor-escrow-'));
  try {
    const state = join(scratch, 'state'); mkdirSync(join(state, 'config'), { recursive: true });
    const etc = join(scratch, 'etc'); mkdirSync(etc);
    writeKey(join(state, 'config/backup.key'));
    const now = Date.UTC(2026, 9, 9);
    writeFileSync(join(state, 'config/usb-backup.last'), `result=ok\nfinished_utc=x\nlast_success_epoch=${Math.floor(now / 1000) - 86400}\nmessage=copied 1\n`);
    const conf = lines => writeFileSync(join(etc, 'warehouse-usb-backup.conf'), `STATE=${state}\n${lines}`);
    conf('ENCRYPT=yes\n');
    assert.match(usbBackupWarning(state, { etc, now }), /archives are encrypted but the backup key copy is not confirmed \(there is no key escrow record\)/);
    writeEscrow(state, 'd4'.repeat(32));
    assert.match(usbBackupWarning(state, { etc, now }), /record is for another backup key/);
    writeFileSync(join(state, 'config/backup-key.escrow'), 'not a record\n');
    assert.match(usbBackupWarning(state, { etc, now }), /the key escrow record is not valid/);
    writeEscrow(state);
    assert.equal(usbBackupWarning(state, { etc, now }), null, 'confirmed for the key in use');
    rmSync(join(state, 'config/backup-key.escrow'));
    conf('ENCRYPT=no\nENCRYPT_SET=typed\n');
    assert.equal(usbBackupWarning(state, { etc, now }), null, 'readable archives need no key copy');
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('the doctor warning and the checker say when an installation still writes readable archives because it never reran the USB setup', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-usb-doctor-stale-'));
  try {
    const state = join(scratch, 'state'); mkdirSync(join(state, 'config'), { recursive: true });
    const etc = join(scratch, 'etc'); mkdirSync(join(etc, 'systemd/system'), { recursive: true });
    writeKey(join(state, 'config/backup.key'));
    writeEscrow(state);
    const now = Date.UTC(2026, 9, 9);
    // The last copy is recent and good: only the setup state can make this a warning.
    writeFileSync(join(state, 'config/usb-backup.last'), `result=ok\nfinished_utc=x\nlast_success_epoch=${Math.floor(now / 1000) - 86400}\nmessage=copied 1\n`);
    const conf = lines => writeFileSync(join(etc, 'warehouse-usb-backup.conf'), `STATE=${state}\n${lines}`);
    const unit = value => writeFileSync(join(etc, 'systemd/system/warehouse-usb-backup@.service'), `[Service]\nEnvironment=WAREHOUSE_STATE_DIR=${state}\nEnvironment=WAREHOUSE_BACKUP_ENCRYPT=${value}\n`);
    const stale = /USB archives are still written unencrypted \(the default of earlier releases; nobody typed --no-encrypt\).*run sudo bash scripts\/backup-usb\.sh setup --state .*state; it switches them to encrypted archives .*--no-encrypt\) and installs this release's unit/;
    // What the previous release's setup wrote: ENCRYPT=no, no ENCRYPT_SET, and WAREHOUSE_BACKUP_ENCRYPT=0 in the unit.
    conf('FRESH_BACKUP=yes\nDAILY=no\nENCRYPT=no\n'); unit(0);
    assert.match(usbBackupWarning(state, { etc, now }), stale);
    // The unit alone says it too (the stored configuration lost its ENCRYPT line).
    conf('FRESH_BACKUP=yes\nDAILY=no\n');
    assert.match(usbBackupWarning(state, { etc, now }), stale);
    // After the rerun: encrypted by default, or readable on purpose with --no-encrypt typed: no warning.
    conf('ENCRYPT=yes\nENCRYPT_SET=default\n'); unit(1);
    assert.equal(usbBackupWarning(state, { etc, now }), null);
    conf('ENCRYPT=no\nENCRYPT_SET=typed\n'); unit(0);
    assert.equal(usbBackupWarning(state, { etc, now }), null, 'a typed --no-encrypt is the operator\'s choice');
    // Another state\'s configuration is not this installation\'s.
    writeFileSync(join(etc, 'warehouse-usb-backup.conf'), `STATE=${join(scratch, 'elsewhere')}\nENCRYPT=no\n`); unit(0);
    assert.equal(usbBackupWarning(state, { etc, now }), null);
    // Not set up at all: no copy outside this host (the key copy is confirmed here, so that is the whole message).
    rmSync(join(etc, 'warehouse-usb-backup.conf')); rmSync(join(state, 'config/usb-backup.last'));
    assert.equal(usbBackupWarning(state, { etc, now }), NO_OFFHOST_COPY);
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('backup-usb.sh status and the setup it asks for agree with the doctor warning about a stale unit', () => {
  const f = fixture('warehouse-usb-stale-status-');
  try {
    // The previous release's configuration and unit; the escrow record is there, so nothing else can raise a warning.
    writeFileSync(join(f.etc, 'warehouse-usb-backup.conf'), `STATE=${f.state}\nCHECKOUT=${f.root}\nUSER=installer\nUID=${process.getuid()}\nGID=${process.getgid()}\nFRESH_BACKUP=yes\nDAILY=no\nENCRYPT=no\n`);
    mkdirSync(join(f.etc, 'systemd/system'), { recursive: true });
    writeFileSync(join(f.etc, 'systemd/system/warehouse-usb-backup@.service'), '[Service]\nEnvironment=WAREHOUSE_BACKUP_ENCRYPT=0\nTimeoutStartSec=2h\n');
    assert.match(usbBackupWarning(f.state, { etc: f.etc }), /still written unencrypted/);
    assert.match(f.run(['status']).stdout, /WARNING: archives are still written unencrypted/);
    assert.equal(f.asRoot(['setup', '--state', f.state]).status, 0);
    assert.doesNotMatch(usbBackupWarning(f.state, { etc: f.etc }), /still written unencrypted/, 'the setup rerun clears it (what is left is that no copy has been made yet)');
    assert.doesNotMatch(f.run(['status']).stdout, /still written unencrypted/);
    assert.match(readFileSync(join(f.etc, 'systemd/system/warehouse-usb-backup@.service'), 'utf8'), /^TimeoutStartSec=6h$/m);
  } finally { f.cleanup(); }
});

test('the checker reads the key escrow record as backup-key.sh does: the first fingerprint counts and a link is not trusted', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-usb-escrow-node-'));
  try {
    const state = join(scratch, 'state'); mkdirSync(join(state, 'config'), { recursive: true });
    writeKey(join(state, 'config/backup.key'));
    const record = join(state, 'config/backup-key.escrow');
    const good = `warehouse-backup-key-escrow-v1\nkey_fingerprint=${escrowFingerprint()}\nconfirmed_utc=2026-10-26T00:00:00Z\nconfirmed_by=tester\n`;
    writeFileSync(record, good);
    assert.equal(escrowProblem(state), null);
    // A second fingerprint line (the right one) after a wrong first one must not rescue the record: bash counts the first.
    writeFileSync(record, good.replace(/key_fingerprint=.*/, `key_fingerprint=${escrowFingerprint('d4'.repeat(32))}\nkey_fingerprint=${escrowFingerprint()}`));
    assert.match(escrowProblem(state), /for another backup key/);
    // A record that is a link elsewhere is not trusted, even when what it points to is a good record.
    rmSync(record); writeFileSync(join(scratch, 'elsewhere.escrow'), good); symlinkSync(join(scratch, 'elsewhere.escrow'), record);
    assert.equal(escrowProblem(state), 'there is no key escrow record');
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('a drive for readable archives, with --no-encrypt typed, is enrolled without a key copy confirmation', () => {
  const f = fixture('warehouse-usb-plainenroll-', { escrow: false });
  try {
    const result = f.asRoot(['setup', '--state', f.state, '--no-encrypt', '--enroll', '/dev/sdb1']);
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /Archives are NOT encrypted \(you typed --no-encrypt\)/);
    assert.doesNotMatch(result.stdout, /ACTION NEEDED/);
    assert.equal(readFileSync(join(f.etc, 'warehouse-usb-backup.drives'), 'utf8'), `${UUID} ${PART}\n`);
    assert.ok(existsSync(f.markerPath));
    // A later plain `enroll` follows the stored choice.
    rmSync(f.markerPath);
    assert.equal(f.asRoot(['enroll', '--device', 'sdb1']).status, 0);
    assert.doesNotMatch(f.run(['status']).stdout, /key copy is not confirmed/);
  } finally { f.cleanup(); }
});

test('the weekly rotation note: exactly one drive wrote in the last 30 days; none, two, old or malformed lines say nothing', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-usb-rotation-'));
  try {
    const state = join(scratch, 'state'); mkdirSync(join(state, 'config'), { recursive: true });
    const now = Date.UTC(2026, 9, 30);
    const day = n => Math.floor(now / 1000) - n * 86400;
    const write = lines => writeFileSync(join(state, 'config/usb-backup.history'), lines.join('\n') + '\n');
    assert.equal(usbRotationNote(state, now), null, 'no history: nothing to say');
    write([`${day(1)} AAAA-1111`, `${day(8)} AAAA-1111`]);
    assert.equal(usbRotationNote(state, now), ROTATION_NOTE);
    assert.match(ROTATION_NOTE, /take a copy away from the building by enrolling a second drive and swapping them weekly/);
    write([`${day(1)} AAAA-1111`, `${day(9)} BBBB-2222`]);
    assert.equal(usbRotationNote(state, now), null, 'two drives wrote');
    write([`${day(1)} AAAA-1111`, `${day(31)} BBBB-2222`]);
    assert.equal(usbRotationNote(state, now), ROTATION_NOTE, 'the second drive wrote more than 30 days ago');
    write([`${day(40)} AAAA-1111`]);
    assert.equal(usbRotationNote(state, now), null, 'nothing in the last 30 days');
    write(['garbage', `${day(1)}`, `${day(1)} AAAA-1111 extra`, `${day(2)} AAAA-1111`]);
    assert.equal(usbRotationNote(state, now), ROTATION_NOTE, 'malformed lines are skipped');
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('not set up: the warning names the backup key copy too when it is unconfirmed, and the recorded decision (exact sentence, 0600) silences it', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-usb-notsetup-'));
  try {
    const state = join(scratch, 'state'); mkdirSync(join(state, 'config'), { recursive: true });
    const etc = join(scratch, 'etc'); mkdirSync(etc);
    assert.equal(usbBackupWarning(state, { etc }), NO_OFFHOST_COPY, 'no backup key yet: only the first sentence');
    assert.match(NO_OFFHOST_COPY, /^No copy of the backups is kept outside this host: set up the USB backup drive \(docs\/OPERATOR_INSTALL\.md, "USB backup drive"\), or record the decision in config\/offhost-copy-declined\.$/);
    writeKey(join(state, 'config/backup.key'));
    const w = usbBackupWarning(state, { etc });
    assert.ok(w.startsWith(NO_OFFHOST_COPY), w);
    assert.match(w, /The backup key copy is not confirmed either \(there is no key escrow record\).*backup-key-escrow\.sh show/);
    writeEscrow(state);
    assert.equal(usbBackupWarning(state, { etc }), NO_OFFHOST_COPY, 'key copy confirmed: only the first sentence');
    const marker = join(state, 'config/offhost-copy-declined');
    writeFileSync(marker, 'we decided something\n', { mode: 0o600 });
    assert.equal(usbBackupWarning(state, { etc }), NO_OFFHOST_COPY, 'another sentence is not the decision');
    writeFileSync(marker, OFFHOST_DECLINED_SENTENCE + '\n'); chmodSync(marker, 0o644);
    assert.equal(usbBackupWarning(state, { etc }), NO_OFFHOST_COPY, 'wrong mode');
    chmodSync(marker, 0o600);
    assert.equal(usbBackupWarning(state, { etc }), null, 'recorded');
    // The decision stands although an old record of a copy is left behind (the USB backup was uninstalled); it does not excuse the key copy.
    rmSync(join(etc, 'warehouse-usb-backup.conf'), { force: true });
    writeFileSync(join(state, 'config/usb-backup.last'), 'result=failed\nfinished_utc=x\nmessage=old\n');
    assert.equal(usbBackupWarning(state, { etc }), null, 'declined, with a leftover usb-backup.last');
    rmSync(join(state, 'config/backup-key.escrow'));
    assert.match(usbBackupWarning(state, { etc }), /^The backup key copy is not confirmed \(there is no key escrow record\): run WAREHOUSE_STATE_DIR=.*backup-key-escrow\.sh show$/, 'declined: the key copy is still checked, and only it is said');
    writeEscrow(state);
    rmSync(join(state, 'config/usb-backup.last'));
    // During the checker's first 7 days (graceOver false) the missing copy waits; a key fault does not.
    chmodSync(marker, 0o644);
    assert.equal(usbBackupWarning(state, { etc, graceOver: false }), null);
    rmSync(join(state, 'config/backup-key.escrow'));
    assert.match(usbBackupWarning(state, { etc, graceOver: false }), /^The backup key copy is not confirmed/);
    writeEscrow(state); chmodSync(marker, 0o600);
    // A drive that is set up is not a decision to go without: the marker does not hide a stale USB copy.
    writeFileSync(join(etc, 'warehouse-usb-backup.conf'), `STATE=${state}\n`);
    assert.match(usbBackupWarning(state, { etc }), /no copy has been made yet/);
    assert.equal(usbBackupWarning(state, { etc, graceOver: false }), null, '"no copy yet" waits in the first 7 days');
    writeFileSync(join(state, 'config/usb-backup.last'), 'result=failed\nfinished_utc=x\nmessage=boom\n');
    assert.match(usbBackupWarning(state, { etc, graceOver: false }), /failed at x: boom/, 'a failed copy is said at once');
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

// ---- WH-712: daily USB copy on by default, nightly hand-off, age thresholds, watch during copy, docs ----

test('WH-712: setup defaults to DAILY=yes, persists --no-daily across reruns, and flips untyped pre-WH-712 DAILY=no with NOTICE', () => {
  const f = fixture('warehouse-wh712-setup-');
  const conf = () => readFileSync(join(f.etc, 'warehouse-usb-backup.conf'), 'utf8');
  try {
    // Default setup: daily ON
    const plain = f.asRoot(['setup', '--state', f.state]);
    assert.equal(plain.status, 0, plain.stderr);
    assert.match(conf(), /^DAILY=yes$/m);
    assert.match(conf(), /^DAILY_SET=default$/m);
    assert.match(f.calls(), /^systemctl enable --now warehouse-usb-backup\.timer$/m);
    assert.doesNotMatch(plain.stdout, /NOTICE/);

    // Rerun after default setup keeps daily ON
    const rerunOn = f.asRoot(['setup', '--state', f.state]);
    assert.equal(rerunOn.status, 0, rerunOn.stderr);
    assert.match(conf(), /^DAILY=yes$/m);
    assert.match(conf(), /^DAILY_SET=default$/m);

    // Explicit --no-daily switches off and records DAILY_SET=typed
    const off = f.asRoot(['setup', '--state', f.state, '--no-daily']);
    assert.equal(off.status, 0, off.stderr);
    assert.match(conf(), /^DAILY=no$/m);
    assert.match(conf(), /^DAILY_SET=typed$/m);
    assert.match(f.calls(), /^systemctl disable --now warehouse-usb-backup\.timer$/m);
    assert.match(off.stdout, /Daily copy: off/);

    // Rerun without options keeps --no-daily persisted
    const rerunOff = f.asRoot(['setup', '--state', f.state]);
    assert.equal(rerunOff.status, 0, rerunOff.stderr);
    assert.match(conf(), /^DAILY=no$/m);
    assert.match(conf(), /^DAILY_SET=typed$/m);
    assert.doesNotMatch(rerunOff.stdout, /NOTICE/);

    // Pre-WH-712 stored DAILY=no without DAILY_SET is flipped to DAILY=yes with NOTICE explaining --no-daily
    const preWh712 = () => writeFileSync(join(f.etc, 'warehouse-usb-backup.conf'),
      `STATE=${f.state}\nCHECKOUT=${f.root}\nUSER=installer\nUID=${process.getuid()}\nGID=${process.getgid()}\nFRESH_BACKUP=yes\nDAILY=no\nENCRYPT=yes\nENCRYPT_SET=default\nKEEP=3\n`);
    preWh712();
    assert.match(f.run(['status']).stdout, /WARNING: the daily copy to a drive that stays plugged in is off/);
    const flipped = f.asRoot(['setup', '--state', f.state]);
    assert.equal(flipped.status, 0, flipped.stderr);
    assert.match(conf(), /^DAILY=yes$/m);
    assert.match(conf(), /^DAILY_SET=default$/m);
    assert.match(flipped.stdout, /NOTICE: the daily copy to the USB drive was off here[\s\S]*--no-daily/);
    // Notice appears only once
    assert.doesNotMatch(f.asRoot(['setup', '--state', f.state]).stdout, /NOTICE/);

    // Pre-WH-712 DAILY=no with explicit --no-daily stays off without flip notice
    preWh712();
    const keepOff = f.asRoot(['setup', '--state', f.state, '--no-daily']);
    assert.equal(keepOff.status, 0, keepOff.stderr);
    assert.match(conf(), /^DAILY=no$/m);
    assert.match(conf(), /^DAILY_SET=typed$/m);
    assert.doesNotMatch(keepOff.stdout, /NOTICE/);
  } finally { f.cleanup(); }
});

test('WH-712: usbBackupWarning uses 2 days when DAILY=yes, 7 days when DAILY=no, respects explicit override, and handles unusable age env', () => {
  assert.equal(DAILY_MAX_AGE_DAYS, 2);
  assert.equal(ATTACHED_MAX_AGE_DAYS, 7);
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-wh712-age-'));
  const origEnv = process.env.WAREHOUSE_USB_BACKUP_MAX_AGE_DAYS;
  try {
    const state = join(scratch, 'state'); mkdirSync(join(state, 'config'), { recursive: true });
    const etc = join(scratch, 'etc'); mkdirSync(etc);
    writeKey(join(state, 'config/backup.key'));
    writeEscrow(state);
    const now = Date.UTC(2026, 11, 22, 12, 0, 0);
    const setAgeDays = days => writeFileSync(join(state, 'config/usb-backup.last'),
      `result=ok\nfinished_utc=2026-12-20T00:00:00Z\nlast_success_epoch=${Math.floor((now - days * 86400000) / 1000)}\nmessage=ok\n`);
    const setDaily = daily => writeFileSync(join(etc, 'warehouse-usb-backup.conf'),
      `STATE=${state}\nENCRYPT=yes\nENCRYPT_SET=default\nDAILY=${daily}\nDAILY_SET=${daily === 'yes' ? 'default' : 'typed'}\n`);
    delete process.env.WAREHOUSE_USB_BACKUP_MAX_AGE_DAYS;

    // Daily ON: ok at 1d, warns at 2d and 7d
    setDaily('yes');
    setAgeDays(1); assert.equal(usbBackupWarning(state, { etc, now }), null, 'daily ON, 1d');
    setAgeDays(2); assert.match(usbBackupWarning(state, { etc, now }), /2 days old although the daily copy is on/, 'daily ON, 2d');
    setAgeDays(7); assert.match(usbBackupWarning(state, { etc, now }), /7 days old although the daily copy is on/, 'daily ON, 7d');

    // Daily OFF: ok at 1d and 2d, warns at 7d
    setDaily('no');
    setAgeDays(1); assert.equal(usbBackupWarning(state, { etc, now }), null, 'daily OFF, 1d');
    setAgeDays(2); assert.equal(usbBackupWarning(state, { etc, now }), null, 'daily OFF, 2d');
    setAgeDays(7); assert.match(usbBackupWarning(state, { etc, now }), /7 days old: attach the enrolled USB drive/, 'daily OFF, 7d');

    // Explicit WAREHOUSE_USB_BACKUP_MAX_AGE_DAYS wins in both cases
    process.env.WAREHOUSE_USB_BACKUP_MAX_AGE_DAYS = '5';
    setDaily('yes'); setAgeDays(4); assert.equal(usbBackupWarning(state, { etc, now }), null, 'override 5, daily ON, 4d');
    setDaily('yes'); setAgeDays(5); assert.match(usbBackupWarning(state, { etc, now }), /5 days old/, 'override 5, daily ON, 5d');
    setDaily('no'); setAgeDays(4); assert.equal(usbBackupWarning(state, { etc, now }), null, 'override 5, daily OFF, 4d');
    setDaily('no'); setAgeDays(5); assert.match(usbBackupWarning(state, { etc, now }), /5 days old/, 'override 5, daily OFF, 5d');

    // Unusable age env falls back to default (does not silence warning)
    for (const bad of ['abc', '-1', '   ', 'NaN']) {
      process.env.WAREHOUSE_USB_BACKUP_MAX_AGE_DAYS = bad;
      setDaily('yes'); setAgeDays(2);
      assert.match(usbBackupWarning(state, { etc, now }), /2 days old/, `bad env=${bad}`);
      setDaily('no'); setAgeDays(7);
      assert.match(usbBackupWarning(state, { etc, now }), /7 days old/, `bad env=${bad} off`);
    }
  } finally {
    if (origEnv === undefined) delete process.env.WAREHOUSE_USB_BACKUP_MAX_AGE_DAYS;
    else process.env.WAREHOUSE_USB_BACKUP_MAX_AGE_DAYS = origEnv;
    rmSync(scratch, { recursive: true, force: true });
  }
});

test('WH-712: watch-daily.sh records proved nightly backup in config/backup-nightly even when a later step fails', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-wh712-dailysh-'));
  try {
    const repo = join(scratch, 'repo');
    const state = join(scratch, 'state');
    mkdirSync(join(repo, 'scripts'), { recursive: true });
    mkdirSync(join(state, 'config'), { recursive: true });
    mkdirSync(join(state, 'backups'), { recursive: true });
    copyFileSync(join(process.cwd(), 'scripts/watch-daily.sh'), join(repo, 'scripts/watch-daily.sh'));
    copyFileSync(join(process.cwd(), 'scripts/operator-lock.sh'), join(repo, 'scripts/operator-lock.sh'));
    const name = 'warehouse-20261222T023000Z';
    const bdir = join(state, 'backups', name);
    mkdirSync(bdir, { recursive: true });
    writeFileSync(join(repo, 'scripts/backup.sh'), `#!/usr/bin/env bash\necho "Backup created at ${bdir}"\n`, { mode: 0o755 });
    writeFileSync(join(repo, 'scripts/verify-restore.sh'), '#!/usr/bin/env bash\nexit 0\n', { mode: 0o755 });
    // Later step (retention) fails
    writeFileSync(join(repo, 'scripts/retention.sh'), '#!/usr/bin/env bash\necho "retention boom" >&2\nexit 1\n', { mode: 0o755 });
    writeFileSync(join(repo, 'scripts/watch.mjs'), 'process.exit(0);\n');
    const resultFile = join(scratch, 'result.txt');
    const r = spawnSync('bash', [join(repo, 'scripts/watch-daily.sh'), resultFile], {
      env: { ...process.env, WAREHOUSE_STATE_DIR: state },
      encoding: 'utf8',
    });
    assert.equal(r.status, 0, r.stderr);
    const result = readFileSync(resultFile, 'utf8');
    assert.match(result, /^verify=ok$/m);
    assert.match(result, /^retention=failed$/m);
    assert.equal(readFileSync(join(state, 'config/backup-nightly'), 'utf8').trim(), name);

    // When verify fails, config/backup-nightly is NOT updated
    const name2 = 'warehouse-20261223T023000Z';
    const bdir2 = join(state, 'backups', name2);
    mkdirSync(bdir2, { recursive: true });
    writeFileSync(join(repo, 'scripts/backup.sh'), `#!/usr/bin/env bash\necho "Backup created at ${bdir2}"\n`, { mode: 0o755 });
    writeFileSync(join(repo, 'scripts/verify-restore.sh'), '#!/usr/bin/env bash\necho "verify failed" >&2\nexit 1\n', { mode: 0o755 });
    const r2 = spawnSync('bash', [join(repo, 'scripts/watch-daily.sh'), resultFile], {
      env: { ...process.env, WAREHOUSE_STATE_DIR: state },
      encoding: 'utf8',
    });
    assert.equal(r2.status, 0, r2.stderr);
    assert.match(readFileSync(resultFile, 'utf8'), /^verify=failed$/m);
    assert.equal(readFileSync(join(state, 'config/backup-nightly'), 'utf8').trim(), name, 'failed verify must not overwrite proved nightly');
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('WH-712: scan copies nightly backup once without running backup.sh, defers on held lock, tries failed copy once, and manual attach prevents second copy', () => {
  const f = fixture('warehouse-wh712-scan-');
  try {
    assert.equal(f.asRoot(['setup', '--state', f.state, '--enroll', 'sdb1']).status, 0);
    // Two backups created up front; watch-daily proved the first one
    const [night, newest] = f.backups(2);
    writeFileSync(join(f.state, 'config/backup-nightly'), `${night}\n`);

    // 1. Scan offers `night` without writing a mark file or usb-backup.daily, and starts @daily_sdb1
    const scan1 = f.asRoot(['scan']);
    assert.equal(scan1.status, 0, scan1.stderr);
    assert.match(scan1.stdout, new RegExp(`Started the daily copy of ${night} to drive ${UUID}`));
    assert.equal(existsSync(join(f.runDir, 'daily.sdb1')), false, 'no daily mark file is written');
    assert.equal(existsSync(join(f.state, 'config/usb-backup.daily')), false, 'scan alone must not note usb-backup.daily');
    assert.match(f.calls(), /^systemctl start --no-block warehouse-usb-backup@daily_sdb1\.service$/m);

    // 2. Running @daily_sdb1 copies `night` WITHOUT calling backup.sh and notes usb-backup.daily under the lock
    const backupLog = join(f.scratch, 'backup-called.log');
    writeFileSync(join(f.root, 'scripts/backup.sh'), `#!/usr/bin/env bash\necho called >> "${backupLog}"\nexit 1\n`, { mode: 0o755 });
    const runRes = f.run(['run', '--device', 'daily_sdb1'], { ...f.verifyEnv(), WAREHOUSE_USB_BACKUP_FRESH: 'yes' });
    assert.equal(runRes.status, 0, runRes.stderr + runRes.stdout);
    assert.match(runRes.stdout, new RegExp(`Daily copy of the nightly backup ${night}: no fresh backup is taken`));
    assert.equal(existsSync(backupLog), false, 'daily copy must never invoke backup.sh');
    assert.equal(readFileSync(join(f.state, 'config/usb-backup.daily'), 'utf8').trim(), `${UUID} ${night}`);
    assert.deepEqual(f.archives(), [`${night}.tar.enc`]);

    // 3. Second scan for the same night does NOT start a second copy (even if copy had failed: offered once per night)
    writeFileSync(join(f.scratch, 'tools.log'), '');
    const scan2 = f.asRoot(['scan']);
    assert.equal(scan2.status, 0, scan2.stderr);
    assert.doesNotMatch(f.calls(), /^systemctl start/m);

    // 4. New night with operator lock held: due/scan defers without marking offered
    const night2 = 'warehouse-20990101T023000Z';
    const bdir2 = join(f.state, 'backups', night2);
    mkdirSync(bdir2, { recursive: true });
    writeFileSync(join(f.state, 'config/backup-nightly'), `${night2}\n`);
    const lockFile = join(f.state, 'config/operator.lock');
    writeFileSync(lockFile, '');
    const lockHolder = spawn('flock', ['-x', lockFile, 'sleep', '30'], { stdio: 'ignore', detached: true });
    try {
      let locked = false;
      for (let i = 0; i < 40; i++) {
        const probe = spawnSync('flock', ['-n', lockFile, 'true']);
        if (probe.status !== 0) { locked = true; break; }
        pause(50);
      }
      assert.equal(locked, true, 'lock holder acquired flock');
      const scanLocked = f.asRoot(['scan']);
      assert.equal(scanLocked.status, 0, scanLocked.stderr);
      assert.doesNotMatch(f.calls(), /^systemctl start/m);
      assert.doesNotMatch(readFileSync(join(f.state, 'config/usb-backup.daily'), 'utf8'), new RegExp(night2), 'deferred night must not be marked offered');
    } finally {
      try { process.kill(-lockHolder.pid, 'SIGKILL'); } catch { /* already gone */ }
      for (let i = 0; i < 40; i++) {
        if (spawnSync('flock', ['-n', lockFile, 'true']).status === 0) break;
        pause(25);
      }
    }

    // 5. Manual attach (sdb1) copies `newest` and records it in usb-backup.daily so scan does not copy it again
    writeFileSync(join(f.state, 'config/backup-nightly'), `${newest}\n`);
    const manual = f.run(['run', '--device', 'sdb1'], { ...f.verifyEnv(), WAREHOUSE_USB_BACKUP_FRESH: 'no' });
    assert.equal(manual.status, 0, manual.stderr + manual.stdout);
    assert.equal(readFileSync(join(f.state, 'config/usb-backup.daily'), 'utf8').trim(), `${UUID} ${newest}`);
    writeFileSync(join(f.scratch, 'tools.log'), '');
    const scanAfterManual = f.asRoot(['scan']);
    assert.equal(scanAfterManual.status, 0, scanAfterManual.stderr);
    assert.doesNotMatch(f.calls(), /^systemctl start/m, 'manual attach prevents a second copy of the same night');
  } finally { f.cleanup(); }
});

test('WH-712: watch.mjs keeps PASS_SAFE_CHECKS running during a USB copy with held=false, detects stuck at 6 h, and ignores dead/foreign markers', async () => {
  const bootId = '11111111-2222-3333-4444-555555555555';
  const otherBoot = '99999999-8888-7777-6666-555555555555';
  const now = Date.parse('2026-12-22T05:00:00Z');
  const makeWatchWorld = ({ startedIso, ownerBoot = bootId, pidAlive = true, cmdline = 'bash\0/opt/warehouse/scripts/backup-usb.sh\0', busySince = null } = {}) => {
    const dir = mkdtempSync(join(tmpdir(), 'warehouse-wh712-watch-'));
    const state = join(dir, 'state');
    const proc = join(dir, 'proc');
    mkdirSync(join(state, 'config'), { recursive: true });
    mkdirSync(join(state, 'public'), { recursive: true });
    mkdirSync(join(proc, 'sys/kernel/random'), { recursive: true });
    writeFileSync(join(proc, 'sys/kernel/random/boot_id'), `${bootId}\n`);
    writeFileSync(join(state, 'public/instance.json'), JSON.stringify({ capabilities: { sensors: true } }));
    writeFileSync(join(state, 'config/watch-state.json'), JSON.stringify({ ...W.freshState(now), lastHeartbeat: now, busySince }));
    const lockFile = join(state, 'config/operator.lock');
    writeFileSync(lockFile, '');
    const ino = statSync(lockFile).ino;
    writeFileSync(join(proc, 'locks'), `1: FLOCK ADVISORY WRITE 5151 fd:01:${ino} 0 EOF\n`);
    writeFileSync(join(state, 'config/usb-backup.running'), `backup 5151 ${startedIso} ${ownerBoot}\n`);
    if (pidAlive) {
      mkdirSync(join(proc, '5151'), { recursive: true });
      writeFileSync(join(proc, '5151/cmdline'), cmdline);
    }
    const deps = {
      state, root: dir, proc, env: {}, now: () => now,
      readText: path => { try { return readFileSync(path, 'utf8'); } catch { return null; } },
      run: () => ({ status: 0, stdout: '[]', stderr: '' }),
    };
    return { deps, ctx: W.makeContext(deps, W.freshState(now)), clean: () => rmSync(dir, { recursive: true, force: true }) };
  };

  assert.equal(W.LIMITS.usbCopyMs, 6 * 3600000);

  // Dead PID and foreign boot_id and wrong script are ignored
  const dead = makeWatchWorld({ startedIso: '2026-12-22T04:00:00Z', pidAlive: false });
  try { assert.equal(W.runningUsbCopy(dead.ctx), null); } finally { dead.clean(); }
  const foreign = makeWatchWorld({ startedIso: '2026-12-22T04:00:00Z', ownerBoot: otherBoot });
  try { assert.equal(W.runningUsbCopy(foreign.ctx), null); } finally { foreign.clean(); }
  const otherCmd = makeWatchWorld({ startedIso: '2026-12-22T04:00:00Z', cmdline: 'sleep\x00300\x00' });
  try { assert.equal(W.runningUsbCopy(otherCmd.ctx), null); } finally { otherCmd.clean(); }

  // Live USB copy (1h old): PASS_SAFE_CHECKS run, others do not, readingsFeed.held is false, plannedStop is null (WH-778)
  const live = makeWatchWorld({ startedIso: '2026-12-22T04:00:00Z' });
  try {
    assert.equal(W.plannedStop(live.ctx), null, 'USB copy is not a planned stop');
    const ran = [];
    let feedHeld = null;
    await W.runOnce(live.deps, {
      checks: [
        ['sensor_alerts', ctx => { ran.push('sensor_alerts'); feedHeld = W.readingsFeed(ctx).held; return []; }],
        ['sensors_stale', () => { ran.push('sensors_stale'); return []; }],
        ['database', () => { ran.push('database'); return []; }],
        ['cpu', () => { ran.push('cpu'); return []; }],
        ['http_health', () => { ran.push('http_health'); return []; }],
      ],
      heal: false,
    });
    assert.deepEqual(ran, ['sensor_alerts', 'sensors_stale', 'database', 'cpu']);
    assert.equal(feedHeld, false, 'USB copy stops no service so readingsFeed.held must be false');
  } finally { live.clean(); }

  // Stuck USB copy (6h old): treated as stuck operator lock even on the first look (busySince null, WH-778)
  const stuck = makeWatchWorld({ startedIso: '2026-12-21T23:00:00Z', busySince: null });
  try {
    const ran = [];
    await W.runOnce(stuck.deps, {
      checks: [
        ['http_health', () => { ran.push('http_health'); return []; }],
      ],
      heal: false,
    });
    assert.deepEqual(ran, ['http_health'], 'USB copy >= 6h is stuck on first look and runs full checks');
  } finally { stuck.clean(); }
});

test('WH-712r1: start failure retries next check, run sdb1 is never daily, mount/unmount respect owner, two drives start, lock lost and unwritable note leave no copy', () => {
  const f = fixture('warehouse-wh712r1-');
  const shimDir = join(f.scratch, 'r1shims');
  mkdirSync(shimDir, { recursive: true });
  writeFileSync(join(shimDir, 'systemctl'), String.raw`#!/bin/sh
echo "systemctl $*" >> "$FAKE_LOG"
if [ "$1" = "show" ] && [ "$2" = "-p" ] && [ "$3" = "ActiveState" ] && [ "$4" = "--value" ]; then
  cat "$FAKE_DIR/active.$5" 2>/dev/null || echo inactive
  exit 0
fi
if [ "$1" = "start" ] && [ "$FAKE_FAIL_START" = "1" ]; then
  exit 1
fi
exit 0
`, { mode: 0o755 });
  const r1Env = (extra = {}) => ({ PATH: `${shimDir}:${f.scratch}/shims:${f.scratch}/dockerbin:${process.env.PATH}`, ...extra });
  try {
    assert.equal(f.asRoot(['setup', '--state', f.state, '--enroll', 'sdb1']).status, 0);
    const [night] = f.backups(1);
    writeFileSync(join(f.state, 'config/backup-nightly'), `${night}\n`);

    // 1. Start fails -> scan exits 1 and writes no note; next check starts it
    const failScan = f.asRoot(['scan'], r1Env({ FAKE_FAIL_START: '1' }));
    assert.equal(failScan.status, 1);
    assert.match(failScan.stderr, /the next check tries again/);
    assert.equal(existsSync(join(f.state, 'config/usb-backup.daily')), false);
    const retryScan = f.asRoot(['scan'], r1Env());
    assert.equal(retryScan.status, 0, retryScan.stderr);
    assert.match(f.calls(), /^systemctl start --no-block warehouse-usb-backup@daily_sdb1\.service$/m);

    // 2. Two attached enrolled drives both start in one check (even when the first fails)
    const uuid2 = '9B22-44CC';
    writeFileSync(join(f.etc, 'warehouse-usb-backup.drives'), `${UUID} ${PART}\n${uuid2} deadbeef-02\n`);
    f.put('uuids', `sda2 210f776f\nsdb1 ${UUID}\nsdc1 ${uuid2}\n`);
    writeFileSync(join(f.scratch, 'tools.log'), '');
    const twoScan = f.asRoot(['scan'], r1Env());
    assert.equal(twoScan.status, 0, twoScan.stderr);
    assert.match(f.calls(), /^systemctl start --no-block warehouse-usb-backup@daily_sdb1\.service$/m);
    assert.match(f.calls(), /^systemctl start --no-block warehouse-usb-backup@daily_sdc1\.service$/m);

    // 3. mount daily_sdb1 gives way while @sdb1 is activating, and unmount daily_sdb1 leaves a drive owned by attach
    f.put('active.warehouse-usb-backup@sdb1.service', 'activating\n');
    const yieldMount = f.asRoot(['mount', 'daily_sdb1'], r1Env());
    assert.equal(yieldMount.status, 1);
    assert.match(yieldMount.stderr, /daily copy waits for the next check/);
    mkdirSync(f.runDir, { recursive: true });
    writeFileSync(join(f.runDir, 'owner.sdb1'), 'attach\n');
    writeFileSync(join(f.scratch, 'tools.log'), '');
    const leaveUnmount = f.asRoot(['unmount', 'daily_sdb1'], r1Env());
    assert.equal(leaveUnmount.status, 0, leaveUnmount.stderr);
    assert.doesNotMatch(f.calls(), /^umount /m);
    assert.equal(readFileSync(join(f.runDir, 'owner.sdb1'), 'utf8').trim(), 'attach');

    // 4. run --device sdb1 is never a daily copy even if a stale daily.sdb1 mark exists
    writeFileSync(join(f.runDir, 'daily.sdb1'), `${night}\n`);
    const attachRun = f.run(['run', '--device', 'sdb1'], { ...f.verifyEnv(), WAREHOUSE_USB_BACKUP_FRESH: 'no' });
    assert.equal(attachRun.status, 0, attachRun.stderr + attachRun.stdout);
    assert.doesNotMatch(attachRun.stdout, /Daily copy of the nightly backup/);

    // 5. Daily copy when operator lock is held: exits 0, records no failure, writes no note
    const night2 = 'warehouse-20990202T023000Z';
    f.localBackup(night2);
    writeFileSync(join(f.state, 'config/backup-nightly'), `${night2}\n`);
    rmSync(join(f.state, 'config/usb-backup.last'), { force: true });
    const lockFile = join(f.state, 'config/operator.lock');
    writeFileSync(lockFile, '');
    const lockHolder = spawn('flock', ['-x', lockFile, 'sleep', '30'], { stdio: 'ignore', detached: true });
    try {
      let locked = false;
      for (let i = 0; i < 40; i++) {
        if (spawnSync('flock', ['-n', lockFile, 'true']).status !== 0) { locked = true; break; }
        pause(50);
      }
      assert.equal(locked, true);
      const deferred = f.run(['run', '--device', 'daily_sdb1'], { ...f.verifyEnv(), WAREHOUSE_USB_BACKUP_FRESH: 'no', WAREHOUSE_USB_BACKUP_LOCK_WAIT: '0' });
      assert.equal(deferred.status, 0, deferred.stderr + deferred.stdout);
      assert.match(deferred.stdout, /daily copy waits for the next check/);
      assert.equal(existsSync(join(f.state, 'config/usb-backup.last')), false, 'lock lost must record no failure');
      assert.doesNotMatch(readFileSync(join(f.state, 'config/usb-backup.daily'), 'utf8'), new RegExp(night2));
    } finally {
      try { process.kill(-lockHolder.pid, 'SIGKILL'); } catch { /* already gone */ }
      for (let i = 0; i < 40; i++) {
        if (spawnSync('flock', ['-n', lockFile, 'true']).status === 0) break;
        pause(25);
      }
    }

    // 6. Unwritable usb-backup.daily directory entry: no copy is made
    writeFileSync(join(f.state, 'config/usb-backup.daily'), `${UUID} ${night}\n`);
    chmodSync(join(f.state, 'config'), 0o555);
    try {
      const noNote = f.run(['run', '--device', 'daily_sdb1'], { ...f.verifyEnv(), WAREHOUSE_USB_BACKUP_FRESH: 'no' });
      assert.notEqual(noNote.status, 0);
      assert.match(noNote.stderr, /Could not write .*usb-backup\.daily/);
      assert.equal(f.archives().includes(`${night2}.tar.enc`), false);
    } finally { chmodSync(join(f.state, 'config'), 0o700); }
  } finally { f.cleanup(); }
});

test('WH-712: STANDARD_INSTALL.md and OPERATOR_INSTALL.md document drive stays plugged in, daily copy behavior, and --no-daily', () => {
  const std = readFileSync(new URL('../docs/STANDARD_INSTALL.md', import.meta.url), 'utf8');
  assert.match(std, /drive stays plugged in/);
  assert.match(std, /No second backup is made/);
  assert.match(std, /--no-daily/);
  assert.match(std, /2 days old/);

  const op = readFileSync(new URL('../docs/OPERATOR_INSTALL.md', import.meta.url), 'utf8');
  assert.match(op, /leave it plugged in/);
  assert.match(op, /makes no backup of its own/);
  assert.match(op, /--no-daily/);
  assert.match(op, /2 days old; with the daily copy off, 7 days/);
});
