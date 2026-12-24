// The one monitoring check of an installation (replaces Prometheus, Alertmanager and the exporters).
//
//   node scripts/watch.mjs run                      one pass: checks, alerts, heartbeat (the systemd timer runs this every 5 minutes)
//   node scripts/watch.mjs daily                    the daily backup, verification, pruning and retention (its own systemd timer runs this)
//   node scripts/watch.mjs test-message [sensors]   post a test message to the facility's alert channel (sensors: the sensor-alert channel)
//   node scripts/watch.mjs history [--days N]       the local record of alert deliveries (logs/alerts.jsonl, default 30 days)
//   node scripts/watch.mjs status                   what is failing, muted, and when the daily jobs last ran
//   node scripts/watch.mjs mute MINUTES ["ALERT"]   silence all alerts, or one alert id, for MINUTES
//   node scripts/watch.mjs unmute ["ALERT"]
//   node scripts/watch.mjs health [--wait SECONDS]  the operator health check (health-check.sh, doctor --local, recovery-check.sh)
//
// Reads WAREHOUSE_STATE_DIR. scripts/watch-timer.sh installs the timer. docs/MONITORING.md describes the alerts.
//
// Rules: an alert fires after two failing runs in a row (some event alerts at once); it is posted once when it
// starts, again every 4 hours while it keeps firing, and once when it clears. One "monitoring is alive" message a
// calendar day, after 09:00 local time. A run's new alerts go out as one message. A check that throws counts as
// failing. The run exits 0 unless the state file cannot be written. Nothing here prints or posts a secret: all text
// goes through redact().
//
// Daily jobs (`daily`, not `run`: a backup must not hold the 5-minute checks off): once a day, between --daily-at and 6
// hours later (local time), scripts/watch-daily.sh makes a backup, verifies it, prunes older backups and applies
// retention under one operator lock; pruning and retention run whatever the backup and its verify said. A pass runs only
// when the database and the services the backup stops are up; a failed
// pass is tried again after an hour, at most 3 times a day. The daily timer fires at --daily-at and each of the 5 hours
// after it, and a trigger with nothing to do exits at once. `run` and `daily` write different keys of the state file (under
// a lock file: withStateLock). While the pass holds the operator lock `run` keeps the checks that do not need the stopped
// services going (PASS_SAFE_CHECKS) and calls the lock stuck only after the pass's own 4 hours (jobStaleMs). A copy to the USB drive
// (scripts/backup-usb.sh), which holds the lock after the pass every night, is treated the same way, with its own 6 hours (usbCopyMs).
// An installation whose checker unit is from before the split (it sets WAREHOUSE_WATCH_DAILY_AT) still has the backup inside
// `run`: `run` makes it as it always did, and raises daily_timer_legacy at once, naming the command that installs the daily timer.
// Pruning keeps the newest 7 backup directories of this installation in $STATE/backups; backups made by hand there
// (same name pattern, same instance) count towards those 7. It also always keeps the newest backup on record as verified
// ($STATE/config/backups-verified.list, written by `prune-backups --verified`), however old, so that nights whose verify
// fails (or whose backup is refused) cannot push the last good backup out, and the backup that an interrupted upgrade.sh
// recorded as its way back (config/upgrade-in-progress, read with readUpgradeRecord). It also keeps, for 60 days, the newest
// verified backup of each distinct migration state (the migration_fingerprint= of its integrity.txt): the last copy from before
// each release that changed the schema, which is what a late-found defect is compared against.
// The check restore_space_low warns when the free space of the state's data directory is below what an in-place restore of the
// newest verified backup needs (its stored files again, as scripts/restore.sh checks, plus the database dump that is replayed and
// 1 GiB), because that restore is the way back. It repeats daily, not every 4 hours.
// External heartbeat: if config/heartbeat-url holds an https URL (mode 0600), every successful run of `run` fetches it
// (5 s limit). A service such as healthchecks.io alerts when the pings stop; a failed ping is logged, never alerted.
// Self-healing: while no operator command holds the lock, an `exited` (or `created`) service of the default profile is started
// again and one `unhealthy` for 3 runs in a row is restarted, at most once an hour and 6 times in 24 hours each (selfHeal); a
// muted service is left alone, and nothing is done while config/stopped-by-operator exists (stop.sh writes it, start.sh removes it) or
// while config/upgrade-in-progress exists (a service restarted then could run the new release's code on a half-migrated schema).
// Mute before a deliberate stop.sh: a stopped service is an alert like any other.
// Upgrades: upgrade.sh holds the operator lock for a backup, its verification and the migrations, so while config/upgrade-in-progress exists the
// lock is called stuck only after max(2 hours, twice the time of the last backup plus the last verify) (upgradeStuckMs, at most a day); and
// once the lock is free again with the record still there, the upgrade did not finish: `upgrade_interrupted` is raised at once and is never muted.
import { spawn, spawnSync } from 'node:child_process';
import { closeSync, fsyncSync, lstatSync, openSync, readdirSync, readFileSync, renameSync, rmSync, statSync, statfsSync, unlinkSync, writeSync } from 'node:fs';
import { createHash, randomUUID } from 'node:crypto';
import { join, resolve } from 'node:path';
import { isMain } from './is-main.mjs';
import { RECORD_FILE, interruptedUpgradeWarning, readUpgradeRecord } from './upgrade-record.mjs';
import { centralKeyFault, gatewayPortText, letterheadProblem, readEnv, root as checkoutRoot } from './doctor-common.mjs';
import {
  LAN_DEFAULT_FAILED_FILE, LAN_SERVICE, LAN_START_PENDING_FILE, describeAddresses, hostHasAddress, lanDefaultFailure, lanOrigin, lanSettings, probeLanEncryption, probeLanKeys, probeLanSigner, readHostInterfaces,
} from './lan-common.mjs';
import { STATEMENT_FILE } from './lan-encryption.mjs';
import { redactServiceLog } from './service-diagnostics.mjs';
import { MIN_VHDX_DRIVE_FREE_BYTES, MIN_VHDX_DRIVE_FREE_PERCENT, driveSpace, isWsl, statfsWithTimeout, vhdxDrive } from './wsl-host.mjs';
import { usbBackupWarning, usbRotationNote, offsiteStatus } from './usb-backup-status.mjs';
import { ageText, sensorCheck, sensorLimitSeconds } from './sensors-check.mjs';
import { ENDED_MAX_AGE_MS, ENDED_PER_POST, ENDED_SINCE_SQL, ENDED_STRETCHES_SQL, RECORD_ALERT_POSTS_SQL, RECORD_ENDED_POSTS_SQL, SENSOR_ALERTS_SQL, droppedFromLog, droppedSummary, endedExcursions,
  readingsGap, refreshStretchesSql, sensorAlertMinutes, sensorAlerts, settledThrough, stretchAlertPosts } from './sensor-alerts.mjs';
import { HEARTBEAT_URL_PATTERN, firstUrlLine, postSlackMessage, sensorTestMessage, testMessage } from './alert-webhook.mjs';
import { fetchGithubJson, releaseLine } from './release-check.mjs';
import { buildReport, closingLink, readLast, readLog, readSupportLink, removeClosing, sendReport, serialize, statusLine as supportStatusLine } from './support-link.mjs';
import { ADAPTERS, AUDIENCES, TARGET_IDS, audienceOf, ALERT_LOG, createAlertLog, deliver, historyLine, loadTargets, pickAudience, readAlertLog, secretsOf, targetsOf } from './notify.mjs';

const MIN = 60 * 1000;
const HOUR = 60 * MIN;
const DAY = 24 * HOUR;
// Thresholds are those of the Prometheus alert rules this checker replaced (docs/MONITORING.md lists them).
export const LIMITS = {
  cpuPercent: 80, memoryPercent: 85, diskRootFreePercent: 20, diskOtherFreePercent: 10,
  dbConnections: 80, txSeconds: 300, lockWaiters: 5, cacheHitRatio: 0.9, cacheMinBlocks: 10000, cacheWindowMs: HOUR - 2 * MIN, deadTuples: 100000,
  containerMemoryRatio: 0.9, restartsPerHour: 3, oomHoldMs: HOUR,
  errorRate: 0.05, latencySeconds: 2, minRequests: 10, backupMaxAgeMs: 26 * HOUR,
  failingRuns: 2, repeatMs: 4 * HOUR, busyGiveUpMs: 2 * HOUR, keepBackups: 7,
  // Pruning also keeps the newest verified backup of each migration state this long (by the backup's own date); restore.sh needs the
  // stored files of the backup again plus this much free space.
  keepMigrationStateMs: 60 * DAY, restoreReserveBytes: 1024 ** 3,
  // A daily pass in progress older than this is taken as interrupted (the unit stops after 4 h).
  jobStaleMs: 4 * HOUR, dailyWindowMs: 6 * HOUR, dailyAttempts: 3,
  // "An hour" less 2 minutes: the daily timer fires on the hour, and a start a few seconds late must not push a retry
  // to the trigger after. dailyHardMs ends the whole pass: the steps before the off-site copy fit in it (scripts/watch-daily.sh), and that
  // copy gets only what is left; the daily unit's 4 hours are above it.
  dailyRetryMs: HOUR - 2 * MIN, dailyHardMs: 3 * HOUR + 45 * MIN,
  // A copy to the USB drive that holds the operator lock longer than this is stuck (its unit's TimeoutStartSec).
  usbCopyMs: 6 * HOUR,
  futureBackupMs: HOUR,
  // Rate limiting: more than 2% of the gateway's requests in 5 minutes answered 429 (judged from 50 requests up), or more
  // than 20 of them whatever the total. SMS, checked every hour: more than 20% of the last 24 hours' code requests (judged from
  // 10 requests up) or more than 10 of them were not accepted by the provider, or at least half of the last hour's (from 5
  // requests up). Clock: more than 10 s from the public address's own clock.
  rateLimitedShare: 0.02, rateLimitedMinRequests: 50, rateLimitedCount: 20,
  // The gateway log read: the last gatewayLogTail lines, cut to the last gatewayLogWindowMs by their time stamps.
  gatewayLogTail: 5000, gatewayLogWindowMs: 5 * MIN,
  smsFailedShare: 0.2, smsFailedCount: 10, smsMinSends: 10, smsHourShare: 0.5, smsHourMinSends: 5, smsEveryMs: HOUR - 2 * MIN,
  clockOffsetMs: 10000,
  // Self-healing: a service unhealthy in this many runs in a row is restarted; no service is acted on more than once per gap,
  // nor more than healMaxPerDay times in any 24 hours (after that the checker only alerts).
  healUnhealthyRuns: 3, healGapMs: HOUR, healMaxPerDay: 6,
  // The state file's lock: how long a save waits for the other process, and when a lock file left by a crash is taken over.
  stateLockWaitMs: 10000, stateLockStaleMs: MIN,
  // The 5-minute checker (not health, doctor or the daily gate) does not fail a container whose health is still "starting" for this
  // long after its StartedAt, unless it restarted in the last hour. The slowest healthchecks in docker/docker-compose.yml (functions,
  // cups, sensor-bridge, pdf-renderer: interval 30 s, timeout 10 s, 3 retries, start_period 30-60 s) turn "starting" into "unhealthy"
  // after at most start_period + one interval + 3 x (interval + timeout) = about 190-200 s, so 4 minutes covers every start that
  // ends healthy or unhealthy by itself; one still "starting" after that is stuck and fails as before. Faster checks (gateway,
  // storage, db: 5-10 s interval) finish well inside it.
  startingGraceMs: 4 * MIN,
  // Containers that all got a new StartedAt within this span of each other are one whole-stack restart (host or distro restart,
  // start.sh): it is not counted as container restarts but as one stack restart (stack_restarts). Compose and the restart policy
  // start every container within a minute or two. A container that starts later than the run that saw the rest, but within this span
  // of that restart's recorded time, belongs to it as well (a start in stages, or a slot between two parts).
  stackRestartSpanMs: 5 * MIN,
};
export const OPTIONAL_SERVICES = ['supavisor', 'cups', 'sensor-bridge'];
export const BACKUP_DIR_PATTERN = /^warehouse-\d{8}T\d{6}Z$/;
const TIME_OF_DAY = /^([01]\d|2[0-3]):([0-5]\d)$/;
const DEFAULT_DAILY_AT = '02:30';
const DEFAULT_HEARTBEAT_AT = '09:00';
const ALERT_ID = /^[a-z_]+(:[\w/. -]+)?$/;
// An installation updated from before the daily backup got its own timer still has a checker unit that sets
// WAREHOUSE_WATCH_DAILY_AT (the time of the pass that then ran inside `run`). Only such a unit sets it for `run`: the checker
// unit written now does not (the daily unit does, for `watch.mjs daily`). The text names the one command that ends this state.
export const LEGACY_DAILY_ALERT = 'daily_timer_legacy';
export const legacyDailyAdvice = (root, state) => `Run: sudo bash ${join(root, 'scripts/watch-timer.sh')} install --state ${state}`;

// ---------------------------------------------------------------- redaction
// `secrets` is one secret address, or a list of them (every target's, from the adapters); null entries are skipped.
export function redact(text, env = {}, secrets = null) {
  let out = redactServiceLog(String(text ?? ''), env);
  for (const url of [secrets].flat()) if (url) out = out.split(url).join('[REDACTED]');
  return out.replace(/https:\/\/hooks\.slack\.com\/services\/[A-Za-z0-9/]+/g, '[REDACTED]');
}
const clip = (text, n = 300) => (text.length > n ? `${text.slice(0, n)}...` : text);

// ---------------------------------------------------------------- state
const isNum = v => typeof v === 'number' && Number.isFinite(v);
const isObj = v => v !== null && typeof v === 'object' && !Array.isArray(v);
const numOrNull = v => v === null || isNum(v);
export const statePath = state => join(state, 'config/watch-state.json');
export const mutesPath = state => join(state, 'config/watch-mutes.json');
export const freshState = now => ({
  version: 1, firstRun: now, alerts: {}, containers: {}, cpu: null, dbCache: null, lastRunAt: null,
  lastDailyRun: {}, releaseCheck: null, dailyAttempt: null, dailyRunning: null, dailySkipped: null, busySince: null, delivery: {},
  memoryNote: null, heal: {}, lastSmsCheck: null, stackRestarts: [], bootId: null, hostRestart: null,
  // The checker's one attempt to reopen the API after a killed backup (reopenAfterBackup): { tag, at, result, message, posted } or null.
  reopen: null,
  // What the checker has dealt with of the sensors' excursions (WH-713, endedExcursions in sensor-alerts.mjs): { since, through: { <sensor id>: ms }, named: { <sensor id>: ms } }
  // (named: the stretch its range alert named last; posting, while a run posts for a sensor: { <sensor id>: { by, at } }, see keepEnded), or null until the first run that can tell where to begin (a state file from before this, or a lost one).
  sensorsEnded: null,
  // Mutes live in their own file (loadMutes) and are filled in from it; they are never part of the run state.
  muteUntil: null, mutes: {},
});

function normalizeAlert(id, raw, log) {
  const a = isObj(raw) ? raw : {};
  const fix = (key, ok, fallback) => {
    if (ok(a[key])) return a[key];
    if (key in a) log(`alert "${id}": field "${key}" had the wrong type and was reset`);
    return fallback;
  };
  const text = v => typeof v === 'string';
  const out = {
    failingRuns: fix('failingRuns', isNum, 0), firingSince: fix('firingSince', numOrNull, null), lastSent: fix('lastSent', numOrNull, null),
    clearPending: fix('clearPending', v => typeof v === 'boolean', false),
    check: fix('check', text, ''), summary: fix('summary', text, ''), detail: fix('detail', text, ''),
  };
  if (!isObj(raw)) log(`alert "${id}" was not an object and was reset`);
  // Optional: hours between two repeats, for an alert that repeats less often than the others. Kept, because its check does not run in every
  // run (the daily pass leaves most of them out), and without it the alert would fall back to the 4 hours of the others.
  if (isNum(a.repeatHours) && a.repeatHours > 0) out.repeatHours = a.repeatHours;
  else if ('repeatHours' in a) log(`alert "${id}": field "repeatHours" had the wrong type and was reset`);
  // Optional: which audience the alert's start was sent to ('facility' | 'sensors'; 'sensor' in older state files), so its repeat and clear go to the same place.
  if (audienceOf(a.via)) out.via = audienceOf(a.via);
  else if ('via' in a) log(`alert "${id}": field "via" had the wrong type and was reset`);
  return out;
}
function normalizeContainer(service, raw, log) {
  const ok = isObj(raw) && isNum(raw.restartCount) && typeof raw.startedAt === 'string' && Array.isArray(raw.events) && raw.events.every(isNum)
    && numOrNull(raw.oomKill ?? null) && numOrNull(raw.lastOom ?? null) && numOrNull(raw.lastOomEvent ?? null);
  if (!ok) log(`container "${service}": history had the wrong shape and was reset`);
  return ok ? raw : null;
}

// Keeps every field that has the right type and resets the others (logging each reset through log).
// Per-target delivery records: delivery: { <targetId>: { lastError: { at, message } | null, lastHeartbeat: ms | null } }.
// State files from before the delivery layer keep the same facts under lastPostError and lastHeartbeat (the facility's
// Slack webhook) and lastSensorPostError and lastSensorHeartbeat (the sensor webhook): they are moved under the stable
// target ids, and the old keys are not written again. A record in `delivery` wins over an old key.
const errorShape = v => v === null || (isObj(v) && isNum(v.at) && typeof v.message === 'string');
function normalizeDelivery(raw, out, log) {
  const record = id => (out.delivery[id] ??= { lastError: null, lastHeartbeat: null });
  const valid = new Set();   // the delivery fields that were present and well-formed: they win over the old keys
  if ('delivery' in raw && !isObj(raw.delivery)) log('state field "delivery" had the wrong type and was reset');
  if (isObj(raw.delivery)) {
    for (const [id, entry] of Object.entries(raw.delivery)) {
      // A malformed field is reset on its own; the other field of the entry is kept, and an old key can still fill the reset one.
      if (!isObj(entry)) { log(`state field "delivery" entry "${id}" had the wrong type and was reset`); continue; }
      const kept = { lastError: null, lastHeartbeat: null };
      let reset = false;
      for (const [field, ok] of [['lastError', errorShape], ['lastHeartbeat', numOrNull]]) {
        if (!(field in entry)) continue;
        if (ok(entry[field])) { kept[field] = entry[field]; valid.add(`${id}/${field}`); } else reset = true;
      }
      if (reset) log(`state field "delivery" entry "${id}" had the wrong type and was reset`);
      out.delivery[id] = kept;
    }
  }
  const legacy = [['lastPostError', TARGET_IDS.facility, 'lastError', errorShape], ['lastHeartbeat', TARGET_IDS.facility, 'lastHeartbeat', numOrNull],
    ['lastSensorPostError', TARGET_IDS.sensors, 'lastError', errorShape], ['lastSensorHeartbeat', TARGET_IDS.sensors, 'lastHeartbeat', numOrNull]];
  for (const [key, id, field, ok] of legacy) {
    if (!(key in raw)) continue;
    if (!ok(raw[key])) { log(`state field "${key}" had the wrong type and was reset`); continue; }
    if (raw[key] === null || valid.has(`${id}/${field}`)) continue;
    record(id)[field] = raw[key];
  }
}

export function normalizeState(raw, now, log = () => {}) {
  const out = freshState(now);
  if (!isObj(raw)) { log('the state file is not a JSON object; starting fresh'); return out; }
  const take = (key, ok) => {
    if (!(key in raw)) return;
    if (ok(raw[key])) out[key] = raw[key]; else log(`state field "${key}" had the wrong type and was reset`);
  };
  take('firstRun', isNum);
  for (const key of ['lastRunAt', 'busySince']) take(key, numOrNull);
  take('cpu', v => v === null || (isObj(v) && isNum(v.total) && isNum(v.idle) && isNum(v.at)));
  take('dbCache', v => v === null || (isObj(v) && isNum(v.hit) && isNum(v.read) && isNum(v.at)));
  take('dailyRunning', v => v === null || (isObj(v) && isNum(v.startedAt)));
  take('dailySkipped', v => v === null || (isObj(v) && isNum(v.at)));
  take('dailyAttempt', v => v === null || (isObj(v) && typeof v.date === 'string' && isNum(v.count) && numOrNull(v.lastAt) && typeof v.done === 'boolean'));
  normalizeDelivery(raw, out, log);
  take('memoryNote', v => v === null || typeof v === 'string');
  take('lastSmsCheck', numOrNull);
  take('bootId', v => v === null || typeof v === 'string');
  take('hostRestart', v => v === null || (isObj(v) && isNum(v.at)));
  take('reopen', v => v === null || (isObj(v) && typeof v.tag === 'string' && isNum(v.at) && ['opened', 'opened-unhealthy', 'failed'].includes(v.result)
    && typeof v.message === 'string' && typeof v.posted === 'boolean'));
  take('sensorsEnded', v => v === null || (isObj(v) && isNum(v.since) && [v.through, v.named].every(m => isObj(m) && Object.values(m).every(isNum))
    && (v.posting === undefined || (isObj(v.posting) && Object.values(v.posting).every(p => isObj(p) && typeof p.by === 'string' && isNum(p.at))))));
  take('stackRestarts', v => Array.isArray(v) && v.every(isNum));   // absent in older state files: the fresh default stays
  take('heal', v => isObj(v) && Object.values(v).every(x => isObj(x) && isNum(x.unhealthyRuns) && numOrNull(x.lastAt) && typeof x.lastAction === 'string'
    && (x.actions === undefined || (Array.isArray(x.actions) && x.actions.every(isNum)))));
  take('releaseCheck', v => v === null || (isObj(v) && typeof v.date === 'string' && (v.line === null || typeof v.line === 'string')));   // the day's release lookup (heartbeat)
  // The LAN fallback's last follow (lanFollow): { lastAt, result, text, failures }; absent until the checker first acts.
  take('lanFollow', v => isObj(v) && numOrNull(v.lastAt) && typeof v.result === 'string' && typeof v.text === 'string' && isNum(v.failures));
  take('lastDailyRun', v => isObj(v) && Object.values(v).every(x => isObj(x) && typeof x.date === 'string' && typeof x.result === 'string'));
  if (isObj(raw.alerts)) for (const [id, a] of Object.entries(raw.alerts)) out.alerts[id] = normalizeAlert(id, a, log);
  else if ('alerts' in raw) log('state field "alerts" had the wrong type and was reset');
  // The alert that was called usb_backup is offhost_copy_missing now: a firing one carries over, so an upgrade posts no false CLEARED.
  if (out.alerts.usb_backup) { out.alerts.offhost_copy_missing ??= out.alerts.usb_backup; delete out.alerts.usb_backup; }
  if (isObj(raw.containers)) {
    for (const [service, c] of Object.entries(raw.containers)) { const fixed = normalizeContainer(service, c, log); if (fixed) out.containers[service] = fixed; }
  } else if ('containers' in raw) log('state field "containers" had the wrong type and was reset');
  return out;
}

const readFileOrNull = path => { try { return readFileSync(path, 'utf8'); } catch { return null; } };
const stderrLog = message => process.stderr.write(`Watch: ${message}\n`);
export function loadState(state, now, readText = readFileOrNull, log = stderrLog) {
  const text = readText(statePath(state));
  if (text === null) return freshState(now);
  try { return normalizeState(JSON.parse(text), now, log); } catch { log('the state file is not valid JSON; starting fresh'); return freshState(now); }
}

// Temporary file in the same directory, mode 0600, flushed, then renamed over the old file.
export function writeFileAtomic(path, text, api = { openSync, writeSync, fsyncSync, closeSync, renameSync, unlinkSync }) {
  const tmp = `${path}.${process.pid}.tmp`;
  let fd;
  try {
    fd = api.openSync(tmp, 'w', 0o600);
    api.writeSync(fd, text);
    api.fsyncSync(fd);
    api.closeSync(fd); fd = undefined;
    api.renameSync(tmp, path);
  } catch (error) {
    if (fd !== undefined) { try { api.closeSync(fd); } catch { /* already closed */ } }
    try { api.unlinkSync(tmp); } catch { /* nothing to remove */ }
    throw error;
  }
}
// Two processes write this file: the 5-minute checker (`run`) and the daily pass (`daily`, hours long). Each owns its keys
// and, when it saves, takes the other's from the file as it is then, so neither undoes what the other wrote meanwhile.
// The read, the merge and the rename (with its fsync, which can take seconds while a backup is writing) happen under a lock
// file, config/watch-state.lock, made with O_EXCL: without it a save that read the file just before the other process renamed
// its own would write the old values of the other's keys back (a lost `dailyRunning` clear blocks the next passes for 4 hours;
// a lost alert mark posts a message twice). The holder's pid is in the file; a lock whose process is gone, or that is older
// than stateLockStaleMs, is taken over. A save that cannot get the lock in stateLockWaitMs, or where no lock file can be made,
// goes ahead without it: monitoring must not stop because of a lock file.
export const stateLockPath = state => join(state, 'config/watch-state.lock');
const sleepSync = ms => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
function lockIsStale(path, staleMs) {
  try {
    if (Date.now() - lstatSync(path).mtimeMs > staleMs) return true;
    const pid = Number.parseInt(readFileSync(path, 'utf8'), 10);
    if (Number.isInteger(pid) && pid > 0) { try { process.kill(pid, 0); } catch (error) { return error.code === 'ESRCH'; } }
    return false;
  } catch { return false; }   // gone or unreadable: the next attempt takes it or waits
}
export function withStateLock(state, fn, { waitMs = LIMITS.stateLockWaitMs, staleMs = LIMITS.stateLockStaleMs, sleep = sleepSync } = {}) {
  const path = stateLockPath(state);
  const started = Date.now();
  let held = false;
  for (;;) {
    try {
      const fd = openSync(path, 'wx', 0o600);
      held = true;
      try { writeSync(fd, `${process.pid}\n`); } finally { closeSync(fd); }
      break;
    } catch (error) {
      if (held || error.code !== 'EEXIST') break;   // no lock file is possible here (read-only, no directory): go ahead without one
    }
    if (lockIsStale(path, staleMs)) { try { unlinkSync(path); } catch { /* the other process was quicker */ } continue; }
    if (Date.now() - started >= waitMs) break;
    sleep(25);
  }
  try { return fn(); } finally { if (held) { try { unlinkSync(path); } catch { /* already taken over */ } } }
}
// For this release the state file also carries the keys of the checker before the delivery layer, mirrored from `delivery`
// (lastPostError, lastHeartbeat, lastSensorPostError, lastSensorHeartbeat) and the old `via` values ('sensor' for the sensors
// audience), so a rollback, or an old-code daily pass running while this one saves, keeps the heartbeat timing, the errors and
// the alert routing. The loader prefers `delivery` and only reads these when it is missing. The mirror can go in a later release.
export function withOldKeys(persisted) {
  const facility = persisted.delivery?.[TARGET_IDS.facility];
  const sensors = persisted.delivery?.[TARGET_IDS.sensors];
  const out = {
    ...persisted, lastPostError: facility?.lastError ?? null, lastHeartbeat: facility?.lastHeartbeat ?? null,
    alerts: Object.fromEntries(Object.entries(persisted.alerts ?? {}).map(([id, a]) => [id, a.via === 'sensors' ? { ...a, via: 'sensor' } : a])),
  };
  // The old loader rejects a null lastSensorPostError, so the sensor keys are written only when they hold something.
  if (sensors?.lastError) out.lastSensorPostError = sensors.lastError;
  if (sensors?.lastHeartbeat != null) out.lastSensorHeartbeat = sensors.lastHeartbeat;
  return out;
}
export const DAILY_KEYS = ['lastDailyRun', 'dailyAttempt', 'dailyRunning', 'dailySkipped'];
// `claim(other, ours)` is called under the lock with the state as it is on disk (null when there is none), before `ours` replaces it: it may change
// `ours`, and `data` in place, so of two runs at the same time only one takes what is to be posted (keepEnded).
export function saveState(state, data, api, { daily = false, readText = readFileOrNull, lock = {}, claim = null } = {}) {
  const { muteUntil, mutes, ...persisted } = data;
  withStateLock(state, () => {
    let other = null;
    const onDisk = readText(statePath(state));
    if (onDisk !== null) {
      try {
        other = normalizeState(JSON.parse(onDisk), 0, () => {});
        for (const key of Object.keys(persisted)) if (DAILY_KEYS.includes(key) !== daily) persisted[key] = other[key];
      } catch { /* an unreadable file is replaced by ours */ }
    }
    claim?.(other, persisted);
    writeFileAtomic(statePath(state), `${JSON.stringify(withOldKeys(persisted), null, 2)}\n`, api);
  }, lock);
}

// Mutes are changed by the mute command while a run is going, so they have a file of their own: a mute never
// rolls back the run state, and a run never overwrites a mute.
export function loadMutes(state, readText = readFileOrNull) {
  const empty = { muteUntil: null, mutes: {} };
  try {
    const json = JSON.parse(readText(mutesPath(state)) ?? 'null');
    if (!isObj(json)) return empty;
    const ids = isObj(json.ids) ? Object.fromEntries(Object.entries(json.ids).filter(([, until]) => isNum(until))) : {};
    return { muteUntil: isNum(json.all) ? json.all : null, mutes: ids };
  } catch { return empty; }
}
export function saveMutes(state, { muteUntil, mutes }, api) {
  writeFileAtomic(mutesPath(state), `${JSON.stringify({ all: muteUntil, ids: mutes }, null, 2)}\n`, api);
}

// ---------------------------------------------------------------- dependencies
// Runs a command in its own process group and, on a timeout, ends the whole group (TERM, then KILL after 2 minutes).
export function runGroup(command, args, { timeoutMs = 30000, env, killGraceMs = 2 * MIN } = {}) {
  return new Promise(done => {
    const child = spawn(command, args, { detached: true, stdio: ['ignore', 'pipe', 'pipe'], env: env ?? process.env });
    let stdout = '';
    let stderr = '';
    let timedOut = false;
    const tail = (text, chunk) => (text + chunk).slice(-65536);
    const signalGroup = signal => { try { process.kill(-child.pid, signal); } catch { /* already gone */ } };
    child.stdout.on('data', chunk => { stdout = tail(stdout, chunk); });
    child.stderr.on('data', chunk => { stderr = tail(stderr, chunk); });
    const kill = setTimeout(() => {
      timedOut = true;
      signalGroup('SIGTERM');
      setTimeout(() => signalGroup('SIGKILL'), killGraceMs).unref();
    }, timeoutMs);
    child.on('error', error => { clearTimeout(kill); done({ status: 127, stdout, stderr: String(error.message), timedOut }); });
    child.on('close', code => { clearTimeout(kill); done({ status: code ?? 1, stdout, stderr, timedOut }); });
  });
}

export function defaultDeps(env = process.env) {
  const state = env.WAREHOUSE_STATE_DIR;
  if (!state || !state.startsWith('/')) throw new Error('Set WAREHOUSE_STATE_DIR to the absolute installed operator state path.');
  return {
    state, root: checkoutRoot, env,
    now: () => Date.now(),
    run: (command, args, { timeoutMs = 30000, env: runEnv, input } = {}) => {
      const r = spawnSync(command, args, { encoding: 'utf8', timeout: timeoutMs, maxBuffer: 64 * 1024 * 1024, input, stdio: [input === undefined ? 'ignore' : 'pipe', 'pipe', 'pipe'], env: runEnv ?? process.env });
      return { status: r.status ?? (r.error ? 127 : 1), stdout: r.stdout ?? '', stderr: r.stderr ?? (r.error ? String(r.error.message) : '') };
    },
    runGroup,
    readText: readFileOrNull,
    statfs: path => statfsSync(path),
    fetch: (url, options) => fetch(url, options),
    post: (url, text) => postSlackMessage(url, text),
    proc: '/proc', cgroup: '/sys/fs/cgroup',
    // The host's IPv4 addresses (the LAN fallback check), replaceable for tests.
    interfaces: () => readHostInterfaces(env),
    usbEtc: env.WAREHOUSE_USB_BACKUP_ETC || '/etc',
    // Under WSL2 the Windows drive is probed through a child process with a timeout (checkDisks, checkRestoreSpace).
    driveStatfs: statfsWithTimeout,
    usbLibexec: env.WAREHOUSE_USB_BACKUP_LIBEXEC || '/usr/local/libexec',
    unitDir: env.WAREHOUSE_WATCH_UNIT_DIR || '/etc/systemd/system',
    nodeVersion: process.version,
    dailyAt: env.WAREHOUSE_WATCH_DAILY_AT || DEFAULT_DAILY_AT,
    heartbeatAt: env.WAREHOUSE_WATCH_HEARTBEAT_AT || DEFAULT_HEARTBEAT_AT,
  };
}

// The alerts that go to the sensors audience: the sensor readings and the sensor-bridge container's own faults.
export const isSensorAlert = id => id === 'sensors_stale' || id === 'check_error:sensors_stale'
  || /^(sensor_range|sensor_silent):/.test(id) || id === 'sensor_dropped' || id === 'check_error:sensor_alerts' || id === 'check_error:sensor_dropped'
  || /^(service_down|container_restarts|container_oom|container_memory):sensor-bridge$/.test(id);

// ---------------------------------------------------------------- context
// `index` and not `.State.Health`: some docker CLIs run the template on the decoded JSON map and stop with
// "map has no entry for key Health" for a container without a healthcheck (seen on the CI runner).
const INSPECT_FORMAT = [
  '{{.Id}}', '{{index .Config.Labels "com.docker.compose.service"}}', '{{.State.Status}}',
  '{{with index .State "Health"}}{{index . "Status"}}{{end}}', '{{.RestartCount}}', '{{.State.OOMKilled}}', '{{.State.StartedAt}}',
  '{{index .Config.Labels "com.docker.compose.oneoff"}}',
].join('|');

export function makeContext(deps, data) {
  const ctx = { ...deps, data, memo: {} };
  // What this run knows of the sensors' ended excursions on disk (keepEnded): its name, `through` as last read or written, the sensors another run
  // has changed, and those it holds while it posts.
  Object.assign(ctx, { runId: randomUUID(), endedOnDisk: { ...data.sensorsEnded?.through }, endedMoved: new Set(), endedPosting: {} });
  // The alert channels of this installation (notify.mjs), read once; their secret addresses; the local record of deliveries.
  ctx.targets = () => (ctx.memo.targets ??= loadTargets(deps.state));
  ctx.secrets = () => secretsOf(ctx.targets());
  // "vX.Y.Z is available (this facility runs vA.B.C)" or null (scripts/release-check.mjs): information for the daily status, never an alert.
  ctx.releaseLine = () => (deps.releaseLine ?? (() => releaseLine({ root: deps.root, state: deps.state, run: deps.run, now: deps.now,
    fetchJson: (url, options) => fetchGithubJson(url, { ...options, fetchImpl: deps.fetch }) })))();
  ctx.alertLog = () => (ctx.memo.alertLog ??= deps.alertLog ?? createAlertLog(deps.state, { now: deps.now, warn: message => (deps.log ?? stderrLog)(message) }));
  ctx.env_ = () => (ctx.memo.env ??= (() => { try { return readEnv(join(deps.state, 'config/compose.env')); } catch { return {}; } })());
  ctx.compose = (args, opts) => deps.run('bash', [join(deps.root, 'scripts/compose.sh'), ...args], opts);
  // The services this installation's compose file runs by default (profile services are not expected).
  ctx.expectedServices = () => {
    if (ctx.memo.expected) return ctx.memo.expected;
    const r = ctx.compose(['config', '--services']);
    const names = r.stdout.split('\n').map(s => s.trim()).filter(s => /^[a-z0-9][a-z0-9_-]*$/.test(s));
    if (r.status !== 0 || !names.length) throw new Error(`compose config --services failed: ${clip(r.stderr.trim(), 200)}`);
    return (ctx.memo.expected = names);
  };
  // Every container of the project, profile services included; one-off containers (compose run) are left out.
  ctx.containers = () => {
    if (ctx.memo.containers) return ctx.memo.containers;
    const ps = ctx.compose(['--profile', '*', 'ps', '-a', '-q']);
    if (ps.status !== 0) throw new Error(`compose ps failed: ${clip(String(ps.stderr ?? '').trim(), 200)}`);
    const ids = ps.stdout.split('\n').map(s => s.trim()).filter(s => /^[a-f0-9]{12,64}$/.test(s));
    const list = [];
    if (ids.length) {
      const inspected = deps.run('docker', ['inspect', '--format', INSPECT_FORMAT, ...ids]);
      // A container removed between `ps` and `inspect` (a finished `compose run --rm`) only makes inspect
      // report "No such object" for that id; any other error fails the check.
      const stderr = String(inspected.stderr ?? '').trim();
      const otherErrors = stderr.split('\n').filter(l => l.trim() && !/No such (object|container)/i.test(l));
      if (inspected.status !== 0 && (otherErrors.length || !stderr)) {
        throw new Error(`docker inspect failed: ${clip(stderr, 200)}`);
      }
      for (const line of inspected.stdout.split('\n')) {
        const [id, service, status, health, restarts, oom, startedAt, oneoff] = line.trim().split('|');
        if (!id || !service || oneoff === 'True') continue;
        list.push({ id, service, status, health, restartCount: Number(restarts) || 0, oomKilled: oom === 'true', startedAt });
      }
    }
    return (ctx.memo.containers = list);
  };
  return ctx;
}
const result = (check, id, ok, summary, detail = '', extra = {}) => ({ check, id, ok, summary, detail, ...extra });

// ---------------------------------------------------------------- host
function parseCpu(text) {
  const line = String(text).split('\n').find(l => l.startsWith('cpu '));
  if (!line) throw new Error('no cpu line in /proc/stat');
  const n = line.trim().split(/\s+/).slice(1).map(Number);
  const total = n.slice(0, 8).reduce((a, b) => a + (b || 0), 0);
  return { total, idle: (n[3] || 0) + (n[4] || 0) };
}
export function checkCpu(ctx) {
  const sample = { ...parseCpu(ctx.readText(join(ctx.proc, 'stat'))), at: ctx.now() };
  const prev = ctx.data.cpu;
  ctx.data.cpu = sample;
  if (!prev || sample.at - prev.at > 30 * MIN || sample.at < prev.at || sample.total <= prev.total) {
    return [result('cpu', 'cpu_high', true, 'CPU usage normal')];
  }
  const busy = 100 * (1 - (sample.idle - prev.idle) / (sample.total - prev.total));
  return [result('cpu', 'cpu_high', !(busy > LIMITS.cpuPercent), `CPU usage ${busy.toFixed(0)}% (limit ${LIMITS.cpuPercent}%)`, 'Averaged since the previous run.')];
}
export function checkMemory(ctx) {
  const lines = String(ctx.readText(join(ctx.proc, 'meminfo'))).split('\n');
  const m = Object.fromEntries(lines.map(l => l.match(/^(\w+):\s+(\d+)/)).filter(Boolean).map(x => [x[1], Number(x[2])]));
  if (!m.MemTotal || m.MemAvailable === undefined) throw new Error('no MemTotal/MemAvailable in /proc/meminfo');
  const used = 100 * (1 - m.MemAvailable / m.MemTotal);
  return [result('memory', 'memory_high', !(used > LIMITS.memoryPercent), `Memory usage ${used.toFixed(0)}% (limit ${LIMITS.memoryPercent}%)`)];
}
// Under WSL2 "/" is the filesystem inside ext4.vhdx and shows its virtual size (about 1 TB); what limits it is the free space of the
// Windows drive that holds that file. Null when the host is not WSL; { drive, free, percent } when the drive was read; { drive, error }
// when it was not (not a Windows mount, a failure or a timeout): the host is WSL and its limiting disk is unknown.
function wslDrive(ctx) {
  if (!isWsl(ctx.readText, ctx.proc)) return null;
  const drive = vhdxDrive(ctx.env ?? {}, ctx.env_());
  try { return { drive, ...driveSpace(drive, { readText: ctx.readText, procDir: ctx.proc, statfs: ctx.driveStatfs ?? ctx.statfs }) }; } catch (e) { return { drive, error: clip(String(e.message ?? e), 200) }; }
}
const gibText = bytes => (bytes / 1024 ** 3).toFixed(1);
const unescapeMount = s => s.replace(/\\([0-7]{3})/g, (_, o) => String.fromCharCode(parseInt(o, 8)));
export function checkDisks(ctx) {
  const free = path => { const s = ctx.statfs(path); return 100 * Number(s.bavail) / Number(s.blocks); };
  const out = [];
  const root = free('/');
  out.push(result('disk', 'disk_root_low', !(root < LIMITS.diskRootFreePercent), `Disk space on / ${root.toFixed(0)}% free (limit ${LIMITS.diskRootFreePercent}%)`));
  const vhdx = wslDrive(ctx);
  if (vhdx?.error) {
    out.push(result('disk', 'disk_vhdx_drive_low', false,
      `Cannot read the free space of ${vhdx.drive}, the Windows drive that holds the WSL virtual disk (${vhdx.error})`,
      'On a Windows host the disk that fills up is that drive, not "/", and without a reading it cannot be watched. If the distro is on another drive, set VHDX_DRIVE=<its mount point> in config/compose.env: docs/OPERATOR_INSTALL.md, "Windows host (Ubuntu in WSL2)", "Watch the Windows drive".'));
  } else if (vhdx) {
    const low = vhdx.free < MIN_VHDX_DRIVE_FREE_BYTES || vhdx.percent < MIN_VHDX_DRIVE_FREE_PERCENT;
    out.push(result('disk', 'disk_vhdx_drive_low', !low,
      `Windows drive ${vhdx.drive}, which holds the WSL virtual disk, has ${gibText(vhdx.free)} GiB free (${vhdx.percent.toFixed(0)}%; limit ${gibText(MIN_VHDX_DRIVE_FREE_BYTES)} GiB and ${MIN_VHDX_DRIVE_FREE_PERCENT}%)`,
      'The virtual disk grows on this Windows drive and PostgreSQL stops when the drive is full, although "/" still shows free space. Free space on the Windows drive: docs/OPERATOR_INSTALL.md, "Windows host (Ubuntu in WSL2)", "Watch the Windows drive".'));
  }
  const mounts = String(ctx.readText(join(ctx.proc, 'mounts')) ?? '').split('\n').map(l => l.split(' ')).filter(p => p.length >= 3);
  const seen = new Set(mounts.filter(p => unescapeMount(p[1]) === '/').map(p => p[0]));
  for (const [dev, mp, type, opts = ''] of mounts) {
    const path = unescapeMount(mp);
    if (path === '/' || !['ext4', 'xfs', 'btrfs'].includes(type) || seen.has(dev) || path.startsWith('/var/lib/docker/')) continue;
    // The stack cannot fill a read-only mount (WSL mounts full images read-only), so its free space does not matter.
    // Skipped before seen.add so a read-only mount does not hide a later read-write mount of the same device.
    if (opts.split(',').includes('ro')) continue;
    seen.add(dev);
    let pct;
    try { pct = free(path); } catch { continue; }   // a mount that vanished or cannot be read must not stop the other checks
    out.push(result('disk', `disk_low:${path}`, !(pct < LIMITS.diskOtherFreePercent), `Disk space on ${path} ${pct.toFixed(0)}% free (limit ${LIMITS.diskOtherFreePercent}%)`));
  }
  return out;
}

// ---------------------------------------------------------------- database
const DB_SQL = `SELECT (SELECT count(*) FROM pg_stat_activity WHERE backend_type='client backend'),
  COALESCE((SELECT floor(max(extract(epoch FROM now()-xact_start))) FROM pg_stat_activity WHERE xact_start IS NOT NULL AND backend_type='client backend' AND pid<>pg_backend_pid()),0),
  COALESCE((SELECT blks_hit FROM pg_stat_database WHERE datname='postgres'),0),
  COALESCE((SELECT blks_read FROM pg_stat_database WHERE datname='postgres'),0),
  COALESCE((SELECT sum(n_dead_tup) FROM pg_stat_user_tables),0),
  (SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a USING (pid) WHERE l.locktype='advisory' AND NOT l.granted AND l.classid=0 AND l.objid=71040 AND l.objsubid=1 AND a.backend_type='client backend')`;
// The sixth column counts the sessions waiting for advisory lock 71040, the lock that serializes stock-changing work (GRN, dispatch,
// document numbers): pg_advisory_xact_lock(71040) shows in pg_locks as classid 0, objid 71040, objsubid 1.
// Asked once a run: every check that reads the database needs the answer.
export const databaseReady = ctx => (ctx.memo.databaseReady ??= ctx.compose(['exec', '-T', 'db', 'pg_isready', '-U', 'supabase_admin', '-d', 'postgres']).status === 0);
// The cache hit ratio of the time since it was last judged: at least an hour, and longer until cacheMinBlocks were read. The counters of
// PostgreSQL run on over a normal restart, so their total would hide a change for months. Not judged (the alert stays as it is), with a new
// start of the count: a first run, counters that went back, a database started within that time (its cache was empty), and the time an
// operator command holds the lock (the backup reads every table from disk once).
function cacheHit(ctx, hit, read) {
  const now = ctx.now();
  const prev = ctx.data.dbCache;
  const open = result('database', 'db_cache_hit_low', true, 'Cache hit ratio not judged in this run', '', { hold: true });
  if (lockIsHeld(ctx)) { ctx.data.dbCache = null; return open; }
  const restarted = prev && Date.parse(ctx.data.containers?.db?.startedAt ?? '') > prev.at;
  if (!prev || now < prev.at || hit < prev.hit || read < prev.read || restarted) { ctx.data.dbCache = { hit, read, at: now }; return open; }
  const hits = hit - prev.hit;
  const blocks = hits + read - prev.read;
  if (now - prev.at < LIMITS.cacheWindowMs || blocks < LIMITS.cacheMinBlocks) return open;
  ctx.data.dbCache = { hit, read, at: now };
  const ratio = hits / blocks;
  return result('database', 'db_cache_hit_low', !(ratio < LIMITS.cacheHitRatio),
    `Cache hit ratio ${(ratio * 100).toFixed(1)}% in the last ${ageText((now - prev.at) / 1000)} (limit ${LIMITS.cacheHitRatio * 100}%)`);
}
export function checkDatabase(ctx) {
  if (!databaseReady(ctx)) return [result('database', 'postgres_down', false, 'PostgreSQL is not responding', 'pg_isready failed.')];
  const q = ctx.compose(['exec', '-T', '-e', 'PGOPTIONS=-c statement_timeout=10000', 'db', 'psql', '-X', '-qAt', '-F', '|',
    '-v', 'ON_ERROR_STOP=1', '-U', 'supabase_admin', '-d', 'postgres', '-c', DB_SQL]);
  if (q.status !== 0) throw new Error(`database query failed: ${clip(q.stderr.trim(), 200)}`);
  const v = q.stdout.trim().split('\n').pop().split('|').map(Number);
  if (v.length !== 6 || v.some(Number.isNaN)) throw new Error('unexpected database query output');
  const [conns, txAge, hit, read, dead, waiters] = v;
  return [
    result('database', 'postgres_down', true, 'PostgreSQL responds'),
    result('database', 'db_connections_high', !(conns > LIMITS.dbConnections), `${conns} client connections (limit ${LIMITS.dbConnections})`),
    // The old stack had a 60 s "slow query" rule and a 300 s "long transaction" rule on the same number. 60 s is
    // normal for a report or a restore tool, so only the 300 s rule is kept: it is the one worth waking someone for.
    result('database', 'db_long_transaction', !(txAge > LIMITS.txSeconds), `Oldest transaction ${txAge} s (limit ${LIMITS.txSeconds} s)`),
    cacheHit(ctx, hit, read),
    // Stock-changing requests queue behind one transaction that holds the lock for too long: the app then shows slow or timed-out saves.
    result('database', 'db_lock_waiters', !(waiters >= LIMITS.lockWaiters), `${waiters} sessions waiting for the stock lock (limit ${LIMITS.lockWaiters})`, 'Sessions queue behind a transaction that holds advisory lock 71040 (GRN, dispatch and numbering work); see docs/MONITORING.md.'),
    result('database', 'db_dead_tuples_high', !(dead > LIMITS.deadTuples), `${dead} dead tuples (limit ${LIMITS.deadTuples}); consider VACUUM`),
  ];
}

// ---------------------------------------------------------------- containers
function cgroupDir(ctx, id) {
  for (const dir of [join(ctx.cgroup, 'system.slice', `docker-${id}.scope`), join(ctx.cgroup, 'docker', id)]) {
    if (ctx.readText(join(dir, 'memory.current')) !== null) return dir;
  }
  return null;
}

// OOM events Docker recorded since the previous run, per compose service: a restart or a recreate starts a new
// cgroup whose counter begins again at zero, but the event stream does not lose them.
function oomEvents(ctx) {
  if (ctx.memo.oom) return ctx.memo.oom;
  const now = ctx.now();
  const found = [];
  const project = ctx.env_().WAREHOUSE_PROJECT_NAME;
  const since = Math.floor(Math.max(ctx.data.lastRunAt ?? now, now - 6 * HOUR) / 1000);
  const until = Math.floor(now / 1000);
  if (project && since < until) {
    const r = ctx.run('docker', ['events', '--since', String(since), '--until', String(until), '--filter', 'event=oom',
      '--filter', `label=com.docker.compose.project=${project}`, '--format', '{{json .}}'], { timeoutMs: 20000 });
    if (r.status === 0) {
      for (const line of r.stdout.split('\n')) {
        try {
          const e = JSON.parse(line);
          const service = e.Actor?.Attributes?.['com.docker.compose.service'];
          if (service && isNum(e.time)) found.push({ service, time: e.time });
        } catch { /* not an event line */ }
      }
    }
  }
  return (ctx.memo.oom = found);
}

function memoryFromStats(ctx, containers) {
  if (ctx.memo.stats) return ctx.memo.stats;
  const stats = new Map();
  const r = ctx.run('docker', ['stats', '--no-stream', '--format', '{{.ID}}|{{.MemPerc}}', ...containers.map(c => c.id)], { timeoutMs: 30000 });
  if (r.status === 0) {
    for (const line of r.stdout.split('\n')) {
      const [id, pct] = line.trim().split('|');
      const value = Number.parseFloat(pct);
      if (id && Number.isFinite(value)) stats.set(id, value / 100);
    }
  }
  ctx.memo.stats = { ok: r.status === 0, stats };
  return ctx.memo.stats;
}

// covered: true when this container's new start is part of a whole-stack restart (see track).
function trackOne(ctx, c, now, covered = false) {
  const prev = ctx.data.containers[c.service];
  const st = prev ?? { restartCount: c.restartCount, startedAt: c.startedAt, events: [], oomKill: null, lastOom: null, oomStart: null, lastOomEvent: null };
  st.events = (st.events ?? []).filter(t => now - t < HOUR);
  // A new container id or start time means a new cgroup: its counters start again, so the baseline is dropped.
  const renewed = Boolean(prev) && (prev.id !== c.id || prev.startedAt !== c.startedAt);
  if (prev) {
    if (c.restartCount > prev.restartCount) for (let i = 0; i < c.restartCount - prev.restartCount; i++) st.events.push(now);
    else if (c.startedAt !== prev.startedAt && !covered) st.events.push(now);
  }
  if (renewed) st.oomKill = null;
  st.id = c.id; st.restartCount = c.restartCount; st.startedAt = c.startedAt;
  for (const e of oomEvents(ctx)) {
    if (e.service !== c.service || e.time <= (st.lastOomEvent ?? 0)) continue;
    st.lastOomEvent = e.time;
    st.lastOom = now;
  }
  const dir = cgroupDir(ctx, c.id);
  let memoryRatio = null;
  if (dir) {
    const events = ctx.readText(join(dir, 'memory.events')) ?? '';
    const kills = Number((events.match(/^oom_kill\s+(\d+)/m) ?? [])[1]);
    if (Number.isFinite(kills)) {
      if (st.oomKill !== null && kills > st.oomKill) st.lastOom = now;
      st.oomKill = kills;
    }
    const max = (ctx.readText(join(dir, 'memory.max')) ?? 'max').trim();
    const current = Number((ctx.readText(join(dir, 'memory.current')) ?? '').trim());
    const inactive = Number(((ctx.readText(join(dir, 'memory.stat')) ?? '').match(/^inactive_file\s+(\d+)/m) ?? [])[1]) || 0;
    if (max !== 'max' && Number(max) > 0 && Number.isFinite(current)) memoryRatio = (current - inactive) / Number(max);
  }
  // Docker's own OOMKilled flag (kept until the container is recreated) is a third signal.
  if (prev && c.oomKilled && st.oomStart !== c.startedAt) st.lastOom = st.lastOom ?? now;
  if (c.oomKilled) st.oomStart = c.startedAt;
  ctx.data.containers[c.service] = st;
  return { c, st, memoryRatio, noCgroup: dir === null };
}

// The time (ms, the newest StartedAt) of the whole-stack restart this run sees, else null. A whole-stack restart is: at least two
// running containers with a stored history, every one of them with a new StartedAt, those StartedAt values within stackRestartSpanMs
// of each other, and (when the expected default-profile services are known) more than half of those services running, so a stack of
// which most is exited or missing is not called a restart. A container whose RestartCount went up is left out of the span (it is
// counted through its counter whatever else happens, so a crash loop cannot hide a stack restart or be hidden by one); a single
// container or a subset restarting is not a whole-stack restart.
export function wholeStackRestart(containers, stored, expected = null) {
  const running = containers.filter(c => c.status === 'running' && stored[c.service]);
  const changed = running.filter(c => c.startedAt !== stored[c.service].startedAt);
  if (changed.length < 2 || changed.length !== running.length) return null;
  if (expected && expected.length && containers.filter(c => c.status === 'running' && expected.includes(c.service)).length * 2 <= expected.length) return null;
  const times = changed.filter(c => !(c.restartCount > stored[c.service].restartCount)).map(c => Date.parse(c.startedAt));
  if (times.length < 2 || times.some(Number.isNaN)) return null;
  return Math.max(...times) - Math.min(...times) <= LIMITS.stackRestartSpanMs ? Math.max(...times) : null;
}
export const isWholeStackRestart = (...args) => wholeStackRestart(...args) !== null;

// One pass over the containers shared by the three container checks; keeps per-service history in the state.
function track(ctx) {
  if (ctx.memo.tracked) return ctx.memo.tracked;
  const now = ctx.now();
  const containers = ctx.containers();
  let expected = null;
  try { expected = ctx.expectedServices(); } catch { /* the services check reports it; the majority rule is then skipped */ }
  // Whole-stack restarts are kept as a list of times (pruned to the last hour like a container's events) for stack_restarts.
  const stack = (ctx.data.stackRestarts = (Array.isArray(ctx.data.stackRestarts) ? ctx.data.stackRestarts : []).filter(t => isNum(t) && now - t < HOUR));
  const at = wholeStackRestart(containers, ctx.data.containers, expected);
  if (at !== null) stack.push(Math.min(at, now));
  const last = stack.length ? Math.max(...stack) : null;
  // A start is covered when this run sees the whole stack restart, or when it lies within the span of the last recorded one.
  const covered = c => at !== null || (last !== null && Math.abs(Date.parse(c.startedAt) - last) <= LIMITS.stackRestartSpanMs);
  const out = containers.map(c => trackOne(ctx, c, now, covered(c)));
  // cgroup v1 or rootless Docker: the cgroup files cannot be read, so ask Docker for the memory share.
  const blind = out.filter(t => t.noCgroup);
  ctx.memo.memoryUnavailable = false;
  if (blind.length) {
    const { ok, stats } = memoryFromStats(ctx, blind.map(t => t.c));
    if (!ok) ctx.memo.memoryUnavailable = true;
    for (const t of blind) t.memoryRatio = stats.get(t.c.id) ?? stats.get(t.c.id.slice(0, 12)) ?? null;
  }
  return (ctx.memo.tracked = out);
}
export const checkContainerOom = ctx => track(ctx).map(({ c, st }) => {
  const recent = st.lastOom !== null && ctx.now() - st.lastOom < LIMITS.oomHoldMs;
  const detail = recent ? `OOM event at ${new Date(st.lastOom).toISOString()}.` : '';
  return result('container_oom', `container_oom:${c.service}`, !recent, `Container ${c.service} was killed for lack of memory`, detail, { immediate: true });
});
export const checkContainerRestarts = ctx => track(ctx).map(({ c, st }) => result('container_restarts', `container_restarts:${c.service}`,
  !(st.events.length > LIMITS.restartsPerHour), `Container ${c.service} restarted ${st.events.length} times in the last hour (limit ${LIMITS.restartsPerHour})`));
export function checkStackRestarts(ctx) {
  track(ctx);
  const n = ctx.data.stackRestarts.length;
  return [result('stack_restarts', 'stack_restarts', !(n > LIMITS.restartsPerHour),
    `The whole stack restarted ${n} times in the last hour (limit ${LIMITS.restartsPerHour})`, 'The host, WSL or Docker keeps restarting.')];
}
export function checkContainerMemory(ctx) {
  const tracked = track(ctx);
  const out = tracked.filter(t => t.memoryRatio !== null).map(({ c, memoryRatio }) => result('container_memory', `container_memory:${c.service}`,
    !(memoryRatio > LIMITS.containerMemoryRatio), `Container ${c.service} uses ${(memoryRatio * 100).toFixed(0)}% of its memory limit (limit ${LIMITS.containerMemoryRatio * 100}%)`));
  if (ctx.memo.memoryUnavailable) {
    // One result that never alerts: the host does not allow this check, which `status` shows.
    ctx.data.memoryNote = 'container memory check unavailable (no readable cgroup and docker stats failed)';
    out.push(result('container_memory', 'container_memory_check', true, 'Container memory check unavailable', ctx.data.memoryNote));
  } else ctx.data.memoryNote = null;
  return out;
}
export function checkServices(ctx) {
  const by = new Map();
  for (const c of ctx.containers()) if (!by.has(c.service) || c.status === 'running') by.set(c.service, c);
  // Only the default-profile services are expected: a profile service (supavisor, cups, sensor-bridge) that is not
  // running is not missing; one that runs but is unhealthy is reported through the container checks and below.
  const wanted = [...ctx.expectedServices(), ...OPTIONAL_SERVICES.filter(name => by.has(name) && !ctx.expectedServices().includes(name))];
  return wanted.map(name => {
    const c = by.get(name);
    const state = c ? `${c.status}${c.health ? ` ${c.health}` : ''}` : 'missing';
    // "starting" is normal for a while after a (re)start; the checker runs seconds after a boot when its timer slot was missed.
    // Only the 5-minute checker sets ctx.startingGrace; health, doctor and the daily gate keep counting "starting" as failing. No
    // grace for a container that restarted in the last hour (a crash loop restarts before its healthcheck can fail), nor for a start
    // time far in the future (the clock moved back; a little skew is allowed).
    const age = c ? ctx.now() - Date.parse(c.startedAt) : NaN;
    const starting = c?.health === 'starting';
    const inWindow = age > -MIN && age < LIMITS.startingGraceMs;
    const restarted = ctx.startingGrace && starting && inWindow && (track(ctx).find(t => t.c.service === name)?.st.events.length ?? 0) > 0;
    const young = Boolean(ctx.startingGrace) && starting && inWindow && !restarted;
    const ok = Boolean(c) && c.status === 'running' && (young || !['unhealthy', 'starting'].includes(c.health));
    let detail = '';
    if (ctx.startingGrace && starting && !young) detail = restarted ? 'It restarted in the last hour, so the start-up grace period does not apply.' : `Still starting more than ${LIMITS.startingGraceMs / MIN} minutes after it started.`;
    return result('services', `service_down:${name}`, ok, `Service ${name} is ${state}`, detail, { running: c?.status === 'running' });
  });
}

// ---------------------------------------------------------------- API
async function getJson(ctx, url) {
  const response = await ctx.fetch(url, { signal: AbortSignal.timeout(15000), redirect: 'error' });
  if (!response.ok) throw new Error(`HTTP ${response.status}`);
  return response.json();
}
export async function checkApiLocal(ctx) {
  const port = gatewayPortText(ctx.env_());
  if (!/^\d+$/.test(port ?? '')) throw new Error('GATEWAY_HTTP_PORT is not set in compose.env');
  try { await getJson(ctx, `http://127.0.0.1:${port}/functions/v1/get-public-config`); return [result('api_local', 'api_down', true, 'API gateway answers')]; }
  catch (error) { return [result('api_local', 'api_down', false, 'API gateway is not answering on this host', error.message)]; }
}
// WH-18: PostgREST has no health check of its own (`postgrest --ready` needs server-host=localhost, which would cut off the gateway, and the
// image has no shell or curl), and get-public-config is answered by the functions, not by REST. So REST is probed through the gateway with the
// anonymous RPC get_public_config and the anon key of compose.env, like the other local API probe (`rest_down`, after two failing runs). Down is: no
// answer in 15 s, a refused connection, or a 5xx (502, 503 and 504 are the gateway saying it cannot reach REST; PostgREST's own 5xx means it
// cannot serve). Answered is any other status: 2xx, and a 4xx too (429 rate limit, 401 a key mismatch that `doctor` and `lan_http_down` report),
// because REST itself is up. Nothing of the request is put in the alert text.
export async function checkApiRest(ctx) {
  const port = gatewayPortText(ctx.env_());
  if (!/^\d+$/.test(port ?? '')) throw new Error('GATEWAY_HTTP_PORT is not set in compose.env');
  try {
    const response = await ctx.fetch(`http://127.0.0.1:${port}/rest/v1/rpc/get_public_config`, {
      method: 'POST', headers: { apikey: ctx.env_().ANON_KEY ?? '', 'Content-Type': 'application/json' }, body: JSON.stringify({ p_environment: 'production' }),
      signal: AbortSignal.timeout(15000), redirect: 'error',
    });
    if (response.status >= 500) throw new Error(`HTTP ${response.status}`);
    return [result('api_rest', 'rest_down', true, 'REST answers through the gateway')];
  } catch (error) { return [result('api_rest', 'rest_down', false, 'REST is not answering through the gateway', `${error.cause?.code ?? error.message} (docker compose logs rest)`)]; }
}
// WH-146: a local-only facility (INGRESS=local-only in compose.env) has no public address, tunnel, Slack or internet time: those checks do not
// run for it (a result list of [] clears an alert left over from before), and its alerts are written to the database for the app's banner.
export const isLocalOnly = ctx => ctx.env_().INGRESS === 'local-only';
const publicManifest = ctx => {
  const manifest = JSON.parse(ctx.readText(join(ctx.state, 'public/instance.json')) ?? 'null');
  if (!manifest?.canonicalOrigin) throw new Error('public/instance.json has no canonicalOrigin');
  return manifest;
};
export async function checkApiPublic(ctx) {
  if (isLocalOnly(ctx)) return [];
  const manifest = publicManifest(ctx);
  try {
    const json = await getJson(ctx, `${manifest.canonicalOrigin}/functions/v1/get-public-config`);
    if (json.success !== true || json.data?.instanceId !== manifest.instanceId) {
      return [result('api_public', 'public_https_down', false, 'The public address answers, but not as this installation', 'instanceId differs.')];
    }
    return [result('api_public', 'public_https_down', true, 'Public HTTPS address works')];
  } catch (error) { return [result('api_public', 'public_https_down', false, 'The public HTTPS address does not work (tunnel or DNS)', error.message)]; }
}
// The LAN fallback (scripts/lan.sh), only while it is on: the host must still have the address the container publishes on (the router
// may hand it another one: `lan_ip_changed`), and that address must answer the public configuration as this installation with the
// header that says the LAN listener answered, and must accept the installation's anon key on the REST route (probeLanKeys: get-public-config
// has no key check, and a container that was not recreated after a key rotation refuses every REST request of every phone while it is
// still green) (`lan_http_down`, after two failing runs like the other API checks). Silent while the fallback is off: nothing is returned,
// so an alert left over from before it was turned off is cleared; except `lan_default_failed` (WH-700, spec step 2): setup or an upgrade
// could not turn it on by default (scripts/lan.sh default wrote the reason), until `lan.sh on` or `lan.sh off` removes the record.
export async function checkApiLan(ctx) {
  const lan = lanSettings(ctx.env_());
  if (!lan.enabled) {
    const failed = lanDefaultFailure(ctx.readText(join(ctx.state, LAN_DEFAULT_FAILED_FILE)));
    return failed ? [result('api_lan', 'lan_default_failed', false, 'The LAN fallback could not be turned on by default', failed)] : [];
  }
  const interfaces = (ctx.interfaces ?? (() => readHostInterfaces()))();
  if (!hostHasAddress(interfaces, lan.ip)) {
    return [
      result('api_lan', 'lan_ip_changed', false, `The LAN address ${lan.ip} is no longer an address of this host`,
        `The host has ${describeAddresses(interfaces)}. Phones cannot reach ${lanOrigin(lan)} and the gateway-lan service is not started; the app keeps working over the internet. The checker moves the fallback to the new address of the same interface by itself when it can tell which one it is (lan_moved; docs/MONITORING.md, "LAN fallback"); if this alert stays, run bash scripts/lan.sh on auto (docs/TROUBLESHOOTING.md, "The app says the LAN address is unreachable").`),
      result('api_lan', 'lan_http_down', true, 'The LAN listener is not probed (its address is gone)'),
    ];
  }
  const manifest = publicManifest(ctx);
  const down = (summary, detail) => [result('api_lan', 'lan_ip_changed', true, `The host still has ${lan.ip}`), result('api_lan', 'lan_http_down', false, summary, detail)];
  try {
    const response = await ctx.fetch(`${lanOrigin(lan)}/functions/v1/get-public-config`, { signal: AbortSignal.timeout(15000), redirect: 'error' });
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    const json = await response.json();
    if (json.success !== true || json.data?.instanceId !== manifest.instanceId) return down('The LAN address answers, but not as this installation', 'instanceId differs.');
    if (response.headers?.get('x-warehouse-path') !== 'lan') return down('The LAN address answers, but not from the gateway-lan listener', 'The header X-Warehouse-Path: lan is missing.');
    const keys = await probeLanKeys(lan, ctx.env_().ANON_KEY, (url, options) => ctx.fetch(url, options));
    if (!keys.ok) return down('The LAN listener does not accept this installation\'s API key', keys.text);
    // WH-133: the probes above need no signature; every phone's request does, and the signer must be able to read keys for it.
    const signer = await probeLanSigner(lan, (url, options) => ctx.fetch(url, options));
    if (!signer.ok) return down('The LAN signer cannot check phones\' requests', signer.text);
    // WH-701: while phones are told that the network is encrypted, the signer has to encrypt.
    if (ctx.readText(join(ctx.state, STATEMENT_FILE)) !== null) {
      const sealed = await probeLanEncryption(lan, (url, options) => ctx.fetch(url, options));
      if (!sealed.ok) return down('The LAN signer does not encrypt', sealed.text);
    }
    return [result('api_lan', 'lan_ip_changed', true, `The host still has ${lan.ip}`), result('api_lan', 'lan_http_down', true, `LAN fallback answers on ${lanOrigin(lan)}`)];
  } catch (error) { return down(`The LAN fallback does not answer on ${lanOrigin(lan)}`, `${error.cause?.code ?? error.message} (bash scripts/lan.sh status)`); }
}
// `sinceMs` (an epoch time) keeps only the lines that `docker logs -t` stamped at or after it: each such line starts with an
// RFC 3339 time with nanoseconds ("2026-10-19T10:00:00.123456789Z "). A line with no readable stamp is kept (it cannot be placed).
// A line ends with the seconds and, since the request id was added to the format, a 32-hex id (docs/MONITORING.md, "Finding one request");
// a line written before that still parses.
export function parseGatewayLog(text, { sinceMs = null } = {}) {
  const rows = [];
  for (const line of text.split('\n')) {
    const m = line.match(/\[[^\]]+\] "[A-Z]+ \S+ [^"]*" (\d{3}) \d+ ([\d.]+)(?: [0-9a-f]{32})?\s*$/);
    if (!m) continue;
    if (sinceMs !== null) {
      const stamp = Date.parse((/^(\d{4}-\d{2}-\d{2}T\S+) /.exec(line) ?? [])[1] ?? '');
      if (Number.isFinite(stamp) && stamp < sinceMs) continue;
    }
    rows.push({ status: Number(m[1]), seconds: Number(m[2]) });
  }
  return rows;
}
// The gateway's last 5 minutes. `docker logs --since` is not used: on a Dev host (Docker 29.9.1) it returned no line at all for
// any window up to an hour while `--tail` and `--since 24h` worked, which would have made every rate below read "too few requests"
// for good. The last gatewayLogTail lines are read with their time stamps (-t) and cut to the window here. A gateway busier than
// about 16 requests a second fills the tail with less than 5 minutes, and the rates are then those of the newest lines.
// The LAN fallback's container (gateway-lan) writes the same log format, and its requests count in the same rates: a phone that
// is refused on the warehouse network is as much a fault as one refused through the tunnel.
export function checkApiLogs(ctx) {
  const all = ctx.containers();
  const gateways = ['gateway', 'gateway-lan'].map(name => all.find(c => c.service === name)).filter(Boolean);
  if (!gateways.length) return [];
  const rows = [];
  for (const gateway of gateways) {
    const logs = ctx.run('docker', ['logs', '-t', '--tail', String(LIMITS.gatewayLogTail), gateway.id]);
    if (logs.status !== 0) throw new Error(`docker logs failed for the ${gateway.service}`);
    rows.push(...parseGatewayLog(`${logs.stdout}\n${logs.stderr}`, { sinceMs: ctx.now() - LIMITS.gatewayLogWindowMs }));
  }
  if (rows.length < LIMITS.minRequests) {
    return [result('api_logs', 'api_error_rate_high', true, `Too few requests (${rows.length}) to judge the error rate`), result('api_logs', 'api_latency_p95_high', true, 'Too few requests to judge latency'),
      result('api_logs', 'api_429_rate_high', true, 'Too few requests to judge the rate-limit answers')];
  }
  const errors = rows.filter(r => r.status >= 500).length / rows.length;
  // 429 is the gateway's rate limit (or the function's own, such as the OTP limit): a few are normal, a share of the
  // traffic means a client or a whole Wi-Fi is being refused.
  const limited = rows.filter(r => r.status === 429).length;
  const limitedShare = limited / rows.length;
  const limitedBad = limited > LIMITS.rateLimitedCount || (rows.length >= LIMITS.rateLimitedMinRequests && limitedShare > LIMITS.rateLimitedShare);
  const sorted = rows.map(r => r.seconds).sort((a, b) => a - b);
  const p95 = sorted[Math.min(sorted.length - 1, Math.ceil(sorted.length * 0.95) - 1)];
  return [
    result('api_logs', 'api_error_rate_high', !(errors > LIMITS.errorRate), `API 5xx rate ${(errors * 100).toFixed(1)}% over ${rows.length} requests (limit ${LIMITS.errorRate * 100}%)`),
    result('api_logs', 'api_latency_p95_high', !(p95 > LIMITS.latencySeconds), `API p95 latency ${p95.toFixed(2)} s over ${rows.length} requests (limit ${LIMITS.latencySeconds} s)`),
    result('api_logs', 'api_429_rate_high', !limitedBad, `API answered 429 (too many requests) to ${limited} of ${rows.length} requests, ${(limitedShare * 100).toFixed(1)}% (limit ${LIMITS.rateLimitedShare * 100}% or ${LIMITS.rateLimitedCount} in 5 minutes)`,
      'One client, or every phone on one Wi-Fi, is being refused: see "Too many requests" in docs/TROUBLESHOOTING.md.'),
  ];
}
// The same probe health-check.sh runs: the PDF functions reach the renderer from the function runtime. The read
// has its own 10 s limit so a renderer that accepts the connection and never answers cannot hang the run.
const PDF_PROBE = 'exec 3<>/dev/tcp/pdf-renderer/3000 && printf "GET /health HTTP/1.1\\r\\nHost: pdf-renderer\\r\\nConnection: close\\r\\n\\r\\n" >&3 && read -t 10 -r line <&3 && [[ "$line" == *" 200 "* ]]';
export function checkPdfRenderer(ctx) {
  const probe = ctx.compose(['exec', '-T', 'functions', 'bash', '-c', PDF_PROBE]);
  const ok = probe.status === 0;
  return [result('pdf_renderer', 'pdf_renderer_down', ok, ok ? 'PDF renderer reachable from functions' : 'PDF renderer is not reachable from functions', ok ? '' : 'docker/docker-compose.yml, network renderer')];
}

// The operator health check, one source for health-check.sh, doctor --local and recovery-check.sh: the services, the database and
// the PDF renderer with the check functions the 5-minute checker also runs, and the gateway probed from inside the project (a
// container that shares a network with the gateway: the intended project is probed, never an unrelated server on the host port). The
// gateway probe is a public-configuration call and the anon-callable RPC get_public_config (it reads the database, and answers 200 with
// null when the environment is not seeded; PostgREST's OpenAPI document at /rest/v1/ is off, PGRST_OPENAPI_MODE=disabled); a container can be healthy before the gateway answers after a recreate, so it retries for
// up to waitMs. Returns { ok, lines: [{ ok, text }] }.
const GATEWAY_PROBES = `
for (const [name, url, headers, init] of [
  ['REST', 'http://gateway:8000/rest/v1/rpc/get_public_config', { apikey: process.env.ANON_KEY, 'Content-Type': 'application/json' },
    { method: 'POST', body: JSON.stringify({ p_environment: 'production' }) }],
  ['configuration', 'http://gateway:8000/functions/v1/get-public-config', {}, {}],
]) {
  try { await waitForHttp(name, url, headers, { timeoutMs: WAIT_MS, init }); console.log('OK ' + name); }
  catch (error) { console.log('FAILED ' + error.message); process.exitCode = 1; }
}
`;
export function gatewayProbe(ctx, waitMs) {
  // Maintenance mode answers 503 "upgrading" to both of these on purpose (and setup of an upgrade ends with this check while it is on): they cannot be
  // probed, so it is said, as a warning that passes. scripts/maintenance.sh off runs this check again once the API is open.
  if (ctx.state && maintenanceMarked(ctx.state)) {
    return [{ ok: true, warn: true, text: 'Gateway: maintenance mode is on (config/maintenance), so the API answers 503 "upgrading" on purpose and REST and the public configuration were not probed through it. bash scripts/maintenance.sh off opens it and runs this check' }];
  }
  const readiness = ctx.readText(join(ctx.root, 'scripts/http-readiness.mjs'));
  if (readiness === null) throw new Error('scripts/http-readiness.mjs is missing');
  const input = `${readiness}\nconst WAIT_MS = ${Number(waitMs)};${GATEWAY_PROBES}`;
  const probe = ctx.compose(['exec', '-T', 'storage', 'node', '--input-type=module'], { input, timeoutMs: waitMs + 120000 });
  const answered = String(probe.stdout ?? '').split('\n').filter(line => /^(OK|FAILED) /.test(line));
  if (answered.length) {
    const out = answered.map(line => (line.startsWith('OK ') ? { ok: true, text: `${line.slice(3)}: answers through the gateway` } : { ok: false, text: `Gateway: ${line.slice(7)}` }));
    // Both probes must have answered: an exec cut short after "OK REST" must not pass without the configuration check.
    const seen = new Set(answered.map(line => line.replace(/^(OK|FAILED) /, '').split(':')[0]));
    for (const name of ['REST', 'configuration']) if (!seen.has(name)) out.push({ ok: false, text: `Gateway: ${name} was not probed (the probe stopped early)` });
    return out;
  }
  return [{ ok: false, text: `Gateway probe could not run in the storage container (${clip(String(probe.stderr ?? '').trim(), 200) || `status ${probe.status}`})` }];
}
export async function runHealth(deps, { waitMs = 90000 } = {}) {
  const ctx = makeContext(deps, {});
  const lines = [];
  const add = (ok, text) => lines.push({ ok, text });
  // Only the default-profile services can fail the health check. A profile service (supavisor, cups, sensor-bridge) that has
  // a container but is not healthy is a warning: an unconfigured sensor bridge exits and restarts, and a stopped pooler is a choice.
  // The LAN fallback (gateway-lan, profile lan) is expected while compose.env turns it on, but it is the fallback: a fault of it is a warning
  // here like an optional service's, never a failure, so a start, a setup, an upgrade, a restore or a key rotation is not stopped by it.
  const expected = ctx.expectedServices();
  for (const r of checkServices(ctx)) {
    const name = r.id.replace(/^service_down:/, '');
    if (expected.includes(name) && (name !== LAN_SERVICE || r.ok)) add(r.ok, r.summary);
    else if (!r.ok) lines.push({ ok: true, warn: true, text: r.summary });
  }
  const databaseOk = databaseReady(ctx);
  add(databaseOk, databaseOk ? 'PostgreSQL accepts connections' : 'PostgreSQL is not accepting connections');
  for (const line of gatewayProbe(ctx, waitMs)) { if (line.warn) lines.push(line); else add(line.ok, line.text); }
  for (const r of checkPdfRenderer(ctx)) add(r.ok, r.ok ? r.summary : `${r.summary} (${r.detail})`);
  return { ok: lines.every(line => line.ok), lines };
}
// The rule is centralKeyFault (doctor-common.mjs), the same one doctor.mjs applies: the file the router reads must be a usable key set.
export function centralKeyProblem(env, state) {
  const fault = centralKeyFault(env.CENTRAL_JWKS_FILE, state);
  if (!fault) return '';
  return {
    name: `CENTRAL_JWKS_FILE must be a plain file name, not ${fault.path}.`,
    missing: `Central sign-in reads its keys from ${fault.path}, but that file is missing: every central sign-in fails while the app still offers it.`,
    'not-file': `${fault.path} must be a regular file.`,
    'too-large': `${fault.path} is larger than 64 KB; central sign-in refuses it.`,
    'not-json': `${fault.path} is not a usable key set: ${fault.detail}`,
    unusable: `${fault.path} is not a usable key set: ${fault.detail}`,
  }[fault.code];
}
export function checkCentralKey(ctx) {
  const problem = centralKeyProblem(ctx.env_(), ctx.state);
  return [problem ? result('central_key', 'central_key_file', false, 'Central sign-in key file is missing or unusable', problem)
    : result('central_key', 'central_key_file', true, 'Central sign-in key file fine or not used')];
}
// The optional letterhead image of the document PDFs (LETTERHEAD_FILE): a missing or unusable file does not stop a PDF, which is
// made plain, so the detail says what to rerun; the rule is letterheadFault (doctor-common.mjs), as in doctor.mjs.
export function checkLetterhead(ctx) {
  const problem = letterheadProblem(ctx.env_(), ctx.state);
  return [problem ? result('letterhead', 'letterhead_file', false, 'Letterhead image is missing or unusable (PDFs are plain)', problem)
    : result('letterhead', 'letterhead_file', true, 'Letterhead image fine or not used')];
}

// ---------------------------------------------------------------- backups
const fieldsOf = text => Object.fromEntries(String(text ?? '').split('\n').filter(l => l.includes('='))
  .map(l => [l.slice(0, l.indexOf('=')), l.slice(l.indexOf('=') + 1)]));
export const backupStatusPath = (state, job) => join(state, `config/watch-${job}.last`);
export function newestBackupMs(state) {
  let newest = 0;
  let names = [];
  try { names = readdirSync(join(state, 'backups')); } catch { return 0; }
  for (const name of names) {
    if (!BACKUP_DIR_PATTERN.test(name)) continue;
    const meta = lstatSync(join(state, 'backups', name, 'metadata.txt'), { throwIfNoEntry: false });
    if (meta?.isFile()) newest = Math.max(newest, meta.mtimeMs);
  }
  return newest;
}
export const OFFHOST_ALERT = 'offhost_copy_missing';
export const OFFSITE_ALERT = 'offsite_upload_failed';
const OFFHOST_GRACE_MS = 7 * 24 * HOUR;
export function checkBackups(ctx) {
  const now = ctx.now();
  const last = fieldsOf(ctx.readText(backupStatusPath(ctx.state, 'backup')));
  const success = Math.max((Number(last.last_success_epoch) || 0) * 1000, newestBackupMs(ctx.state));
  const age = now - success;
  const graceOver = now - ctx.data.firstRun > LIMITS.backupMaxAgeMs;
  const missing = success === 0 ? graceOver : age > LIMITS.backupMaxAgeMs;
  const failed = last.result === 'failed' && (Number(last.finished_epoch) || 0) * 1000 > success;
  const agoText = success === 0 ? 'No backup has been made yet' : `Last good backup is ${Math.floor(age / HOUR)} h old (limit 26 h)`;
  const out = [
    result('backups', 'backup_missing', !missing, agoText, 'Check the backup schedule: node scripts/watch.mjs status'),
    // The failed daily backup is reported only here (after two failing runs), with the job's own message.
    result('backups', 'backup_failed', !failed, `The last backup failed${last.message ? `: ${last.message}` : ''}`, last.message ?? ''),
  ];
  // The copies of the backups that survive the loss of this host are the USB drive and the optional off-site copy. Weekly, never muted. Only
  // "no copy yet" (USB never set up, or set up and never run) waits for the checker's first 7 days, the time to plug a drive in; a failed or
  // stale copy and an unconfirmed key copy are said at once. The recorded decision not to keep a copy, or a fresh off-site upload where USB is
  // not set up, clears the first (usbBackupWarning); where USB is set up, its own checks stand whatever the off-site copy does.
  const offsite = offsiteStatus(ctx.state, now);
  const usb = usbBackupWarning(ctx.state, { now, etc: ctx.usbEtc, offsiteFresh: offsite.fresh, graceOver: now - ctx.data.firstRun > OFFHOST_GRACE_MS });
  out.push(result('backups', OFFHOST_ALERT, usb === null, usb ?? 'An off-host copy of the backups exists or is declined, or the checker is in its first 7 days', usb ?? '', { repeatHours: 168 }));
  // The optional off-site copy (scripts/offsite.sh): nothing when it is off. A failed or unchecked upload says so on the first run that sees it and
  // daily while it lasts. It never blocks the local backup, which has its own alerts above.
  if (offsite.enabled) out.push(result('backups', OFFSITE_ALERT, offsite.problem === null, offsite.problem ?? 'The off-site copy was uploaded and checked within the last 2 days', offsite.problem ?? '', { repeatHours: 24 }));
  const ret = fieldsOf(ctx.readText(backupStatusPath(ctx.state, 'retention')));
  out.push(result('backups', 'retention_failed', ret.result !== 'failed', `The last retention clean-up failed${ret.message ? `: ${ret.message}` : ''}`, ret.message ?? ''));
  return out;
}

// Room for the way back. The way back from an upgrade is `db:restore` of the backup the upgrade took: it keeps the data it replaces and
// copies the stored files in again, so scripts/restore.sh refuses unless the free space holds them plus 1 GiB, and only after it has been
// started; the database is then replayed from the dump, which takes room too. This says it in advance: below the sum of the three (the
// stored files, the size of database.dump as a stand-in for the replayed database, 1 GiB), the way back would not fit. It is a minimum:
// the photos added since that backup and the images a release builds come on top. Judged against the newest verified backup, on the
// filesystem of the state's data directory; no verified backup yet, nothing to compare. Not run while the daily pass holds the lock (the
// pass's own copy takes space for a while); a facility with room is never told anything. It repeats once a day (repeatHours), because
// a facility that cannot add disk at once has nothing to do about it every 4 hours.
export function checkRestoreSpace(ctx) {
  const newest = newestVerifiedBackup(ctx.state);
  if (!newest) return [];
  const stat = ctx.statfs(join(ctx.state, 'data'));
  const free = Number(stat.bavail) * Number(stat.bsize);
  if (!Number.isFinite(free)) throw new Error('could not read the free space of the data directory');
  const need = newest.bytes + newest.dumpBytes + LIMITS.restoreReserveBytes;
  const gib = bytes => (bytes / 1024 ** 3).toFixed(1);
  // Under WSL2 the restore grows the virtual disk on the Windows drive: that drive must keep its floor after the restore as well.
  const vhdx = wslDrive(ctx);
  const driveShort = vhdx !== null && !vhdx.error && vhdx.free - need < MIN_VHDX_DRIVE_FREE_BYTES;
  if (free >= need && driveShort) {
    return [result('restore_space', 'restore_space_low', false,
      `Windows drive ${vhdx.drive}, which holds the WSL virtual disk, has ${gib(vhdx.free)} GiB free, and an in-place restore of ${newest.name} needs ${gib(need)} GiB, which would leave it below ${gib(MIN_VHDX_DRIVE_FREE_BYTES)} GiB`,
      'The in-place restore that is the way back from an upgrade grows the virtual disk on this Windows drive, and PostgreSQL stops when the drive is full. Free space on the Windows drive: docs/OPERATOR_INSTALL.md, "Windows host (Ubuntu in WSL2)", "Watch the Windows drive".',
      { repeatHours: 24 })];
  }
  return [result('restore_space', 'restore_space_low', free >= need,
    `Free space in data/ is ${gib(free)} GiB, and an in-place restore of ${newest.name} needs ${gib(need)} GiB (its stored files, ${gib(newest.bytes)} GiB, ${newest.dumpBytes ? `its database dump, ${gib(newest.dumpBytes)} GiB, ` : ''}plus 1 GiB)`,
    'The way back from an upgrade is an in-place restore, which copies the stored files in again and replays the database while it keeps the replaced ones; this is a minimum (the photos added since that backup and any new images come on top). Free space (the data/*.pre-restore-* directories of restores you have accepted, backups you no longer need) or add disk: docs/OPERATOR_INSTALL.md, "Disk space".',
    { repeatHours: 24 })];
}

// ---------------------------------------------------------------- SMS delivery, break-glass, clock
// The sign-in codes of the last 24 hours (public.otp_verifications): `delivery_status` is 'accepted' when MSG91 took the
// request, 'failed' when it refused it (balance, DLT header, sender ID, template) or the request expired, and 'sending' until
// the function has an answer. A request still 'sending' after 5 minutes never got one and counts as not accepted; younger
// ones are in flight and are left out. Alerts when more than 20% of at least 10 requests of the last 24 hours, or more than 10
// of them, were not accepted, or when at least half of at least 5 requests of the last hour were not. This sees explicit
// refusals and lost answers; a code the provider accepted and then dropped (a DLT suspension after acceptance) is silent here
// and shows as users reporting that no code arrives.
// Once an hour (not once a day: a balance that lapsed during the Monday sign-in wave must be told in the hour, not the next
// morning), and the alert is immediate: its next judgement is an hour away.
const SMS_SQL = `SELECT count(*) FILTER (WHERE delivery_status IS DISTINCT FROM 'accepted'), count(*),
  count(*) FILTER (WHERE delivery_status IS DISTINCT FROM 'accepted' AND created_at > now() - interval '1 hour'),
  count(*) FILTER (WHERE created_at > now() - interval '1 hour')
  FROM public.otp_verifications
  WHERE created_at > now() - interval '24 hours' AND NOT (delivery_status = 'sending' AND created_at > now() - interval '5 minutes')`;
export function smsCheckDue(now, last) {
  return last === null || last === undefined || now < last || now - last >= LIMITS.smsEveryMs;
}
export function checkSmsDelivery(ctx) {
  const now = ctx.now();
  if (!smsCheckDue(now, ctx.data.lastSmsCheck)) return null;   // not due: its alert, if any, stays as it is
  if (!databaseReady(ctx)) return null;                       // postgres_down says so; try again next run
  const q = ctx.compose(['exec', '-T', '-e', 'PGOPTIONS=-c statement_timeout=10000', 'db', 'psql', '-X', '-qAt', '-F', '|',
    '-v', 'ON_ERROR_STOP=1', '-U', 'supabase_admin', '-d', 'postgres', '-c', SMS_SQL]);
  if (q.status !== 0) throw new Error(`SMS delivery query failed: ${clip(q.stderr.trim(), 200)}`);
  const [failed, sends, hourFailed, hourSends] = q.stdout.trim().split('\n').pop().split('|').map(Number);
  if (![failed, sends, hourFailed, hourSends].every(Number.isInteger)) throw new Error('unexpected SMS delivery query output');
  ctx.data.lastSmsCheck = now;
  const share = sends ? failed / sends : 0;
  const dayBad = failed > LIMITS.smsFailedCount || (sends >= LIMITS.smsMinSends && share > LIMITS.smsFailedShare);
  const hourBad = hourSends >= LIMITS.smsHourMinSends && hourFailed / hourSends >= LIMITS.smsHourShare;
  const summary = hourBad && !dayBad
    ? `${hourFailed} of ${hourSends} sign-in code requests in the last hour were not accepted by the SMS provider (limit ${LIMITS.smsHourShare * 100}% from ${LIMITS.smsHourMinSends} requests)`
    : `${failed} of ${sends} sign-in code requests in the last 24 hours were not accepted by the SMS provider (limit ${LIMITS.smsFailedShare * 100}% or ${LIMITS.smsFailedCount})`;
  return [result('sms_delivery', 'sms_delivery', !(dayBad || hourBad), summary,
    'Check the MSG91 balance, DLT template and sender ID: docs/TROUBLESHOOTING.md, "SMS codes not arriving".', { immediate: true })];
}

// The break-glass administrator sign-in (migration 126, scripts/break-glass-admin.sh): issuing a code and signing in with one
// each write a public.audit_log row with table_name 'break_glass' and the action CODE_ISSUED or SIGN_IN (the code is never
// written; new_data holds the number, which this check does not read). It is a way past the SMS code, so any use of it in the
// last 24 hours is told at once. A database without that migration has no such rows: the check passes.
const BREAK_GLASS_SQL = `SELECT count(*), COALESCE(string_agg(DISTINCT action, ',' ORDER BY action), ''),
  COALESCE(to_char(max(created_at) AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), '')
  FROM public.audit_log
  WHERE table_name = 'break_glass' AND action IN ('CODE_ISSUED', 'SIGN_IN') AND created_at > now() - interval '24 hours'`;
export function checkBreakGlass(ctx) {
  if (!databaseReady(ctx)) return null;   // postgres_down says so
  const q = ctx.compose(['exec', '-T', '-e', 'PGOPTIONS=-c statement_timeout=10000', 'db', 'psql', '-X', '-qAt', '-F', '|',
    '-v', 'ON_ERROR_STOP=1', '-U', 'supabase_admin', '-d', 'postgres', '-c', BREAK_GLASS_SQL]);
  if (q.status !== 0) throw new Error(`break-glass query failed: ${clip(q.stderr.trim(), 200)}`);
  const [count, actions = '', latest = ''] = q.stdout.trim().split('\n').pop().split('|');
  if (!/^\d+$/.test(count ?? '')) throw new Error('unexpected break-glass query output');
  const rows = Number(count);
  return [result('break_glass', 'break_glass_used', rows === 0,
    rows ? `A break-glass administrator sign-in was used in the last 24 hours (${rows} audit row${rows === 1 ? '' : 's'}: ${actions.replaceAll(',', ', ')}; latest ${latest || 'unknown'})`
      : 'No break-glass sign-in in the last 24 hours',
    'Someone with shell access made a one-time administrator code (scripts/break-glass-admin.sh) or signed in with one. Check that it was you or your staff: docs/MONITORING.md, "Break-glass sign-in".', { immediate: true })];
}

// A save whose audit row could not be written (WH-115): audit_trigger_func lets the save through and records the failure in
// warehouse_security.audit_write_failures (table, row id, action, error). The audit trail has a gap for each row; the operator is told
// once a day while there are failures in the last 24 hours. Read-only.
const AUDIT_FAILURE_SQL = `SELECT count(*), COALESCE(string_agg(DISTINCT table_name, ','), ''), COALESCE(max(created_at)::text, '')
  FROM warehouse_security.audit_write_failures WHERE created_at > now() - interval '24 hours'`;
export function checkAuditWrites(ctx) {
  if (!databaseReady(ctx)) return null;   // postgres_down says so
  const q = ctx.compose(['exec', '-T', '-e', 'PGOPTIONS=-c statement_timeout=10000', 'db', 'psql', '-X', '-qAt', '-F', '|',
    '-v', 'ON_ERROR_STOP=1', '-U', 'supabase_admin', '-d', 'postgres', '-c', AUDIT_FAILURE_SQL]);
  if (q.status !== 0) throw new Error(`audit failure query failed: ${clip(q.stderr.trim(), 200)}`);
  const [count, tables = '', latest = ''] = q.stdout.trim().split('\n').pop().split('|');
  if (!/^\d+$/.test(count ?? '')) throw new Error('unexpected audit failure query output');
  const rows = Number(count);
  return [result('audit_writes', 'audit_write_failed', rows === 0,
    rows ? `${rows} audit row${rows === 1 ? '' : 's'} could not be written in the last 24 hours (tables: ${tables.replaceAll(',', ', ')}; latest ${latest || 'unknown'}). The saves went through.`
      : 'Every audit row of the last 24 hours was written',
    'The audit trail has a gap for each of these saves. Look at warehouse_security.audit_write_failures (table, row id, error): docs/MONITORING.md, "audit_write_failed".',
    { repeatHours: 24 })];
}

// The SMS spending ceilings (docs/OPERATOR_INSTALL.md, "SMS spending ceiling"; WH-119): the facility-wide hourly ceiling on SMS sends
// (auth_config `otp_global_hourly_cap`, 300 when unset) and the ceiling on provider requests in any 24 hours
// (`otp_daily_provider_attempt_cap`, none when unset). While either is reached, every code request is refused (429) until older
// requests leave the window, so the operator is told once a day (repeatHours 24, at once the first time). Read-only; the counters
// are the ones operator_prepare_otp keeps.
//
// The share of unknown numbers (WH-771) is a part of both ceilings: while it is used up, a number the facility does not know is refused and
// a known one still gets its code. The rule is that of public.operator_prepare_otp (migrations/definitions/operator_prepare_otp.sql,
// WH-728), and the two change together: `unknown_cap` with `unknown_count` for the hour, `provider_unknown` for the 24 hours. The
// database offers the share nowhere else. Its hour and its 24 hours are two alerts, so that the second is told while the first stands. A
// window whose whole ceiling is reached is left to sms_ceiling_reached. The last column says whether the function in the database has the
// rule (its source holds the variable `provider_unknown`); without it only the ceilings are judged. Only sums are read, no phone number.
// A stored figure that is not a whole number counts as not stored, as in the function.
const SMS_CEILING_SQL = `SELECT COALESCE((SELECT g.hourly_count FROM warehouse_security.operator_otp_global_limit g
    WHERE g.id AND g.window_started >= now() - interval '1 hour'), 0),
  COALESCE((SELECT c.value FROM warehouse_security.auth_config c WHERE c.key = 'otp_global_hourly_cap' AND c.value ~ '^[0-9]{1,6}$'), ''),
  COALESCE((SELECT sum(a.attempts) FROM warehouse_security.otp_provider_attempts a WHERE a.created_at > now() - interval '24 hours'), 0),
  COALESCE((SELECT c.value FROM warehouse_security.auth_config c WHERE c.key = 'otp_daily_provider_attempt_cap' AND c.value ~ '^[0-9]{1,7}$'), ''),
  COALESCE((SELECT g.unknown_count FROM warehouse_security.operator_otp_global_limit g
    WHERE g.id AND g.window_started >= now() - interval '1 hour'), 0),
  COALESCE((SELECT c.value FROM warehouse_security.auth_config c WHERE c.key = 'otp_unknown_hourly_cap' AND c.value ~ '^[0-9]{1,6}$'), ''),
  COALESCE((SELECT sum(a.attempts) FILTER (WHERE v.quota_known IS NOT TRUE) FROM warehouse_security.otp_provider_attempts a
    LEFT JOIN public.otp_verifications v ON v.id = a.request_id WHERE a.created_at > now() - interval '24 hours'), 0),
  (SELECT count(*) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.operator_prepare_otp(text,inet)')
    AND strpos(p.prosrc, 'provider_unknown') > 0)`;
export function checkSmsCeiling(ctx) {
  if (!databaseReady(ctx)) return null;   // postgres_down says so
  const q = ctx.compose(['exec', '-T', '-e', 'PGOPTIONS=-c statement_timeout=10000', 'db', 'psql', '-X', '-qAt', '-F', '|',
    '-v', 'ON_ERROR_STOP=1', '-U', 'supabase_admin', '-d', 'postgres', '-c', SMS_CEILING_SQL]);
  if (q.status !== 0) throw new Error(`SMS ceiling query failed: ${clip(q.stderr.trim(), 200)}`);
  const [hourUsedText, hourCapText = '', dayUsedText, dayCapText = '', hourUnknownText, hourShareText = '', dayUnknownText, hasShare] = q.stdout.trim().split('\n').pop().split('|');
  if (!/^\d+$/.test(hourUsedText ?? '') || !/^\d+$/.test(dayUsedText ?? '')) throw new Error('unexpected SMS ceiling query output');
  const hourUsed = Number(hourUsedText);
  const dayUsed = Number(dayUsedText);
  const hourCap = /^[0-9]{1,6}$/.test(hourCapText) ? Number(hourCapText) : 300;   // the default of operator_prepare_otp
  const dayCap = /^[0-9]{1,7}$/.test(dayCapText) ? Number(dayCapText) : null;       // no ceiling when unset or not a whole number
  const hourHit = hourUsed >= hourCap;
  const dayHit = dayCap !== null && dayUsed >= dayCap;
  const which = [hourHit && `${hourUsed} of ${hourCap} SMS sends this hour`, dayHit && `${dayUsed} of ${dayCap} SMS sends in 24 hours`].filter(Boolean);
  const results = [result('sms_ceiling', 'sms_ceiling_reached', !(hourHit || dayHit),
    which.length ? `The SMS spending ceiling is reached: ${which.join('; ')}. Sign-in code requests are refused until it frees up.`
      : 'The SMS spending ceilings are not reached',
    'People cannot get a sign-in code until the hour or the 24 hours pass. If the traffic is real, raise the ceiling; if not, look for abuse: docs/OPERATOR_INSTALL.md, "SMS spending ceiling".',
    { repeatHours: 24 })];
  if (hasShare !== '1') return results;   // a database from before WH-728: unknown numbers have no share of their own to judge
  if (!/^\d+$/.test(hourUnknownText) || !/^\d+$/.test(dayUnknownText)) throw new Error('unexpected SMS ceiling query output');
  const half = cap => Math.floor((cap + 1) / 2);
  const storedShare = /^[0-9]{1,6}$/.test(hourShareText) ? Number(hourShareText) : null;
  const hourShare = storedShare === null || storedShare >= hourCap ? half(hourCap) : storedShare;
  const shareResult = (id, windowName, used, share, ceilingHit, until) => {
    const usedUp = share !== null && !ceilingHit && used >= share;
    // The ceiling of the other window may be reached: then nobody gets a code, and this alert must not say otherwise. (A detail is cut at 300.)
    const advice = hourHit || dayHit
      ? `The SMS spending ceiling is reached too, so nobody gets a code now. Once it frees up, people the facility knows can sign in again; new people get no code until ${until}: docs/OPERATOR_INSTALL.md, "SMS spending ceiling".`
      : `People the facility knows can still sign in; new people get no code until ${until}. Many new people today? Raise the ceilings. If not, look for abuse: docs/OPERATOR_INSTALL.md, "SMS spending ceiling".`;
    return result('sms_ceiling', id, !usedUp,
      usedUp ? `Unknown numbers have used up their share of the sign-in SMS ${windowName}: ${used} of ${share} SMS sends`
        : `Unknown numbers have not used up their share of the sign-in SMS ${windowName}`,
      advice, { repeatHours: 24 });
  };
  results.push(
    shareResult('sms_unknown_share_hour', 'for this hour', Number(hourUnknownText), hourShare, hourHit, 'the hour passes'),
    shareResult('sms_unknown_share_day', 'for the last 24 hours', Number(dayUnknownText), dayCap === null ? null : half(dayCap), dayHit, 'older sends leave the 24 hours'));
  return results;
}

// The host clock: systemd's own verdict (NTPSynchronized) and, when the public address answers, the difference from the
// clock of the address's edge. Central sign-in refuses a token when the clock is over 30 s off (docs/CENTRAL_LOGIN.md); backup
// names and the 26 h backup rule use it too. The reference is Cloudflare's own `ts=` line of <origin>/cdn-cgi/trace, which the
// edge answers itself (the request never reaches the gateway: no log line, no rate-limit budget, and the answer does not come from
// this host's clock). An address that is not behind Cloudflare has no such page: the Date header of a HEAD to the function
// route is the fallback (it may be passed through from the origin, so it can hide a wrong clock). An unreachable address or
// a host without timedatectl is not judged here (public_https_down says the first).
async function publicClockOffset(ctx, origin) {
  try {
    const before = ctx.now();
    const response = await ctx.fetch(`${origin}/cdn-cgi/trace`, { signal: AbortSignal.timeout(15000), redirect: 'error' });
    const after = ctx.now();
    if (response.ok) {
      const ts = Number(/^ts=(\d+(?:\.\d+)?)$/m.exec(String(await response.text?.() ?? ''))?.[1]);
      if (Number.isFinite(ts)) return (before + after) / 2 - ts * 1000;
    }
  } catch { /* not behind Cloudflare, or not reachable: the Date header is tried */ }
  try {
    const before = ctx.now();
    const response = await ctx.fetch(`${origin}/functions/v1/get-public-config`, { method: 'HEAD', signal: AbortSignal.timeout(15000), redirect: 'error' });
    const after = ctx.now();
    const served = Date.parse(response.headers?.get?.('date') ?? '');
    if (Number.isFinite(served)) return (before + after) / 2 - served;
  } catch { /* not reachable: the public check reports it */ }
  return null;
}
export async function checkClock(ctx) {
  const problems = [];
  const ntp = ctx.run('timedatectl', ['show', '-p', 'NTPSynchronized', '--value'], { timeoutMs: 10000 });
  if (ntp.status === 0 && ntp.stdout.trim() === 'no') problems.push('the system clock is not synchronised with a time server (timedatectl: NTPSynchronized=no)');
  let offset = null;
  // Nothing outside to compare with in a local-only facility: only whether a time source set the clock (docs/OPERATOR_INSTALL.md, "Local-only facility").
  if (!isLocalOnly(ctx)) try { offset = await publicClockOffset(ctx, publicManifest(ctx).canonicalOrigin); } catch { /* no manifest: the public check reports it */ }
  if (offset !== null && Math.abs(offset) > LIMITS.clockOffsetMs) {
    problems.push(`the host clock is ${Math.round(Math.abs(offset) / 1000)} s ${offset < 0 ? 'behind' : 'ahead of'} the public address's clock`);
  }
  const state = [ntp.status === 0 ? `NTPSynchronized=${ntp.stdout.trim()}` : 'NTP status unknown', offset === null ? 'no offset reading' : `offset ${(offset / 1000).toFixed(1)} s`].join(', ');
  return [result('clock', 'clock_unsynced', problems.length === 0,
    problems.length ? `The host clock may be wrong: ${problems.join('; ')}` : `Host clock fine (${state})`,
    isLocalOnly(ctx) ? 'Invoice, GRN and dispatch dates come from this clock. Point chrony or systemd-timesyncd at a time server on your network and check timedatectl (docs/OPERATOR_INSTALL.md, "Local-only facility", clock).'
      : 'Central sign-in refuses tokens when the clock is over 30 s off. Fix: timedatectl set-ntp true (docs/TROUBLESHOOTING.md, "Monitoring and Slack alerts").')];
}

// ---------------------------------------------------------------- host drift: cloudflared, Node.js, root-installed copies
// Three things on the host that nothing in this repository updates by itself and that fail quietly. Weekly (repeatHours 168):
// nothing here is urgent on the day it is told, and none of it calls the network.
export const HOST_DRIFT_REPEAT_HOURS = 168;
// Cloudflare supports only versions within a year of its newest release (docs/OPERATOR_INSTALL.md, "Monthly host maintenance"); the
// alert comes one month before that.
export const CLOUDFLARED_MAX_AGE_MONTHS = 11;
// End of security support of each Node.js major the host may run (https://nodejs.org/en/about/previous-releases); docs/MAINTENANCE_CALENDAR.md
// cites this table. 22 is the oldest major scripts/doctor-common.mjs accepts.
export const NODE_END_OF_LIFE = { 22: '2027-04-30', 24: '2028-04-30', 26: '2029-04-30' };
export const NODE_WARN_DAYS = 60;

// "cloudflared version 2025.11.1 (built 2025-11-26-1412 UTC)" -> the build date; the version's year and month when there is no build date.
export function cloudflaredReleased(text) {
  const built = /\(built (\d{4})-(\d{2})-(\d{2})/.exec(text);
  if (built) return Date.UTC(+built[1], +built[2] - 1, +built[3]);
  const version = /version (\d{4})\.(\d{1,2})\./.exec(text);
  return version ? Date.UTC(+version[1], +version[2] - 1, 1) : null;
}
const addMonths = (ms, months) => { const d = new Date(ms); d.setUTCMonth(d.getUTCMonth() + months); return d.getTime(); };
const isoDay = ms => new Date(ms).toISOString().slice(0, 10);

// The tunnel's unit (scripts/tunnel.sh names it warehouse-<state directory name>-tunnel.service): when it runs, the process must be the
// binary on disk. A package upgrade replaces the file and leaves the running process on the old one ("(deleted)" on its /proc exe link; the
// file is also newer than the process start), and with --no-autoupdate nothing restarts it. Null when there is nothing to judge.
// A host that did not use scripts/tunnel.sh (the Dev facility) runs the stock cloudflared.service instead; it is looked at when the
// named unit is not running.
function cloudflaredRestartDue(ctx) {
  const units = [`warehouse-${ctx.state.split('/').filter(Boolean).pop()}-tunnel.service`, 'cloudflared.service'];
  let unit;
  let f;
  let pid;
  let started;
  for (const candidate of units) {
    const shown = ctx.run('systemctl', ['show', candidate, '--timestamp=unix', '-p', 'ActiveState', '-p', 'ActiveEnterTimestamp', '-p', 'MainPID'], { timeoutMs: 10000 });
    if (shown.status !== 0) continue;
    f = fieldsOf(shown.stdout);
    pid = Number(f.MainPID);
    started = Number(/^@(\d+)$/.exec(f.ActiveEnterTimestamp ?? '')?.[1]) * 1000;
    if (f.ActiveState === 'active' && Number.isInteger(pid) && pid > 0 && Number.isFinite(started)) { unit = candidate; break; }
  }
  if (!unit) return null;
  const exe = ctx.run('readlink', [join(ctx.proc, String(pid), 'exe')], { timeoutMs: 5000 });
  if (exe.status === 0 && /\(deleted\)\s*$/.test(exe.stdout)) return `${unit} still runs the cloudflared that was replaced on disk`;
  const mtime = ctx.run('stat', ['-L', '-c', '%Y', ctx.cloudflared ?? '/usr/bin/cloudflared'], { timeoutMs: 5000 });
  const changed = Number(mtime.stdout.trim()) * 1000;
  if (mtime.status === 0 && Number.isFinite(changed) && changed > started) return `${unit} started before the cloudflared on disk was installed`;
  return null;
}
export function checkCloudflared(ctx) {
  if (isLocalOnly(ctx)) return [];
  const now = ctx.now();
  const version = ctx.run(ctx.cloudflared ?? '/usr/bin/cloudflared', ['--version'], { timeoutMs: 10000 });
  if (version.status !== 0) return [result('cloudflared', 'cloudflared_old', true, 'cloudflared is not installed here')];   // another host runs the tunnel, or none
  const text = `${version.stdout}\n${version.stderr}`;
  const released = cloudflaredReleased(text);
  // An unknown answer is a warning of its own (weekly, like the rest of this check), not a thrown error: that would be reported as
  // check_error and repeat every 4 hours.
  if (released === null) {
    return [result('cloudflared', 'cloudflared_old', false, `cloudflared --version said something this check does not know: ${clip(text.trim(), 120)}`,
      'Check the installed cloudflared by hand (cloudflared --version) and keep it within a year of the newest release; this check needs the "version YYYY.M.x" or "built YYYY-MM-DD" form.', { repeatHours: HOST_DRIFT_REPEAT_HOURS })];
  }
  const problems = [];
  if (now >= addMonths(released, CLOUDFLARED_MAX_AGE_MONTHS)) problems.push(`this cloudflared was released on ${isoDay(released)}; Cloudflare supports only versions within a year of its newest, and the tunnel runs with --no-autoupdate`);
  const restart = cloudflaredRestartDue(ctx);
  if (restart) problems.push(`${restart}: restart it`);
  return [result('cloudflared', 'cloudflared_old', problems.length === 0,
    problems.length ? `cloudflared needs attention: ${problems.join('; ')}` : `cloudflared released ${isoDay(released)} and running`,
    'Monthly host maintenance (docs/OPERATOR_INSTALL.md): sudo apt update && sudo apt install --only-upgrade cloudflared, then sudo systemctl restart the tunnel unit.', { repeatHours: HOST_DRIFT_REPEAT_HOURS })];
}

export function checkHostNode(ctx) {
  const now = ctx.now();
  const major = Number(/^v?(\d+)\./.exec(ctx.nodeVersion ?? process.version)?.[1]);
  const end = NODE_END_OF_LIFE[major];
  if (!end) {
    // Not in the table: an odd-numbered major never gets long-term support (it ends six months after its release, 25 on 2026-06-01), an
    // older even one has ended, and a newer one means this table was not updated. None of these is a quiet pass.
    const known = Object.keys(NODE_END_OF_LIFE).map(Number);
    const why = !Number.isInteger(major) ? 'its version could not be read'
      : major % 2 === 1 ? 'it is an odd-numbered release without long-term support'
        : major < Math.min(...known) ? 'it is older than every major this check knows, so it has reached its end of life'
          : 'this check has no end date for it (add it to NODE_END_OF_LIFE in scripts/watch.mjs)';
    return [result('host_node', 'host_node_eol', false, `Node.js ${Number.isInteger(major) ? major : (ctx.nodeVersion ?? process.version)} on this host is not judged safe: ${why}`,
      'Install an even-numbered Node.js major that is still supported and point the checker at it: sudo bash scripts/watch-timer.sh install --state <state> --node /absolute/path/to/node (docs/OPERATOR_INSTALL.md, "Monthly host maintenance"; docs/MAINTENANCE_CALENDAR.md).', { repeatHours: HOST_DRIFT_REPEAT_HOURS })];
  }
  const endMs = Date.parse(`${end}T00:00:00Z`);
  const days = Math.ceil((endMs - now) / DAY);
  return [result('host_node', 'host_node_eol', days > NODE_WARN_DAYS,
    days >= 0 ? `Node.js ${major} on this host reaches its end of life on ${end} (${days} days)` : `Node.js ${major} on this host reached its end of life on ${end}`,
    'Install the next even-numbered Node.js major and point the checker at it: sudo bash scripts/watch-timer.sh install --state <state> --node /absolute/path/to/node (docs/OPERATOR_INSTALL.md, "Monthly host maintenance"; docs/MAINTENANCE_CALENDAR.md).', { repeatHours: HOST_DRIFT_REPEAT_HOURS })];
}

// Copies that root runs and that setup writes: the USB backup helper, its udev rule and units (scripts/backup-usb.sh) and the
// monitoring units (scripts/watch-timer.sh). Each file records the sha256 of the script that rendered it ("# Recipe: sha256:..."); the
// helper is a byte copy of its script. A copy whose recipe is not this checkout's script (or is absent: written by an earlier release)
// is stale, and the repair is the command that wrote it. Files that are not installed for this state are not judged.
const RECIPE = /^# Recipe: sha256:([0-9a-f]{64})$/m;
const sha256 = text => createHash('sha256').update(text).digest('hex');
export function checkRootCopies(ctx) {
  const scriptHash = name => { const text = ctx.readText(join(ctx.root, 'scripts', name)); return text === null ? null : sha256(text); };
  const stale = [];
  const fixes = [];
  const judge = (path, wanted, kind, fix, byContent = false) => {
    const text = ctx.readText(path);
    if (text === null || wanted === null) return;
    const have = byContent ? sha256(text) : RECIPE.exec(text)?.[1];
    if (have !== wanted) { stale.push(path); if (!fixes.includes(fix)) fixes.push(fix); }
  };
  const usbEtc = ctx.usbEtc ?? '/etc';
  const conf = ctx.readText(join(usbEtc, 'warehouse-usb-backup.conf'));
  if (conf !== null && fieldsOf(conf).STATE === ctx.state) {
    const wanted = scriptHash('backup-usb.sh');
    const fix = `sudo bash ${join(ctx.root, 'scripts/backup-usb.sh')} setup --state ${ctx.state}`;
    judge(join(ctx.usbLibexec ?? '/usr/local/libexec', 'warehouse-usb-backup'), wanted, 'helper', fix, true);
    judge(join(usbEtc, 'udev/rules.d/90-warehouse-usb-backup.rules'), wanted, 'rule', fix);
    judge(join(usbEtc, 'systemd/system/warehouse-usb-backup@.service'), wanted, 'unit', fix);
  }
  const project = ctx.env_().WAREHOUSE_PROJECT_NAME;
  const unitDir = ctx.unitDir ?? '/etc/systemd/system';
  if (/^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/.test(project ?? '')) {
    const checker = ctx.readText(join(unitDir, `${project}-watch.service`));
    if (checker !== null && checker.split('\n').includes(`Environment=WAREHOUSE_STATE_DIR=${ctx.state}`)) {
      const wanted = scriptHash('watch-timer.sh');
      const fix = `sudo bash ${join(ctx.root, 'scripts/watch-timer.sh')} install --state ${ctx.state}`;
      for (const name of ['watch', 'daily', 'stack']) judge(join(unitDir, `${project}-${name}.service`), wanted, 'unit', fix);
    }
  }
  return [result('root_copies', 'root_copy_stale', stale.length === 0,
    stale.length ? `Files installed with sudo are older than this checkout: ${stale.join(', ')}` : 'Root-installed copies match this checkout',
    `They run as root or at boot from an earlier release's recipe. Run: ${fixes.join(' ; ')}`, { repeatHours: HOST_DRIFT_REPEAT_HOURS })];
}

// ---------------------------------------------------------------- sensors
// The `sensors` capability (public/instance.json) needs readings in the database: a bridge container can be healthy while it polls
// hub addresses that no longer exist, so only the data says whether sensors work (scripts/sensors-check.mjs, which the doctor also
// uses: one query, one limit, one set of rules). One alert, sensors_stale, whatever the fault; its summary names each one. Silent
// (an empty list, so a standing alert clears) while the capability is off.
//   Container: a missing sensor-bridge container (SENSOR_BRIDGE_HUBS set, none exists) is told here, because service_down judges only
//   containers that exist. An existing container that is exited or unhealthy is service_down:sensor-bridge's; its stale data is told
//   here as well (a different fault: the data), which is why the two alerts may fire together.
//   Settling: after a host restart or a bridge start the first readings need up to the limit (3 x the larger poll or heartbeat
//   interval + the post interval, 16 minutes by default) and the alert already needs two failing runs (10 minutes), so while the
//   db or the sensor-bridge container has run for less than the limit the readings are not judged (nothing is returned, so a standing
//   alert stays as it is; only a missing container is told). A container that restarted in the last hour gets no grace. A crash-looping bridge never gets past this, which is right: container_restarts and service_down say so.
//   A bridge run as its own Compose project is not in this project's containers; the db container's age is then the grace.
//   The same grace holds after a start of the services that take the readings in (readingsFeed), and nothing is judged while the backup keeps
//   them stopped: the bridge then keeps the readings and sends them later, so the quiet is the backup's, not a hub's (WH-713).
//   Database: not responding is postgres_down's alone (null: the alert stays as it is); a query that fails is the finding "could not
//   read the sensor tables", the same text as the doctor's.
export function checkSensors(ctx) {
  let manifest = null;
  try { manifest = JSON.parse(ctx.readText(join(ctx.state, 'public/instance.json')) ?? 'null'); } catch { /* no manifest: not on */ }
  if (manifest?.capabilities?.sensors !== true) return [];
  if (!databaseReady(ctx)) return null;
  const env = ctx.env_();
  const limitMs = sensorLimitSeconds(env) * 1000;
  const now = ctx.now();
  // No grace for a container that restarted in the last hour (the rule of checkServices), nor for a start time far in the future
  // (the clock moved back; a little skew is allowed).
  // During the daily pass or a copy to the USB drive the history is not touched (an OOM kill or a restart noted now would be forgotten before
  // its own check runs again): Docker's own restart counter tells a crash then.
  const partial = ctx.passHolds || ctx.usbHolds;
  const tracked = partial ? [] : track(ctx);
  const restarted = c => (partial ? c.restartCount > 0 : (tracked.find(t => t.c.service === c.service)?.st.events.length ?? 0) > 0);
  const own = ctx.containers().filter(c => ['db', 'sensor-bridge'].includes(c.service) && c.status === 'running');
  const feed = readingsFeed(ctx);
  const settling = feed.held || own.some(c => now - Date.parse(c.startedAt) > -MIN && now - Date.parse(c.startedAt) < limitMs && !restarted(c))
    || (feed.sinceMs !== null && now - feed.sinceMs < limitMs && !own.some(restarted));
  const asResult = r => ({ ok: r.status === 0, output: String(r.stdout ?? '') });
  const { limitSeconds, findings } = sensorCheck({
    env, settling,
    db: args => asResult(ctx.compose(['exec', '-T', '-e', 'PGOPTIONS=-c statement_timeout=10000', 'db', ...args])),
    compose: args => asResult(ctx.compose(args)),
  });
  const limit = ageText(limitSeconds);
  if (!findings.length) {
    // Settling: nothing was judged, so a standing alert is left as it is (null), not cleared by a restart.
    if (settling) return null;
    return [result('sensors_stale', 'sensors_stale', true, 'Sensors: readings arrive')];
  }
  // The limit applies to readings only; it is left out when every finding is a missing container or an offline hub.
  const readingsLimit = findings.some(f => /silent|no hub has ever|newest reading|no reading stored/.test(f.short)) ? ` (readings limit ${limit})` : '';
  return [result('sensors_stale', 'sensors_stale', false, `Sensors: ${findings.map(f => f.short).join('; ')}${readingsLimit}`,
    'See docs/SENSORS.md, Troubleshooting, and docs/TROUBLESHOOTING.md#sensors-show-no-data. node scripts/doctor.mjs --local names each fault with the command to read the bridge log.')];
}

// WH-713: whether readings can reach the database now. The bridge posts them to the gateway, which hands them to the functions and those to REST,
// and the backup stops these for its dump (the gateway then answers 503).
//   held     the backup of the daily pass has them stopped: maintenance mode is on and the backup.sh that config/maintenance-owner names is alive
//            (backupProcess). Nothing less counts: the pass goes on for hours after the stop, and a service that is down without a living owner
//            (it could not be started again, it crashed later, the backup was killed) is a fault and is reported as at any other hour.
//            The file is missing for some minutes at both ends of a stop: the gateway is closed just before it is written, and `maintenance.sh off`
//            removes it before the gateway is open again. No silence is reported then either: at the first end the hubs were heard from minutes
//            ago (the limit is never under 16 minutes), at the other the services have just been started (sinceMs).
//            Never during a copy to the USB drive (ctx.usbHolds): it stops no service, so a sensor that is quiet then is reported.
//   sinceMs  when the newest of them, or the database or the bridge, was started; one that Docker restarted after a crash does not count.
//            null when the containers cannot be listed.
const FEED_SERVICES = ['gateway', 'functions', 'rest', 'db', 'sensor-bridge'];
export function readingsFeed(ctx) {
  const held = Boolean(ctx.passHolds) && maintenanceMarked(ctx.state) && backupProcess(ctx, readBackupOwner(ctx.state)) === 'running';
  let running;
  try { running = ctx.containers().filter(c => FEED_SERVICES.includes(c.service) && c.status === 'running'); } catch { return { held, sinceMs: null }; }
  const starts = running.filter(c => !(c.restartCount > 0)).map(c => Date.parse(c.startedAt)).filter(t => t - ctx.now() < MIN);
  return { held, sinceMs: starts.length ? Math.max(...starts) : null };
}

// Per sensor (scripts/sensor-alerts.mjs): outside its temperature limits for 15 minutes, or silent for 30 minutes while its hub is up
// (facility settings WAREHOUSE_SENSOR_OUT_OF_RANGE_MINUTES and WAREHOUSE_SENSOR_SILENT_MINUTES), one alert id per sensor and kind.
// The minutes are counted from the readings, so the alerts are immediate; a sensor missing from the list clears its alert.
// The excursions that were over before a check could see them go to ctx.ended (judgeEnded); runOnce posts them.
export function checkSensorAlerts(ctx) {
  let manifest = null;
  try { manifest = JSON.parse(ctx.readText(join(ctx.state, 'public/instance.json')) ?? 'null'); } catch { /* no manifest: not on */ }
  if (manifest?.capabilities?.sensors !== true) return [];
  if (!databaseReady(ctx)) return null;
  const env = ctx.env_();
  const { outMinutes, silentMinutes } = sensorAlertMinutes(env);
  if (!ctx.data.sensorsEnded) beginEnded(ctx);   // before the refresh moves the time it reads
  ctx.stretchMinutes = { silentMinutes, outMinutes };
  // The nightly retention refreshes the stretches too and keeps the lock until its deletes are done: the alerts do not wait for it.
  ctx.stretchesFresh = refreshStretches(ctx, ctx.stretchMinutes, { lockTimeoutMs: 10000 });
  const r = ctx.compose(['exec', '-T', '-e', 'PGOPTIONS=-c statement_timeout=10000', 'db', 'psql', '-X', '-qAt', '-v', 'ON_ERROR_STOP=1', '-U', 'supabase_admin', '-d', 'postgres', '-c', SENSOR_ALERTS_SQL]);
  if (r.status !== 0) return null;   // sensors_stale already says the sensor tables could not be read
  let devices;
  try { devices = JSON.parse(String(r.stdout ?? '').trim()); } catch { return null; }
  if (!Array.isArray(devices)) return null;
  const judged = { nowMs: ctx.now(), limitSeconds: sensorLimitSeconds(env), feed: readingsFeed(ctx) };
  const alerts = sensorAlerts({ devices, outMinutes, silentMinutes, ...judged });
  if (ctx.stretchesFresh) judgeEnded(ctx, { outMinutes, alerts, waiting: new Set(devices.filter(d => readingsGap(d, judged)).map(d => d.id)) });
  return alerts.map(a => (a.hold ? result('sensor_alerts', a.id, true, '', '', { hold: true })
    : result('sensor_alerts', a.id, false, a.summary, a.detail, { immediate: true, repeatHours: a.repeatHours })));
}

// WH-713: the excursions that were over before a check could see them. beginEnded finds where to begin (ENDED_SINCE_SQL); judgeEnded puts what is to be
// posted in ctx.ended ({ sensors }, see endedExcursions). Of a sensor whose readings are held up or still coming in (`waiting`) only
// what the readings themselves end is over. An answer that cannot be read changes nothing: the next run looks at the same stretches.
const psqlArgs = (seconds, vars = {}) => ['exec', '-T', '-e', `PGOPTIONS=-c statement_timeout=${seconds * 1000}`, 'db', 'psql', '-X', '-qAt', '-v', 'ON_ERROR_STOP=1',
  '-U', 'supabase_admin', '-d', 'postgres', ...Object.entries(vars).flatMap(([name, value]) => ['-v', `${name}=${value}`])];
function beginEnded(ctx) {
  const r = ctx.compose([...psqlArgs(10), '-c', ENDED_SINCE_SQL]);
  const text = String(r.stdout ?? '').trim();
  if (r.status === 0 && /^\d{12,14}$/.test(text)) ctx.data.sensorsEnded = { since: Number(text), through: {}, named: {} };
}
const rangeStanding = (data, sensor) => { const a = data.alerts[`sensor_range:${sensor}`]; return Boolean(a?.firingSince) && a.lastSent !== null; };
function judgeEnded(ctx, { outMinutes, alerts, waiting }) {
  const state = ctx.data.sensorsEnded;
  if (!state) return;
  const iso = ms => new Date(ms).toISOString();
  let answer = null;
  try {
    const r = ctx.compose(psqlArgs(30, { since: iso(state.since), out: outMinutes, through: JSON.stringify(Object.fromEntries(Object.entries(state.through).map(([id, ms]) => [id, iso(ms)]))) }),
      { timeoutMs: 60000, input: `${ENDED_STRETCHES_SQL};\n` });
    if (r.status === 0) answer = JSON.parse(String(r.stdout ?? '').trim());
    else (ctx.log ?? stderrLog)(`could not read the ended excursions: ${clip(redact(String(r.stderr ?? '').trim(), ctx.env_(), ctx.secrets()), 200)}`);
  } catch { /* not an answer */ }
  const nowMs = Date.parse(answer?.now);
  if (!Number.isFinite(nowMs) || !Array.isArray(answer.sensors)) return;
  // A clock that went backwards must not silence the sensors until it is past the old time again.
  state.since = Math.min(Math.max(state.since, nowMs - ENDED_MAX_AGE_MS), nowMs);
  for (const [id, ms] of Object.entries(state.through)) {
    if (ms > nowMs) state.through[id] = nowMs;
    else if (ms < state.since - ENDED_MAX_AGE_MS) delete state.through[id];   // the query looks no further back than this
  }
  const { sensors } = answer;
  ctx.ended = { sensors: endedExcursions({ sensors, waiting, nowMs, since: state.since, through: state.through, outMinutes,
    standing: new Map(sensors.map(d => d.id).filter(id => rangeStanding(ctx.data, id)).map(id => [id, state.named[id] ?? null])),
    live: new Map(alerts.filter(a => !a.hold && a.id.startsWith('sensor_range:')).map(a => [a.id.slice('sensor_range:'.length), a.outSinceAge])) }) };
  // Kept although the alert may not get out in this run: it can be posted by a run that cannot read the database.
  for (const id of Object.keys(state.named)) if (!ctx.data.alerts[`sensor_range:${id}`]) delete state.named[id];
  for (const s of ctx.ended.sensors) if (s.live.length) state.named[s.id] = Date.parse(s.live.at(-1).started_at);
}
// What of it this run posts: a muted alert is not told afterwards either; the oldest ENDED_PER_POST of the rest.
function endedToPost(ctx, now) {
  const all = (ctx.ended?.sensors ?? []).flatMap(s => s.ended);
  for (const e of all) if (isMuted(ctx.data, e.id, now)) e.done = true;
  return all.filter(e => !e.done).sort((a, b) => a.from - b.from).slice(0, ENDED_PER_POST);
}
// Two runs at the same time (one started by hand). A run that posts for a sensor holds it (`posting` in the state file) from the save before the
// post to the save after it, and only that run may change the sensor's `through` then: it can put it back when the post failed, since nobody
// has built on it. A run that finds a sensor held by another, or its `through` changed since it read it (ctx.endedOnDisk), knows too little of
// it: it keeps what is on disk, posts nothing of it and leaves it to the next run (ctx.endedMoved). Every save of a run goes through this (`claim` of
// saveState, under its lock); `change` gets `through` and this run's own holds.
// A hold older than POSTING_MS is of a run that died (a post takes 10 seconds per channel at most): `through` stays, for the message may be out.
const POSTING_MS = 10 * MIN;
const keepEnded = (ctx, change = null) => (other, ours) => {
  const own = ctx.data.sensorsEnded;
  if (!own) {   // this run never knew where to begin; the other run may have found it since
    if (other?.sensorsEnded) ours.sensorsEnded = other.sensorsEnded;
    return;
  }
  const { through } = own;
  const theirs = {};
  if (other?.sensorsEnded) {
    const disk = other.sensorsEnded;
    for (const [id, p] of Object.entries(disk.posting ?? {})) if (p.by !== ctx.runId && Math.abs(ctx.now() - p.at) < POSTING_MS) theirs[id] = p;
    for (const id of new Set([...Object.keys(disk.through), ...Object.keys(ctx.endedOnDisk), ...Object.keys(theirs)])) {
      if (!theirs[id] && disk.through[id] === ctx.endedOnDisk[id]) continue;
      ctx.endedMoved.add(id);
      if (id in disk.through) through[id] = disk.through[id]; else delete through[id];
    }
  }
  change?.(through);
  own.posting = { ...theirs, ...ctx.endedPosting };
  ctx.endedOnDisk = { ...through };
};
// The excursions of a message as postThenKeep takes and settles them. claim: in the save before the post, so that neither a crash nor another run posts
// one twice; `mine` are then those this run may post. release: in the save after it; when nobody took the message they are given back.
function endedClaim(ctx, ended) {
  const before = {};
  const self = { mine: [],
    claim: through => {
      self.mine = ended.filter(e => !ctx.endedMoved.has(e.sensor));
      for (const e of self.mine) {
        if (!(e.sensor in before)) before[e.sensor] = through[e.sensor];
        through[e.sensor] = e.last;   // oldest first, and all of them later than what was dealt with
        ctx.endedPosting[e.sensor] = { by: ctx.runId, at: ctx.now() };
      }
    },
    release: posted => through => {
      for (const [id, ms] of Object.entries(before)) {
        delete ctx.endedPosting[id];
        if (posted || ctx.endedMoved.has(id)) continue;
        if (ms === undefined) delete through[id]; else through[id] = ms;
      }
    } };
  return self;
}
// Writes the outcome on the stretches, for the temperature report and for a state file that is lost later. Never throws.
function recordEnded(ctx, ended, { state, via = null }) {
  if (!ended.length) return;
  const posts = ended.flatMap(e => e.parts).map(p => ({ ...p, at: new Date(ctx.now()).toISOString(), via, state }));
  try {
    const r = ctx.compose(psqlArgs(300, { posts: JSON.stringify(posts) }), { timeoutMs: 330000, input: RECORD_ENDED_POSTS_SQL });
    if (r.status !== 0) (ctx.log ?? stderrLog)(`could not record the sensor alert posts: ${clip(redact(String(r.stderr ?? '').trim(), ctx.env_(), ctx.secrets()), 200)}`);
  } catch (error) { (ctx.log ?? stderrLog)(`could not record the sensor alert posts: ${error.message}`); }
}
// After the posts: how far each sensor is dealt with (settledThrough). Nothing that was not told is passed over.
function settleEnded(ctx) {
  for (const s of ctx.ended?.sensors ?? []) {
    if (ctx.endedMoved.has(s.id)) continue;   // the other run's, or the next one's
    const { through } = ctx.data.sensorsEnded;
    through[s.id] = Math.max(through[s.id] ?? -Infinity, settledThrough(s, rangeStanding(ctx.data, s.id)));
  }
}

// WH-157 (migration 186): the out-of-range and no-reading stretches the temperature report lists are brought up to date before the
// alerts are judged, so a stretch exists when its alert's posting time is written (recordStretchAlerts). The first run after the upgrade
// derives every stored reading, hence the longer limit. A failure is written to stderr and never stops the check. Returns whether it worked.
export function refreshStretches(ctx, minutes, { lockTimeoutMs = 0 } = {}) {
  try {
    const r = ctx.compose(['exec', '-T', '-e', `PGOPTIONS=-c statement_timeout=300000${lockTimeoutMs ? ` -c lock_timeout=${lockTimeoutMs}` : ''}`, 'db', 'psql', '-X', '-qAt', '-v', 'ON_ERROR_STOP=1',
      '-U', 'supabase_admin', '-d', 'postgres', '-c', refreshStretchesSql(minutes)], { timeoutMs: 330000 });
    if (r.status === 0) return true;
    (ctx.log ?? stderrLog)(`could not refresh the sensor stretches: ${clip(redact(String(r.stderr ?? '').trim(), ctx.env_(), ctx.secrets()), 200)}`);
  } catch (error) { (ctx.log ?? stderrLog)(`could not refresh the sensor stretches: ${error.message}`); }
  return false;
}

// WH-157: writes onto the stretches what became of a sensor alert's start: posted (with the audience), 'failed' (no target took it) or
// 'no_channel' (the audience has no target). Only sensor_range, sensor_silent and sensors_stale count. Never throws.
// The message is out by now, so this may wait for the nightly retention (it holds the same lock); a refresh that did not wait is made up for first,
// or the stretch may not exist yet.
export function recordStretchAlerts(ctx, alerts, outcome) {
  const posts = stretchAlertPosts(alerts.map(a => a.id), ctx.data.alerts, { at: ctx.now(), ...outcome });
  if (!posts.length) return;
  if (ctx.stretchesFresh === false) ctx.stretchesFresh = refreshStretches(ctx, ctx.stretchMinutes);
  try {
    const r = ctx.compose(['exec', '-T', '-e', 'PGOPTIONS=-c statement_timeout=300000', 'db', 'psql', '-X', '-q', '-v', 'ON_ERROR_STOP=1',
      '-U', 'supabase_admin', '-d', 'postgres', '-v', `posts=${JSON.stringify(posts)}`], { timeoutMs: 330000, input: `${RECORD_ALERT_POSTS_SQL};\n` });
    if (r.status !== 0) (ctx.log ?? stderrLog)(`could not record the sensor alert posts: ${clip(redact(String(r.stderr ?? '').trim(), ctx.env_(), ctx.secrets()), 200)}`);
  } catch (error) { (ctx.log ?? stderrLog)(`could not record the sensor alert posts: ${error.message}`); }
}

// Readings the sensor bridge dropped in the last 24 hours (it logs each drop with its reason): one alert, repeated daily while
// the log still shows a drop. Only while this Compose project runs the bridge; a bridge run on its own is read with its own log.
export function checkSensorDrops(ctx) {
  let manifest = null;
  try { manifest = JSON.parse(ctx.readText(join(ctx.state, 'public/instance.json')) ?? 'null'); } catch { /* no manifest: not on */ }
  if (manifest?.capabilities?.sensors !== true) return [];
  if (String(ctx.env_().SENSOR_BRIDGE_HUBS ?? '').trim() === '') return [];
  const logs = ctx.compose(['--profile', 'sensors', 'logs', '--since', '24h', '--no-color', '--no-log-prefix', 'sensor-bridge'], { timeoutMs: 30000 });
  if (logs.status !== 0) return null;
  const found = droppedFromLog(String(logs.stdout ?? ''));
  if (!found.total) return [result('sensor_dropped', 'sensor_dropped', true, 'The sensor bridge dropped no readings')];
  return [result('sensor_dropped', 'sensor_dropped', false, droppedSummary(found),
    'Dropped readings are gone for good: see docs/SENSORS.md, Delivery, for the three reasons. The bridge log lines are event=readings_dropped.', { immediate: true, repeatHours: 24 })];
}

// Settles print jobs nothing follows any more: the sweep-print-jobs function turns a job still queued or printing after 5 minutes into
// 'unknown'. Runs only while printing is on and the API answers locally; the service-role key never leaves this host.
export async function checkPrintSweep(ctx) {
  let manifest = null;
  try { manifest = JSON.parse(ctx.readText(join(ctx.state, 'public/instance.json')) ?? 'null'); } catch { /* no manifest: not on */ }
  if (manifest?.capabilities?.printing !== true) return [];
  const env = ctx.env_();
  const port = gatewayPortText(env);
  const key = env.SERVICE_ROLE_KEY;
  if (!/^\d+$/.test(port ?? '') || !key) return null;   // not judged: checkApiLocal reports a missing port
  try {
    const response = await ctx.fetch(`http://127.0.0.1:${port}/functions/v1/sweep-print-jobs`, {
      method: 'POST', headers: { apikey: key, Authorization: `Bearer ${key}` }, signal: AbortSignal.timeout(15000), redirect: 'error',
    });
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    return [result('print_sweep', 'print_sweep_failed', true, 'Print jobs are swept')];
  } catch (error) {
    return [result('print_sweep', 'print_sweep_failed', false, 'Stuck print jobs could not be settled', `${error.message}. A print job that lost its status monitor stays "printing" until this works.`)];
  }
}

export const CHECKS = [
  ['cpu', checkCpu], ['memory', checkMemory], ['disk', checkDisks], ['database', checkDatabase],
  ['services', checkServices], ['container_oom', checkContainerOom], ['container_restarts', checkContainerRestarts],
  ['stack_restarts', checkStackRestarts],
  ['container_memory', checkContainerMemory], ['api_local', checkApiLocal], ['api_rest', checkApiRest], ['api_public', checkApiPublic], ['api_lan', checkApiLan],
  ['api_logs', checkApiLogs], ['pdf_renderer', checkPdfRenderer], ['central_key', checkCentralKey], ['letterhead', checkLetterhead], ['backups', checkBackups],
  ['restore_space', checkRestoreSpace], ['upgrade', checkUpgrade], ['sms_delivery', checkSmsDelivery], ['sms_ceiling', checkSmsCeiling], ['break_glass', checkBreakGlass], ['audit_writes', checkAuditWrites], ['clock', checkClock],
  ['cloudflared', checkCloudflared], ['host_node', checkHostNode], ['root_copies', checkRootCopies], ['sensors_stale', checkSensors],
  ['sensor_alerts', checkSensorAlerts], ['sensor_dropped', checkSensorDrops],
  ['print_sweep', checkPrintSweep],
];

// Runs every check; a throwing check becomes one failing result carrying its (redacted) error text.
export async function runChecks(ctx, checks = CHECKS) {
  const results = [];
  const ran = new Set();
  const env = ctx.env_();
  const webhook = ctx.secrets();
  for (const [name, fn] of checks) {
    try {
      const list = await fn(ctx);
      if (list === null) continue;   // not due this run (a daily check): it did not run, so its alerts are left as they are
      for (const r of list) { r.check = r.check ?? name; results.push(r); ran.add(r.check); }
      ran.add(name);
      results.push({ check: `error:${name}`, id: `check_error:${name}`, ok: true, summary: '', detail: '' });
    } catch (error) {
      const detail = clip(redact(error?.message ?? String(error), env, webhook));
      results.push({ check: `error:${name}`, id: `check_error:${name}`, ok: false, summary: `Check "${name}" could not run`, detail });
    }
  }
  return { results, ran };
}

// ---------------------------------------------------------------- self-healing
// Docker restarts a container that exited, but not one that was stopped, and the backup stops four services for a while: a
// power cut then leaves them stopped, and the daemon does not start them again. A service of the default profile that is
// `exited` (or `created`: a power cut during `up`) is started again; one that stays `unhealthy` for 3 runs in a row is
// restarted; each at most once an hour and at most 6 times in any 24 hours (after that the checker only alerts: a service that
// never recovers needs a person). Only while no operator command holds the lock (those stop services on purpose), not while
// the service's alert is muted (a planned stop), not while config/stopped-by-operator exists (stop.sh wrote it: the operator
// stopped the stack and start.sh has not brought it back), and never the database for being unhealthy: a database in crash
// recovery reports unhealthy too, and a restart only begins the recovery again. The start touches that one container and
// nothing else: --no-recreate keeps it, --no-deps leaves its dependencies alone, --no-build and --pull never keep `up` from
// building or pulling anything. Applying a changed compose file or image is the operator's job (setup.sh), not the checker's.
// Nothing is done at all while config/upgrade-in-progress exists (see the first lines of selfHeal).
// Every action is reported as the alert service_healed:<name>, held for an hour like an OOM kill.
export const holdPath = state => join(state, 'config/stopped-by-operator');
// (lanFollow, below, keeps to the same rules.)
export const stoppedByOperator = state => lstatSync(holdPath(state), { throwIfNoEntry: false }) !== undefined;
export function selfHeal(ctx) {
  const now = ctx.now();
  const out = [];
  const by = new Map();
  let expected;
  if (stoppedByOperator(ctx.state)) return out;
  // An upgrade that stopped half way (config/upgrade-in-progress, and the lock is free): a person decides. A service started or restarted now could be the
  // new release's code (the functions container reads its code at start) on a schema that is only part migrated.
  if (upgradeRecordExists(ctx.state)) return out;
  try {
    for (const c of ctx.containers()) if (!by.has(c.service) || c.status === 'running') by.set(c.service, c);
    expected = ctx.expectedServices();
  } catch { return out; }   // the services check reports why it cannot see them
  for (const name of expected) {
    const c = by.get(name);
    const h = ctx.data.heal[name] ??= { unhealthyRuns: 0, lastAt: null, lastAction: '', actions: [] };
    h.actions = (h.actions ?? []).filter(t => t <= now && now - t < DAY);   // a time in the future is a clock that went back
    const stopped = c?.status === 'exited' || c?.status === 'created';
    const unhealthy = c?.status === 'running' && c.health === 'unhealthy';
    if (unhealthy) h.unhealthyRuns += 1; else if (c?.health !== 'starting') h.unhealthyRuns = 0;
    const idle = h.lastAt === null || h.lastAt > now || now - h.lastAt >= LIMITS.healGapMs;
    let act = null;
    if (stopped) act = { args: ['up', '-d', '--no-build', '--no-recreate', '--no-deps', '--pull', 'never', name], what: `was ${c.status}`, did: 'started it again' };
    else if (unhealthy && name !== 'db' && h.unhealthyRuns >= LIMITS.healUnhealthyRuns) {
      act = { args: ['restart', name], what: `was unhealthy for ${h.unhealthyRuns} runs`, did: 'restarted it' };
    }
    const capped = Boolean(act) && h.actions.length >= LIMITS.healMaxPerDay;
    if (act && !isMuted(ctx.data, `service_down:${name}`, now) && !lockIsHeld(ctx)) {
      if (capped) {
        h.lastAction = `${act.what}; the checker has already tried ${h.actions.length} times in the last 24 hours and stops here: it needs a person (docs/MONITORING.md, "Self-healing")`;
      } else if (idle) {
        const r = ctx.compose(act.args, { timeoutMs: 180000 });
        h.lastAt = now; h.unhealthyRuns = 0; h.actions.push(now);
        // functions holds PRINTBRIDGE_URL from its creation: after a restart, put the current bridge address in (a no-op unless PRINT_TRANSPORT=bridge).
        if (r.status === 0 && name === 'functions') ctx.run('bash', [join(ctx.root, 'scripts/print-bridge-sync.sh'), '--quiet'], { timeoutMs: 180000 });
        h.lastAction = r.status === 0 ? `${act.what}; the checker ${act.did}`
          : `${act.what}; the checker could not do it: ${clip(redact(String(r.stderr ?? '').trim(), ctx.env_()), 200)}`;
      }
    }
    if ((h.lastAt !== null && h.lastAt <= now && now - h.lastAt < LIMITS.healGapMs) || (capped && h.lastAction)) {
      out.push(result('self_heal', `service_healed:${name}`, false, `Service ${name} ${h.lastAction}`, 'See docs/MONITORING.md, "Self-healing".', { immediate: true }));
    }
  }
  return out;
}

// ---------------------------------------------------------------- the LAN fallback follows the host's address (WH-700)
// While the fallback is on and the host no longer has its address (the router gave it another), or has it but gateway-lan is not running
// (the router answered late after a power cut, so the boot's `up` left the lan profile out), or has it again after a start that was put off
// because it was missing (LAN_START_PENDING_FILE; gateway-lan may still run, as the upgrade found it), the checker runs `bash scripts/lan.sh follow`,
// which moves the listener to the new private address of the same interface (never a guessed or public one) or starts it. A move recreates
// the function runtime (a pause of seconds) so that signed-in phones are offered the new address. Each move is the alert lan_moved, held for
// an hour; a move or start that failed is lan_follow_failed, tried again at the next run, then after 10, 20 and at most 30 minutes. Only while
// no operator command holds the lock, no upgrade is unfinished, the API is not in maintenance mode and the operator has not stopped the
// stack (the rules of selfHeal); lan.sh checks the same again. A new address that cannot be told is not taken: lan_ip_changed stays.
export const LAN_FOLLOW_TIMEOUT_MS = 8 * MIN;
export function lanFollow(ctx) {
  const now = ctx.now();
  const lan = lanSettings(ctx.env_());
  if (!lan.enabled) return [];
  const f = ctx.data.lanFollow;
  const blocked = stoppedByOperator(ctx.state) || upgradeRecordExists(ctx.state) || lstatSync(maintenancePath(ctx.state), { throwIfNoEntry: false }) !== undefined || lockIsHeld(ctx);
  let needed = false;
  if (!blocked) {
    needed = !hostHasAddress((ctx.interfaces ?? (() => readHostInterfaces()))(), lan.ip);
    if (!needed) {
      try {
        needed = !ctx.containers().some(c => c.service === LAN_SERVICE && c.status === 'running')
          || lstatSync(join(ctx.state, LAN_START_PENDING_FILE), { throwIfNoEntry: false }) !== undefined;
      } catch { needed = false; }   // checkServices says why
    }
  }
  const failures = f?.failures ?? 0;
  const gap = failures <= 1 ? 0 : Math.min(5 * 2 ** (failures - 1), 30) * MIN - MIN;   // a minute short: the timer's runs are not exactly 5 minutes apart
  const due = !f?.lastAt || f.lastAt > now || now - f.lastAt >= gap;
  if (needed && due) {
    const r = ctx.run('bash', [join(ctx.root, 'scripts/lan.sh'), 'follow'], { timeoutMs: LAN_FOLLOW_TIMEOUT_MS });
    const line = /^LAN follow: (\w+): ?(.*)$/m.exec([...String(r.stdout ?? '').matchAll(/^LAN follow: .*$/mg)].pop()?.[0] ?? '');
    const word = r.status === 0 ? line?.[1] : r.status === 75 ? 'skipped' : 'failed';
    const clean = text => clip(redact(String(text ?? '').trim(), ctx.env_()), 300);
    if (word === 'moved') ctx.data.lanFollow = { lastAt: now, result: 'moved', text: clean(`The listener moved ${line[2]}`), failures: 0 };
    else if (word === 'failed') {
      const lastError = String(r.stderr ?? '').split('\n').map(item => item.trim()).filter(Boolean).pop();
      const why = [line?.[1] === 'failed' ? line[2] : '', lastError].filter(Boolean).join(' ') || `lan.sh follow ended with status ${r.status}${r.timedOut ? ' (timed out)' : ''}.`;
      ctx.data.lanFollow = { lastAt: now, result: 'failed', text: clean(why), failures: failures + 1 };
    } else if (word !== 'skipped' && f) {
      // started, nothing to do, or waiting for an address: not a failure. A move of the last hour stays reported.
      ctx.data.lanFollow = f.result === 'moved' ? { ...f, failures: 0 } : { lastAt: f.lastAt, result: word ?? '', text: '', failures: 0 };
    }
  }
  const last = ctx.data.lanFollow;
  if (last?.result === 'moved' && last.lastAt <= now && now - last.lastAt < HOUR) {
    return [result('lan_follow', 'lan_moved', false, 'The LAN fallback moved to the host\'s new address',
      `${last.text} Phones that use the internet learn the new address within minutes; reserve the address for this host in the router (DHCP reservation) so it stays. See docs/MONITORING.md, "LAN fallback".`, { immediate: true })];
  }
  if (last?.result === 'failed') {
    return [result('lan_follow', 'lan_follow_failed', false, 'The LAN fallback could not follow the host\'s new address',
      `${last.text} The public services are not affected; the checker tries again. Check: bash scripts/lan.sh status (docs/MONITORING.md, "LAN fallback").`, { immediate: true })];
  }
  return [];
}

// ---------------------------------------------------------------- the operator lock
// True while another process holds the flock on config/operator.lock. /proc/locks is read instead of trying the
// lock: taking it, even for an instant, could make a real operator command fail.
export function lockIsHeld(ctx) {
  return fileIsLocked(join(ctx.state, 'config/operator.lock'), ctx.readText(join(ctx.proc, 'locks'))) === true;
}
// true or false, or null when the kernel's list of locks (the text of /proc/locks) could not be read.
function fileIsLocked(path, locks) {
  let inode;
  try { inode = statSync(path).ino; } catch { return false; }
  if (locks === null) return null;
  return locks.split('\n').some(line => {
    if (line.includes('->') || !/\bFLOCK\b/.test(line)) return false;
    const m = line.match(/\s[0-9a-f]+:[0-9a-f]+:(\d+)\s/);
    return Boolean(m) && Number(m[1]) === inode;
  });
}
// The off-site upload that is running, or null: { name, daily }, the backup it sends and whether the daily pass started it. scripts/offsite.sh
// holds config/offsite.lock for its whole run and names the backup in config/offsite.uploading. It gives the operator lock back once it has
// chosen the backup, so these two say what the operator lock no longer does. A mark without the lock is left by a run that was killed; when
// the locks cannot be read the mark counts, because a backup removed under an upload is the worse mistake.
export function offsiteUpload(state, { readText = readFileOrNull, proc = '/proc' } = {}) {
  const [name, by] = (readText(join(state, 'config/offsite.uploading')) ?? '').split('\n');
  if (!BACKUP_DIR_PATTERN.test(name)) return null;
  return fileIsLocked(join(state, 'config/offsite.lock'), readText(join(proc, 'locks'))) === false ? null : { name, daily: by === 'daily' };
}

// ---------------------------------------------------------------- upgrades and maintenance mode
// The record upgrade.sh leaves from before its backup until it succeeds (scripts/upgrade-record.mjs), and the marker of maintenance mode
// (scripts/maintenance.sh; scripts/compose.sh turns it into WAREHOUSE_MAINTENANCE=upgrading for the gateways). Both are looked for by name:
// whatever is there counts, even a file that cannot be read.
export const upgradeRecordExists = state => lstatSync(join(state, RECORD_FILE), { throwIfNoEntry: false }) !== undefined;
export const maintenancePath = state => join(state, 'config/maintenance');
// The tag scripts/backup.sh writes next to the marker while it owns maintenance mode: "backup <pid> <start time> <boot id>". A tag from before
// the boot id was recorded has none (bootId null): it names a backup, but whether that backup is gone cannot be told. null: no tag, an
// unreadable one, or one that does not name a backup (scripts/maintenance.sh on removes the file, so only a backup writes one).
const OWNER_TAG = /^backup (\d{1,10}) (\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ)(?: ([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}))?$/;
export const ownerPath = state => join(state, 'config/maintenance-owner');
export function parseOwnerTag(text) {
  const m = OWNER_TAG.exec(String(text ?? '').trim());
  if (!m || !Number.isFinite(Date.parse(m[2]))) return null;
  return { tag: m[0], pid: Number(m[1]), started: m[2], startedAt: Date.parse(m[2]), bootId: m[3] ?? null };
}
export function readBackupOwner(state) {
  try { return parseOwnerTag(readFileSync(ownerPath(state), 'utf8')); } catch { return null; }
}
function readOwnerTag(state) {
  const owner = readBackupOwner(state);
  return owner ? `pid ${owner.pid}, started ${owner.started}` : null;
}
export const maintenanceMarked = state => lstatSync(maintenancePath(state), { throwIfNoEntry: false }) !== undefined;

// How long the newest backup that says so took (duration_seconds= in its metadata.txt), or null.
function newestBackupSeconds(state) {
  let names;
  try { names = readdirSync(join(state, 'backups')); } catch { return null; }
  for (const name of names.filter(n => BACKUP_DIR_PATTERN.test(n)).sort().reverse()) {
    try {
      const meta = join(state, 'backups', name, 'metadata.txt');
      if (!lstatSync(meta, { throwIfNoEntry: false })?.isFile()) continue;
      const seconds = /^duration_seconds=(\d{1,7})$/m.exec(readFileSync(meta, 'utf8'))?.[1];
      if (seconds !== undefined) return Number(seconds);
    } catch { /* the next one */ }
  }
  return null;
}
// When the operator lock, held while config/upgrade-in-progress exists, is called stuck: twice the time of the last backup plus the last
// verify, but never under the 2 hours any other command gets and never over a day. An upgrade does what the daily pass does (a backup and the
// proof that it restores) and then the migrations, so a limit that is only 2 hours would be passed by a healthy upgrade of a large facility. The
// verify time is the newest one on config/backups-verified.list (upgrade.sh records the third field: how long its verify took); a backup
// verified by the daily pass has none, and the backup's own time stands in.
export function upgradeStuckMs(state) {
  const backup = newestBackupSeconds(state) ?? 0;
  const verify = readVerifiedList(state).filter(e => e.seconds !== undefined).at(-1)?.seconds ?? backup;
  return Math.min(DAY, Math.max(LIMITS.busyGiveUpMs, 2 * (backup + verify) * 1000));
}

// The upgrade that did not finish: the record exists and the operator lock is free, so upgrade.sh is not running. Raised at once and never
// muted (UPGRADE_ALERT is in NEVER_MUTED): the facility may be half upgraded and is closed to phones until a person finishes or undoes it. While
// the lock is held the check says nothing (null: the alert stays as it is); a run of upgrade.sh that is too slow is operator_lock_stuck.
export function checkUpgrade(ctx) {
  if (lockIsHeld(ctx)) return null;
  if (!upgradeRecordExists(ctx.state)) {
    // No upgrade is recorded and nothing holds the operator lock, yet the API is closed: a backup that was killed (SIGKILL, out of memory, power
    // loss) or a maintenance mode somebody left on. Every Compose start reads the marker, so phones see "being updated" until a person opens it.
    if (maintenanceMarked(ctx.state)) {
      // A killed backup that the checker is about to reopen by itself (reopenAfterBackup) is not alerted while it waits after the boot.
      const candidate = reopenCandidate(ctx);
      if (candidate.state === 'waiting') return null;
      const owner = readOwnerTag(ctx.state);
      const who = owner ? `It was turned on by a backup (${owner}) that no longer runs` : 'Nothing that runs owns it (no upgrade is recorded)';
      const tried = ctx.data.reopen;
      let auto = '';
      if (candidate.state === 'ready') auto = ' The checker opens it by itself once the database and the services are up.';
      else if (tried && candidate.owner && tried.tag === candidate.owner.tag && tried.result === 'failed') {
        auto = ` The checker tried to open it at ${clockText(tried.at)} and could not${tried.message ? ` (${tried.message})` : ''}.`;
      }
      return [result('upgrade', UPGRADE_ALERT, false, 'Maintenance mode is on and nothing is running that owns it',
        `${who}. The API is closed to phones (they see "being updated").${auto} If no backup or upgrade is meant to be running: bash scripts/maintenance.sh off`, { immediate: true })];
    }
    return [result('upgrade', UPGRADE_ALERT, true, 'No upgrade is left half done')];
  }
  let record = null;
  try { record = readUpgradeRecord(ctx.state); } catch { record = { invalid: `${RECORD_FILE} cannot be read` }; }
  if (record?.invalid) {
    return [result('upgrade', UPGRADE_ALERT, false, 'The record of an upgrade cannot be read',
      `${record.invalid}. upgrade.sh left it: read it ('cat'), and remove it when no upgrade is pending. If the API answers "upgrading" to phones: bash scripts/maintenance.sh off.`, { immediate: true })];
  }
  // The detail is clipped to a few hundred characters in Slack: what matters comes first, and the full way forward and way back are one command away
  // (upgrade-record.mjs report, the text upgrade.sh printed when it stopped).
  const summary = `An upgrade from ${record.fromLabel} to ${record.toLabel} did not finish`;
  const closed = record.maintenance ? 'The API is closed to phones (maintenance mode) until then: bash scripts/maintenance.sh off opens it. '
    : record.apiOpen ? 'The API is open to phones (maintenance mode is off), but the health check after opening it failed: node scripts/watch.mjs health. ' : '';
  if (!record.verified) {
    return [result('upgrade', UPGRADE_ALERT, false, summary,
      `It stopped before the first backup was proved to restore, so the facility was not changed. ${closed}Run the same command again: bash upgrade.sh ${record.command || '<the same command as before>'}`, { immediate: true })];
  }
  return [result('upgrade', UPGRADE_ALERT, false, summary,
    `Stopped at step "${record.step}": the facility may be half upgraded. ${closed}On the server: node scripts/upgrade-record.mjs report (the way forward and the way back).`, { immediate: true })];
}

// ---------------------------------------------------------------- reopening after a killed backup
// scripts/backup.sh closes the API (maintenance mode) while it holds the services stopped, and writes config/maintenance-owner beside the marker.
// A backup killed then (a power cut, out of memory, SIGKILL) leaves both. The checker runs `bash scripts/maintenance.sh off` itself only when
// ALL of these hold, and leaves the API closed with the upgrade_interrupted alert otherwise (any doubt is "no"):
//   - the owner tag names a backup with the boot id it ran in (an upgrade, a restore and a person's `maintenance.sh on` leave no tag);
//   - that backup is gone: the host booted since (another boot id), or no backup.sh runs with that pid in this boot;
//   - no upgrade is recorded (config/upgrade-in-progress) and nothing holds the operator lock;
//   - the host has been up REOPEN_BOOT_WAIT_MS;
//   - the database and the services the backup stops are up (the daily pass's gate: dailyHealthy).
// One attempt per tag (data.reopen). A success is posted once to the facility's alert channel.
// The wait: the daily timer is Persistent, so a pass that a power cut made it miss starts at boot, and the stack unit starts the services at
// boot; 15 minutes (three checker runs) lets both happen and the containers' health checks settle (startingGraceMs is 4 minutes). A backup that
// runs, however slow, holds the operator lock and its process is alive, so it is never cut off; a pass that the timer starts later in its
// window (on the hour) closes and opens the API by itself, so opening it before that pass cuts nothing off either.
export const REOPEN_BOOT_WAIT_MS = 15 * MIN;
export function uptimeMs(ctx) {
  const seconds = Number.parseFloat(String(ctx.readText(join(ctx.proc, 'uptime')) ?? '').trim().split(/\s+/)[0]);
  return Number.isFinite(seconds) && seconds >= 0 ? seconds * 1000 : null;
}
// 'gone', 'running', or null when it cannot be told (no boot id in the tag or on the host, a process that cannot be read). `script`: what the
// process that wrote the tag runs.
export function backupProcess(ctx, owner, script = 'backup.sh') {
  if (!owner?.bootId) return null;
  const boot = String(ctx.readText(join(ctx.proc, 'sys/kernel/random/boot_id')) ?? '').trim();
  if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(boot)) return null;
  if (boot !== owner.bootId) return 'gone';
  if (!lstatSync(join(ctx.proc, String(owner.pid)), { throwIfNoEntry: false })) return 'gone';
  const cmdline = ctx.readText(join(ctx.proc, String(owner.pid), 'cmdline'));
  if (cmdline === null) return null;
  // The pid was reused by another program in this boot: the backup is gone. Its own process runs `bash .../scripts/backup.sh`.
  return cmdline.split('\0').some(arg => arg.split('/').pop() === script) ? 'running' : 'gone';
}
// The copy to the USB drive that holds the operator lock, or null: scripts/backup-usb.sh writes the same tag as backup.sh into
// config/usb-backup.running once it has the lock, and removes it at its end. A copy that was killed left the file, but its process is gone.
export const usbRunningPath = state => join(state, 'config/usb-backup.running');
export function runningUsbCopy(ctx) {
  const owner = parseOwnerTag(ctx.readText(usbRunningPath(ctx.state)));
  return owner && backupProcess(ctx, owner, 'backup-usb.sh') === 'running' ? owner : null;
}
// { state: 'ready' | 'waiting' | 'no', owner }: 'ready' when every condition but the health of the services holds, 'waiting' when only the
// wait after the boot is left. The operator lock is judged here too.
export function reopenCandidate(ctx) {
  const no = owner => ({ state: 'no', owner });
  if (!maintenanceMarked(ctx.state) || upgradeRecordExists(ctx.state)) return no(null);
  const owner = readBackupOwner(ctx.state);
  if (!owner) return no(null);
  if (ctx.data.reopen?.tag === owner.tag) return no(owner);   // tried once already
  if (backupProcess(ctx, owner) !== 'gone' || lockIsHeld(ctx)) return no(owner);
  const up = uptimeMs(ctx);
  if (up === null) return no(owner);
  return { state: up < REOPEN_BOOT_WAIT_MS ? 'waiting' : 'ready', owner };
}
const clockText = ms => `${pad(new Date(ms).getHours())}:${pad(new Date(ms).getMinutes())} on ${localDate(ms)}`;
export function reopenText(ctx, reopen) {
  const owner = parseOwnerTag(reopen.tag);
  const started = owner ? clockText(owner.startedAt) : 'unknown';
  const since = newestBackupMs(ctx.state);
  const backupLine = owner && since > owner.startedAt
    ? `A backup has been made since then (at ${clockText(since)}).`
    : 'That backup did not finish, so last night\'s backup is missing: the next daily pass makes one, and backup_missing alerts if no good backup is made in time.';
  const health = reopen.result === 'opened-unhealthy' ? ' The health check after opening it failed: node scripts/watch.mjs health' : '';
  return `[REOPENED] ${describe(ctx)}\nThe API was opened to phones again at ${clockText(reopen.at)} after an interrupted backup (started ${started}${owner ? `, pid ${owner.pid}` : ''}; a power cut, out of memory or a kill) had left it closed. ${backupLine}${health}`;
}
// Posts a reopening that has not gone out yet (once; a failed post is tried again by the next runs for a day).
async function postReopen(ctx) {
  const r = ctx.data.reopen;
  if (!r || r.posted) return;
  const now = ctx.now();
  const list = targetsOf(ctx.targets(), pickAudience(ctx.targets(), 'facility'));
  if (!list.length || !(r.at <= now && now - r.at < DAY)) { r.posted = true; return; }
  const text = redact(reopenText(ctx, r), ctx.env_(), ctx.secrets());
  await postThenKeep(ctx, list, { audience: 'facility', kind: 'warning', name: describe(ctx), text }, () => { r.posted = true; }, () => { r.posted = false; });
}
export async function reopenAfterBackup(ctx, gate = DAILY_GATE_CHECKS) {
  await postReopen(ctx);
  const candidate = reopenCandidate(ctx);
  if (candidate.state !== 'ready') return;
  // The gate on a context of its own (strict about "starting", as the daily pass is), so the run's own checks see the gateways as they are after.
  if (!dailyHealthy((await runChecks(makeContext({ ...ctx, startingGrace: false }, ctx.data), gate)).results)) return;
  if (lockIsHeld(ctx)) return;
  const r = ctx.run('bash', [join(ctx.root, 'scripts/maintenance.sh'), 'off'], { timeoutMs: 10 * MIN });
  const result_ = r.status === 0 ? 'opened' : r.status === 2 ? 'opened-unhealthy' : 'failed';
  const why = (String(r.stderr ?? '').trim().split('\n').filter(Boolean).at(-1) ?? `exit status ${r.status}`).replace(/\.$/, '');
  ctx.data.reopen = { tag: candidate.owner.tag, at: ctx.now(), result: result_, message: result_ === 'failed' ? clip(redact(why, ctx.env_(), ctx.secrets()), 200) : '', posted: result_ === 'failed' };
  delete ctx.memo.containers; delete ctx.memo.expected; delete ctx.memo.databaseReady;
  if (result_ === 'failed') await saveOrWarn(ctx); else await postReopen(ctx);
}

// What the gateways say about maintenance mode, for `status` and the health check: 'upgrading' when a gateway container was created with
// WAREHOUSE_MAINTENANCE=upgrading (so it answers 503 to every API request), 'off' when they were not, null when no gateway container can be read.
export function gatewayMaintenance(ctx) {
  let found = null;
  try {
    for (const c of ctx.containers().filter(item => item.service === 'gateway' || item.service === LAN_SERVICE)) {
      const inspected = ctx.run('docker', ['inspect', '--format', '{{range .Config.Env}}{{println .}}{{end}}', c.id]);
      if (inspected.status !== 0) continue;
      const word = /^WAREHOUSE_MAINTENANCE=(.*)$/m.exec(String(inspected.stdout ?? ''))?.[1];
      if (word === 'upgrading') return 'upgrading';
      found = 'off';
    }
  } catch { return null; }
  return found;
}

// ---------------------------------------------------------------- alerting
// A mute covers every alert but the ones that say no backup exists, that the backup depends on a unit that is out of date, or that an
// upgrade stopped half way: a facility that muted "everything" for a week while a service was being repaired would otherwise also silence
// the only warning that its data is not being saved, or that it is closed to phones and half upgraded.
export const UPGRADE_ALERT = 'upgrade_interrupted';
export const NEVER_MUTED = ['backup_missing', 'backup_failed', OFFHOST_ALERT, LEGACY_DAILY_ALERT, UPGRADE_ALERT];
const listIds = ids => (ids.length > 1 ? `${ids.slice(0, -1).join(', ')} and ${ids.at(-1)}` : ids.join(''));
export const isMuted = (data, id, now) => !NEVER_MUTED.includes(id) && Boolean((data.muteUntil && now < data.muteUntil) || (data.mutes?.[id] && now < data.mutes[id]));

// Updates the per-alert counters and returns what to tell Slack. Nothing is marked as sent here. A result with `hold` was not judged: its
// alert, if there is one, stays as it is.
export function evaluate(data, results, ran, now) {
  const seen = new Set();
  for (const r of results) {
    seen.add(r.id);
    if (r.hold) continue;
    let a = data.alerts[r.id];
    if (!r.ok) {
      a ??= data.alerts[r.id] = { failingRuns: 0, firingSince: null, lastSent: null };
      a.failingRuns = (a.failingRuns || 0) + 1; a.check = r.check; a.summary = r.summary; a.detail = r.detail;
      if (r.repeatHours !== undefined) a.repeatHours = r.repeatHours;   // an alert that repeats less often than the 4 hours of every other one
      if (!a.firingSince && (a.failingRuns >= LIMITS.failingRuns || r.immediate)) a.firingSince = now;
      // Failing again while its clear post was still unsent: a new episode, so its start is posted at once (not held by the old repeat time).
      if (a.clearPending) { a.lastSent = null; a.firingSince = (r.immediate ? now : null); a.failingRuns = 1; }
      a.clearPending = false;
    } else if (a) recover(data, r.id, a);
  }
  for (const [id, a] of Object.entries(data.alerts)) if (!seen.has(id) && ran.has(a.check)) recover(data, id, a);
  const start = [];
  const repeat = [];
  const clear = [];
  for (const [id, a] of Object.entries(data.alerts)) {
    const line = { id, summary: a.summary, detail: a.detail };
    if (a.clearPending) { if (isMuted(data, id, now)) delete data.alerts[id]; else clear.push(line); continue; }
    if (!a.firingSince || isMuted(data, id, now)) continue;
    // A clock that went backwards must not silence an alert for good.
    if (a.lastSent === null || a.lastSent > now) start.push(line);
    else if (now - a.lastSent >= (a.repeatHours > 0 ? a.repeatHours * HOUR : LIMITS.repeatMs)) repeat.push(line);
  }
  return { start, repeat, clear };
}
function recover(data, id, a) {
  if (a.firingSince && a.lastSent !== null) { a.clearPending = true; a.failingRuns = 0; a.firingSince = null; }
  else delete data.alerts[id];
}

// WH-146: the alerts a local-only facility shows administrators in the app (a banner on Home). Every run writes the alerts that are firing now
// and not muted to the database (warehouse_security.sync_server_alerts, migration 170): one that is no longer in the list is cleared there.
// Text goes through redact() like every outgoing alert. A failure is written to stderr and never stops the run.
export const SYNC_ALERTS_SQL = 'SELECT warehouse_security.sync_server_alerts(:\'alerts\'::jsonb)';
export function serverAlertList(ctx, now) {
  const env = ctx.env_();
  const secrets = ctx.secrets();
  const text = (value, n) => clip(redact(value ?? '', env, secrets), n);
  return Object.entries(ctx.data.alerts)
    .filter(([id, a]) => a.firingSince && !a.clearPending && !isMuted(ctx.data, id, now))
    .map(([id, a]) => ({ id: clip(id, 100), summary: text(a.summary, 200), detail: text(a.detail, 300), since: new Date(a.firingSince).toISOString() }));
}
export function syncServerAlerts(ctx, now) {
  if (!isLocalOnly(ctx) || !databaseReady(ctx)) return;
  try {
    const list = serverAlertList(ctx, now);
    const r = ctx.compose(['exec', '-T', '-e', 'PGOPTIONS=-c statement_timeout=10000', 'db', 'psql', '-X', '-q', '-v', 'ON_ERROR_STOP=1',
      '-U', 'supabase_admin', '-d', 'postgres', '-v', `alerts=${JSON.stringify(list)}`], { timeoutMs: 30000, input: `${SYNC_ALERTS_SQL};\n` });
    if (r.status !== 0) (ctx.log ?? stderrLog)(`could not write the server alerts for the app: ${clip(redact(r.stderr.trim(), ctx.env_(), ctx.secrets()), 200)}`);
  } catch (error) { (ctx.log ?? stderrLog)(`could not write the server alerts for the app: ${error.message}`); }
}

export function describe(ctx) {
  let company = '';
  const project = ctx.env_().WAREHOUSE_PROJECT_NAME ?? '';
  try { company = JSON.parse(ctx.readText(join(ctx.state, 'public/instance.json')) ?? '{}').companyName ?? ''; } catch { /* no manifest */ }
  return company ? `${company} (${project})` : project || ctx.state;
}
// The channel-neutral message for one audience (notify.mjs renders it for each channel; Slack gets the same text as always).
// `ended` (WH-713): excursions that were over before they could be posted. They are told as cleared, with their detail (from when to when).
export function formatAlerts({ start, repeat, clear, ended = [] }, name, env, secrets, audience = 'facility') {
  const text = (value, n) => clip(redact(value, env, secrets), n);
  const line = a => `- ${text(a.summary, 200)}${a.detail ? `: ${text(a.detail, 300)}` : ''}`;
  const sections = [];
  const add = (heading, list, format) => {
    if (list.length) sections.push({ heading, lines: list.map(format), items: list.map(a => ({ id: a.id, summary: text(a.summary, 200) })) });
  };
  add('FIRING', start, line);
  add('STILL FIRING', repeat, line);
  add('CLEARED', [...clear, ...ended], a => (ended.includes(a) ? line(a) : `- ${text(a.summary, 200)}`));
  return { audience, kind: 'alerts', name, sections };
}

// ---------------------------------------------------------------- posting
export const deliveryOf = (data, id) => (data.delivery[id] ??= { lastError: null, lastHeartbeat: null });

// Sends `message` to the targets in `list` through notify.mjs and writes the attempt to the local alert record
// (logs/alerts.jsonl; no URL, and a failure to write it never gets here). Resolves with one result per target; errors are
// redacted and clipped. Never throws.
async function sendAndRecord(ctx, list, message) {
  const raw = await deliver({ post: ctx.post }, list, message);
  const env = ctx.env_();
  const secrets = ctx.secrets();
  const results = raw.map(r => ({ target: r.target, label: r.label, ok: r.ok === true, status: r.status, error: r.ok ? undefined : clip(redact(r.error ?? 'not delivered', env, secrets), 200) }));
  const alerts = (message.sections ?? []).flatMap(s => (s.items ?? []).map(i => ({ id: i.id, change: s.heading, summary: i.summary })));
  ctx.alertLog().append({
    t: new Date(ctx.now()).toISOString(), audience: message.audience, kind: message.kind, ...(alerts.length ? { alerts } : {}),
    results: results.map(r => ({ target: r.target, ok: r.ok, ...(r.status === undefined ? {} : { status: r.status }), ...(r.error ? { error: r.error } : {}) })),
  });
  return results;
}

// If the state cannot be saved, say so once an hour (a stateless rule: only the run that starts in the first 5
// minutes of an hour), then stop the run.
async function saveOrWarn(ctx, change = null) {
  try { saveState(ctx.state, ctx.data, ctx.fsApi, { claim: keepEnded(ctx, change) }); } catch (error) {
    const list = targetsOf(ctx.targets(), pickAudience(ctx.targets(), 'facility'));
    if (list.length && new Date(ctx.now()).getMinutes() < 5) {
      const text = redact(`[WATCH] cannot save its state: ${error.message}`, ctx.env_(), ctx.secrets());
      try { await sendAndRecord(ctx, list, { audience: 'facility', kind: 'warning', name: describe(ctx), text }); } catch { /* nowhere left to report */ }
    }
    throw error;
  }
}

// Marks the message as sent and saves BEFORE sending, so a crash or a second process cannot send it twice; when no
// target accepted it the marks are undone and saved again. Each target's own outcome is kept in data.delivery[<target id>]
// (lastError is set by that target's failure and cleared only by its own success), so one channel's failure never hides
// another's. With several targets for one audience the message counts as delivered when any of them took it (a retry would
// repeat it to the others); the ones that failed still show their error.
// `ended` (endedClaim): the excursions of the message are claimed in that same save, so when it fails nothing is marked and nothing claimed. What the
// message says then depends on what was claimed: `message` is a function, and null means there is nothing left to send.
async function postThenKeep(ctx, list, message, apply, undo, ended = null) {
  const now = ctx.now();
  apply();
  await saveOrWarn(ctx, ended?.claim);
  const built = typeof message === 'function' ? message() : message;
  if (!built) return [];
  const results = await sendAndRecord(ctx, list, built);
  const posted = results.some(r => r.ok);
  if (!posted) undo();
  for (const r of results) deliveryOf(ctx.data, r.target).lastError = r.ok ? null : { at: now, message: r.error };
  if (ended?.mine.length || results.some(r => !r.ok)) await saveOrWarn(ctx, ended?.release(posted));
  return results;
}

// Sensor alerts (start, repeat and clear) go to the sensors audience when it has a target, everything else to the
// facility's. Without a sensors target the sensor alerts go to the facility's, so nothing is lost. An alert's start
// records where it went (`via`, an audience); its repeat and clear go to the same place, even when the routing changed
// meanwhile (a sensor channel added or removed), unless that audience is gone: then to the one that exists.
function audienceFor(ctx, alert, kind) {
  const via = kind === 'start' ? undefined : ctx.data.alerts[alert.id]?.via;
  return pickAudience(ctx.targets(), via ?? (isSensorAlert(alert.id) ? 'sensors' : 'facility'));
}
async function notify(ctx, plan) {
  const parts = { facility: { start: [], repeat: [], clear: [], ended: [] }, sensors: { start: [], repeat: [], clear: [], ended: [] } };
  for (const kind of ['start', 'repeat', 'clear']) for (const a of plan[kind]) parts[audienceFor(ctx, a, kind)][kind].push(a);
  for (const e of plan.ended) parts[audienceFor(ctx, e, 'start')].ended.push(e);
  await notifyTo(ctx, parts.facility, 'facility');
  await notifyTo(ctx, parts.sensors, 'sensors');
}
async function notifyTo(ctx, plan, audience) {
  const { start, repeat, clear } = plan;
  const list = targetsOf(ctx.targets(), audience);
  if (!start.length && !repeat.length && !clear.length && !plan.ended.length) return;
  // No target for this audience: nothing is posted; a sensor alert's stretch says "no alert channel set up" (WH-157).
  const told = start.map(a => ({ parts: ctx.ended?.sensors.find(s => a.id === `sensor_range:${s.id}`)?.live ?? [] })).filter(a => a.parts.length);
  if (!list.length) {
    recordStretchAlerts(ctx, start, { state: 'no_channel' });
    recordEnded(ctx, [...told, ...plan.ended], { state: 'no_channel' });
    for (const e of plan.ended) e.done = true;
    return;
  }
  const { data } = ctx;
  const now = ctx.now();
  const ended = plan.ended.length ? endedClaim(ctx, plan.ended) : null;
  const message = () => {
    const alerts = { start, repeat, clear, ended: ended?.mine ?? [] };
    return Object.values(alerts).some(of => of.length) ? formatAlerts(alerts, describe(ctx), ctx.env_(), ctx.secrets(), audience) : null;
  };
  const sent = [...start, ...repeat].map(a => [a.id, data.alerts[a.id].lastSent, data.alerts[a.id].via]);
  const cleared = clear.map(a => [a.id, data.alerts[a.id]]);
  const results = await postThenKeep(ctx, list, message, () => {
    for (const [id] of sent) { data.alerts[id].lastSent = now; data.alerts[id].via = audience; }
    for (const [id] of cleared) delete data.alerts[id];
  }, () => {
    for (const [id, before, viaBefore] of sent) if (data.alerts[id]) { data.alerts[id].lastSent = before; if (viaBefore === undefined) delete data.alerts[id].via; else data.alerts[id].via = viaBefore; }
    for (const [id, entry] of cleared) data.alerts[id] = entry;
  }, ended);
  if (!results.length) return;
  const outcome = { state: results.some(r => r.ok) ? 'posted' : 'failed', via: audience };
  recordStretchAlerts(ctx, start, outcome);
  recordEnded(ctx, [...told, ...(ended?.mine ?? [])], outcome);
  if (outcome.state === 'posted') for (const e of ended?.mine ?? []) e.done = true;
}

// A restart of the host (the kernel's boot id changed since the previous run) is remembered once and said once in the daily status
// ("Host restarted at HH:MM"); it is information, never an alert. The first run only records the id. An unreadable id changes nothing.
export function noteHostBoot(ctx) {
  const { data } = ctx;
  const id = String(ctx.readText(join(ctx.proc, 'sys/kernel/random/boot_id')) ?? '').trim();
  if (!/^[0-9a-f-]{8,64}$/i.test(id)) return;
  if (data.bootId !== null && data.bootId !== id) data.hostRestart = { at: ctx.now() };
  data.bootId = id;
}
export function hostRestartLine(restart, now) {
  const when = `${pad(new Date(restart.at).getHours())}:${pad(new Date(restart.at).getMinutes())}`;
  return `Host restarted at ${when}${localDate(restart.at) === localDate(now) ? '' : ` on ${localDate(restart.at)}`}.`;
}

// ---------------------------------------------------------------- calendar rules
const pad = n => String(n).padStart(2, '0');
export const localDate = ms => { const d = new Date(ms); return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`; };
const parseTime = (text, fallback) => TIME_OF_DAY.exec(text) ?? TIME_OF_DAY.exec(fallback);
const minutesOfDay = ms => { const d = new Date(ms); return d.getHours() * 60 + d.getMinutes(); };

// One heartbeat per local calendar day, after heartbeatAt. A clock that went backwards (last in the future) is due.
export function heartbeatDue(now, last, heartbeatAt = DEFAULT_HEARTBEAT_AT) {
  if (last === null || last === undefined || now < last) return true;
  const m = parseTime(heartbeatAt, DEFAULT_HEARTBEAT_AT);
  return localDate(now) !== localDate(last) && minutesOfDay(now) >= Number(m[1]) * 60 + Number(m[2]);
}
// One heartbeat per target and calendar day (delivery[<target id>].lastHeartbeat): a failing target does not block the others.
async function heartbeat(ctx) {
  const { data } = ctx;
  const now = ctx.now();
  const firingOf = keep => Object.entries(data.alerts).filter(([id, a]) => a.firingSince && keep(id)).length;
  for (const target of ctx.targets()) {
    const before = data.delivery[target.id]?.lastHeartbeat ?? null;
    if (!heartbeatDue(now, before, ctx.heartbeatAt)) continue;
    let text;
    if (target.audience === 'sensors') {
      const firing = firingOf(isSensorAlert);
      text = `Monitoring is alive (sensor alerts) - ${describe(ctx)}\n${firing ? `${firing} sensor alert(s) firing.` : 'No sensor alerts firing.'}`;
    } else {
      const firing = firingOf(() => true);
      const notes = [];
      if (data.muteUntil && now < data.muteUntil) notes.push(`Alerts are muted until ${new Date(data.muteUntil).toISOString()}.`);
      const mutedIds = Object.entries(data.mutes ?? {}).filter(([, until]) => now < until).map(([id]) => id);
      if (mutedIds.length) notes.push(`Muted: ${mutedIds.join(', ')}.`);
      if (notes.length) notes.push(`${listIds(NEVER_MUTED)} are never muted: they are posted anyway.`);
      const muted = notes.length ? ` ${notes.join(' ')}` : '';
      text = `Monitoring is alive - ${describe(ctx)}\n${firing ? `${firing} alert(s) firing.` : 'No alerts firing.'}${muted}`;
      // A field of the daily status, not a result or an alert: a failed lookup leaves it out.
      // Looked up once per local day (data.releaseCheck), also when the post has to be retried.
      let release = null;
      const day = localDate(now);
      if (data.releaseCheck?.date === day) release = data.releaseCheck.line;
      else { try { release = (await ctx.releaseLine()) ?? null; data.releaseCheck = { date: day, line: release }; } catch { /* information only */ } }
      if (release) text += `\nRelease: ${release}`;
    }
    const restart = target.audience === 'sensors' ? null : data.hostRestart;
    if (restart) text += `\n${hostRestartLine(restart, now)}`;
    const message = { audience: target.audience, kind: 'heartbeat', name: describe(ctx), text: redact(text, ctx.env_(), ctx.secrets()) };
    await postThenKeep(ctx, [target], message, () => { deliveryOf(data, target.id).lastHeartbeat = now; if (restart && data.hostRestart === restart) data.hostRestart = null; }, () => { deliveryOf(data, target.id).lastHeartbeat = before; if (restart && data.hostRestart === null) data.hostRestart = restart; });
  }
}

// The daily window starts at the latest local occurrence of dailyAt that is not after now and lasts 6 hours. Its
// local calendar date names the day: it is the same rule across a clock change or midnight.
export function dailyWindow(now, dailyAt) {
  const m = parseTime(dailyAt, DEFAULT_DAILY_AT);
  const d = new Date(now);
  let start = new Date(d.getFullYear(), d.getMonth(), d.getDate(), Number(m[1]), Number(m[2]), 0, 0).getTime();
  if (start > now) { const y = new Date(d.getFullYear(), d.getMonth(), d.getDate() - 1, Number(m[1]), Number(m[2]), 0, 0); start = y.getTime(); }
  return { start, date: localDate(start), open: now - start < LIMITS.dailyWindowMs };
}

// ---------------------------------------------------------------- backups pruning
const BACKUP_STAMP = /^warehouse-(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z/;
const stampMs = name => { const m = BACKUP_STAMP.exec(name); return m ? Date.UTC(+m[1], +m[2] - 1, +m[3], +m[4], +m[5], +m[6]) : null; };
const instanceIdOf = path => { try { return JSON.parse(readFileSync(path, 'utf8')).instanceId ?? null; } catch { return null; } };

// The backups the daily pass has verified: $STATE/config/backups-verified.list, one "NAME EPOCH [SECONDS]" line per backup (EPOCH: seconds
// since 1970 when its verify passed; SECONDS, when the writer knew it: how long that verify took), newest last. Outside any backup, written
// by `prune-backups --verified` and by `record-verified` (upgrade.sh records the backup it proved before an upgrade), read by
// the pruning below and by scripts/backup.sh (the newest backup verified within the last two days is the next night's link base). A name that no
// longer exists as a directory is dropped when the list is written; a line that is not a backup name is ignored; a reader that knows only
// "NAME EPOCH" (backup.sh, backup-usb.sh and the preflight take the first and second field with awk) is not disturbed by the third.
export const verifiedListPath = state => join(state, 'config/backups-verified.list');
export function readVerifiedList(state) {
  const path = verifiedListPath(state);
  const entry = lstatSync(path, { throwIfNoEntry: false });
  if (!entry?.isFile()) return [];   // absent, or a link / directory in its place: no list
  let text;
  try { text = readFileSync(path, 'utf8'); } catch { return []; }
  const byName = new Map();
  for (const line of text.split('\n')) {
    const [name, epoch, seconds] = line.trim().split(/\s+/);
    if (name && BACKUP_DIR_PATTERN.test(name)) { byName.delete(name); byName.set(name, { epoch: Number(epoch) || 0, seconds: /^\d{1,7}$/.test(seconds ?? '') ? Number(seconds) : null }); }
  }
  return [...byName].map(([name, { epoch, seconds }]) => (seconds === null ? { name, epoch } : { name, epoch, seconds }));
}
const writeVerifiedList = (state, entries) => writeFileAtomic(verifiedListPath(state), entries.map(e => `${e.name} ${e.epoch}${e.seconds === undefined ? '' : ` ${e.seconds}`}\n`).join(''));
const backupDirExists = (state, name) => Boolean(lstatSync(join(state, 'backups', name), { throwIfNoEntry: false })?.isDirectory());
// Records `name` (a backup directory in $STATE/backups) as verified now: its line goes last, any older line of the same name
// goes, and so do the lines of backups that no longer exist. Throws when `name` is not such a directory.
export function recordVerified(state, name, now = Date.now(), seconds = null) {
  if (typeof state !== 'string' || !state.startsWith('/')) throw new Error(`the state path must be absolute: ${state}`);
  if (!BACKUP_DIR_PATTERN.test(String(name))) throw new Error(`not a backup name: ${name}`);
  if (!backupDirExists(state, name)) throw new Error(`${name} is not a backup directory in ${join(state, 'backups')}`);
  if (seconds !== null && !(Number.isInteger(seconds) && seconds >= 0 && seconds <= 9999999)) throw new Error(`not a number of seconds: ${seconds}`);
  const kept = readVerifiedList(state).filter(e => e.name !== name && backupDirExists(state, e.name));
  writeVerifiedList(state, [...kept, seconds === null ? { name, epoch: Math.floor(now / 1000) } : { name, epoch: Math.floor(now / 1000), seconds }]);
}

// The size of the stored files a backup holds: storage_bytes= in metadata.txt (format v6, a tree), else the size of storage.tar.gz
// (format v5), the same two figures scripts/restore.sh checks the free space against. Null when the backup records neither.
export function backupStorageBytes(dir) {
  try {
    const meta = lstatSync(join(dir, 'metadata.txt'), { throwIfNoEntry: false });
    if (!meta?.isFile()) return null;
    const recorded = /^storage_bytes=(\d{1,15})$/m.exec(readFileSync(join(dir, 'metadata.txt'), 'utf8'))?.[1];
    if (recorded !== undefined) return Number(recorded);
    const tarball = lstatSync(join(dir, 'storage.tar.gz'), { throwIfNoEntry: false });
    return tarball?.isFile() ? tarball.size : null;
  } catch { return null; }
}
// The newest backup on the verified list that still exists and records a size: { name, bytes, dumpBytes }, or null.
export function newestVerifiedBackup(state) {
  const names = readVerifiedList(state).map(e => e.name).filter(name => backupDirExists(state, name)).sort().reverse();
  for (const name of names) {
    const bytes = backupStorageBytes(join(state, 'backups', name));
    if (bytes !== null) return { name, bytes, dumpBytes: backupDumpBytes(join(state, 'backups', name)) };
  }
  return null;
}
// The size of the database dump of a backup (what a restore replays), 0 when there is none to be read.
function backupDumpBytes(dir) {
  try {
    const dump = lstatSync(join(dir, 'database.dump'), { throwIfNoEntry: false });
    return dump?.isFile() ? dump.size : 0;
  } catch { return 0; }
}
// The migration state a backup was taken at: migration_fingerprint= of its integrity.txt (scripts/backup-integrity.sql), or null.
const migrationFingerprintOf = path => { try { return /^migration_fingerprint=([0-9a-f]{64})$/m.exec(readFileSync(path, 'utf8'))?.[1] ?? null; } catch { return null; } };

// A backup that is being removed is first renamed to this prefix (one atomic step): the name is then no longer a backup, so a
// pass cut short while it removes a large tree leaves a leftover that the next pass finds and finishes instead of an
// unrecognisable half-backup that nothing would ever prune.
const REMOVING_PREFIX = '.warehouse-backup-removing.';
// Directories get u+rwx first (rsync keeps the modes of the source tree, and a read-only folder cannot be emptied); files are never
// chmodded, they may be hard links shared with other backups.
function removeBackupTree(path) {
  spawnSync('find', [path, '-type', 'd', '-exec', 'chmod', 'u+rwx', '{}', '+'], { stdio: 'ignore' });
  rmSync(path, { recursive: true, force: true });
}
// The backup that an interrupted upgrade.sh recorded as the way back, or null (no record, an invalid one, or none that names a backup).
function upgradeBackupName(state) {
  try {
    const record = readUpgradeRecord(state);
    const name = record && !record.invalid && record.backup ? record.backup.split('/').filter(Boolean).pop() : '';
    return name && BACKUP_DIR_PATTERN.test(name) ? name : null;
  } catch { return null; }
}

// Keeps the newest `keep` backup directories of THIS installation in $STATE/backups and removes the older ones.
// A directory counts only when its name is one backup.sh gives, it is a real directory holding metadata.txt, and its
// instance.json names the same instanceId as $STATE/public/instance.json. Manual backups in that directory that meet
// these rules count towards `keep`. Never removed, on top of the newest `keep`: `protect` (the backup just made), the
// newest backup on the verified list that still exists, whatever its age, and the backup that an interrupted upgrade recorded
// as its way back (config/upgrade-in-progress). When nothing newer has been verified, the verified one is therefore kept
// through any number of nights whose verify failed. Removal order, in case the pass is cut short: backups that were never
// verified and are older than the newest verified one first, then the rest, each newest first. Nothing at all is removed when
// any warehouse-* name is dated more than an hour ahead of now (a clock that was wrong would otherwise make the newest-first
// order delete good backups). Names of removed backups leave the verified list. A folder that does not exist yet has nothing to prune.
// Also kept, for LIMITS.keepMigrationStateMs after the backup's own date: the newest verified backup of each distinct migration state
// (a changed set of applied migrations makes a new fingerprint), so that the copy from before a schema change outlives the nightly
// rotation for two months. A backup without a readable integrity.txt has no state to be the newest of.
// Returns { removed, note, verifiedKept } (verifiedKept: the name of the newest verified backup of this installation that exists, or '').
export function pruneBackups(state, { keep = LIMITS.keepBackups, protect = null, now = Date.now() } = {}) {
  if (typeof state !== 'string' || !state.startsWith('/')) throw new Error(`the state path must be absolute: ${state}`);
  const dir = join(state, 'backups');
  let names;
  try { names = readdirSync(dir); } catch (error) { if (error.code === 'ENOENT') return { removed: [], note: '', verifiedKept: '' }; throw error; }
  const mine = instanceIdOf(join(state, 'public/instance.json'));
  const ours = !mine ? [] : names.filter(name => {
    if (!BACKUP_DIR_PATTERN.test(name)) return false;
    const s = lstatSync(join(dir, name), { throwIfNoEntry: false });
    const meta = lstatSync(join(dir, name, 'metadata.txt'), { throwIfNoEntry: false });
    return Boolean(s?.isDirectory()) && !s.isSymbolicLink() && Boolean(meta?.isFile()) && instanceIdOf(join(dir, name, 'instance.json')) === mine;
  }).sort().reverse();
  const verified = new Set(readVerifiedList(state).map(e => e.name).filter(name => ours.includes(name)));
  const newestVerified = [...verified].sort().at(-1) ?? null;
  const future = names.find(name => { const t = stampMs(name); return t !== null && t > now + LIMITS.futureBackupMs; });
  if (future) return { removed: [], note: `pruning skipped: ${future} is dated in the future (check the clock)`, verifiedKept: newestVerified ?? '' };
  if (!mine) return { removed: [], note: 'pruning skipped: public/instance.json has no instanceId', verifiedKept: '' };
  const protectName = protect ? String(protect).split('/').pop() : null;
  const upgradeName = upgradeBackupName(state);
  const kept = new Set([...ours.slice(0, keep), protectName, newestVerified]);
  const uploading = offsiteUpload(state)?.name ?? null;   // a first upload can outlast the nights that would remove its backup
  const newestOfState = new Map();   // fingerprint -> newest verified backup that has it (ours is newest first)
  for (const name of ours) {
    if (!verified.has(name)) continue;
    const fingerprint = migrationFingerprintOf(join(dir, name, 'integrity.txt'));
    if (fingerprint !== null && !newestOfState.has(fingerprint)) newestOfState.set(fingerprint, name);
  }
  const ofEarlierState = [...newestOfState.values()].filter(name => !kept.has(name) && now - stampMs(name) <= LIMITS.keepMigrationStateMs);
  for (const name of ofEarlierState) kept.add(name);
  const doomed = ours.filter(name => !kept.has(name));
  const notes = [];
  if (ofEarlierState.length) notes.push(`kept ${ofEarlierState.join(', ')}, the newest verified backup of an earlier migration state (60 days)`);
  if (uploading && doomed.includes(uploading)) { doomed.splice(doomed.indexOf(uploading), 1); notes.push(`kept ${uploading}, which is being sent to the off-site copy`); }
  if (upgradeName && doomed.includes(upgradeName)) { doomed.splice(doomed.indexOf(upgradeName), 1); notes.push(`kept ${upgradeName}, the backup of the interrupted upgrade (config/upgrade-in-progress)`); }
  const neverVerifiedOlder = name => newestVerified !== null && !verified.has(name) && name < newestVerified;
  const removed = [...doomed.filter(neverVerifiedOlder), ...doomed.filter(name => !neverVerifiedOlder(name))];
  for (const name of names) if (name.startsWith(REMOVING_PREFIX)) removeBackupTree(join(dir, name));   // finish a removal that was cut short
  for (const name of removed) {
    const doing = join(dir, `${REMOVING_PREFIX}${name}`);
    renameSync(join(dir, name), doing);
    removeBackupTree(doing);
  }
  if (removed.length) {
    const entries = readVerifiedList(state);
    if (entries.some(e => removed.includes(e.name))) { try { writeVerifiedList(state, entries.filter(e => !removed.includes(e.name))); } catch { /* names that do not exist are ignored on reading */ } }
  }
  return { removed, note: notes.join('; '), verifiedKept: newestVerified ?? '' };
}

// ---------------------------------------------------------------- daily jobs
function writeJobStatus(ctx, job, ok, message, extra = {}) {
  const now = ctx.now();
  const previous = fieldsOf(ctx.readText(backupStatusPath(ctx.state, job)));
  const success = ok ? Math.floor(now / 1000) : Number(previous.last_success_epoch) || 0;
  const clean = String(message).replace(/[\r\n]+/g, ' ').slice(0, 400);
  const lines = [`result=${ok ? 'ok' : 'failed'}`, `finished_utc=${new Date(now).toISOString()}`, `finished_epoch=${Math.floor(now / 1000)}`,
    `last_success_epoch=${success}`, `message=${clean}`, ...Object.entries(extra).map(([k, v]) => `${k}=${v}`)];
  writeFileAtomic(backupStatusPath(ctx.state, job), `${lines.join('\n')}\n`);
}
const lastLine = text => String(text).trim().split('\n').filter(Boolean).pop() ?? '';
export const dailyResultPath = state => join(state, 'config/watch-daily.result');

// Turns watch-daily.sh's result file into { skipped } or { backup, verify, prune, retention } steps. A pass that was cut short (no done=1) keeps
// the results that are in the file: the first step that is missing is the one that was running, and only that one failed; the steps after it
// did not run. `offsite` is there only when it is that step (else scripts/offsite.sh has recorded its own end).
export function interpretDaily(ctx, run, fields) {
  const step = (key, fallback = 'skipped') => ({ result: fields[key] ?? fallback, message: fields[`${key}_message`] ?? '' });
  if (fields.lock === 'held' || run.status === 75) return { skipped: 'operator lock is held' };
  const cut = fields.done !== '1';
  const why = run.interrupted ? 'the daily run was cut short (a power cut or a kill)' : run.timedOut ? 'the daily run timed out'
    : `the daily run did not finish${lastLine(run.stderr) ? `: ${lastLine(run.stderr)}` : ''}`;
  if (fields.backup === 'skipped') return { skipped: fields.backup_message || 'the database is not running or not healthy' };
  const backup = { ...step('backup', 'failed'), dir: fields.backup_dir ?? null, warning: fields.backup_warning ?? '' };
  if (cut && !fields.backup) backup.message = why;
  const dir = backup.dir;
  if (backup.result === 'ok' && !(dir && BACKUP_DIR_PATTERN.test(dir.split('/').pop()) && resolve(dir, '..') === resolve(ctx.state, 'backups'))) {
    backup.result = 'failed'; backup.message = cut ? why : 'backup finished but its location could not be read';
  }
  const steps = { backup, verify: step('verify'), prune: { ...step('prune'), pruned: Number(fields.pruned) || 0, verifiedKept: fields.verified_kept ?? '' }, retention: step('retention') };
  if (!cut) return steps;
  if (!fields.retention) steps.retention.message = 'retention not run: the daily run did not finish';
  const sends = fields.verify === 'ok' && offsiteStatus(ctx.state).enabled;
  const running = ['backup', 'verify', 'prune', 'retention', ...(sends ? ['offsite'] : [])].find(key => !fields[key]);
  if (running) steps[running] = { ...steps[running], result: 'failed', message: why };
  return steps;
}

export async function dailyRunner(ctx) {
  const resultFile = dailyResultPath(ctx.state);
  const env = { ...process.env, WAREHOUSE_STATE_DIR: ctx.state };
  delete env.WAREHOUSE_BACKUP_DIR;
  const launch = ctx.runGroup ?? ((command, args, options) => ctx.run(command, args, options));
  env.WAREHOUSE_WATCH_PASS_SECS = String(LIMITS.dailyHardMs / 1000);   // the off-site copy gets what the other steps left of it
  const r = await launch('bash', [join(ctx.root, 'scripts/watch-daily.sh'), resultFile], { timeoutMs: LIMITS.dailyHardMs, env });
  return interpretDaily(ctx, r, fieldsOf(ctx.readText(resultFile)));
}

// What the pass says about the verified backup that pruning keeps, when today's backup is not it.
// (Put before the reason of a failed verify, not after it: the status line cuts a message at 400 characters.)
function keptNote(prune) {
  if (prune.verifiedKept) return ` (the newest verified backup, ${prune.verifiedKept}, is kept)`;
  return prune.result === 'ok' ? ' (no backup is on record as verified yet)' : '';
}

// Records one finished pass; returns whether today's backup is done (made and verified).
function recordDaily(ctx, data, outcome, attempt, secrets) {
  const now = ctx.now();
  const env = ctx.env_();
  const clean = text => redact(text, env, secrets);
  const date = localDate(now);
  const { backup, verify } = outcome;
  const name = backup.dir ? backup.dir.split('/').pop() : '';
  const backupOk = backup.result === 'ok' && verify.result === 'ok';
  let message;
  if (backup.result !== 'ok') message = backup.message.startsWith('backup') || backup.message.startsWith('the daily') ? backup.message : `backup failed: ${backup.message}`;
  else if (verify.result !== 'ok') message = `backup ${name} was made but verification failed${keptNote(outcome.prune)}: ${verify.message}`;
  else message = `backup ${name} verified${outcome.prune.pruned ? `; removed ${outcome.prune.pruned} old` : ''}${outcome.prune.message ? `; ${outcome.prune.message}` : ''}${backup.warning ? `; ${backup.warning}` : ''}`;
  // Once a week (Monday), information only: one drive that never leaves the building is not a copy away from it.
  const rotation = backupOk && new Date(now).getDay() === 1 ? usbRotationNote(ctx.state, now) : null;
  if (rotation) message = `${message}; ${rotation}`;
  message = `${clean(message)}${backupOk ? '' : ` (attempt ${attempt} of ${LIMITS.dailyAttempts})`}`;
  data.lastDailyRun.backup = { date, at: now, result: backupOk ? 'ok' : 'failed', message };
  try { writeJobStatus(ctx, 'backup', backupOk, message, name && backup.result === 'ok' ? { backup: name } : {}); } catch { /* the state file carries the result */ }

  // Pruning belongs to the retention job: its failure is reported as a retention failure.
  const { retention, prune } = outcome;
  let retentionResult = retention.result;
  // Pruning and retention run whatever the backup and its verify said, so the retention line also tells what pruning did when
  // today's backup is not the news (a refused or unverified backup is when old backups matter most).
  const removedText = !backupOk && prune.result === 'ok' ? `${prune.pruned ? `; removed ${prune.pruned} old backup${prune.pruned === 1 ? '' : 's'}${keptNote(prune)}` : ''}${prune.message ? `; ${prune.message}` : ''}` : '';
  const defaultNote = { ok: `retention applied${removedText}`, skipped: 'retention not run' };
  let retentionMessage = retention.message || defaultNote[retention.result] || '';
  if (prune.result === 'failed') { retentionResult = 'failed'; retentionMessage = `removing old backups failed: ${prune.message}`; }
  retentionMessage = clean(retentionMessage);
  data.lastDailyRun.retention = { date, at: now, result: retentionResult, message: retentionMessage };
  if (retentionResult !== 'skipped') {
    try { writeJobStatus(ctx, 'retention', retentionResult === 'ok', retentionMessage); } catch { /* the state file carries the result */ }
  }
  return backupOk;
}

// The off-site copy that was running when the pass was cut short: scripts/offsite.sh could not record its own end, so it is recorded here, as
// failed (offsite_upload_failed). It goes on the next night. An end that it did record in this pass stands.
function recordOffsiteCut(ctx, outcome, startedAt) {
  if (outcome.offsite?.result !== 'failed') return;
  const last = fieldsOf(ctx.readText(join(ctx.state, 'config/offsite.last')));
  if ((Number(last.finished_epoch) || 0) * 1000 >= startedAt) return;
  const r = ctx.run('bash', [join(ctx.root, 'scripts/offsite.sh'), 'mark-failed', `the upload was cut short: ${outcome.offsite.message}; it is tried again the next night`]);
  if (r.status !== 0) (ctx.log ?? stderrLog)(`the off-site copy that was cut short could not be recorded: ${clip(redact(lastLine(r.stderr), ctx.env_()), 200)}`);
}
// A pass that ended without its record (a power cut, a killed unit). When its result file proves that this pass made its backup and that the
// verify passed, tonight's backup is done: it is recorded now and no second one is made, which would close the app again. In any doubt
// (another night, no verify=ok, a backup from before this pass or one that is gone) nothing is recorded, and the night is tried again.
function settleCutPass(ctx, data, secrets) {
  const { startedAt } = data.dailyRunning;
  data.dailyRunning = null;
  const attempt = data.dailyAttempt;
  const win = dailyWindow(ctx.now(), ctx.dailyAt);
  if (!attempt || attempt.done || !win.open || attempt.date !== win.date) return;
  const outcome = interpretDaily(ctx, { status: null, stderr: '', interrupted: true }, fieldsOf(ctx.readText(dailyResultPath(ctx.state))));
  if (outcome.skipped || outcome.backup.result !== 'ok' || outcome.verify.result !== 'ok') return;
  if (stampMs(outcome.backup.dir.split('/').pop()) < Math.floor(startedAt / 1000) * 1000) return;
  if (!lstatSync(join(outcome.backup.dir, 'metadata.txt'), { throwIfNoEntry: false })?.isFile()) return;
  attempt.count += 1; attempt.lastAt = startedAt;
  attempt.done = recordDaily(ctx, data, outcome, attempt.count, secrets);
  recordOffsiteCut(ctx, outcome, startedAt);
  saveState(ctx.state, data, ctx.fsApi, { daily: true });
}

export async function runDaily(ctx, data, healthy, runner = dailyRunner, secrets = null) {
  const now = ctx.now();
  if (data.dailyRunning) {
    if (now >= data.dailyRunning.startedAt && now - data.dailyRunning.startedAt < LIMITS.jobStaleMs) return;
    settleCutPass(ctx, data, secrets);   // an interrupted pass (killed unit, power loss): stale
  }
  const win = dailyWindow(now, ctx.dailyAt);
  if (!win.open) return;
  // A new state file (or a reset one) waits for the next window instead of backing up at once.
  if (win.start < data.firstRun && !data.lastDailyRun.backup) return;
  if (!data.dailyAttempt || data.dailyAttempt.date !== win.date) data.dailyAttempt = { date: win.date, count: 0, lastAt: null, done: false };
  const attempt = data.dailyAttempt;
  if (attempt.done || attempt.count >= LIMITS.dailyAttempts) return;
  if (attempt.lastAt !== null && now >= attempt.lastAt && now - attempt.lastAt < LIMITS.dailyRetryMs) return;
  // The gate is a function for `daily` (its checks run only when a pass would start) and a value in tests.
  if (!(typeof healthy === 'function' ? await healthy() : healthy)) { data.dailySkipped = { at: now, reason: 'the database or a service is not up in this run' }; return; }

  data.dailyRunning = { job: 'daily', startedAt: now };
  saveState(ctx.state, data, ctx.fsApi, { daily: true });
  let outcome;
  try { outcome = await runner(ctx); } catch (error) {
    outcome = { backup: { result: 'failed', message: `the daily run crashed: ${error.message}` }, verify: { result: 'skipped' }, prune: { result: 'skipped' }, retention: { result: 'skipped', message: 'retention not run: the daily run crashed' } };
  }
  data.dailyRunning = null;
  if (outcome.skipped) { data.dailySkipped = { at: now, reason: redact(outcome.skipped, ctx.env_(), secrets) }; saveState(ctx.state, data, ctx.fsApi, { daily: true }); return; }
  data.dailySkipped = null;
  attempt.count += 1; attempt.lastAt = now;
  attempt.done = recordDaily(ctx, data, outcome, attempt.count, secrets);
  recordOffsiteCut(ctx, outcome, now);
  saveState(ctx.state, data, ctx.fsApi, { daily: true });
}

// The daily jobs need the database and the services the backup stops (scripts/backup.sh stops the gateway, functions, rest and
// storage, and the pooler when it runs) in THIS run: right after a boot the first runs find them down. The pooler counts only
// while it is running (a running one that is unhealthy would make the backup fail when it restarts it with --wait; one that was
// stopped on purpose is left alone by the backup). Not the other optional services and not the PDF renderer: a renderer that
// turned unhealthy after a host update must not stop the backups.
export const BACKUP_SERVICES = ['gateway', 'functions', 'rest', 'storage'];
export const BACKUP_OPTIONAL_SERVICES = ['supavisor'];
export function dailyHealthy(results) {
  const pg = results.find(r => r.id === 'postgres_down');
  if (!pg || !pg.ok) return false;
  return !results.some(r => !r.ok && (BACKUP_SERVICES.some(name => r.id === `service_down:${name}`)
    || (r.running && BACKUP_OPTIONAL_SERVICES.some(name => r.id === `service_down:${name}`))
    || r.id === 'check_error:services' || r.id === 'check_error:database'));
}

// ---------------------------------------------------------------- external heartbeat
// config/heartbeat-url: one https URL (blank lines and # comments are skipped) of a dead-man switch (healthchecks.io, or any address that alerts when its pings
// stop), written by the operator, mode 0600 because whoever knows the URL can fake the ping. Returns { url } (empty when
// there is no file) or { problem }.
export const heartbeatUrlPath = state => join(state, 'config/heartbeat-url');
export const HEARTBEAT_TIMEOUT_MS = 5000;
export function readHeartbeatUrl(state) {
  const path = heartbeatUrlPath(state);
  const stat = lstatSync(path, { throwIfNoEntry: false });
  if (!stat) return { url: '' };
  if (!stat.isFile() || stat.uid !== process.getuid() || (stat.mode & 0o077)) return { problem: 'config/heartbeat-url must be a regular file owned by the installation user with mode 0600' };
  const url = firstUrlLine(readFileOrNull(path) ?? '');
  if (!HEARTBEAT_URL_PATTERN.test(url)) return { problem: 'config/heartbeat-url must hold one https URL' };
  return { url };
}
// The end of every successful run: a GET with a 5 s limit. A failure is logged (never the URL, which is a secret) and
// never alerted: if the ping cannot leave, the dead-man switch is the thing that tells the operator.
export async function pingExternalHeartbeat(ctx) {
  const log = ctx.log ?? stderrLog;
  let found;
  try { found = readHeartbeatUrl(ctx.state); } catch (error) { log(`external heartbeat not sent: ${error.message}`); return; }
  if (found.problem) { log(`external heartbeat not sent: ${found.problem}`); return; }
  if (!found.url) return;
  const timeout = ctx.heartbeatTimeoutMs ?? HEARTBEAT_TIMEOUT_MS;
  try {
    const response = await ctx.fetch(found.url, { signal: AbortSignal.timeout(timeout), redirect: 'error' });
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
  } catch (error) {
    log(`external heartbeat ping failed: ${redact(String(error?.cause?.code ?? error?.message ?? error), ctx.env_()).split(found.url).join('[REDACTED]')}`);
  }
}

// ---------------------------------------------------------------- support link (WH-159)
// After each run, when config/support-link-url exists, one health report goes outward (scripts/support-link.mjs says what it holds). It is built
// only from what the checker already knows, never blocks the run past a short timeout and never raises an alert at the store.
const readJson = (ctx, path) => { try { return JSON.parse(ctx.readText(join(ctx.state, path)) ?? 'null'); } catch { return null; } };
// 'upgrade', 'backup' or 'operator_command' while a command that stops services on purpose runs (its markers: the operator lock, config/upgrade-in-progress,
// and the maintenance owner tag a live backup.sh writes); null otherwise, when the lock is stuck, or when a copy to the USB drive holds it (it stops none).
export function plannedStop(ctx, { stuck = false, passHolds = false } = {}) {
  if (stuck) return null;
  if (lockIsHeld(ctx)) {
    if (upgradeRecordExists(ctx.state)) return 'upgrade';
    if (runningUsbCopy(ctx)) return null;
    return passHolds || dailyPassRunning(ctx.data, ctx.now()) ? 'backup' : 'operator_command';
  }
  if (maintenanceMarked(ctx.state) && !upgradeRecordExists(ctx.state) && backupProcess(ctx, readBackupOwner(ctx.state)) === 'running') return 'backup';
  return null;
}
const freePercent = (ctx, path) => { try { const s = ctx.statfs(path); return 100 * Number(s.bavail) / Number(s.blocks); } catch { return null; } };
export function supportFacts(ctx, { planned = null, switchedOff = false } = {}) {
  const status = fieldsOf(ctx.readText(backupStatusPath(ctx.state, 'backup')));
  const usb = fieldsOf(ctx.readText(join(ctx.state, 'config/usb-backup.last')));
  const manifest = readJson(ctx, 'public/instance.json') ?? {};
  const release = readJson(ctx, 'public/release.json') ?? {};
  const compat = readJson(ctx, 'public/app-compat.json') ?? {};
  const verified = readVerifiedList(ctx.state).at(-1);
  const last = readLast(ctx.state);
  const lastSent = Date.parse(last.sentAt ?? '');
  const secs = value => ((Number(value) || 0) * 1000);
  return {
    instanceId: manifest.instanceId, facility: manifest.companyName, release: release.backendRelease, schemaHead: release.schemaHead, now: ctx.now(),
    hostRestarted: Boolean(ctx.data.hostRestart) && Number.isFinite(lastSent) && ctx.data.hostRestart.at > lastSent,
    lastBackupMs: Math.max(secs(status.last_success_epoch), newestBackupMs(ctx.state)) || null,
    lastVerifiedMs: verified ? verified.epoch * 1000 : null,
    offBoxMs: usb.result === 'ok' || usb.last_success_epoch ? secs(usb.last_success_epoch) || null : null,
    diskSystem: freePercent(ctx, '/'), diskData: freePercent(ctx, join(ctx.state, 'data')),
    alerts: Object.entries(ctx.data.alerts).filter(([, a]) => a.firingSince).map(([id, a]) => ({ id, since: a.firingSince })),
    alertChannelSet: targetsOf(ctx.targets(), 'facility').length > 0,
    minAppVersion: compat.minimumClientVersion, planned, switchedOff,
  };
}
export const supportReport = (ctx, options) => buildReport(supportFacts(ctx, options));
// Never throws and never alerts: a failed send is only in config/support-link.last, the log and `watch status`.
export async function sendSupportReport(ctx, { planned = null } = {}) {
  const log = ctx.log ?? stderrLog;
  try {
    const link = readSupportLink(ctx.state);
    if (link.problem) { log(`support link not sent: ${link.problem}`); return; }
    if (link.on) {
      removeClosing(ctx.state);   // switched on again: a leftover last-report address is stale
      await sendReport({ state: ctx.state, urls: link.urls, report: supportReport(ctx, { planned }), fetch: ctx.fetch, now: ctx.now(), log, timeoutMs: ctx.supportTimeoutMs });
      return;
    }
    // Switched off by setup: one last report saying so, then nothing (tried for a day; then the address is dropped).
    const closing = closingLink(ctx.state, ctx.now());
    if (!closing) return;
    const done = !closing.expired && await sendReport({ state: ctx.state, urls: closing.urls, report: supportReport(ctx, { switchedOff: true }), fetch: ctx.fetch, now: ctx.now(), log, timeoutMs: ctx.supportTimeoutMs });
    if (done || closing.expired) removeClosing(ctx.state);
  } catch (error) { log(`support link not sent: ${clip(redact(String(error?.message ?? error), ctx.env_()), 120)}`); }
}

// ---------------------------------------------------------------- the run
// The checks that need none of the services the backup stops (the gateway, functions, rest, storage, the pooler): while the daily pass
// holds the operator lock these keep running. The others would only report the stop. The two sensor checks read the database, which the backup
// never stops, and know when the readings are held up by the stop (readingsFeed), so a cold room is watched all night (WH-713). The same checks
// go on during a copy to the USB drive: it stops nothing, but it reads and writes for an hour or more, which the others could take for a fault (WH-712).
export const PASS_SAFE_CHECKS = ['cpu', 'memory', 'disk', 'database', 'backups', 'break_glass', 'sensors_stale', 'sensor_alerts'];
// A pass the state calls running and younger than jobStaleMs (the daily unit's own limit): the holder of the lock, if it is held.
const dailyPassRunning = (data, now) => Boolean(data.dailyRunning) && data.dailyRunning.startedAt <= now && now - data.dailyRunning.startedAt < LIMITS.jobStaleMs;

export async function runOnce(deps, { checks = CHECKS, heal = selfHeal, reopen = reopenAfterBackup, follow = lanFollow } = {}) {
  const now = deps.now();
  const data = loadState(deps.state, now, deps.readText, deps.log);
  Object.assign(data, loadMutes(deps.state, deps.readText));
  const ctx = makeContext(deps, data);
  ctx.startingGrace = true;   // only this run tolerates a young "starting" container (see checkServices)
  // A checker unit from before the split still carries the daily time: the backup then runs below, inside this run.
  const legacy = Boolean(deps.env?.WAREHOUSE_WATCH_DAILY_AT);
  let stuck = false;
  let passHolds = false;
  let usbHolds = false;
  let heldSince = null;
  if (lockIsHeld(ctx)) {
    // Backup, restore, setup and stop stop services on purpose: judge nothing while one runs, unless it hangs. The daily pass
    // is such a command that runs for hours by design: the checks that do not need the stopped services go on, and the lock
    // is called stuck only after the pass's own limit (jobStaleMs, 4 h, the daily unit's TimeoutStartSec) instead of 2 hours. So is a copy
    // to the USB drive. It says itself since when it has the lock, so nothing is remembered for it: neither the pass before it nor a command
    // that follows it is counted together with it when no run saw the lock free between the two.
    // Any other command: after 2 hours, an upgrade after upgradeStuckMs (2 hours at least). Either way a lock cannot stay unnoticed for longer than a day.
    const usbCopy = runningUsbCopy(ctx);
    usbHolds = usbCopy !== null;
    if (usbHolds) data.busySince = null;
    else if (data.busySince === null || data.busySince > now) data.busySince = now;
    heldSince = usbHolds ? Math.min(usbCopy.startedAt, now) : data.busySince;
    // A pass that has come to its off-site copy has given the lock back (scripts/offsite.sh): whatever holds it now is another command.
    passHolds = !usbHolds && dailyPassRunning(data, now) && !offsiteUpload(deps.state, ctx)?.daily;
    // An upgrade holds the lock for a backup, the proof that it restores and the migrations: its limit follows how long those took last time.
    const limit = usbHolds ? LIMITS.usbCopyMs : passHolds ? LIMITS.jobStaleMs : upgradeRecordExists(deps.state) ? upgradeStuckMs(deps.state) : LIMITS.busyGiveUpMs;
    if (now - heldSince >= limit) { stuck = true; passHolds = false; usbHolds = false; }
    else if (!passHolds && !usbHolds) {
      saveState(deps.state, data, deps.fsApi, { claim: keepEnded(ctx) });
      await pingExternalHeartbeat(ctx);   // the checker is alive; it is the operator command that is busy
      await sendSupportReport(ctx, { planned: plannedStop(ctx) });
      return { skipped: 'operator lock is held', data };
    }
  } else {
    data.busySince = null;
    // A killed backup's maintenance mode, before the checks, so they see the API as it is after (see reopenAfterBackup).
    if (reopen) {
      try { await reopen(ctx); } catch (error) { (deps.log ?? stderrLog)(`reopening the API after an interrupted backup failed: ${clip(redact(String(error?.message ?? error), ctx.env_()), 200)}`); }
    }
  }
  ctx.passHolds = passHolds;
  ctx.usbHolds = usbHolds;
  const partial = passHolds || usbHolds;   // only the checks that need none of the other services, and no self-healing
  const { results, ran } = await runChecks(ctx, partial ? checks.filter(([name]) => PASS_SAFE_CHECKS.includes(name)) : checks);
  // Not while an operator command holds the lock (it stops services on purpose), nor while it is stuck.
  if (heal && !stuck && !partial) {
    const healed = await runChecks(ctx, [['self_heal', heal]]);
    results.push(...healed.results);
    for (const name of healed.ran) ran.add(name);
  }
  // The LAN fallback follows a changed address (WH-700), under the same conditions as self-healing.
  if (follow && !stuck && !partial) {
    const followed = await runChecks(ctx, [['lan_follow', follow]]);
    results.push(...followed.results);
    for (const name of followed.ran) ran.add(name);
  }
  const heldHours = stuck ? Math.floor((now - heldSince) / HOUR) : 0;
  results.push(result('operator_lock', 'operator_lock_stuck', !stuck, `An operator command has held the lock for ${heldHours} h or more`, 'Look for a hung setup, backup or restore, or an upgrade.sh waiting at a terminal for Enter after the operator actions (it stops by itself after 30 minutes of no answer): node scripts/watch.mjs status'));
  ran.add('operator_lock');
  // Immediate, and listed among NEVER_MUTED: the backup goes on, but a long pass now holds the 5-minute checks off, and an
  // installation that cannot run sudo (an agent-driven update) would otherwise never be told.
  if (legacy) {
    results.push(result('daily_timer', LEGACY_DAILY_ALERT, false, 'The daily backup still runs from the old checker unit',
      `Backups continue, but the checks wait while a backup runs. ${legacyDailyAdvice(deps.root ?? checkoutRoot, deps.state)}`, { immediate: true }));
  }
  ran.add('daily_timer');   // every run, so the alert clears once the unit is replaced
  data.lastRunAt = now;
  noteHostBoot(ctx);
  const plan = { ...evaluate(data, results, ran, now), ended: endedToPost(ctx, now) };
  syncServerAlerts(ctx, now);
  await notify(ctx, plan);
  settleEnded(ctx);
  await heartbeat(ctx);
  saveState(deps.state, data, deps.fsApi, { claim: keepEnded(ctx) });
  ctx.alertLog().ensure();   // the record exists after the first run, whether or not a channel is set
  await pingExternalHeartbeat(ctx);
  await sendSupportReport(ctx, { planned: plannedStop(ctx, { stuck, passHolds }) });
  // The old unit's pass, as it always ran (the old unit allows it 4 hours): after the checks, the alert and the ping, so none
  // of them waits for it and a crash of the pass loses nothing already saved.
  if (legacy && !stuck && !partial) {
    await runDaily(ctx, data, dailyHealthy(results), dailyRunner, ctx.secrets());
    saveState(deps.state, data, deps.fsApi, { daily: true });
  }
  return { results, plan, data };
}

// `watch.mjs daily`: what the daily timer runs. The gate (the database and the services the backup stops) is judged by the
// same two checks the checker runs, and only when a pass is about to start.
export const DAILY_GATE_CHECKS = [['database', checkDatabase], ['services', checkServices]];
export async function runDailyCommand(deps, { checks = DAILY_GATE_CHECKS, daily = dailyRunner } = {}) {
  const data = loadState(deps.state, deps.now(), deps.readText, deps.log);
  const ctx = makeContext(deps, data);
  // This unit never runs twice at once (systemd does not start an active oneshot), so a pass the state calls running while
  // nothing holds the operator lock was cut off (a power cut, a killed unit): clear the mark now instead of after 4 hours,
  // or the day's backup waits for the next trigger after that. What it had proved counts (settleCutPass).
  // A pass started by hand beside this unit may be at its off-site copy, which holds a lock of its own: that one is not cut off.
  if (data.dailyRunning && !lockIsHeld(ctx) && !offsiteUpload(deps.state, ctx)?.daily) settleCutPass(ctx, data, ctx.secrets());
  await runDaily(ctx, data, async () => dailyHealthy((await runChecks(ctx, checks)).results), daily, ctx.secrets());
  saveState(deps.state, data, deps.fsApi, { daily: true });
  return { data };
}

// ---------------------------------------------------------------- commands
const USAGE = `Usage: node scripts/watch.mjs run | daily | health [--wait SECONDS] | test-message [sensors] | history [--days N] | status | support-report | support-log [--days N] | mute MINUTES ["ALERT ID"] | unmute ["ALERT ID"]
  run           one pass of the checks (the systemd timer runs this every 5 minutes); it makes no backup, except under an old checker unit that sets WAREHOUSE_WATCH_DAILY_AT (daily_timer_legacy)
  daily         the daily backup, verification, pruning and retention, inside the window after --daily-at (its own timer runs this)
  health        the operator health check now: services, database, gateway, get_public_config RPC probe, PDF renderer (exit 1 on a fault; --wait: seconds to wait for the gateway, default 90)
  test-message  post a test message to the facility's alert channel (test-message sensors: to the separate sensor-alert channel)
  history       the local record of alert deliveries (logs/alerts.jsonl, 12 months): when, which alerts, which channel, delivered or failed; --days N (default 30)
  status        failing alerts, mutes, the daily jobs and the time zone
  support-report   print the exact report the support link would send now (nothing is sent)
  support-log   the reports the support link sent (logs/support-link.jsonl, 12 months); --days N (default 30)
  mute          silence all alerts (or one alert id, quoted when it has spaces) for MINUTES; backup_missing, backup_failed, offhost_copy_missing, daily_timer_legacy and upgrade_interrupted are never muted
  unmute        end the mute (all, or one alert id)
Mute before a deliberate stop.sh (or any planned stop): a stopped service is an alert like any other.
The daily backup, verification, pruning and retention run once a day inside a 6-hour window after the time chosen
with: sudo bash scripts/watch-timer.sh install --daily-at HH:MM (host local time; shown by status). Pruning keeps the
newest 7 backups of this installation in $STATE/backups (backups made by hand there count towards the 7) and always the
newest one that passed its verify; pruning and retention run even when the day's backup or verify failed.
Needs WAREHOUSE_STATE_DIR. Install the timer with: sudo bash scripts/watch-timer.sh install`;

// "Slack" (the labels of the audience's targets), or null when it has none. Never the address.
const channelsText = (ctx, audience) => {
  const labels = targetsOf(ctx.targets(), audience).map(t => `${ADAPTERS[t.type].label} configured`);
  return labels.length ? labels.join(', ') : null;
};
function statusLines(ctx, now) {
  const { data } = ctx;
  const lines = [`Installation: ${describe(ctx)}`, `Alert channel: ${channelsText(ctx, 'facility') ?? 'none (alerts are recorded, not posted)'}`,
    `Sensor alert channel: ${channelsText(ctx, 'sensors') ?? 'none (sensor alerts go to the facility channel)'}`];
  let external;
  try { external = readHeartbeatUrl(ctx.state); } catch { external = { problem: 'cannot be read' }; }
  lines.push(`External heartbeat: ${external.problem ? `not sent (${external.problem})` : external.url ? 'configured (pinged at the end of each run)' : 'none (config/heartbeat-url)'}`);
  lines.push(supportStatusLine(ctx.state, now));
  lines.push(`Time zone: ${Intl.DateTimeFormat().resolvedOptions().timeZone} (daily jobs start at ${ctx.dailyAt} in this zone)`);
  if (stoppedByOperator(ctx.state)) lines.push('Stack: stopped by the operator (config/stopped-by-operator); nothing restarts it at boot or by self-healing. Run start.sh to bring it back.');
  const interruptedUpgrade = interruptedUpgradeWarning(ctx.state);
  if (interruptedUpgrade) lines.push(`Upgrade: ${interruptedUpgrade}`);
  // Maintenance mode: what the gateway containers were started with (the fact: they answer 503 "upgrading" to every API request), and the marker
  // that makes the next start of one the same (the intention). Both are said when they differ.
  const gatewayWord = gatewayMaintenance(ctx);
  const marked = maintenanceMarked(ctx.state);
  if (gatewayWord === 'upgrading') lines.push('Maintenance mode: upgrading (the gateway answers 503 "upgrading" to every API request; phones are told the server is being updated). Open it with: bash scripts/maintenance.sh off');
  else if (marked) lines.push(`Maintenance mode: marked (${maintenancePath(ctx.state)} exists) but the gateway ${gatewayWord === 'off' ? 'runs without it; the next recreate closes it' : 'is not running; it starts closed'}. Open it with: bash scripts/maintenance.sh off`);
  if (data.alerts[LEGACY_DAILY_ALERT]) lines.push(`Daily backup: still run by the old checker unit, inside the 5-minute check. ${legacyDailyAdvice(ctx.root, ctx.state)}`);
  const firing = Object.entries(data.alerts).filter(([, a]) => a.firingSince);
  lines.push(firing.length ? `Firing: ${firing.map(([id]) => id).join(', ')}` : 'Firing: none');
  const failing = Object.entries(data.alerts).filter(([, a]) => !a.firingSince && a.failingRuns);
  if (failing.length) lines.push(`Failing once (not yet firing): ${failing.map(([id]) => id).join(', ')}`);
  if (data.muteUntil && now < data.muteUntil) lines.push(`All alerts muted until ${new Date(data.muteUntil).toISOString()}`);
  for (const [id, until] of Object.entries(data.mutes ?? {})) if (now < until) lines.push(`Muted until ${new Date(until).toISOString()}: ${id}`);
  for (const [job, run] of Object.entries(data.lastDailyRun)) lines.push(`Daily ${job}: ${run.result} on ${run.date} - ${run.message}`);
  if (data.dailyRunning) {
    const since = new Date(data.dailyRunning.startedAt).toISOString();
    lines.push(dailyPassRunning(data, now) ? `Daily pass: running since ${since} (it may take up to 4 hours; systemctl is-active <project>-daily.service says whether the unit is still working)`
      : `Daily pass: marked running since ${since} but cut short (the next daily trigger clears the mark)`);
  }
  const attempt = data.dailyAttempt;
  if (attempt) lines.push(`Daily pass ${attempt.date}: ${attempt.count} of ${LIMITS.dailyAttempts} attempts${attempt.done ? ', done' : ''}`);
  if (data.dailySkipped) lines.push(`Daily pass last skipped at ${new Date(data.dailySkipped.at).toISOString()}: ${data.dailySkipped.reason}`);
  if (data.memoryNote) lines.push(`Note: ${data.memoryNote}`);
  // The same wording as before the delivery layer: "Last Slack post failed" (facility) and "Last sensor Slack post failed".
  for (const audience of AUDIENCES) {
    const failed = data.delivery[TARGET_IDS[audience]]?.lastError;
    if (failed) lines.push(`Last ${audience === 'sensors' ? 'sensor ' : ''}${ADAPTERS.slack.label} post failed at ${new Date(failed.at).toISOString()}: ${failed.message}`);
  }
  lines.push(`Last heartbeat: ${data.delivery[TARGET_IDS.facility]?.lastHeartbeat ? new Date(data.delivery[TARGET_IDS.facility].lastHeartbeat).toISOString() : 'never'}`);
  return lines;
}

export async function main(argv, deps = defaultDeps(), out = text => console.log(text), err = text => console.error(text)) {
  const [command, ...args] = argv;
  if (!command || ['--help', '-h', 'help'].includes(command)) { out(USAGE); return command ? 0 : 1; }
  const now = deps.now();
  if (command === 'run') { await runOnce(deps); return 0; }
  if (command === 'daily') { await runDailyCommand(deps); return 0; }
  if (command === 'health') {
    if (args.length && !(args.length === 2 && args[0] === '--wait' && /^\d{1,4}$/.test(args[1]))) { out('health takes only --wait SECONDS.'); return 1; }
    const report = await runHealth(deps, { waitMs: args.length ? Number(args[1]) * 1000 : undefined });
    for (const line of report.lines) out(`${line.warn ? 'warn   ' : line.ok ? 'ok     ' : 'FAILED '}${line.text}`);
    return report.ok ? 0 : 1;
  }
  if (command === 'prune-backups') {
    // prune-backups [PATH] [--verified NAME]. Used by scripts/watch-daily.sh under its lock: PATH is the backup just made (never
    // pruned; none when the backup failed), NAME the backup whose verify passed (recorded in config/backups-verified.list
    // first, so that pruning never takes it); NAME or a path to it. Prints removed=N, note=TEXT and verified_kept=NAME.
    // Wrong arguments are said on standard error (watch-daily.sh reads the reason from there) and nothing is touched; a NAME that
    // is not a backup of this installation is a note, and pruning goes on without recording it.
    let protect = null;
    let verifiedName = null;
    for (let i = 0; i < args.length; i += 1) {
      if (args[i] === '--verified' && verifiedName === null && i + 1 < args.length) { verifiedName = args[i + 1].split('/').filter(Boolean).pop() ?? ''; i += 1; }
      else if (protect === null && !args[i].startsWith('--')) protect = args[i];
      else { err('Usage: prune-backups [PATH_OF_THE_BACKUP_JUST_MADE] [--verified NAME]'); return 1; }
    }
    const notes = [];
    if (verifiedName !== null) {
      if (!BACKUP_DIR_PATTERN.test(verifiedName) || !backupDirExists(deps.state, verifiedName)) notes.push(`--verified needs the name of a backup directory in ${join(deps.state, 'backups')} (it was '${verifiedName}'); nothing was recorded as verified`);
      else { try { recordVerified(deps.state, verifiedName, now); } catch (error) { notes.push(`could not record ${verifiedName} as verified: ${error.message}`); } }
    }
    const { removed, note, verifiedKept } = pruneBackups(deps.state, { protect, now });
    if (note) notes.push(note);
    out(`removed=${removed.length}\nnote=${notes.join('; ')}\nverified_kept=${verifiedKept}`);
    return 0;
  }
  if (command === 'record-verified') {
    // record-verified NAME [SECONDS]. Used by upgrade.sh, which has just proved the backup it took before an upgrade with
    // scripts/verify-restore.sh (SECONDS: how long that took): the backup goes on config/backups-verified.list, so that the
    // keep-for-60-days rule of pruneBackups holds for it too, and is not pruned as an unverified one. Nothing is pruned here.
    // NAME is a backup directory of this installation (or a path to one). Exit 1, with the reason on standard error, when it is not.
    const name = String(args[0] ?? '').split('/').filter(Boolean).pop() ?? '';
    const seconds = args.length > 1 ? (/^\d{1,7}$/.test(args[1]) ? Number(args[1]) : NaN) : null;
    if (args.length < 1 || args.length > 2 || Number.isNaN(seconds)) { err('Usage: record-verified BACKUP_NAME [SECONDS_THE_VERIFY_TOOK]'); return 1; }
    try { recordVerified(deps.state, name, now, seconds); } catch (error) { err(`could not record ${name} as verified: ${error.message}`); return 1; }
    out(`recorded ${name} as verified`);
    return 0;
  }
  if (command === 'history') {
    if (args.length && !(args.length === 2 && args[0] === '--days' && /^\d{1,4}$/.test(args[1]) && Number(args[1]) > 0)) { out('history takes only --days N (1 to 9999).'); return 1; }
    const days = args.length ? Number(args[1]) : 30;
    let entries;
    try { entries = readAlertLog(deps.state, { days, now }); } catch (error) { err(`cannot read ${join(deps.state, ALERT_LOG)} (${error?.code ?? 'error'})`); return 1; }
    out(entries.length ? entries.map(historyLine).join('\n') : `No alert deliveries are recorded for the last ${days} day${days === 1 ? '' : 's'}.`);
    return 0;
  }
  const ctx = makeContext(deps, Object.assign(loadState(deps.state, now, deps.readText), loadMutes(deps.state, deps.readText)));
  if (command === 'test-message') {
    const sensors = args[0] === 'sensors';
    const list = targetsOf(ctx.targets(), sensors ? 'sensors' : 'facility');
    if (!list.length) {
      out(sensors ? 'No sensor alert channel is configured for this installation; nothing was sent (sensor alerts go to the facility channel).' : 'No alert channel is configured for this installation; nothing was sent.');
      return 1;
    }
    const text = (sensors ? sensorTestMessage : testMessage)(describe(ctx));
    const results = await sendAndRecord(ctx, list, { audience: sensors ? 'sensors' : 'facility', kind: 'test', name: describe(ctx), text });
    // As before the delivery layer: an answer is said on the normal output, a network error on standard error as "Watch: ...".
    for (const r of results) { if (r.status === undefined) err(`Watch: ${r.error}`); else out(`${r.label} answered HTTP ${r.status}.`); }
    return results.every(r => r.ok) ? 0 : 1;
  }
  const data = ctx.data;
  if (command === 'status') { out(statusLines(ctx, now).join('\n')); return 0; }
  if (command === 'support-report') {
    // The exact body the next run would send (the open alerts are those of the last run; the time is now).
    out(serialize(supportReport(ctx, { planned: plannedStop(ctx) })).trimEnd());
    return 0;
  }
  if (command === 'support-log') {
    if (args.length && !(args.length === 2 && args[0] === '--days' && /^\d{1,4}$/.test(args[1]))) { out('support-log takes only --days N.'); return 1; }
    const entries = readLog(ctx.state, { days: args.length ? Number(args[1]) : 30, now });
    if (!entries.length) out('No support-link reports in that time.');
    for (const e of entries) {
      out(`${e.t}  ${e.state}  ${e.ok ? `sent to the ${e.address} address (HTTP ${e.status})` : `NOT SENT (${e.error})`}  ${e.bytes} bytes`);
      if (e.report) out(JSON.stringify(e.report, null, 2).split('\n').map(l => `    ${l}`).join('\n'));
    }
    return 0;
  }
  if (command === 'mute') {
    const minutes = Number(args[0]);
    if (!Number.isFinite(minutes) || minutes <= 0 || minutes > 60 * 24 * 14) { out('mute needs MINUTES (1 to 20160).'); return 1; }
    const until = now + minutes * MIN;
    if (args[1]) {
      if (!ALERT_ID.test(args[1])) { out('Not an alert id.'); return 1; }
      if (NEVER_MUTED.includes(args[1])) {
        const why = { [LEGACY_DAILY_ALERT]: 'it says the daily backup is kept running by an out-of-date unit', [UPGRADE_ALERT]: 'it says an upgrade stopped half way, with the facility closed to phones', [OFFHOST_ALERT]: 'it says the backups have no copy outside this host' }[args[1]] ?? 'it says no backup exists';
        out(`${args[1]} cannot be muted: ${why}.`);
        return 1;
      }
      data.mutes[args[1]] = until;
    } else data.muteUntil = until;
    saveMutes(deps.state, data);
    out(`Muted ${args[1] ?? 'all alerts'} until ${new Date(until).toISOString()}.${args[1] ? '' : ` ${listIds(NEVER_MUTED)} are not muted.`}`);
    return 0;
  }
  if (command === 'unmute') {
    if (args[0]) delete data.mutes[args[0]]; else { data.muteUntil = null; data.mutes = {}; }
    saveMutes(deps.state, data);
    out(`Unmuted ${args[0] ?? 'all alerts'}.`);
    return 0;
  }
  out(USAGE);
  return 1;
}

if (isMain(import.meta.url)) {
  const argv = process.argv.slice(2);
  try {
    const helpOnly = !argv[0] || ['--help', '-h', 'help'].includes(argv[0]);
    process.exitCode = await main(argv, helpOnly ? { now: () => Date.now() } : defaultDeps());
  } catch (error) {
    let env = {};
    try { env = readEnv(join(process.env.WAREHOUSE_STATE_DIR ?? '', 'config/compose.env')); } catch { /* no environment */ }
    console.error(`Watch: ${redact(error.message, env)}`);
    process.exitCode = 1;
  }
}
