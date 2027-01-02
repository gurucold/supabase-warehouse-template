import { accessSync, constants, existsSync, lstatSync, statSync, statfsSync, realpathSync, readFileSync } from 'node:fs';
import { availableParallelism, userInfo } from 'node:os';
import { join, resolve, sep } from 'node:path';
import { createConnection } from 'node:net';
import { spawnSync } from 'node:child_process';
import { createHash, createHmac, timingSafeEqual } from 'node:crypto';
import { backupToolProblems, centralKeyFault, collationProblem, localClockProblem, gatewayPortText, letterheadProblem, probe, projectPublishesPort, readEnv, root, supportedNode, waitForDocker } from './doctor-common.mjs';
import { numberingLine, numberingProblems } from './numbering.mjs';
import { legalProblems } from './legal.mjs';
import { canonicalOrigin } from './configure.mjs';
import { DEFAULT_INGRESS, INGRESS_MODES, proxyAddressValue, proxyHeaderValue } from './ingress.mjs';
import { validateDbValues } from './db-roles.mjs';
import { isFixtureAddress, isProviderPlaceholder } from './provider-placeholder.mjs';
import { isMain } from './is-main.mjs';
import { driveSpace, isWslHost, statfsWithTimeout, vhdxDrive, wslDriveVerdict } from './wsl-host.mjs';
import { usbBackupWarning, offsiteStatus } from './usb-backup-status.mjs';
import { interruptedUpgradeWarning } from './upgrade-record.mjs';
import { storedHeartbeatUrl, storedSensorWebhook, storedWebhook } from './alert-webhook.mjs';
import { HEARTBEAT_DECLINED_NAME, HEARTBEAT_DECLINED_SENTENCE, declinedMarker } from './declined-marker.mjs';
import { releaseLine } from './release-check.mjs';
import { defaultDeps, legacyDailyAdvice, loadState, maintenanceMarked, runHealth, statePath, stoppedByOperator } from './watch.mjs';
import { ADAPTERS, TARGET_IDS } from './notify.mjs';
import { sensorReport } from './sensors-check.mjs';
import { hostLeftOffReason, lanChecks } from './lan.mjs';
import { LAN_DEFAULT_FAILED_FILE, lanAddressLine, lanChoice, lanDefaultFailure, lanSettings } from './lan-common.mjs';

export const CHECKER_MAX_AGE_MS = 15 * 60 * 1000;
// The unit is named from the facility's Compose project (WAREHOUSE_PROJECT_NAME in config/compose.env), not from the
// state directory's name: two installs on one host may both end in /state. Without a readable project it is a hash of
// the state path. scripts/watch-timer.sh (unit_base) builds the same name.
export function timerBase(state) {
  let project = '';
  try { project = readEnv(join(state, 'config/compose.env')).WAREHOUSE_PROJECT_NAME ?? ''; } catch { /* no readable configuration */ }
  if (/^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/.test(project)) return `${project}-watch`;
  return `warehouse-h${createHash('sha256').update(state).digest('hex').slice(0, 12)}-watch`;
}
export const timerUnit = state => `${timerBase(state)}.timer`;
// The daily backup has its own timer next to the checker's (scripts/watch-timer.sh, unit_sibling).
export const dailyTimerUnit = state => `${timerBase(state).replace(/-watch$/, '-daily')}.timer`;
const unitDir = () => process.env.WAREHOUSE_WATCH_UNIT_DIR || '/etc/systemd/system';
export const stoppedWarning = `The stack was stopped by the operator (config/stopped-by-operator, written by stop.sh): the boot unit and self-healing leave it down, also after a reboot. Run start.sh to bring it back.`;
export const NO_SENSOR_WEBHOOK_WARNING = 'Sensors are on and Slack alerts are on, but no separate sensor webhook is set: sensor alerts go to the facility channel. Set one with setup.sh --sensor-webhook-file ... (docs/MONITORING.md).';
export const SAME_SENSOR_WEBHOOK_WARNING = 'The sensor webhook is the same URL as the facility webhook: it must be a separate Slack webhook, or sensor alerts are not separated. Create a second incoming webhook and set it with setup.sh --sensor-webhook-file ... (docs/MONITORING.md).';
export const NO_WEBHOOK_WARNING = 'No Slack webhook: alerts are recorded on this host but not delivered, so nobody is told when a backup fails or the database stops. That is acceptable only for a test install. For a real facility, rerun setup.sh --operator with your usual inputs, leaving out --alert-webhook-file off (it then asks for the URL on a terminal), or pass --alert-webhook-file <a private file holding the URL> (docs/MONITORING.md, "Alert delivery").';

export const INVALID_SENSOR_WEBHOOK_WARNING = 'Sensors are on and Slack alerts are on, but the sensor webhook file (config/sensor-webhook-url) is not a valid Slack webhook: sensor alerts go to the facility channel. Set a valid one with setup.sh --sensor-webhook-file ... (docs/MONITORING.md).';
const SENSOR_POST_FAILURE_WINDOW_MS = 24 * 60 * 60 * 1000;
export const NO_HEARTBEAT_WARNING = 'No external heartbeat: if this host or the monitoring checker stops, nobody outside this host is told, because the checker cannot report its own death. Give setup.sh --operator (with your usual inputs) --heartbeat-url-file <a private file holding the ping URL of a dead-man switch such as healthchecks.io> (docs/MONITORING.md, "External heartbeat"), or record the decision with: printf \'%s\\n\' \'We have decided not to use an external heartbeat.\' > config/heartbeat-declined && chmod 600 config/heartbeat-declined';

const sensorWebhookFileExists = state => Boolean(lstatSync(join(state, 'config/sensor-webhook-url'), { throwIfNoEntry: false })?.isFile());
// The checker's record of its latest failed delivery to the sensor channel ({ at, message }), or null. Read through the
// checker's own loader, so a state file from before the delivery layer (lastSensorPostError) is understood too.
function sensorPostFailure(state) {
  try {
    const failed = loadState(state, 0, undefined, () => {}).delivery[TARGET_IDS.sensors]?.lastError;
    return failed && Number.isFinite(failed.at) && typeof failed.message === 'string' ? failed : null;
  } catch { return null; }
}

// The sensors capability in the state's manifest (false when it cannot be read).
function sensorsOn(state) {
  try { return JSON.parse(readFileSync(join(state, 'public/instance.json'), 'utf8'))?.capabilities?.sensors === true; } catch { return false; }
}

// Warnings about the checker: its timer is not active, it has not run in the last 15 minutes (the mtime of its
// state file; the daily backup is a separate unit, so a backup in progress does not explain a silent checker), the daily
// backup timer is not active (or the checker unit is the old one that still makes the backup inside its own run), no Slack
// webhook is stored, the operator stopped the stack (stop.sh) and has not started it again. `timerActive(unit)` and `now` are
// injectable for tests.
// The owner of <state>/config (the state owner), as names where the system can resolve them, else the numeric ids.
// Falls back to the current user when the folder cannot be read. The lookups give up after 5 seconds each (a slow directory service must not
// hang doctor); checkerWarnings asks only when a log path is not writable.
export function stateOwner(state) {
  let uid, gid;
  try { ({ uid, gid } = statSync(join(state, 'config'))); } catch { const me = userInfo(); uid = me.uid; gid = me.gid; }
  const name = (cmd, args) => { const r = spawnSync(cmd, args, { encoding: 'utf8', timeout: 5000 }); return r.status === 0 && r.stdout.trim() ? r.stdout.trim() : null; };
  return {
    user: name('id', ['-un', String(uid)]) ?? String(uid),
    group: name('getent', ['group', String(gid)])?.split(':')[0] ?? String(gid),
  };
}

export function checkerWarnings(state, {
  now = Date.now(),
  timerActive = unit => spawnSync('systemctl', ['is-active', '--quiet', unit], { timeout: 10000 }).status === 0,
  serviceText = unit => { try { return readFileSync(join(unitDir(), unit.replace(/\.timer$/, '.service')), 'utf8'); } catch { return null; } },
  // setup.sh prints the same advice, with the exact command, at its end (alert-webhook.mjs sensor-notice), so its doctor run leaves it out.
  skipSensorWebhookAdvice = false,
  // A local-only facility (WH-146) has no internet: no Slack webhook and no outside heartbeat are advised; its alerts show in the app.
  localOnly = false,
  // WH-700: while the LAN fallback is on, the checker is also what moves it to the host's new address (scripts/lan.sh follow).
  lanOn = false,
  canWrite = path => { try { accessSync(path, constants.W_OK); return true; } catch (error) { return error?.code === 'ENOENT'; } },
} = {}) {
  const out = [];
  const unit = timerUnit(state);
  const checkerActive = timerActive(unit);
  // A checker unit from before the daily timer sets WAREHOUSE_WATCH_DAILY_AT: its run still makes the backup.
  const legacy = checkerActive && /^Environment=WAREHOUSE_WATCH_DAILY_AT=/m.test(serviceText(unit) ?? '');
  if (stoppedByOperator(state)) out.push(stoppedWarning);
  if (!checkerActive) {
    out.push(`The monitoring checker is not running: ${unit} is not installed or not active, so no check, alert, daily backup or retention runs for this facility. Install it with: sudo bash scripts/watch-timer.sh install --state ${state} (docs/MONITORING.md).`);
    if (lanOn) out.push('Without the monitoring checker the LAN fallback does not follow a changed address of this host: when the router gives it another one, run bash scripts/lan.sh on auto by hand (docs/MONITORING.md, "LAN fallback").');
  } else if (serviceText(unit) !== null && !serviceText(unit).split('\n').includes(`Environment=WAREHOUSE_STATE_DIR=${state}`)) {
    out.push(`${unit} is active but its service does not name this state (${state}), so this facility is not being checked. Install it for this state with: sudo bash scripts/watch-timer.sh install --state ${state} (docs/MONITORING.md).`);
  } else {
    const modified = lstatSync(statePath(state), { throwIfNoEntry: false })?.mtimeMs;
    if (modified === undefined) out.push(`${unit} is active but the monitoring checker has never run (no ${statePath(state)}): check journalctl -u ${unit.replace(/\.timer$/, '.service')}.`);
    else if (now - modified > CHECKER_MAX_AGE_MS) out.push(`The monitoring checker last ran ${Math.round((now - modified) / 60000)} minutes ago (it should run every 5): check journalctl -u ${unit.replace(/\.timer$/, '.service')} and node scripts/watch.mjs status.`);
  }
  // The checker no longer makes the backup itself: without the daily timer (and with no old unit that still makes it) none is made.
  // (When the checker's timer is missing, the install command it names brings the daily one too.)
  if (legacy) {
    out.push(`The daily backup still runs from the old monitoring checker unit ${unit.replace(/\.timer$/, '.service')}, inside its 5-minute run: backups continue, but a long backup holds the checks off and the services do not start at boot. ${legacyDailyAdvice(root, state)} (docs/MONITORING.md).`);
  } else if (checkerActive && !timerActive(dailyTimerUnit(state))) {
    out.push(`The daily backup timer ${dailyTimerUnit(state)} is not installed or not active, so no backup, verification or retention runs for this facility. Install it with: sudo bash scripts/watch-timer.sh install --state ${state} (docs/MONITORING.md).`);
  }
  const facilityWebhook = storedWebhook(state);
  if (localOnly) { /* no outside alert channel in this mode */ }
  else if (!facilityWebhook) out.push(NO_WEBHOOK_WARNING);
  else if (sensorsOn(state)) {
    const sensorWebhook = storedSensorWebhook(state);
    if (!sensorWebhook) {
      if (sensorWebhookFileExists(state)) out.push(INVALID_SENSOR_WEBHOOK_WARNING);
      else if (!skipSensorWebhookAdvice) out.push(NO_SENSOR_WEBHOOK_WARNING);
    }
    else {
      if (sensorWebhook === facilityWebhook) out.push(SAME_SENSOR_WEBHOOK_WARNING);
      // The checker clears the sensor target's lastError on its next successful delivery to it, so a recent one means the latest post failed.
      const failed = sensorPostFailure(state);
      if (failed && now - failed.at < SENSOR_POST_FAILURE_WINDOW_MS) out.push(`The last post to the sensor ${ADAPTERS.slack.label} webhook failed ${Math.max(0, Math.round((now - failed.at) / 60000))} minutes ago (${failed.message}): sensor alerts may not be reaching the channel. Test it with node scripts/watch.mjs test-message sensors (docs/MONITORING.md).`);
    }
  }
  // The checker's own death is reported by nobody inside the host: an external dead-man switch does, unless the facility decided against it.
  if (!localOnly && !storedHeartbeatUrl(state) && !declinedMarker(state, HEARTBEAT_DECLINED_NAME, HEARTBEAT_DECLINED_SENTENCE)) out.push(NO_HEARTBEAT_WARNING);
  // The alert record (logs/alerts.jsonl) is written by the checker and the daily pass as the operator user; a root-owned copy
  // (made by a sudo run of watch.mjs) would make every write fail quietly.
  let owner;
  for (const path of [join(state, 'logs'), join(state, 'logs/alerts.jsonl')]) {
    if (!canWrite(path)) {
      owner ??= stateOwner(state);
      out.push(`${path} is not writable by this user (probably created by a run with sudo): the alert record cannot be written. Fix it with: sudo chown -R ${owner.user}:${owner.group} ${join(state, 'logs')}`);
    }
  }
  return out;
}

// Free space on the state's filesystem. A new installation (--host-preflight) needs 10 GiB. A start after a power cut does
// not: refusing it on a disk that has filled up past that point only keeps the facility down, so below 10 GiB every
// other mode prints a warning and refuses only below 2 GiB (PostgreSQL stops on a full disk).
export const MIN_FREE_NEW_BYTES = 10 * 1024 ** 3;
export const MIN_FREE_RUNNING_BYTES = 2 * 1024 ** 3;
export function freeSpaceVerdict(freeBytes, { newInstall = false } = {}) {
  const gib = (freeBytes / 1024 ** 3).toFixed(1);
  if (freeBytes < (newInstall ? MIN_FREE_NEW_BYTES : MIN_FREE_RUNNING_BYTES)) {
    return { error: `At least ${newInstall ? 10 : 2} GiB free space is required for database and storage (${gib} GiB is free).` };
  }
  if (!newInstall && freeBytes < MIN_FREE_NEW_BYTES) {
    return { warning: `Only ${gib} GiB is free on the state's disk (less than 10 GiB): the next backup, image build or upgrade may not fit. Free space or add disk soon (docs/TROUBLESHOOTING.md, "Disk full").` };
  }
  return {};
}

// The Windows drive that holds the WSL virtual disk: an error for a new installation below 20 GiB, a warning for a running one; a drive
// that cannot be read, or is not a Windows mount, is a warning (the distro may be on another drive: VHDX_DRIVE in config/compose.env).
// Nothing when the host is not WSL. WAREHOUSE_OSRELEASE_FILE names the kernel-release file, as for scripts/backup.sh.
export function wslDriveCheck({ hostPreflight = false, readText = path => readFileSync(path, 'utf8'), statfs = statfsWithTimeout, env = process.env, composeEnv = {} } = {}) {
  if (!isWslHost(env, readText)) return {};
  const drive = vhdxDrive(env, composeEnv);
  let space;
  try { space = driveSpace(drive, { readText, statfs }); } catch (e) {
    return { warning: `could not read the free space of ${drive}, the Windows drive that holds the WSL virtual disk (${String(e.message ?? e).slice(0, 200)}); if the distro is on another drive, set VHDX_DRIVE=<its mount point> in config/compose.env.` };
  }
  return wslDriveVerdict(space.free, { newInstall: hostPreflight, drive });
}

// The host minimum (docs/OPERATOR_INSTALL.md, "Host prerequisites"): 4 vCPU, 8 GiB RAM, 60 GB disk. Below it a host still runs, so
// --host-preflight only warns; the thresholds leave room for what the kernel and the disk format take (an 8 GiB machine reports about
// 7.7 GiB, a 60 GB disk about 56 GiB). WAREHOUSE_MEMINFO_FILE names the meminfo file, so tests need not depend on the host.
export const MIN_CPUS = 4;
export const MIN_MEMORY_BYTES = 7.5 * 1024 ** 3;
export const MIN_DISK_TOTAL_BYTES = 55 * 1024 ** 3;
export function hostMinimumWarnings({ cpus, memoryBytes, diskBytes }) {
  const gib = bytes => (bytes / 1024 ** 3).toFixed(1);
  const out = [];
  if (Number.isFinite(cpus) && cpus < MIN_CPUS) out.push(`this host has ${cpus} vCPU; the supported minimum is ${MIN_CPUS} (docs/OPERATOR_INSTALL.md, "Host prerequisites"). The services run, but a database query, a PDF and a backup then compete for the processor.`);
  if (Number.isFinite(memoryBytes) && memoryBytes < MIN_MEMORY_BYTES) out.push(`this host has ${gib(memoryBytes)} GiB of memory; the supported minimum is 8 GiB (docs/OPERATOR_INSTALL.md, "Host prerequisites"). Containers can be killed for lack of memory.`);
  if (Number.isFinite(diskBytes) && diskBytes < MIN_DISK_TOTAL_BYTES) out.push(`the state's filesystem is ${gib(diskBytes)} GiB in total; the supported minimum is 60 GB (docs/OPERATOR_INSTALL.md, "Host prerequisites").`);
  return out;
}

// MemTotal of a /proc/meminfo text, in bytes; NaN when it is missing.
export function memTotalBytes(text) {
  const m = /^MemTotal:\s+(\d+)\s+kB$/m.exec(String(text ?? ''));
  return m ? Number(m[1]) * 1024 : NaN;
}

// Full-disk encryption (docs/OPERATOR_INSTALL.md, "Host prerequisites"): the facility's data, its backup key and its signing keys sit
// on this disk, and a stolen or discarded host exposes them. The root filesystem is encrypted when a `crypt` (dm-crypt/LUKS) device is
// in the chain beneath it. Silent when either command fails or the root is not a block device: the check must never be a false alarm.
// Not run under WSL (the disk is a file on a Windows drive: BitLocker there, checked by hand). `run(command, args)` returns
// { status, stdout }; tests inject it.
export const NO_ENCRYPTION_WARNING = 'the root filesystem of this host is not on an encrypted disk (no dm-crypt/LUKS device under it). Anyone who takes or discards the disk can read the database, the photos, the signing keys and the backup key. Full-disk encryption is recommended for a real facility (docs/OPERATOR_INSTALL.md, "Host prerequisites"); it can only be added at install time or by reinstalling the host.';
const defaultRun = (command, args) => spawnSync(command, args, { encoding: 'utf8', timeout: 10000 });
export function diskEncryptionWarning({ run = defaultRun } = {}) {
  let source;
  try {
    const found = run('findmnt', ['-no', 'SOURCE', '/']);
    if (found.status !== 0) return null;
    source = String(found.stdout ?? '').trim().split('\n')[0].replace(/\[.*\]$/, '');
  } catch { return null; }
  if (!source.startsWith('/dev/')) return null;
  let types;
  try {
    const chain = run('lsblk', ['-s', '-n', '-o', 'TYPE', source]);
    if (chain.status !== 0) return null;
    types = String(chain.stdout ?? '').split('\n').map(line => line.trim()).filter(Boolean);
  } catch { return null; }
  if (!types.length) return null;
  return types.includes('crypt') ? null : NO_ENCRYPTION_WARNING;
}

export const listening = port => new Promise(resolve => {
  const socket = createConnection({ host: '127.0.0.1', port });
  const done = value => { socket.destroy(); resolve(value); };
  socket.setTimeout(1000, () => done(false));
  socket.once('connect', () => done(true));
  socket.once('error', () => done(false));
});

// projectPublishesPort (whether this installation's own containers publish a port) is in doctor-common.mjs, where scripts/lan.mjs
// uses it too; it is exported from here as well.
export { projectPublishesPort };

export function validateOperatorEnv(env, stateDir) {
  const state = resolve(stateDir);
  if (env.AUTH_MODE !== 'operator' || env.APP_ENV !== 'production' || env.SMS_PRODUCTION_MODE !== 'true') throw new Error('Operator configuration must use production mode and MSG91.');
  // An installation made before WH-148 that signs in through the association alone has no SMS provider: all five lines empty.
  // That is still accepted (the full doctor warns, centralNoProviderWarning) only with CENTRAL_ISSUER set (without it nobody could
  // sign in) and without the facility's own SMS code (CENTRAL_LOCAL_CODE=on, or CENTRAL_ADMIN_TRUST=no for administrators, needs a
  // provider to send it). Setup no longer makes such an installation. Any other set must be a complete production MSG91 provider.
  const providerKeys = ['SMS_PROVIDER', 'MSG91_AUTH_KEY', 'MSG91_TEMPLATE_ID', 'MSG91_PE_ID', 'MSG91_SENDER_ID'];
  const noProvider = providerKeys.every(key => !(env[key] || '').trim());
  // WH-146: the way requests reach the installation. A local-only installation has no SMS provider and no central sign-in by design.
  const ingress = env.INGRESS || DEFAULT_INGRESS;
  if (!INGRESS_MODES.includes(ingress)) throw new Error(`INGRESS must be one of ${INGRESS_MODES.join(', ')}.`);
  if (ingress === 'trusted-proxy') { proxyAddressValue(env.TRUSTED_PROXY_ADDRESS); proxyHeaderValue(env.TRUSTED_PROXY_HEADER); }
  else if ((env.TRUSTED_PROXY_ADDRESS || '') !== '' || (env.TRUSTED_PROXY_HEADER || '') !== '') throw new Error('TRUSTED_PROXY_ADDRESS and TRUSTED_PROXY_HEADER are set but INGRESS is not trusted-proxy.');
  if (ingress === 'local-only' && (!noProvider || (env.CENTRAL_ISSUER || '').trim())) throw new Error('A local-only installation has no SMS provider and no central sign-in, and compose.env has one.');
  if (noProvider && ingress === 'local-only') {
    // Nothing to check: sign-in is by break-glass and, later, pairing codes (docs/OPERATOR_INSTALL.md, "Local-only facility").
  } else if (noProvider) {
    if (!(env.CENTRAL_ISSUER || '').trim()) throw new Error('Operator configuration must use production mode and MSG91 (no SMS provider is set, and central sign-in is off: nobody could sign in).');
    if (env.CENTRAL_LOCAL_CODE === 'on') throw new Error('CENTRAL_LOCAL_CODE=on needs an SMS provider, and none is set: run setup.sh --central-local-code off, or give --provider-env.');
    if (env.CENTRAL_ADMIN_TRUST === 'no') throw new Error('CENTRAL_ADMIN_TRUST=no needs an SMS provider (the administrator\'s code is an SMS), and none is set: give --provider-env, or run setup.sh --central-admin-trust yes.');
  } else {
    if (env.SMS_PROVIDER !== 'msg91') throw new Error('Operator configuration must use production mode and MSG91.');
    // One rule with the edge function (scripts/provider-placeholder.mjs): template text is never accepted,
    // the fixture sentinel `isolated-` only for a reserved .test address (CI and fixtures).
    const fixture = isFixtureAddress(env.SUPABASE_PUBLIC_URL);
    for (const key of ['MSG91_AUTH_KEY', 'MSG91_TEMPLATE_ID', 'MSG91_PE_ID', 'MSG91_SENDER_ID']) if (isProviderPlaceholder(env[key], { allowFixtureSentinel: fixture })) throw new Error(`Missing production MSG91 setting: ${key}.`);
  }
  const origin = canonicalOrigin(env.SUPABASE_PUBLIC_URL, 'SUPABASE_PUBLIC_URL');
  if (canonicalOrigin(env.API_EXTERNAL_URL, 'API_EXTERNAL_URL') !== origin) throw new Error('Public API origins differ.');
  if (canonicalOrigin(env.CORS_ALLOWED_ORIGIN, 'CORS_ALLOWED_ORIGIN') !== canonicalOrigin(env.SITE_URL, 'SITE_URL')) throw new Error('Trusted browser origins differ.');
  const port = Number(gatewayPortText(env));
  if (!Number.isInteger(port) || port < 1024 || port > 65535) throw new Error('Invalid GATEWAY_HTTP_PORT.');
  if (!/^[0-9a-f]{96}$/.test(env.JWT_SECRET || '')) throw new Error('Invalid JWT_SECRET.');
  // One password per database login (docs/CONTAINER_SECURITY.md, "Database passwords").
  validateDbValues(env);
  for (const [key, role] of [['ANON_KEY', 'anon'], ['SERVICE_ROLE_KEY', 'service_role']]) {
    const parts = (env[key] || '').split('.');
    if (parts.length !== 3) throw new Error(`Invalid ${key}.`);
    const expected = createHmac('sha256', env.JWT_SECRET).update(`${parts[0]}.${parts[1]}`).digest();
    const signature = Buffer.from(parts[2], 'base64url');
    let header, payload;
    try { header = JSON.parse(Buffer.from(parts[0], 'base64url')); payload = JSON.parse(Buffer.from(parts[1], 'base64url')); } catch { throw new Error(`Invalid ${key}.`); }
    if (signature.length !== expected.length || !timingSafeEqual(signature, expected) || header.alg !== 'HS256' || payload.iss !== 'supabase' || payload.role !== role || !Number.isInteger(payload.exp) || payload.exp <= Date.now() / 1000) throw new Error(`Invalid ${key}.`);
  }
  for (const path of ['config', 'public', 'data']) {
    const part = lstatSync(resolve(state, path), { throwIfNoEntry: false });
    if (!part?.isDirectory() || part.uid !== process.getuid() || (part.mode & 0o077)) throw new Error(`State directory ${path} must be owned by this user and private.`);
  }
  for (const path of ['data/db', 'data/storage']) {
    if (!lstatSync(resolve(state, path), { throwIfNoEntry: false })?.isDirectory()) throw new Error(`State directory ${path} must be a regular directory.`);
  }
  for (const [key, path] of [['WAREHOUSE_DB_PATH', 'data/db'], ['WAREHOUSE_STORAGE_PATH', 'data/storage']]) {
    if (env[key] !== resolve(state, path)) throw new Error(`${key} must be an existing directory within selected state.`);
  }
  if (env.WAREHOUSE_MANIFEST_PATH !== resolve(state, 'public/instance.json')) throw new Error('Manifest path differs from selected state.');
  const manifestStat = lstatSync(env.WAREHOUSE_MANIFEST_PATH, { throwIfNoEntry: false });
  if (!manifestStat?.isFile() || manifestStat.uid !== process.getuid()) throw new Error('Public manifest must be an owned regular file.');
  const manifest = JSON.parse(readFileSync(env.WAREHOUSE_MANIFEST_PATH, 'utf8'));
  if (manifest.schemaVersion !== 1 || !/^[0-9a-f-]{36}$/.test(manifest.instanceId) || manifest.canonicalOrigin !== origin || !manifest.companyName || !Array.isArray(manifest.supportedApiVersions) || !manifest.supportedApiVersions.includes('1')) throw new Error('Invalid public instance manifest.');
  if (env.MSG91_AUTH_KEY && JSON.stringify(manifest).includes(env.MSG91_AUTH_KEY)) throw new Error('Public manifest contains a provider secret.');
  if (env.WAREHOUSE_PROJECT_NAME !== `warehouse-${manifest.instanceId.slice(0, 12)}`) throw new Error('Compose project differs from instance identity.');
  return { port, origin, manifest };
}

// Where the operator state may live. Returns the existing directory to measure
// free space on. A fresh install stages <state>.installing-* next to the state
// and renames it into place, so the parent must be writable even when the
// operator pre-created the (empty) state directory; a rerun of an installed
// state never stages and needs no parent write access.
export function checkStatePlacement(state, checkoutRoot = root) {
  if (!state || !state.startsWith('/') || resolve(state) === realpathSync(checkoutRoot) || resolve(state).startsWith(realpathSync(checkoutRoot) + sep)) throw new Error('Set WAREHOUSE_STATE_DIR to an absolute path outside this checkout.');
  const parent = existsSync(state) ? state : resolve(state, '..');
  const st = lstatSync(parent, { throwIfNoEntry: false });
  if (!st?.isDirectory() || st.uid !== process.getuid()) throw new Error('State directory or parent must exist and be owned by this user.');
  if (realpathSync(parent) !== resolve(parent)) throw new Error('State path must not use a symlink.');
  if (existsSync(state) && (st.mode & 0o077)) throw new Error('State directory must be mode 0700.');
  if (!existsSync(resolve(state, 'config/compose.env'))) {
    const container = resolve(state, '..');
    try {
      accessSync(container, constants.W_OK | constants.X_OK);
    } catch {
      throw new Error(`A fresh install creates its files next to the state directory, so ${container} must be writable by ${userInfo().username}. Run: sudo chown ${userInfo().username} ${container} (or choose a state path inside a directory you own), then run setup again.`);
    }
  }
  return parent;
}

// The checks of the LAN fallback (scripts/lan.mjs, lanChecks), only while it is on (LAN_ENABLED=true in compose.env). Returns the
// failures and warnings as text and the address line for the app.
export async function lanReport(env, instanceId, options = {}) {
  const lan = lanSettings(env);
  if (!lan.enabled) return { failures: [], warnings: [], address: '' };
  const checks = await lanChecks(env, { instanceId, state: process.env.WAREHOUSE_STATE_DIR, ...options });
  return {
    failures: checks.filter(check => check.level === 'fail').map(check => check.text),
    warnings: checks.filter(check => check.level === 'warn').map(check => check.text),
    address: lanAddressLine(lan),
  };
}

// WH-700, spec step 2: the reason setup or an upgrade could not turn the fallback on by default (scripts/lan.sh default), while it is off.
export function lanDefaultFailedWarning(env, state) {
  if (lanSettings(env).enabled) return null;
  let text = null;
  try { text = readFileSync(resolve(state, LAN_DEFAULT_FAILED_FILE), 'utf8'); } catch { /* none recorded */ }
  return lanDefaultFailure(text);
}

// `doctor --lan`: only the LAN checks (scripts/lan.sh runs it after turning the fallback on). Throws with the failures.
export async function lanDoctor(options = {}) {
  const state = process.env.WAREHOUSE_STATE_DIR;
  checkStatePlacement(state);
  const envPath = resolve(state, 'config/compose.env');
  const env = readEnv(envPath);
  if (!lanSettings(env).enabled) {
    // As `lan.sh status` says it (scripts/lan.mjs, statusLines): turned off by the operator, left off on this host (Windows or a rented
    // cloud machine, with the reason and the command), or not turned on.
    if (lanChoice(readFileSync(envPath, 'utf8')) === 'off') return 'The LAN fallback is off: it was turned off on this server (bash scripts/lan.sh off), so setup and upgrade leave it off. Turn it on with: bash scripts/lan.sh on auto';
    const host = hostLeftOffReason();
    if (host) return `The LAN fallback is off (LAN_ENABLED is not true in config/compose.env). ${host}`;
    const failed = lanDefaultFailedWarning(env, state);
    return `The LAN fallback is off (LAN_ENABLED is not true in config/compose.env). Turn it on with: bash scripts/lan.sh on auto${failed ? `\nWarning: ${failed}` : ''}`;
  }
  const manifest = JSON.parse(readFileSync(resolve(state, 'public/instance.json'), 'utf8'));
  const report = await lanReport(env, manifest.instanceId, options);
  if (report.failures.length) throw new Error(`LAN fallback: ${report.failures.join('; ')}.${report.warnings.map(text => `\nWarning: ${text}`).join('')}`);
  return [report.address, ...report.warnings.map(text => `Warning: ${text}`), 'The LAN fallback answers from this host as this installation.'].join('\n');
}

// What the collation check asks, through the db container; rotate-db-passwords.sh, rotate-keys.sh and restore.sh run it alone as
// `node scripts/doctor.mjs --collation`, so that a collation fault is told as one and not as a fault of what they changed.
export function databaseCollationProblem() {
  return collationProblem(args => probe('bash', [resolve(root, 'scripts/compose.sh'), 'exec', '-T', 'db', ...args]));
}

// "\nNote: vX.Y.Z is available (this facility runs vA.B.C)", or '' (nothing newer, or no answer): information, never a Warning.
export async function releaseNote(state, lookup = releaseLine) {
  try { const line = await lookup({ root, state }); return line ? `\nNote: ${line}` : ''; } catch { return ''; }
}

export async function doctor({ hostPreflight = false, preflight = false, local = false } = {}) {
  if (process.platform !== 'linux' || process.arch !== 'x64') throw new Error('Linux x86-64 required.');
  if (!supportedNode()) throw new Error('Node.js 22.18+ required.');
  for (const [command, args] of [['npm', ['--version']], ['openssl', ['version']], ['flock', ['--version']], ['docker', ['compose', 'version']]]) {
    if (!probe(command, args).ok) throw new Error(`Missing or unavailable prerequisite: ${command}${args[0] === 'compose' ? ' Compose' : ''}.`);
  }
  // The docker CLI is there; its daemon may still be starting after a cold start, so it is waited for (up to 60 s) before refusing.
  const dockerProblem = waitForDocker();
  if (dockerProblem) throw new Error(dockerProblem);
  // Backups keep the stored files as a tree with their extended attributes (content type, cache control): rsync copies it, and
  // a backup archive from a USB drive is unpacked with GNU tar --xattrs (scripts/backup.sh, restore.sh, restore-host.sh).
  // Setup and restore-host (--host-preflight) refuse a host without them. Every other run only warns: a host that pulled this
  // release without installing rsync must still start its services after a reboot (start.sh --preflight), and only backups
  // and restores need the tools.
  const toolProblems = backupToolProblems();
  if (hostPreflight && toolProblems.length) throw new Error(`Missing or unavailable prerequisite: ${toolProblems.join(' ')}`);
  for (const problem of toolProblems) console.error(`Warning: ${problem}. The services start without it, but backups and restores need it.`);
  // The requirement is a capability, not a version: the scripts wait with `up --wait --wait-timeout`.
  if (!/--wait-timeout/.test(probe('docker', ['compose', 'up', '--help']).output)) throw new Error('This Docker Compose plugin does not accept `up --wait-timeout`; install a Compose plugin that does (see the host prerequisites).');
  const state = process.env.WAREHOUSE_STATE_DIR;
  const parent = checkStatePlacement(state);
  const fs = statfsSync(parent);
  const space = freeSpaceVerdict(Number(fs.bavail) * Number(fs.bsize), { newInstall: hostPreflight });
  if (space.error) throw new Error(space.error);
  if (space.warning) console.error(`Warning: ${space.warning}`);
  // WSL2: "/" shows the virtual size of the disk, so the free space that matters is that of the Windows drive holding ext4.vhdx.
  let composeEnv = {};
  try { composeEnv = readEnv(resolve(state, 'config/compose.env')); } catch { /* a new installation has none yet */ }
  const wsl = wslDriveCheck({ hostPreflight, composeEnv });
  if (wsl.error) throw new Error(wsl.error);
  if (wsl.warning) console.error(`Warning: ${wsl.warning}`);
  if (!isWslHost(process.env, path => readFileSync(path, 'utf8'))) {
    const encryption = diskEncryptionWarning();
    if (encryption) console.error(`Warning: ${encryption}`);
  }
  if (hostPreflight) {
    let memoryBytes = NaN;
    try { memoryBytes = memTotalBytes(readFileSync(process.env.WAREHOUSE_MEMINFO_FILE || '/proc/meminfo', 'utf8')); } catch { /* unreadable: no warning */ }
    for (const warning of hostMinimumWarnings({ cpus: availableParallelism(), memoryBytes, diskBytes: Number(fs.blocks) * Number(fs.bsize) })) console.error(`Warning: ${warning}`);
  }
  if (hostPreflight) return 'Host prerequisites and state filesystem preflight passed.';
  const envPath = resolve(state, 'config/compose.env');
  const env = readEnv(envPath);
  const envStat = lstatSync(envPath);
  if (envStat.uid !== process.getuid() || (envStat.mode & 0o077)) throw new Error('Private configuration must be owned by this user and mode 0600.');
  const { port, origin, manifest } = validateOperatorEnv(env, state);
  const owned = probe('bash', [resolve(root, 'scripts/compose.sh'), 'ps', '-q', 'gateway']);
  if (!owned.ok) throw new Error('Compose configuration or project ownership check failed.');
  if (preflight) {
    // The port is the installation's own when its gateway runs, or when any other container of its project (the `kong` container
    // of the release before the nginx gateway) publishes it; only a listener that is none of those is a stranger's.
    if (!owned.output.trim() && !projectPublishesPort(env.WAREHOUSE_PROJECT_NAME, port) && await listening(port)) throw new Error(`Loopback gateway port ${port} is already in use.`);
    return 'Operator configuration, private paths and gateway port preflight passed.';
  }
  checkAppCompatFile(state);
  // Central sign-in from a key file: the file must be there, or every sign-in fails while the app still offers it.
  const keyFileWarning = checkCentralKeyFile(env, state);
  if (keyFileWarning) console.error(`Warning: ${keyFileWarning}`);
  const providerWarning = centralNoProviderWarning(env);
  if (providerWarning) console.error(`Warning: ${providerWarning}`);
  // The optional letterhead image: a fault is a warning only, because the PDFs are then made without it.
  const letterheadWarning = checkLetterhead(env, state);
  if (letterheadWarning) console.error(`Warning: ${letterheadWarning}`);
  // The same check health-check.sh runs (scripts/watch.mjs, runHealth): the default-profile services (an unhealthy optional
  // service only warns), the database, the gateway's public configuration, the get_public_config RPC probe and the PDF renderer, waiting up to 90 s for the gateway after a recreate.
  const health = await runHealth(defaultDeps(process.env));
  // An upgrade that stopped half way (scripts/upgrade.sh leaves config/upgrade-in-progress): said here, healthy or not, because a
  // facility that fails its health check after one is most likely that.
  const upgradeWarning = interruptedUpgradeWarning(state);
  if (!health.ok) throw new Error(`Local service health check failed: ${health.lines.filter(line => !line.ok).map(line => line.text).join('; ')}.${stoppedByOperator(state) ? ` ${stoppedWarning}` : ''}${upgradeWarning ? ` ${upgradeWarning}` : ''}`);
  for (const line of health.lines.filter(l => l.warn)) console.error(`Warning: ${line.text}`);
  // The database is up (the health check passed): its text indexes are only right while the C library's collation is the one they were built with.
  const collation = databaseCollationProblem();
  if (collation) throw new Error(collation);
  // The LAN fallback, when it is on. Its address is printed here (`--local` is what start.sh and setup.sh show last). A fault of
  // it never stops a start, an upgrade or a setup: with `--local` it is a warning, because the public path is the facility's;
  // `node scripts/doctor.mjs` (the full check) and `--lan` fail on it.
  // Maintenance mode (scripts/maintenance.sh; an upgrade is under way or stopped half way): the LAN listener answers 503 "upgrading" like the public
  // gateway, on purpose, so it is not probed; the health check above said so as a warning.
  const maintenance = maintenanceMarked(state);
  const localOnly = (env.INGRESS || DEFAULT_INGRESS) === 'local-only';
  // A local-only facility (WH-146) has no public address: the warehouse network listener is its only one, so it must be on and healthy,
  // and there is no tunnel, public address, outside release lookup or Slack to check.
  if (localOnly && !lanSettings(env).enabled) throw new Error('This facility is local-only and the warehouse network listener is off, so nothing can reach it. Turn it on with: bash scripts/lan.sh on auto');
  const lan = maintenance ? { failures: [], warnings: [], address: '' } : await lanReport(env, manifest.instanceId);
  const lanDefaultFailed = lanDefaultFailedWarning(env, state);
  const lanNote = (lan.address ? `\n${lan.address}` : '') + [...lan.warnings, ...(local ? lan.failures : [])].map(text => `\nWarning: LAN fallback: ${text}`).join('')
    + (lanDefaultFailed ? `\nWarning: ${lanDefaultFailed}` : '');
  const usb = usbBackupWarning(state, { offsiteFresh: offsiteStatus(state).fresh });
  // The monitoring checker (scripts/watch.mjs) is run by a systemd timer that an operator installs with sudo
  // (scripts/watch-timer.sh); doctor warns when it is missing, silent, or has nowhere to post.
  const checker = checkerWarnings(state, { skipSensorWebhookAdvice: process.env.WAREHOUSE_SETUP_SENSOR_NOTICE === 'yes', localOnly, lanOn: lanSettings(env).enabled });
  // The numbering rules the facility's GRN, dispatch and invoice numbers follow (docs/OPERATOR_INSTALL.md, "Document numbers"); information only.
  const inDb = args => probe('bash', [resolve(root, 'scripts/compose.sh'), 'exec', '-T', 'db', ...args]);
  const numbering = numberingLine(inDb);
  const numberingWarnings = numberingProblems(inDb).concat(legalProblems(inDb)).map(text => `\nWarning: ${text}`).join('');
  // Sensors are optional. When the capability is on, readings must reach the database; every fault is a warning (scripts/sensors-check.mjs).
  const sensorWarnings = manifest?.capabilities?.sensors === true
    ? sensorReport({ env, db: inDb, compose: args => probe('bash', [resolve(root, 'scripts/compose.sh'), ...args]) }).map(text => `\nWarning: ${text}`).join('')
    : '';
  // A newer release, as a Note (not a Warning), for `--local` only: the full check stays free of the network lookup.
  const releaseText = local && !localOnly ? await releaseNote(state) : '';
  // With no internet time the host clock is not checked against anything outside; say when no time source sets it (invoice and GRN dates rely on it).
  const clockText = localOnly ? localClockProblem() : '';
  const note = [upgradeWarning, usb, ...checker, clockText].filter(Boolean).map(text => `\nWarning: ${text}`).join('') + lanNote + numberingWarnings + sensorWarnings + (numbering ? `\n${numbering}` : '') + releaseText;
  if (localOnly) {
    if (lan.failures.length) throw new Error(`The warehouse network listener, this facility's only address, does not work: ${lan.failures.join('; ')}.`);
    return `Local-only facility: services and the warehouse network listener are healthy (no public address, tunnel, SMS or Slack to check).${note}`;
  }
  if (local) return `Local operator services and gateway are healthy.${note}`;
  if (maintenance) throw new Error('Maintenance mode is on (config/maintenance): the API answers 503 "upgrading" to phones on purpose, so the external check cannot pass. Open it with: bash scripts/maintenance.sh off');
  const response = await fetch(`${origin}/functions/v1/get-public-config`, { signal: AbortSignal.timeout(15000), redirect: 'error' });
  if (!response.ok) throw new Error(`External public configuration returned HTTP ${response.status}.`);
  const json = await response.json();
  if (json.success !== true || json.data?.anonKey !== env.ANON_KEY || json.data?.instanceId !== manifest.instanceId || json.data?.canonicalOrigin !== origin) throw new Error('External public configuration does not match this instance.');
  if (lan.failures.length) throw new Error(`The public address works, but the LAN fallback does not: ${lan.failures.join('; ')}.`);
  return `Local services and external HTTPS discovery are healthy.${note}`;
}

// public/app-compat.json (scripts/release-info.sh writes it on every setup and restore) holds the oldest app build this backend answers.
// get-public-config fails closed without it (HTTP 503), which no phone gets past; say which file and what to do rather than only that the
// gateway's public configuration failed. Throws when it is missing or invalid.
export function checkAppCompatFile(stateDir) {
  const path = resolve(stateDir, 'public/app-compat.json');
  let version;
  try { version = JSON.parse(readFileSync(path, 'utf8'))?.minimumClientVersion; } catch { /* reported below */ }
  if (typeof version !== 'string' || !/^\d+\.\d+\.\d+$/.test(version)) {
    // An upgrade that stopped inside migrate.sh (before release-info.sh wrote the file) lands here, and "run setup.sh again" alone would hide
    // that it is an interrupted upgrade whose way forward is upgrade.sh: the notes of the full doctor follow.
    const notes = [interruptedUpgradeWarning(stateDir), maintenanceMarked(stateDir) ? 'Maintenance mode is on (config/maintenance): the API answers 503 "upgrading" to phones on purpose. Open it with: bash scripts/maintenance.sh off' : ''].filter(Boolean);
    throw new Error(`${path} is missing or invalid, so the public configuration answers 503 and no phone can sign in. Run setup.sh again (it writes the file).${notes.length ? ` ${notes.join(' ')}` : ''}`);
  }
}

// WH-148: a facility on central sign-in keeps its own SMS provider, so customers can still sign in when the central service cannot send
// codes. An installation with a central issuer and no provider (made before the rule) gets this warning from the full doctor.
export function centralNoProviderWarning(env) {
  if (!(env.CENTRAL_ISSUER || '').trim()) return '';
  const providerKeys = ['SMS_PROVIDER', 'MSG91_AUTH_KEY', 'MSG91_TEMPLATE_ID', 'MSG91_PE_ID', 'MSG91_SENDER_ID'];
  if (!providerKeys.every(key => !(env[key] || '').trim())) return '';
  return 'This facility signs in through central sign-in and has no SMS provider of its own: when the central service cannot send codes, customers have no way in (administrators, supervisors and staff still have break-glass). Rerun setup.sh with --provider-env (docs/OPERATOR_INSTALL.md, "MSG91 provider file").';
}

// Central sign-in with keys from a file (CENTRAL_JWKS_FILE, set by setup.sh --central-jwks-file): the
// functions container reads <state>/public/<file>. compose.env comes back with a backup but the file
// does not unless the backup carries it, and an unreadable file only produces a log line in the router
// while get-public-config keeps offering central sign-in. Nothing to check when the keys are fetched
// from an address or central sign-in is off. Returns '' when the file is fine or none is configured;
// throws when it is missing or not a usable key set. Only while db:restore-host is waiting for the
// operator to put a missing file back (WAREHOUSE_CENTRAL_KEY_PENDING=yes, set by restore-host for
// restore.sh and so for this doctor) is a missing file a returned warning instead of a failure.
export function checkCentralKeyFile(env, stateDir, { pending = process.env.WAREHOUSE_CENTRAL_KEY_PENDING === 'yes' } = {}) {
  // The rule itself (plain name, regular file, 64 KB, usable key set) is centralKeyFault in doctor-common.mjs, shared with watch.mjs.
  const fault = centralKeyFault(env.CENTRAL_JWKS_FILE, stateDir);
  if (!fault) return '';
  const replace = 'Replace it with setup.sh --central-jwks-file.';
  const message = {
    name: `CENTRAL_JWKS_FILE must be a plain file name (such as central-jwks.json), not ${fault.path}.`,
    missing: `Central sign-in reads its keys from ${fault.path}, but that file is missing: every central sign-in fails while the app still offers it. `
      + `Put it back by rerunning setup.sh --operator with your usual inputs plus --central-issuer ${env.CENTRAL_ISSUER || '<issuer>'} --central-jwks-file <the key set the association sent you> (docs/OPERATOR_INSTALL.md, "Central sign-in").`,
    'not-file': `${fault.path} must be a regular file.`,
    'too-large': `${fault.path} is larger than 64 KB; central sign-in refuses it. ${replace}`,
    'not-json': `${fault.path} is not a JSON key set; central sign-in cannot verify a token. ${replace}`,
    unusable: `${fault.path} is not usable: ${fault.detail}. ${replace}`,
  }[fault.code];
  if (fault.code === 'missing' && pending) return message;
  throw new Error(message);
}

// The optional letterhead image (LETTERHEAD_FILE, set by setup.sh --letterhead-file). Returns '' when it is fine or none is
// configured, else the warning with the rerun command. Never throws: a PDF is made without an unusable letterhead, and a
// restore from an older backup (which carries none) must not fail here.
export function checkLetterhead(env, stateDir) {
  return letterheadProblem(env, stateDir);
}

if (isMain(import.meta.url)) {
  try {
    const args = process.argv.slice(2);
    if (args.some(arg => !['--host-preflight', '--preflight', '--local', '--lan', '--collation'].includes(arg)) || args.length > 1) throw new Error('Usage: node scripts/doctor.mjs [--host-preflight|--preflight|--local|--lan|--collation]');
    if (args.includes('--collation')) {
      const collation = databaseCollationProblem();
      if (collation) throw new Error(collation);
      console.log('The collation version of the postgres database matches its C library.');
    } else if (args.includes('--lan')) console.log(await lanDoctor());
    else console.log(await doctor({ hostPreflight: args.includes('--host-preflight'), preflight: args.includes('--preflight'), local: args.includes('--local') }));
  } catch (error) {
    // Node's fetch reports only "fetch failed"; the reason (DNS, refused, unreachable) is in error.cause.
    const cause = error.cause ? ` (${error.cause.code ?? ''} ${error.cause.message ?? error.cause})`.replace('( ', '(') : '';
    console.error(`Doctor: ${error.message}${cause}`); process.exitCode = 1;
  }
}
