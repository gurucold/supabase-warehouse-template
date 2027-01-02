import test from 'node:test';
import assert from 'node:assert/strict';
import { supportedNode, waitForDocker, DOCKER_WAIT_MS } from '../scripts/doctor-common.mjs';
import { canonicalOrigin } from '../scripts/configure.mjs';

test('operator configuration requires canonical HTTPS origins and supported Node', () => {
  assert.equal(supportedNode('22.17.0'), false);
  assert.equal(supportedNode('22.18.0'), true);
  assert.equal(canonicalOrigin('https://api.example.com'), 'https://api.example.com');
  for (const value of ['http://api.example.com', 'https://api.example.com/path', 'https://user:pass@api.example.com', 'https://api.example.com:8443', 'https://api.example.com?q=1']) assert.throws(() => canonicalOrigin(value));
});

// testvm2 F1 / known issue 3: a pre-created state under a root-owned parent passed
// the preflight and then failed with EACCES when setup staged its files next to it.
import { mkdtempSync, mkdirSync, writeFileSync, chmodSync, rmSync, utimesSync } from 'node:fs';
import { tmpdir, userInfo } from 'node:os';
import { join } from 'node:path';
import { checkStatePlacement, checkerWarnings, CHECKER_MAX_AGE_MS, NO_WEBHOOK_WARNING, NO_HEARTBEAT_WARNING, releaseNote, NO_SENSOR_WEBHOOK_WARNING, INVALID_SENSOR_WEBHOOK_WARNING, SAME_SENSOR_WEBHOOK_WARNING, stoppedWarning, timerUnit, dailyTimerUnit, freeSpaceVerdict, wslDriveCheck, hostMinimumWarnings, memTotalBytes, diskEncryptionWarning, NO_ENCRYPTION_WARNING } from '../scripts/doctor.mjs';

test('a fresh install refuses a state whose parent is not writable, naming the fix', { skip: process.getuid() === 0 && 'root can write anywhere' }, () => {
  const base = mkdtempSync(join(tmpdir(), 'state-parent-'));
  const parent = join(base, 'srv-warehouse');
  const state = join(parent, 'acme');
  try {
    mkdirSync(state, { recursive: true, mode: 0o700 });
    chmodSync(state, 0o700);
    chmodSync(parent, 0o555);
    assert.throws(() => checkStatePlacement(state), err => err.message.includes(`${parent} must be writable`) && err.message.includes('sudo chown'));
    chmodSync(parent, 0o755);
    assert.equal(checkStatePlacement(state), state);
  } finally { chmodSync(parent, 0o755); rmSync(base, { recursive: true, force: true }); }
});

test('a rerun of an installed state needs no write access to the parent', { skip: process.getuid() === 0 && 'root can write anywhere' }, () => {
  const base = mkdtempSync(join(tmpdir(), 'state-parent-'));
  const parent = join(base, 'srv-warehouse');
  const state = join(parent, 'acme');
  try {
    mkdirSync(join(state, 'config'), { recursive: true });
    chmodSync(state, 0o700);
    writeFileSync(join(state, 'config', 'compose.env'), 'AUTH_MODE=operator\n', { mode: 0o600 });
    chmodSync(parent, 0o555);
    assert.equal(checkStatePlacement(state), state);
  } finally { chmodSync(parent, 0o755); rmSync(base, { recursive: true, force: true }); }
});

test('a state that does not exist yet is checked against its parent', () => {
  const base = mkdtempSync(join(tmpdir(), 'state-parent-'));
  try {
    assert.equal(checkStatePlacement(join(base, 'acme')), base);
    assert.throws(() => checkStatePlacement('relative/path'), /absolute path outside this checkout/);
  } finally { rmSync(base, { recursive: true, force: true }); }
});

// TW-BE-020: central sign-in from a key file. The functions container reads public/<CENTRAL_JWKS_FILE>;
// when it is missing the router only logs a line, every exchange fails and get-public-config still offers
// central sign-in. A lost-host restore from a backup without the file left exactly that, with doctor passing.
import { readFileSync, symlinkSync } from 'node:fs';
import { checkAppCompatFile, checkCentralKeyFile } from '../scripts/doctor.mjs';
import { centralKeySet } from './backup-test-helpers.mjs';

function keyState(file) {
  const state = mkdtempSync(join(tmpdir(), 'doctor-central-'));
  mkdirSync(join(state, 'public'));
  if (file !== undefined) writeFileSync(join(state, 'public/central-jwks.json'), file);
  return state;
}
const fileEnv = { CENTRAL_ISSUER: 'https://login.association.example.test', CENTRAL_JWKS_URL: '', CENTRAL_JWKS_FILE: 'central-jwks.json' };

test('doctor fails when the configured central key file is missing, naming the file and the setup rerun', () => {
  const state = keyState();
  try {
    assert.throws(() => checkCentralKeyFile(fileEnv, state, { pending: false }), error => {
      assert.match(error.message, new RegExp(`${state}/public/central-jwks\\.json`));
      assert.match(error.message, /missing/);
      assert.match(error.message, /setup\.sh --operator[^]*--central-issuer https:\/\/login\.association\.example\.test[^]*--central-jwks-file/);
      return true;
    });
  } finally { rmSync(state, { recursive: true, force: true }); }
});

test('doctor accepts a usable central key file, and needs none when the keys are fetched or central sign-in is off', () => {
  const state = keyState(centralKeySet);
  const empty = keyState();
  try {
    assert.equal(checkCentralKeyFile(fileEnv, state, { pending: false }), '');
    // Nothing configured: no file is needed, whether or not one lies around.
    for (const env of [{}, { CENTRAL_ISSUER: '', CENTRAL_JWKS_URL: '', CENTRAL_JWKS_FILE: '' },
      { CENTRAL_ISSUER: fileEnv.CENTRAL_ISSUER, CENTRAL_JWKS_URL: 'https://login.association.example.test/jwks.json', CENTRAL_JWKS_FILE: '' }]) {
      assert.equal(checkCentralKeyFile(env, empty, { pending: false }), '');
    }
  } finally { rmSync(state, { recursive: true, force: true }); rmSync(empty, { recursive: true, force: true }); }
});

test('doctor fails on a central key file that is not a usable key set, or not a plain file', () => {
  const bad = {
    'not JSON': ['<html>moved</html>', /not a JSON key set/],
    'empty': ['', /not a JSON key set/],
    'no keys member': [JSON.stringify({ jwks: [] }), /not usable: key set malformed/],
    'no usable key': [JSON.stringify({ keys: [] }), /not usable: key set holds no P-256 signature key/],
    'larger than 64 KB': [JSON.stringify({ keys: JSON.parse(centralKeySet).keys, padding: 'x'.repeat(64 * 1024) }), /larger than 64 KB/],
  };
  for (const [label, [text, message]] of Object.entries(bad)) {
    const state = keyState(text);
    try {
      assert.throws(() => checkCentralKeyFile(fileEnv, state, { pending: false }), message, label);
      assert.throws(() => checkCentralKeyFile(fileEnv, state, { pending: true }), message, `${label}: the restore allowance covers a missing file only`);
    } finally { rmSync(state, { recursive: true, force: true }); }
  }
  const state = keyState();
  try {
    symlinkSync(join(state, 'public'), join(state, 'public/central-jwks.json'));
    assert.throws(() => checkCentralKeyFile(fileEnv, state, { pending: false }), /must be a regular file/);
    for (const name of ['../config/compose.env', '/etc/passwd', '.hidden', 'a b.json']) {
      assert.throws(() => checkCentralKeyFile({ ...fileEnv, CENTRAL_JWKS_FILE: name }, state, { pending: false }), /plain file name/, name);
    }
  } finally { rmSync(state, { recursive: true, force: true }); }
});

test('while a lost-host restore waits for the key file, doctor warns instead of failing the restore', () => {
  const state = keyState();
  const before = process.env.WAREHOUSE_CENTRAL_KEY_PENDING;
  try {
    const warning = checkCentralKeyFile(fileEnv, state, { pending: true });
    assert.match(warning, /central-jwks\.json[^]*missing[^]*setup\.sh --operator/);
    // restore-host hands this to restore.sh, and so to its doctor --local, through the environment; anything else is not an allowance.
    delete process.env.WAREHOUSE_CENTRAL_KEY_PENDING;
    assert.throws(() => checkCentralKeyFile(fileEnv, state), /missing/);
    process.env.WAREHOUSE_CENTRAL_KEY_PENDING = 'no';
    assert.throws(() => checkCentralKeyFile(fileEnv, state), /missing/);
    process.env.WAREHOUSE_CENTRAL_KEY_PENDING = 'yes';
    assert.match(checkCentralKeyFile(fileEnv, state), /missing/);
  } finally {
    if (before === undefined) delete process.env.WAREHOUSE_CENTRAL_KEY_PENDING; else process.env.WAREHOUSE_CENTRAL_KEY_PENDING = before;
    rmSync(state, { recursive: true, force: true });
  }
});

test('doctor runs the central key file check for --local and the full run, after the preflight return and before the health check', () => {
  const source = readFileSync(new URL('../scripts/doctor.mjs', import.meta.url), 'utf8');
  const call = source.indexOf('checkCentralKeyFile(env, state)');
  const preflight = source.indexOf("return 'Operator configuration, private paths and gateway port preflight passed.'");
  const health = source.indexOf('const health = await runHealth(');
  assert.ok(preflight > 0 && health > preflight, 'the doctor still has the shape this test expects');
  assert.ok(call > preflight && call < health, 'checkCentralKeyFile(env, state) sits between them');
  assert.equal(source.split('checkCentralKeyFile(env, state)').length, 2, 'one call site');
});

// X-6: the Compose requirement is the `up --wait-timeout` flag, checked by running doctor against a fake docker.
import { spawnSync } from 'node:child_process';
import { statfsSync } from 'node:fs';

function doctorWithCompose(help, extraBin = {}, mode = '--host-preflight', extraEnv = {}) {
  const base = mkdtempSync(join(tmpdir(), 'doctor-compose-'));
  try {
    const bin = join(base, 'bin');
    mkdirSync(bin);
    writeFileSync(join(bin, 'docker'), `#!/bin/sh
case "$*" in
  'compose version') echo 'Docker Compose version v5.6.1' ;;
  'info --format {{.ServerVersion}}') echo 29.9.1 ;;
  'compose up --help') printf '%s\\n' ${JSON.stringify(help)} ;;
  *) exit 1 ;;
esac
`, { mode: 0o755 });
    for (const [name, body] of Object.entries(extraBin)) writeFileSync(join(bin, name), `#!/bin/sh\n${body}\n`, { mode: 0o755 });
    const state = join(base, 'state');
    mkdirSync(state, { mode: 0o700 });
    return spawnSync(process.execPath, [new URL('../scripts/doctor.mjs', import.meta.url).pathname, mode], {
      encoding: 'utf8', env: { ...process.env, PATH: `${bin}:${process.env.PATH}`, WAREHOUSE_STATE_DIR: state, NODE_TEST_CONTEXT: '', ...extraEnv } });
  } finally { rmSync(base, { recursive: true, force: true }); }
}

test('doctor passes the Compose check when `up --help` lists --wait-timeout', { skip: Number(statfsSync(tmpdir()).bavail) * Number(statfsSync(tmpdir()).bsize) < 10 * 1024 ** 3 && 'needs 10 GiB free in the temp directory' }, () => {
  const run = doctorWithCompose('      --wait-timeout int   Maximum duration in seconds to wait for the project to be running|healthy');
  assert.equal(run.status, 0, run.stderr);
  assert.match(run.stdout, /Host prerequisites and state filesystem preflight passed/);
});

// Backups copy the stored files with rsync and unpack archives with GNU tar --xattrs (scripts/backup.sh, restore-host.sh).
// Setup and restore-host (--host-preflight) refuse a host without them and name the install command; start.sh (--preflight) and
// the other runs only warn, so a host that pulled this release without installing rsync can still start its services.
const WAIT = '      --wait-timeout int   Maximum duration in seconds to wait for the project to be running|healthy';
const SPACE = { skip: Number(statfsSync(tmpdir()).bavail) * Number(statfsSync(tmpdir()).bsize) < 10 * 1024 ** 3 && 'needs 10 GiB free in the temp directory' };
const NO_XATTRS = 'echo "rsync  version 3.2.7  protocol version 31"; printf "Capabilities:\\n    64-bit files, socketpairs, symlinks, hardlinks, ACLs,\\n    no xattrs, iconv\\nOptimizations:\\n    SIMD-roll, no asm-roll\\n"';
const WITH_XATTRS = 'echo "rsync  version 3.2.7  protocol version 31"; printf "Capabilities:\\n    64-bit files, socketpairs, symlinks, hardlinks, ACLs,\\n    xattrs, optional secluded-args, iconv\\nOptimizations:\\n    SIMD-roll, no asm-roll\\n"';
const BSD_TAR = 'case "$*" in *--xattrs*) echo "tar: unrecognized option --xattrs" >&2; exit 1 ;; esac; echo "bsdtar 3.7.2"';

test('doctor --host-preflight refuses a host without rsync, and names the install command', SPACE, () => {
  const run = doctorWithCompose(WAIT, { rsync: 'exit 127' });
  assert.equal(run.status, 1);
  assert.match(run.stderr, /Doctor: Missing or unavailable prerequisite: rsync \(the package rsync\) is missing; .*Install it: sudo apt-get install rsync/);
});

test('doctor --host-preflight refuses an rsync built without extended attributes, and a tar that is not GNU tar with --xattrs', SPACE, () => {
  let run = doctorWithCompose(WAIT, { rsync: NO_XATTRS });
  assert.equal(run.status, 1);
  assert.match(run.stderr, /Missing or unavailable prerequisite: this rsync was built without extended-attribute support .*Install the distribution's rsync: sudo apt-get install rsync/);
  run = doctorWithCompose(WAIT, { rsync: WITH_XATTRS });
  assert.equal(run.status, 0, run.stderr);
  assert.match(run.stdout, /Host prerequisites and state filesystem preflight passed/);
  run = doctorWithCompose(WAIT, { tar: BSD_TAR });
  assert.equal(run.status, 1);
  assert.match(run.stderr, /Missing or unavailable prerequisite: GNU tar with --xattrs support is missing; .*Install it: sudo apt-get install tar/);
  // Both missing: both are named in the one refusal.
  run = doctorWithCompose(WAIT, { rsync: 'exit 127', tar: BSD_TAR });
  assert.equal(run.status, 1);
  assert.match(run.stderr, /rsync \(the package rsync\) is missing[\s\S]*GNU tar with --xattrs support is missing/);
});

test('doctor --preflight and --local only warn about a missing rsync or tar: start.sh must still start the services', SPACE, () => {
  // The run goes on past the prerequisites and stops at the state, which this fixture does not have: that is the error, not rsync.
  for (const mode of ['--preflight', '--local']) {
    const run = doctorWithCompose(WAIT, { rsync: 'exit 127', tar: BSD_TAR }, mode);
    assert.match(run.stderr, /Warning: rsync \(the package rsync\) is missing; .*Install it: sudo apt-get install rsync\. The services start without it, but backups and restores need it\./, mode);
    assert.match(run.stderr, /Warning: GNU tar with --xattrs support is missing; .*Install it: sudo apt-get install tar\./, mode);
    assert.doesNotMatch(run.stderr, /Missing or unavailable prerequisite/, `${mode}: not a refusal`);
    assert.match(run.stderr, /Doctor: Configuration is missing; run the documented setup first\./, `${mode}: it got as far as the configuration`);
    const clean = doctorWithCompose(WAIT, {}, mode);
    assert.doesNotMatch(clean.stderr, /Warning: (rsync|GNU tar)/, `${mode}: nothing to warn about on a host that has both`);
  }
});

test('doctor refuses a Compose plugin whose `up --help` lacks --wait-timeout, and says so', () => {
  const run = doctorWithCompose('      --wait   Wait for services to be running|healthy');
  assert.equal(run.status, 1);
  assert.match(run.stderr, /does not accept `up --wait-timeout`/);
});

// H1 (review of the nginx gateway): the port preflight of setup.sh and start.sh must accept a port that the installation's own `kong`
// container (the release before the nginx gateway) still holds, or the documented upgrade stops before `up --remove-orphans` can
// replace it; and it must still refuse a port that a stranger holds. A real operator state (scripts/configure.mjs) and a real
// listener, with a fake docker that answers as the Docker of a host whose project has the containers the test names.
import { createServer } from 'node:net';
import { spawn } from 'node:child_process';
import { copyFileSync } from 'node:fs';
import { configure } from '../scripts/configure.mjs';
import { projectPublishesPort } from '../scripts/doctor.mjs';

const FAKE_DOCKER = `#!/bin/sh
case "$*" in
  'compose version') echo 'Docker Compose version v5.6.1' ;;
  'info --format {{.ServerVersion}}') echo 29.9.1 ;;
  'compose up --help') echo '      --wait-timeout int   Maximum duration in seconds to wait for the project to be running|healthy' ;;
  'ps -aq --filter label=com.docker.compose.project='*) ;;
  "ps --filter label=com.docker.compose.project=$FAKE_PROJECT --format {{.Ports}}") printf '%s\\n' "$FAKE_PORTS" ;;
  'ps --filter label=com.docker.compose.project='*' --format {{.Ports}}') ;;
  *' ps -q gateway') printf '%s' "$FAKE_GATEWAY" ;;
  *) exit 1 ;;
esac
`;

async function gatewayPreflight({ holdPort, ports = '', gateway = '', project = null }) {
  const scratch = mkdtempSync(join(tmpdir(), 'doctor-port-'));
  const server = createServer();
  try {
    const checkout = join(scratch, 'checkout');
    mkdirSync(checkout);
    copyFileSync(new URL('../.env.example', import.meta.url), join(checkout, '.env.example'));
    const providerEnv = join(scratch, 'provider.env');
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=real-provider-key\nMSG91_TEMPLATE_ID=flow-id\nMSG91_PE_ID=pe-id\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o600 });
    const state = join(scratch, 'state');
    configure(checkout, { stateDir: state, apiUrl: 'https://api.example.com', appUrl: 'https://app.example.com', company: 'Acme Stores', providerEnv });
    // A free port, which a listener takes when the case has a process holding it.
    await new Promise(done => server.listen(0, '127.0.0.1', done));
    const port = server.address().port;
    if (!holdPort) await new Promise(done => server.close(done));
    const envPath = join(state, 'config/compose.env');
    // The installation made before the nginx gateway: its port line has the old name.
    writeFileSync(envPath, readFileSync(envPath, 'utf8').replace(/^GATEWAY_HTTP_PORT=.*$/m, `KONG_HTTP_PORT=${port}`), { mode: 0o600 });
    const projectName = /^WAREHOUSE_PROJECT_NAME=(.*)$/m.exec(readFileSync(envPath, 'utf8'))[1];
    const bin = join(scratch, 'bin');
    mkdirSync(bin);
    writeFileSync(join(bin, 'docker'), FAKE_DOCKER, { mode: 0o755 });
    const env = { ...process.env, PATH: `${bin}:${process.env.PATH}`, WAREHOUSE_STATE_DIR: state, NODE_TEST_CONTEXT: '',
      FAKE_PROJECT: project ?? projectName, FAKE_PORTS: ports.replaceAll('{port}', String(port)), FAKE_GATEWAY: gateway };
    const child = spawn(process.execPath, [new URL('../scripts/doctor.mjs', import.meta.url).pathname, '--preflight'], { env });
    let stdout = '';
    let stderr = '';
    child.stdout.on('data', chunk => { stdout += chunk; });
    child.stderr.on('data', chunk => { stderr += chunk; });
    const status = await new Promise(done => child.on('close', done));
    return { status, stdout, stderr, port };
  } finally { server.close(); rmSync(scratch, { recursive: true, force: true }); }
}
const enoughSpace = Number(statfsSync(tmpdir()).bavail) * Number(statfsSync(tmpdir()).bsize) >= 3 * 1024 ** 3;
const portSkip = !enoughSpace && 'needs 3 GiB free in the temp directory (doctor refuses below 2 GiB)';

test('port preflight: the old kong container of this project holds the gateway port, and the upgrade is let through', { skip: portSkip }, async () => {
  const run = await gatewayPreflight({ holdPort: true, ports: '127.0.0.1:{port}->8000/tcp' });
  assert.equal(run.status, 0, run.stderr);
  assert.match(run.stdout, /gateway port preflight passed/);
});

test('port preflight: the nginx gateway container of this project holds the port, and a free port passes', { skip: portSkip }, async () => {
  const running = await gatewayPreflight({ holdPort: true, ports: '127.0.0.1:{port}->8000/tcp', gateway: 'abc123' });
  assert.equal(running.status, 0, running.stderr);
  const free = await gatewayPreflight({ holdPort: false });
  assert.equal(free.status, 0, free.stderr);
});

test('port preflight: a process or a container of another project on the port is still refused', { skip: portSkip }, async () => {
  // Nothing of the project publishes the port: a stranger holds it.
  const foreign = await gatewayPreflight({ holdPort: true });
  assert.equal(foreign.status, 1);
  assert.match(foreign.stderr, new RegExp(`Loopback gateway port ${foreign.port} is already in use`));
  // A container of another Compose project publishes it (the fake answers the question for that project only).
  const other = await gatewayPreflight({ holdPort: true, ports: '127.0.0.1:{port}->8000/tcp', project: 'warehouse-someoneelse' });
  assert.equal(other.status, 1);
  assert.match(other.stderr, /is already in use/);
  // A container of this project that publishes some other port does not make this one its own.
  const elsewhere = await gatewayPreflight({ holdPort: true, ports: '127.0.0.1:1->5432/tcp' });
  assert.equal(elsewhere.status, 1);
  assert.match(elsewhere.stderr, /is already in use/);
});

test('port preflight: the way docker prints published ports is read in each form', () => {
  const answer = ports => (_command, _args) => ({ ok: true, output: `${ports}\n` });
  assert.equal(projectPublishesPort('warehouse-x', 18000, answer('127.0.0.1:18000->8000/tcp')), true);
  assert.equal(projectPublishesPort('warehouse-x', 18000, answer('5432/tcp, 127.0.0.1:18000->8000/tcp, [::1]:18000->8000/tcp')), true);
  assert.equal(projectPublishesPort('warehouse-x', 18000, answer('[::1]:18000->8000/tcp')), true);
  assert.equal(projectPublishesPort('warehouse-x', 18001, answer('127.0.0.1:18000-18002->8000-8002/tcp')), true);
  assert.equal(projectPublishesPort('warehouse-x', 18000, answer('5432/tcp\n3000/tcp')), false, 'exposed but not published');
  assert.equal(projectPublishesPort('warehouse-x', 18000, answer('127.0.0.1:118000->8000/tcp')), false);
  assert.equal(projectPublishesPort('warehouse-x', 18000, answer('127.0.0.1:1800->8000/tcp')), false);
  assert.equal(projectPublishesPort('warehouse-x', 18000, answer('')), false);
  assert.equal(projectPublishesPort('warehouse-x', 18000, () => ({ ok: false, output: '' })), false, 'docker could not answer');
  // The question is asked of this project's containers only.
  let asked;
  projectPublishesPort('warehouse-x', 18000, (command, args) => { asked = [command, ...args]; return { ok: true, output: '' }; });
  assert.deepEqual(asked.slice(0, 4), ['docker', 'ps', '--filter', 'label=com.docker.compose.project=warehouse-x']);
});

// The monitoring checker (scripts/watch.mjs, a systemd timer) replaced the Alertmanager warning.
const HOOK = 'https://hooks.slack.com/services/' + 'T0000000/B0000000/fictionalfictionalfictional';
function checkerState({ webhook = true, ran = null, daily = null, heartbeat = true } = {}) {
  const base = mkdtempSync(join(tmpdir(), 'doctor-checker-'));
  const state = join(base, 'acme');
  mkdirSync(join(state, 'config'), { recursive: true });
  mkdirSync(join(state, 'public'), { recursive: true });
  writeFileSync(join(state, 'config/compose.env'), 'WAREHOUSE_PROJECT_NAME=warehouse-acme\n', { mode: 0o600 });
  if (webhook) writeFileSync(join(state, 'config/slack-webhook-url'), `${HOOK}\n`, { mode: 0o600 });
  if (heartbeat) writeFileSync(join(state, 'config/heartbeat-url'), 'https://hc-ping.example.test/00000000-0000-0000-0000-000000000000\n', { mode: 0o600 });
  if (ran !== null) {
    const file = join(state, 'config/watch-state.json');
    writeFileSync(file, daily === null ? '{}\n' : `${JSON.stringify({ dailyRunning: { job: 'daily', startedAt: daily } })}\n`);
    utimesSync(file, new Date(ran), new Date(ran));
  }
  return { base, state };
}

test('doctor is silent when the timer is active, the checker ran 4 minutes ago and a webhook is stored', () => {
  const now = Date.now();
  const f = checkerState({ ran: now - 4 * 60 * 1000 });
  try { assert.deepEqual(checkerWarnings(f.state, { now, timerActive: () => true }), []); } finally { rmSync(f.base, { recursive: true, force: true }); }
});

test('doctor warns, naming the unit and the install command, when the timer is not installed or not active', () => {
  const now = Date.now();
  const f = checkerState({ ran: now - 60 * 1000 });
  try {
    const asked = [];
    const out = checkerWarnings(f.state, { now, timerActive: unit => { asked.push(unit); return false; } });
    assert.deepEqual(asked, ['warehouse-acme-watch.timer']);
    assert.equal(timerUnit(f.state), 'warehouse-acme-watch.timer');
    assert.equal(out.length, 1);
    assert.match(out[0], /warehouse-acme-watch\.timer is not installed or not active/);
    assert.ok(out[0].includes(`sudo bash scripts/watch-timer.sh install --state ${f.state}`));
  } finally { rmSync(f.base, { recursive: true, force: true }); }
});

test('the unit is named from the Compose project, so two states that both end in /state get different units', () => {
  const a = checkerState(); const b = checkerState();
  try {
    const one = join(a.base, 'state'); const two = join(b.base, 'state');
    mkdirSync(join(one, 'config'), { recursive: true }); mkdirSync(join(two, 'config'), { recursive: true });
    writeFileSync(join(one, 'config/compose.env'), 'WAREHOUSE_PROJECT_NAME=warehouse-aaaaaaaaaaaa\n');
    writeFileSync(join(two, 'config/compose.env'), 'WAREHOUSE_PROJECT_NAME=warehouse-bbbbbbbbbbbb\n');
    assert.equal(timerUnit(one), 'warehouse-aaaaaaaaaaaa-watch.timer');
    assert.equal(timerUnit(two), 'warehouse-bbbbbbbbbbbb-watch.timer');
    // No readable project: a hash of the whole path (watch-timer.sh computes the same with sha256sum).
    const gone = join(a.base, 'gone/state'); const other = join(b.base, 'gone/state');
    assert.match(timerUnit(gone), /^warehouse-h[0-9a-f]{12}-watch\.timer$/);
    assert.notEqual(timerUnit(gone), timerUnit(other));
  } finally { for (const f of [a, b]) rmSync(f.base, { recursive: true, force: true }); }
});

test('doctor warns when the installed service names another state, and stays silent when it names this one', () => {
  const now = Date.now();
  const f = checkerState({ ran: now - 60 * 1000 });
  try {
    const own = checkerWarnings(f.state, { now, timerActive: () => true, serviceText: () => `[Service]\nEnvironment=WAREHOUSE_STATE_DIR=${f.state}\n` });
    assert.deepEqual(own, []);
    const wrong = checkerWarnings(f.state, { now, timerActive: () => true, serviceText: () => '[Service]\nEnvironment=WAREHOUSE_STATE_DIR=/elsewhere/state\n' });
    assert.equal(wrong.length, 1);
    assert.match(wrong[0], /service does not name this state/);
    assert.ok(wrong[0].includes(`install --state ${f.state}`));
  } finally { rmSync(f.base, { recursive: true, force: true }); }
});

test('doctor reports a silent checker even while a daily backup is in progress: the backup is a separate unit now', () => {
  const now = Date.now();
  const silent = checkerState({ ran: now - 3 * 60 * 60 * 1000, daily: now - 3 * 60 * 60 * 1000 });
  try {
    const out = checkerWarnings(silent.state, { now, timerActive: () => true });
    assert.equal(out.length, 1);
    assert.match(out[0], /last ran 180 minutes ago/);
  } finally { rmSync(silent.base, { recursive: true, force: true }); }
});

test('doctor warns, naming the unit and the install command, when the daily backup timer is not active', () => {
  const now = Date.now();
  const f = checkerState({ ran: now - 60 * 1000 });
  try {
    const asked = [];
    const out = checkerWarnings(f.state, { now, timerActive: unit => { asked.push(unit); return unit.endsWith('-watch.timer'); } });
    assert.deepEqual(asked, ['warehouse-acme-watch.timer', 'warehouse-acme-daily.timer']);
    assert.equal(dailyTimerUnit(f.state), 'warehouse-acme-daily.timer');
    assert.equal(out.length, 1);
    assert.match(out[0], /daily backup timer warehouse-acme-daily\.timer is not installed or not active, so no backup, verification or retention runs/);
    assert.ok(out[0].includes(`sudo bash scripts/watch-timer.sh install --state ${f.state}`));
    // Without the checker's timer one warning is enough: its install command brings the daily timer too.
    assert.equal(checkerWarnings(f.state, { now, timerActive: () => false }).length, 1);
    // A hash-named unit (no readable project) gets the same sibling name.
    assert.match(dailyTimerUnit(join(f.base, 'gone/state')), /^warehouse-h[0-9a-f]{12}-daily\.timer$/);
  } finally { rmSync(f.base, { recursive: true, force: true }); }
});

test('doctor says that the backup still runs from an old checker unit (one that carries the daily time), with the command, and not that no backup runs', () => {
  const now = Date.now();
  const f = checkerState({ ran: now - 60 * 1000 });
  try {
    const old = `[Service]\nEnvironment=WAREHOUSE_STATE_DIR=${f.state}\nEnvironment=WAREHOUSE_WATCH_DAILY_AT=02:30\nExecStart=/n/node /r/scripts/watch.mjs run\n`;
    const out = checkerWarnings(f.state, { now, timerActive: unit => unit.endsWith('-watch.timer'), serviceText: () => old });
    assert.equal(out.length, 1, 'one warning: the daily timer is missing because the old unit still does the work');
    assert.match(out[0], /The daily backup still runs from the old monitoring checker unit warehouse-acme-watch\.service, inside its 5-minute run: backups continue, but a long backup holds the checks off and the services do not start at boot\./);
    assert.match(out[0], /Run: sudo bash \S+\/scripts\/watch-timer\.sh install --state /);
    assert.ok(out[0].includes(`--state ${f.state}`));
    assert.doesNotMatch(out[0], /no backup, verification or retention runs/);
    // The unit written now carries no daily time: a missing daily timer then does mean no backup.
    const fresh = checkerWarnings(f.state, { now, timerActive: unit => unit.endsWith('-watch.timer'), serviceText: () => `[Service]\nEnvironment=WAREHOUSE_STATE_DIR=${f.state}\n` });
    assert.match(fresh[0], /so no backup, verification or retention runs/);
  } finally { rmSync(f.base, { recursive: true, force: true }); }
});

test('doctor says the stack was stopped by the operator while config/stopped-by-operator exists, and adds it to a failing health check', () => {
  const now = Date.now();
  const f = checkerState({ ran: now - 60 * 1000 });
  try {
    assert.deepEqual(checkerWarnings(f.state, { now, timerActive: () => true }), []);
    writeFileSync(join(f.state, 'config/stopped-by-operator'), 'stopped by stop.sh\n');
    const out = checkerWarnings(f.state, { now, timerActive: () => true });
    assert.equal(out.length, 1);
    assert.equal(out[0], stoppedWarning);
    assert.match(out[0], /stopped by the operator \(config\/stopped-by-operator, written by stop\.sh\): the boot unit and self-healing leave it down, also after a reboot\. Run start\.sh to bring it back\./);
    // doctor.mjs adds the same sentence to the failure of a local health check.
    assert.match(readFileSync(new URL('../scripts/doctor.mjs', import.meta.url), 'utf8'), /Local service health check failed: .*\$\{stoppedByOperator\(state\) \? ` \$\{stoppedWarning\}` : ''\}/);
  } finally { rmSync(f.base, { recursive: true, force: true }); }
});

test('doctor warns when an active timer has not produced a run for 15 minutes, or ever', () => {
  const now = Date.now();
  const stale = checkerState({ ran: now - CHECKER_MAX_AGE_MS - 60 * 1000 });
  const never = checkerState();
  const edge = checkerState({ ran: now - CHECKER_MAX_AGE_MS + 60 * 1000 });
  try {
    const old = checkerWarnings(stale.state, { now, timerActive: () => true });
    assert.equal(old.length, 1);
    assert.match(old[0], /last ran 16 minutes ago \(it should run every 5\)/);
    const none = checkerWarnings(never.state, { now, timerActive: () => true });
    assert.equal(none.length, 1);
    assert.match(none[0], /active but the monitoring checker has never run/);
    assert.deepEqual(checkerWarnings(edge.state, { now, timerActive: () => true }), [], '14 minutes is fine');
  } finally { for (const f of [stale, never, edge]) rmSync(f.base, { recursive: true, force: true }); }
});

test('doctor keeps the no-webhook warning, also with --alert-webhook-file off, and a stored webhook at the old path counts', () => {
  const now = Date.now();
  const off = checkerState({ webhook: false, ran: now - 60 * 1000 });
  const legacy = checkerState({ webhook: false, ran: now - 60 * 1000 });
  try {
    assert.deepEqual(checkerWarnings(off.state, { now, timerActive: () => true }), [NO_WEBHOOK_WARNING]);
    assert.match(NO_WEBHOOK_WARNING, /^No Slack webhook: alerts are recorded on this host but not delivered/);
    mkdirSync(join(legacy.state, 'config/monitoring/alertmanager'), { recursive: true });
    writeFileSync(join(legacy.state, 'config/monitoring/alertmanager/webhook-url'), `${HOOK}\n`, { mode: 0o600 });
    assert.deepEqual(checkerWarnings(legacy.state, { now, timerActive: () => true }), []);
    const all = checkerState({ webhook: false });
    try { assert.equal(checkerWarnings(all.state, { now, timerActive: () => false }).length, 2, 'timer and webhook'); } finally { rmSync(all.base, { recursive: true, force: true }); }
  } finally { for (const f of [off, legacy]) rmSync(f.base, { recursive: true, force: true }); }
});

test('free space: a new installation needs 10 GiB; a start only warns below 10 GiB and refuses below 2 GiB', () => {
  const GiB = 1024 ** 3;
  assert.deepEqual(freeSpaceVerdict(10 * GiB, { newInstall: true }), {});
  assert.match(freeSpaceVerdict(10 * GiB - 1, { newInstall: true }).error, /At least 10 GiB free space is required/);
  assert.deepEqual(freeSpaceVerdict(10 * GiB), {});
  const warn = freeSpaceVerdict(7.5 * GiB);
  assert.equal(warn.error, undefined);
  assert.match(warn.warning, /Only 7\.5 GiB is free[^]*less than 10 GiB[^]*Disk full/);
  assert.deepEqual(Object.keys(freeSpaceVerdict(2 * GiB)), ['warning'], '2 GiB exactly still starts');
  assert.match(freeSpaceVerdict(2 * GiB - 1).error, /At least 2 GiB free space is required[^]*\(2\.0 GiB is free\)/);
  // The scripts use the right mode: only setup's host preflight is strict.
  const doctor = readFileSync(new URL('../scripts/doctor.mjs', import.meta.url), 'utf8');
  assert.match(doctor, /freeSpaceVerdict\(Number\(fs\.bavail\) \* Number\(fs\.bsize\), \{ newInstall: hostPreflight \}\)/);
});

test('host minimum: warns below 4 vCPU, 7.5 GiB of memory and 55 GiB of disk, silent at the boundary or when a figure is unknown', () => {
  const GiB = 1024 ** 3;
  const ok = { cpus: 4, memoryBytes: 7.5 * GiB, diskBytes: 55 * GiB };
  assert.deepEqual(hostMinimumWarnings(ok), []);
  assert.match(hostMinimumWarnings({ ...ok, cpus: 3 }).join(), /3 vCPU; the supported minimum is 4/);
  assert.match(hostMinimumWarnings({ ...ok, memoryBytes: 7.5 * GiB - 1 }).join(), /7\.5 GiB of memory; the supported minimum is 8 GiB/);
  assert.match(hostMinimumWarnings({ ...ok, diskBytes: 55 * GiB - 1 }).join(), /55\.0 GiB in total; the supported minimum is 60 GB/);
  assert.equal(hostMinimumWarnings({ cpus: 2, memoryBytes: GiB, diskBytes: GiB }).length, 3);
  assert.deepEqual(hostMinimumWarnings({ cpus: NaN, memoryBytes: NaN, diskBytes: NaN }), [], 'unknown figures never warn');
  assert.equal(memTotalBytes('MemTotal:        8048576 kB\nMemFree: 1 kB\n'), 8048576 * 1024);
  assert.ok(Number.isNaN(memTotalBytes('nothing')));
});

test('disk encryption: warns when no crypt device is under /; silent with one, and when a command or the source cannot be read', () => {
  const runner = ({ findmnt = { status: 0, stdout: '/dev/mapper/root\n' }, lsblk = { status: 0, stdout: 'crypt\npart\ndisk\n' } } = {}) => {
    const calls = [];
    const run = (command, args) => { calls.push([command, ...args]); const r = command === 'findmnt' ? findmnt : lsblk; if (r instanceof Error) throw r; return r; };
    run.calls = calls;
    return run;
  };
  const run = runner();
  assert.equal(diskEncryptionWarning({ run }), null, 'a crypt device in the chain');
  assert.deepEqual(run.calls, [['findmnt', '-no', 'SOURCE', '/'], ['lsblk', '-s', '-n', '-o', 'TYPE', '/dev/mapper/root']]);
  assert.equal(diskEncryptionWarning({ run: runner({ lsblk: { status: 0, stdout: 'disk\npart\n' } }) }), NO_ENCRYPTION_WARNING, 'plain disk and partition');
  assert.equal(diskEncryptionWarning({ run: runner({ findmnt: { status: 0, stdout: '/dev/sda2[/@]\n' }, lsblk: { status: 0, stdout: 'part\ndisk\n' } }) }), NO_ENCRYPTION_WARNING, 'a btrfs subvolume suffix is removed');
  assert.equal(diskEncryptionWarning({ run: runner({ findmnt: { status: 1, stdout: '' } }) }), null, 'findmnt fails');
  assert.equal(diskEncryptionWarning({ run: runner({ lsblk: { status: 1, stdout: 'disk\n' } }) }), null, 'lsblk fails');
  assert.equal(diskEncryptionWarning({ run: runner({ findmnt: new Error('ENOENT') }) }), null, 'findmnt missing');
  assert.equal(diskEncryptionWarning({ run: runner({ lsblk: new Error('ENOENT') }) }), null, 'lsblk missing');
  assert.equal(diskEncryptionWarning({ run: runner({ findmnt: { status: 0, stdout: 'overlay\n' } }) }), null, 'not a block device');
  assert.equal(diskEncryptionWarning({ run: runner({ lsblk: { status: 0, stdout: '' } }) }), null, 'no types printed');
  const source = readFileSync(new URL('../scripts/doctor.mjs', import.meta.url), 'utf8');
  assert.match(source, /if \(!isWslHost\(process\.env, path => readFileSync\(path, 'utf8'\)\)\) \{\n    const encryption = diskEncryptionWarning\(\);/, 'not run under WSL');
});

function memWarning(kb) {
  const base = mkdtempSync(join(tmpdir(), 'doctor-mem-'));
  try {
    writeFileSync(join(base, 'meminfo'), `MemTotal:       ${kb} kB\n`);
    return doctorWithCompose(WAIT, {}, '--host-preflight', { WAREHOUSE_MEMINFO_FILE: join(base, 'meminfo') });
  } finally { rmSync(base, { recursive: true, force: true }); }
}
test('doctor --host-preflight reads memory from WAREHOUSE_MEMINFO_FILE and only warns', SPACE, () => {
  let run = memWarning(7.5 * 1024 * 1024 - 1);
  assert.equal(run.status, 0, run.stderr);
  assert.match(run.stderr, /Warning: this host has [\d.]+ GiB of memory; the supported minimum is 8 GiB/);
  run = memWarning(7.5 * 1024 * 1024);
  assert.doesNotMatch(run.stderr, /of memory/);
});

test('WSL drive check: nothing off WSL; at exactly 20 GiB passes; below it an error for a new installation and a warning for a start; an unreadable or non-Windows drive warns', () => {
  const GiB = 1024 ** 3;
  const files = { '/os-wsl': '5.15.153.1-microsoft-standard-WSL2\n', '/os-plain': '6.8.0-generic\n', '/proc/mounts': '/dev/sdc / ext4 rw 0 0\nC:\\134 /mnt/c 9p rw 0 0\nD:\\134 /mnt/d drvfs rw 0 0\n' };
  const readText = path => { if (!(path in files)) throw new Error('ENOENT'); return files[path]; };
  const base = { readText, env: { WAREHOUSE_OSRELEASE_FILE: '/os-wsl' } };
  const drive = (bytes, expected = '/mnt/c') => path => { assert.equal(path, expected); return { bavail: bytes / 4096, bsize: 4096, blocks: 1e9 }; };
  const refuse = () => { throw new Error('not asked'); };
  assert.deepEqual(wslDriveCheck({ ...base, env: { WAREHOUSE_OSRELEASE_FILE: '/os-plain' }, hostPreflight: true, statfs: refuse }), {}, 'a plain host');
  assert.deepEqual(wslDriveCheck({ ...base, env: { WAREHOUSE_OSRELEASE_FILE: '/absent' }, hostPreflight: true, statfs: refuse }), {}, 'no kernel-release file');
  for (const hostPreflight of [true, false]) assert.deepEqual(wslDriveCheck({ ...base, hostPreflight, statfs: drive(20 * GiB) }), {}, `exactly 20 GiB, preflight ${hostPreflight}`);
  const strict = wslDriveCheck({ ...base, hostPreflight: true, statfs: drive(20 * GiB - 4096) });
  assert.deepEqual(Object.keys(strict), ['error']);
  assert.match(strict.error, /At least 20 GiB free space is required on the Windows drive that holds the WSL virtual disk \(\/mnt\/c\); 20\.0 GiB is free[^]*"Windows host \(Ubuntu in WSL2\)"/);
  const running = wslDriveCheck({ ...base, hostPreflight: false, statfs: drive(12.5 * GiB) });
  assert.deepEqual(Object.keys(running), ['warning']);
  assert.match(running.warning, /Only 12\.5 GiB is free on the Windows drive that holds the WSL virtual disk \(\/mnt\/c\) \(less than 20 GiB\)/);
  assert.equal(wslDriveCheck({ ...base, statfs: drive(0) }).error, undefined, 'a start never refuses on this drive');
  // The drive: WAREHOUSE_VHDX_DRIVE over VHDX_DRIVE in compose.env over /mnt/c.
  assert.match(wslDriveCheck({ ...base, hostPreflight: true, composeEnv: { VHDX_DRIVE: '/mnt/d' }, statfs: drive(1, '/mnt/d') }).error, /\(\/mnt\/d\)/);
  assert.match(wslDriveCheck({ ...base, env: { ...base.env, WAREHOUSE_VHDX_DRIVE: '/mnt/c' }, hostPreflight: true, composeEnv: { VHDX_DRIVE: '/mnt/d' }, statfs: drive(1) }).error, /\(\/mnt\/c\)/);
  for (const hostPreflight of [true, false]) {
    const unreadable = wslDriveCheck({ ...base, hostPreflight, statfs: () => { throw new Error('ENOENT'); } });
    assert.deepEqual(Object.keys(unreadable), ['warning'], 'an unreadable drive never refuses');
    assert.match(unreadable.warning, /could not read the free space of \/mnt\/c[^]*\(ENOENT\)[^]*VHDX_DRIVE=<its mount point> in config\/compose\.env/);
    // An empty /mnt/c on the Linux filesystem is not the Windows drive: never judged, however much space statfs reports.
    files['/proc/mounts'] = '/dev/sdc / ext4 rw 0 0\n';
    const folder = wslDriveCheck({ ...base, hostPreflight, statfs: refuse });
    assert.deepEqual(Object.keys(folder), ['warning']);
    assert.match(folder.warning, /\/mnt\/c is not a Windows drive mount \(filesystem type ext4\)/);
    files['/proc/mounts'] = '/dev/sdc / ext4 rw 0 0\nC:\\134 /mnt/c 9p rw 0 0\n';
  }
  // doctor() wires it in after the state-disk check, with the mode of the run and the installation's compose.env.
  const doctorSource = readFileSync(new URL('../scripts/doctor.mjs', import.meta.url), 'utf8');
  assert.match(doctorSource, /wslDriveCheck\(\{ hostPreflight, composeEnv \}\)/);
});

// ---- the LAN fallback checks (scripts/lan.mjs, lanChecks), as doctor reports them ---------------------------------------------------
import { lanDoctor, lanReport } from '../scripts/doctor.mjs';
import { chooseEncryption, prepareEncryption, publishEncryption, withdrawEncryption } from '../scripts/lan-encryption.mjs';
import { QRENCODE_MISSING } from '../scripts/lan.mjs';

const LAN_HOST = [{ name: 'ens33', address: '192.168.1.52', prefix: 24, cidr: '192.168.1.0/24', defaultRoute: true }];
const LAN_ENV = { LAN_ENABLED: 'true', LAN_BIND_IP: '192.168.1.52', LAN_HTTP_PORT: '8080', LAN_CIDR: '192.168.1.0/24', COMPOSE_PROFILES: 'lan', WAREHOUSE_PROJECT_NAME: 'warehouse-test', ANON_KEY: 'unit.anon.key' };
const LAN_ANSWER = { ok: true, status: 200, headers: new Headers({ 'x-warehouse-path': 'lan' }), json: async () => ({ success: true, data: { instanceId: 'iid-1' } }) };
// WH-133: besides the listener's own answers, the signer's refusal of the identity check (403 lan_key_unknown) is part of a healthy listener.
const LAN_SIGNER_ANSWER = { ok: false, status: 403, headers: new Headers(), json: async () => ({ code: 'lan_key_unknown' }) };
const lanSigned = inner => async (url, options) => (options?.headers?.['x-lan-key-id'] ? LAN_SIGNER_ANSWER : inner(url, options));
const lanOptions = ({ fetchImpl = async () => LAN_ANSWER, ...over } = {}) => ({ interfaces: LAN_HOST, run: () => ({ ok: true, output: '192.168.1.52:8080->8080/tcp\n' }), fetchImpl: lanSigned(fetchImpl), readText: () => '', ...over });

test('doctor LAN report: nothing while off; the address line while it works; the failures and warnings when it does not', async () => {
  assert.deepEqual(await lanReport({ ...LAN_ENV, LAN_ENABLED: 'false' }, 'iid-1', lanOptions()), { failures: [], warnings: [], address: '' });
  assert.deepEqual(await lanReport({}, 'iid-1', lanOptions()), { failures: [], warnings: [], address: '' });
  assert.deepEqual(await lanReport(LAN_ENV, 'iid-1', lanOptions()), { failures: [], warnings: [], address: 'LAN address for the app: http://192.168.1.52:8080' });
  const gone = await lanReport(LAN_ENV, 'iid-1', lanOptions({ interfaces: [] }));
  assert.equal(gone.address, 'LAN address for the app: http://192.168.1.52:8080', 'the address is still printed, so the operator sees what the phones have saved');
  assert.match(gone.failures[0], /LAN_BIND_IP 192\.168\.1\.52 is not an address of this host \(it has no IPv4 address\)/);
  const silent = await lanReport(LAN_ENV, 'iid-1', lanOptions({ fetchImpl: async () => { throw new Error('boom'); } }));
  assert.match(silent.failures[0], /does not answer from this host \(boom\)/);
  const wrongPublisher = await lanReport(LAN_ENV, 'iid-1', lanOptions({ run: () => ({ ok: true, output: '0.0.0.0:8080->8080/tcp\n' }) }));
  assert.match(wrongPublisher.failures[0], /not only on 192\.168\.1\.52:8080/);
  // A listener that does not sign (a container from before the signer), and a signer that cannot read the keys, are failures.
  const unsigned = await lanReport(LAN_ENV, 'iid-1', lanOptions({ fetchImpl: async () => LAN_ANSWER, run: () => ({ ok: true, output: '192.168.1.52:8080->8080/tcp\n' }) }));
  assert.deepEqual(unsigned, { failures: [], warnings: [], address: 'LAN address for the app: http://192.168.1.52:8080' });
  const unsignedRaw = await lanReport(LAN_ENV, 'iid-1', { ...lanOptions(), fetchImpl: async () => LAN_ANSWER });
  assert.match(unsignedRaw.failures[0], /answered HTTP 200 to the identity check instead of the signer's 403 lan_key_unknown/);
  const lookup = await lanReport(LAN_ENV, 'iid-1', { ...lanOptions(), fetchImpl: async (url, options) => (options?.headers?.['x-lan-key-id'] ? { ok: false, status: 503, headers: new Headers(), json: async () => ({ code: 'lan_key_lookup' }) } : LAN_ANSWER) });
  assert.match(lookup.failures[0], /the LAN signer \(lan-signer\) cannot read the warehouse network keys/);
  const noDocker = await lanReport(LAN_ENV, 'iid-1', lanOptions({ run: () => ({ ok: false, output: '' }) }));
  assert.deepEqual([noDocker.failures.length, noDocker.warnings.length], [0, 1]);
});

test('doctor --lan: the address and a closing line when it works; an error naming each failure when it does not; a hint while it is off', async () => {
  const scratch = mkdtempSync(join(tmpdir(), 'doctor-lan-'));
  const saved = process.env.WAREHOUSE_STATE_DIR;
  // lanDoctor reads this process's environment: the machine is a plain Linux server, whatever this host is (a CI runner is a cloud VM).
  const savedHost = { WAREHOUSE_SYS_DIR: process.env.WAREHOUSE_SYS_DIR, WAREHOUSE_OSRELEASE_FILE: process.env.WAREHOUSE_OSRELEASE_FILE };
  try {
    writeFileSync(join(scratch, 'osrelease'), '6.8.0-40-generic\n');
    process.env.WAREHOUSE_OSRELEASE_FILE = join(scratch, 'osrelease');
    process.env.WAREHOUSE_SYS_DIR = join(scratch, 'sys');
    const state = join(scratch, 'state');
    const provider = join(scratch, 'provider.env');
    writeFileSync(provider, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=isolated-no-delivery-key\nMSG91_TEMPLATE_ID=000000000000000000000001\nMSG91_PE_ID=1\nMSG91_SENDER_ID=CHECK\n', { mode: 0o600 });
    configure(new URL('..', import.meta.url).pathname, { stateDir: state, apiUrl: 'https://api.example.test', company: 'Acme', providerEnv: provider });
    process.env.WAREHOUSE_STATE_DIR = state;
    const manifest = JSON.parse(readFileSync(join(state, 'public/instance.json'), 'utf8'));
    const answer = { ...LAN_ANSWER, json: async () => ({ success: true, data: { instanceId: manifest.instanceId } }) };
    assert.match(await lanDoctor(lanOptions()), /^The LAN fallback is off \(LAN_ENABLED is not true in config\/compose\.env\)\. Turn it on with: bash scripts\/lan\.sh on auto$/);
    const envPath = join(state, 'config/compose.env');
    const base = readFileSync(envPath, 'utf8');
    // Off on a rented cloud machine: the same reason and command as `lan.sh status`; the operator's own off is said first.
    mkdirSync(join(scratch, 'sys/class/dmi/id'), { recursive: true });
    writeFileSync(join(scratch, 'sys/class/dmi/id/sys_vendor'), 'Hetzner\n');
    assert.match(await lanDoctor(lanOptions()), /^The LAN fallback is off \(LAN_ENABLED is not true in config\/compose\.env\)\. The LAN fallback is not turned on: this server looks like a rented Hetzner machine \(sys_vendor "Hetzner"\).*bash scripts\/lan\.sh on <its address on that network> \(or on auto\)$/);
    writeFileSync(envPath, `${base.replace(/^LAN_ENABLED=.*$/m, 'LAN_ENABLED=false')}LAN_OPERATOR_OFF=true\n`, { mode: 0o600 });
    assert.match(await lanDoctor(lanOptions()), /^The LAN fallback is off: it was turned off on this server \(bash scripts\/lan\.sh off\)/);
    rmSync(join(scratch, 'sys'), { recursive: true });
    writeFileSync(envPath, `${base.replace(/^LAN_ENABLED=.*$/m, 'LAN_ENABLED=true').replace(/^LAN_BIND_IP=.*$/m, 'LAN_BIND_IP=192.168.1.52').replace(/^LAN_CIDR=.*$/m, 'LAN_CIDR=192.168.1.0/24')}COMPOSE_PROFILES=lan\n`, { mode: 0o600 });
    // WH-701 (91f6cd9): setup made the server key, but no signer has said yet that it encrypts, so phones are not told: a warning, never a failure.
    const notEncrypted = 'Warning: The warehouse network is not encrypted: what phones send there is signed, and can be read on the Wi-Fi. Run: bash scripts/lan.sh start, which turns the encryption on or says why it cannot.';
    assert.equal(await lanDoctor(lanOptions({ fetchImpl: async () => answer })), `LAN address for the app: http://192.168.1.52:8080\n${notEncrypted}\nThe LAN fallback answers from this host as this installation.`);
    // Once phones are told, the signer's key proof is asked (without its headers, a 403 lan_malformed); qrencode is looked for.
    const settings = prepareEncryption(state, 'yes');
    assert.deepEqual(settings, { on: true, created: false, reason: null });
    const publicKey = JSON.parse(readFileSync(join(state, 'config/lan-encryption/settings.json'), 'utf8')).publicKey;
    assert.equal(publishEncryption(state, `ok encrypted ${publicKey}\n`), 'new');
    const asked = [];
    const proofAnswer = code => ({ ok: false, status: 403, headers: new Headers(), json: async () => ({ code }) });
    const withProof = code => async url => {
      if (new URL(url).pathname !== '/lan/2/proof') return answer;
      asked.push('/lan/2/proof');
      return proofAnswer(code);
    };
    const encryptedDoctor = code => lanDoctor(lanOptions({ fetchImpl: withProof(code) }));
    assert.equal(await encryptedDoctor('lan_malformed'), 'LAN address for the app: http://192.168.1.52:8080\nThe LAN fallback answers from this host as this installation.');
    assert.deepEqual(asked, ['/lan/2/proof']);
    // A signer that does not encrypt while phones are told it does: a failure, with the command.
    await assert.rejects(encryptedDoctor('lan_not_signed'), /LAN fallback: phones are told that the warehouse network is encrypted, but the LAN signer does not encrypt \(http:\/\/192\.168\.1\.52:8080\/lan\/2\/proof answered lan_not_signed\)[^]*Run: bash scripts\/lan\.sh start\./);
    // qrencode missing: a warning naming it.
    const noQr = lanOptions({ fetchImpl: withProof('lan_malformed'), run: (command, args) => ({ ok: !(command === 'bash' && args.join(' ') === '-c command -v qrencode'), output: '192.168.1.52:8080->8080/tcp\n' }) });
    assert.equal(await lanDoctor(noQr), `LAN address for the app: http://192.168.1.52:8080\nWarning: ${QRENCODE_MISSING}\nThe LAN fallback answers from this host as this installation.`);
    // Turned off by the operator: no warning, and the proof is not asked.
    chooseEncryption(state, false);
    asked.length = 0;
    assert.equal(await encryptedDoctor('lan_not_signed'), 'LAN address for the app: http://192.168.1.52:8080\nThe LAN fallback answers from this host as this installation.');
    assert.deepEqual(asked, []);
    chooseEncryption(state, true);
    withdrawEncryption(state);
    // The instance id of the manifest is the one compared.
    await assert.rejects(lanDoctor(lanOptions()), /LAN fallback: http:\/\/192\.168\.1\.52:8080 answers, but not as this installation \(instanceId differs\)\./);
    await assert.rejects(lanDoctor(lanOptions({ interfaces: [], fetchImpl: async () => answer })), /LAN fallback: LAN_BIND_IP 192\.168\.1\.52 is not an address of this host/);
  } finally {
    if (saved === undefined) delete process.env.WAREHOUSE_STATE_DIR; else process.env.WAREHOUSE_STATE_DIR = saved;
    for (const [name, value] of Object.entries(savedHost)) { if (value === undefined) delete process.env[name]; else process.env[name] = value; }
    rmSync(scratch, { recursive: true, force: true });
  }
});

test('doctor: the LAN report is made after the health check and before the local return; --local shows its faults as warnings, the full run and --lan fail on them', () => {
  // That a service of the fallback never fails the health check itself is tested on the report that check makes (tests/watch.test.mjs, "health: the LAN
  // fallback ... is a warning"); the order of the steps is what this test pins.
  const source = readFileSync(new URL('../scripts/doctor.mjs', import.meta.url), 'utf8');
  const health = source.indexOf('const health = await runHealth(');
  const report = source.indexOf('await lanReport(env, manifest.instanceId)');
  const local = source.indexOf('if (local) return `Local operator services and gateway are healthy.${note}`;');
  const external = source.indexOf("if (lan.failures.length) throw new Error(`The public address works, but the LAN fallback does not:");
  assert.ok(health > 0 && report > health && local > report && external > local, 'the LAN report is made after the health check and before the local return; the full run throws after the public check');
  assert.match(source, /\.\.\.\(local \? lan\.failures : \[\]\)/);
  assert.equal(source.split('await lanReport(env, manifest.instanceId)').length, 2, 'one call site in doctor()');
  assert.match(source, /'--lan'/);
  // The preflight (start.sh, before anything starts) does not look at the fallback at all.
  assert.ok(source.indexOf("return 'Operator configuration, private paths and gateway port preflight passed.'") < report);
});

test('doctor: while maintenance mode is on the LAN listener is not probed (it answers 503 on purpose), and the full run says why it cannot pass, after the local return and before the public check', () => {
  const source = readFileSync(new URL('../scripts/doctor.mjs', import.meta.url), 'utf8');
  const health = source.indexOf('const health = await runHealth(');
  const marked = source.indexOf('const maintenance = maintenanceMarked(state);');
  const report = source.indexOf('await lanReport(env, manifest.instanceId)');
  const local = source.indexOf('if (local) return `Local operator services and gateway are healthy.${note}`;');
  const refusal = source.indexOf("if (maintenance) throw new Error('Maintenance mode is on (config/maintenance)");
  const external = source.indexOf('await fetch(`${origin}/functions/v1/get-public-config`');
  assert.ok(health > 0 && marked > health && report > marked && local > report && refusal > local && external > refusal, 'the steps are in this order');
  assert.match(source, /const lan = maintenance \? \{ failures: \[\], warnings: \[\], address: '' \} : await lanReport\(env, manifest\.instanceId\);/);
  assert.match(source, /the external check cannot pass\. Open it with: bash scripts\/maintenance\.sh off'\);/);
  assert.match(source, /import \{[^}]*\bmaintenanceMarked\b[^}]*\} from '\.\/watch\.mjs';/);
});

// get-public-config answers 503 without a valid public/app-compat.json: doctor names the file and the fix.
test('doctor names public/app-compat.json when it is missing or invalid, and passes with a valid one', () => {
  for (const [label, file] of [['missing', undefined], ['empty', ''], ['not json', 'nope'], ['no minimum', '{}'], ['bad version', '{"minimumClientVersion":"1.4"}']]) {
    const state = keyState();
    try {
      if (file !== undefined) writeFileSync(join(state, 'public/app-compat.json'), file);
      assert.throws(() => checkAppCompatFile(state), error => {
        assert.match(error.message, new RegExp(`${state}/public/app-compat\\.json is missing or invalid`), label);
        assert.match(error.message, /Run setup\.sh again/, label);
        return true;
      }, label);
    } finally { rmSync(state, { recursive: true, force: true }); }
  }
  const state = keyState();
  try {
    writeFileSync(join(state, 'public/app-compat.json'), '{"minimumClientVersion":"0.1.0"}');
    assert.doesNotThrow(() => checkAppCompatFile(state));
  } finally { rmSync(state, { recursive: true, force: true }); }
});

test('a missing app-compat.json after an interrupted upgrade still says so, and so does a maintenance marker', () => {
  const state = keyState();
  try {
    mkdirSync(join(state, 'config'));
    const sha = char => char.repeat(40);
    writeFileSync(join(state, 'config/upgrade-in-progress'), `format=1\nfrom_sha=${sha('a')}\nto_sha=${sha('b')}\nfrom_label=v0.1.0\nto_label=v0.2.0\nverified=yes\nbackup=/x/warehouse-20260101T000000Z\nstep=Setup\ncommand=v0.2.0\nmaintenance=on\n`);
    writeFileSync(join(state, 'config/maintenance'), 'upgrading\n');
    assert.throws(() => checkAppCompatFile(state), error => {
      assert.match(error.message, /is missing or invalid[^]*Run setup\.sh again/);
      assert.match(error.message, /An upgrade from v0\.1\.0 to v0\.2\.0 was interrupted at step "Setup"[^]*Continue: bash upgrade\.sh v0\.2\.0/);
      assert.match(error.message, /Maintenance mode is on \(config\/maintenance\)[^]*bash scripts\/maintenance\.sh off/);
      return true;
    });
    // Without either, the message is what it was.
    rmSync(join(state, 'config'), { recursive: true });
    assert.throws(() => checkAppCompatFile(state), error => { assert.doesNotMatch(error.message, /interrupted|Maintenance mode/); return true; });
  } finally { rmSync(state, { recursive: true, force: true }); }
});

test('the full doctor checks app-compat.json before the health check, so its own message is the one an operator reads', () => {
  const source = readFileSync(new URL('../scripts/doctor.mjs', import.meta.url), 'utf8');
  const check = source.indexOf('  checkAppCompatFile(state);');
  assert.ok(check > 0 && check < source.indexOf('await runHealth('), 'checkAppCompatFile(state) runs before runHealth');
});

// Right after a cold start the Docker daemon does not answer yet: setup waits for it (up to a 60 s deadline, 2 s apart) before refusing.
const DOWN = { ok: false, output: '', error: 'Cannot connect to the Docker daemon' };
// A fake pause that fails the test when waitForDocker keeps pausing past its deadline, instead of looping for ever.
const GUARD_PAUSES = 100;
const guardedPause = advance => { let pauses = 0; return ms => { if (++pauses > GUARD_PAUSES) assert.fail(`waitForDocker paused more than ${GUARD_PAUSES} times: the deadline is never reached`); advance(ms); }; };
test('waitForDocker: a daemon that answers on the 3rd try passes, after two pauses and one line', () => {
  let calls = 0; const pauses = []; const said = [];
  assert.equal(waitForDocker(() => (++calls === 3 ? { ok: true, output: '' } : DOWN), ms => pauses.push(ms), line => said.push(line)), null);
  assert.equal(calls, 3);
  assert.deepEqual(pauses, [2000, 2000]);
  assert.equal(said.length, 1);
});

test('waitForDocker: a daemon that never answers is given up at the deadline, with the hint', () => {
  let clock = 0; let calls = 0;
  const message = waitForDocker(() => { calls++; return DOWN; }, guardedPause(ms => { clock += ms; }), () => {}, () => clock);
  assert.equal(clock, DOCKER_WAIT_MS);
  assert.equal(calls, 31);
  assert.match(message, /Missing or unavailable prerequisite: docker\. Docker did not answer within 60 s; check `systemctl status docker`.*docker ps.*without sudo/);
});

test('waitForDocker: probes that hang for their whole timeout still end at the deadline, each capped at the time left', () => {
  let clock = 0; const timeouts = [];
  const message = waitForDocker((c, a, timeout) => { timeouts.push(timeout); clock += timeout; return DOWN; }, guardedPause(ms => { clock += ms; }), () => {}, () => clock);
  assert.match(message, /did not answer within 60 s/);
  assert.ok(clock <= DOCKER_WAIT_MS, `took ${clock} ms`);
  assert.ok(timeouts.every(t => t >= 1 && t <= 15000));
  assert.ok(timeouts.length <= 5, `${timeouts.length} probes`);
});

test('waitForDocker: permission denied (not in the docker group) is refused at once with the group hint, without waiting', () => {
  let calls = 0;
  const message = waitForDocker(() => { calls++; return { ok: false, output: '', error: 'permission denied while trying to connect to the Docker daemon socket' }; }, () => assert.fail('paused'), () => assert.fail('announced'));
  assert.equal(calls, 1);
  assert.match(message, /permission denied\).*docker ps.*without sudo \(docker group/);
});

test('stateOwner gives up on a slow lookup, and checkerWarnings asks for the owner only when a log path is not writable', () => {
  const source = readFileSync(new URL('../scripts/doctor.mjs', import.meta.url), 'utf8');
  const owner = source.slice(source.indexOf('export function stateOwner'), source.indexOf('export function checkerWarnings'));
  assert.match(owner, /spawnSync\(cmd, args, \{[^}]*timeout: \d+/, 'both lookups have a timeout');
  const warnings = source.slice(source.indexOf('export function checkerWarnings'));
  assert.equal(warnings.split('stateOwner(state)').length - 1, 1, 'one call');
  assert.ok(warnings.indexOf('stateOwner(state)') > warnings.indexOf('if (!canWrite(path))'), 'inside the unwritable branch, not before the loop');
});

test('waitForDocker: a daemon that answers at once is neither waited for nor announced', () => {
  assert.equal(waitForDocker(() => ({ ok: true, output: '' }), () => assert.fail('paused'), () => assert.fail('announced')), null);
});

test('doctor() throws what waitForDocker returns, after the prerequisite loop', () => {
  const source = readFileSync(new URL('../scripts/doctor.mjs', import.meta.url), 'utf8');
  const loop = source.indexOf("['docker', ['compose', 'version']]");
  const wait = source.indexOf('const dockerProblem = waitForDocker();');
  assert.ok(loop > 0 && wait > loop, 'the daemon wait must come after the CLI and Compose probes');
  assert.ok(source.indexOf('if (dockerProblem) throw new Error(dockerProblem);') > wait);
});

test('doctor refuses at once, without waiting, when the docker CLI is missing', () => {
  const started = Date.now();
  const run = doctorWithCompose(WAIT, { docker: 'exit 127' });
  assert.equal(run.status, 1);
  assert.match(run.stderr, /Missing or unavailable prerequisite: docker Compose\./);
  assert.doesNotMatch(run.stderr, /Waiting for the Docker daemon/);
  assert.ok(Date.now() - started < 20000, 'it waited');
});

// The separate sensor-alert webhook (docs/MONITORING.md).
test('doctor warns when facility Slack and sensors are on but no sensor webhook is stored, and when both hold the same URL', () => {
  const now = Date.now();
  const f = checkerState({ ran: now - 60 * 1000 });
  try {
    const opts = { now, timerActive: () => true };
    const sensorsOn = on => writeFileSync(join(f.state, 'public/instance.json'), JSON.stringify({ capabilities: { sensors: on } }));
    sensorsOn(false);
    assert.deepEqual(checkerWarnings(f.state, opts), [], 'sensors off: silent');
    sensorsOn(true);
    assert.deepEqual(checkerWarnings(f.state, opts), [NO_SENSOR_WEBHOOK_WARNING]);
    assert.match(NO_SENSOR_WEBHOOK_WARNING, /^Sensors are on and Slack alerts are on, but no separate sensor webhook is set: sensor alerts go to the facility channel\. Set one with setup\.sh --sensor-webhook-file/);
    writeFileSync(join(f.state, 'config/sensor-webhook-url'), `${HOOK}\n`, { mode: 0o600 });
    assert.deepEqual(checkerWarnings(f.state, opts), [SAME_SENSOR_WEBHOOK_WARNING]);
    writeFileSync(join(f.state, 'config/sensor-webhook-url'), `${HOOK.replace('B0000000', 'B0000001')}\n`, { mode: 0o600 });
    assert.deepEqual(checkerWarnings(f.state, opts), [], 'a separate sensor webhook: silent');
    assert.ok(![NO_SENSOR_WEBHOOK_WARNING, SAME_SENSOR_WEBHOOK_WARNING].some(text => text.includes('hooks.slack.com')), 'the warnings never quote a URL');
  } finally { rmSync(f.base, { recursive: true, force: true }); }
});

test('doctor says nothing about the sensor webhook when no facility webhook is stored', () => {
  const now = Date.now();
  const f = checkerState({ webhook: false, ran: now - 60 * 1000 });
  try {
    writeFileSync(join(f.state, 'public/instance.json'), JSON.stringify({ capabilities: { sensors: true } }));
    assert.deepEqual(checkerWarnings(f.state, { now, timerActive: () => true }), [NO_WEBHOOK_WARNING]);
  } finally { rmSync(f.base, { recursive: true, force: true }); }
});

test('doctor says the sensor webhook file is invalid (not "not set") when it exists but holds no Slack URL', () => {
  const now = Date.now();
  const f = checkerState({ ran: now - 60 * 1000 });
  try {
    writeFileSync(join(f.state, 'public/instance.json'), JSON.stringify({ capabilities: { sensors: true } }));
    writeFileSync(join(f.state, 'config/sensor-webhook-url'), 'not a webhook\n', { mode: 0o600 });
    assert.deepEqual(checkerWarnings(f.state, { now, timerActive: () => true }), [INVALID_SENSOR_WEBHOOK_WARNING]);
    assert.match(INVALID_SENSOR_WEBHOOK_WARNING, /sensor webhook file .* is not a valid Slack webhook/);
    assert.ok(!INVALID_SENSOR_WEBHOOK_WARNING.includes('not a webhook\n'));
  } finally { rmSync(f.base, { recursive: true, force: true }); }
});

test('doctor warns when the latest post to the sensor webhook failed within 24 hours, and not for an old failure or sensors off', () => {
  const now = Date.now();
  const f = checkerState({ ran: now - 60 * 1000 });
  try {
    const opts = { now, timerActive: () => true };
    writeFileSync(join(f.state, 'public/instance.json'), JSON.stringify({ capabilities: { sensors: true } }));
    writeFileSync(join(f.state, 'config/sensor-webhook-url'), `${HOOK.replace('B0000000', 'B0000001')}\n`, { mode: 0o600 });
    const record = at => {
      const file = join(f.state, 'config/watch-state.json');
      writeFileSync(file, `${JSON.stringify({ lastSensorPostError: { at, message: 'Slack answered HTTP 404' } })}\n`);
      utimesSync(file, new Date(now - 60 * 1000), new Date(now - 60 * 1000));
    };
    assert.deepEqual(checkerWarnings(f.state, opts), [], 'no failure recorded: silent');
    record(now - 2 * 60 * 60 * 1000);
    const warnings = checkerWarnings(f.state, opts);
    assert.equal(warnings.length, 1);
    assert.match(warnings[0], /last post to the sensor Slack webhook failed 120 minutes ago \(Slack answered HTTP 404\)/);
    assert.match(warnings[0], /node scripts\/watch\.mjs test-message sensors/);
    assert.match(warnings[0], /docs\/MONITORING\.md/);
    record(now - 25 * 60 * 60 * 1000);
    assert.deepEqual(checkerWarnings(f.state, opts), [], 'older than 24 hours: silent');
    record(now - 60 * 1000);
    writeFileSync(join(f.state, 'public/instance.json'), JSON.stringify({ capabilities: { sensors: false } }));
    assert.deepEqual(checkerWarnings(f.state, opts), [], 'sensors off: silent');
  } finally { rmSync(f.base, { recursive: true, force: true }); }
});

test('doctor reads a failed sensor delivery from the delivery record of the sensors target (the shape the checker writes now)', () => {
  const now = Date.now();
  const f = checkerState({ ran: now - 60 * 1000 });
  try {
    const opts = { now, timerActive: () => true };
    writeFileSync(join(f.state, 'public/instance.json'), JSON.stringify({ capabilities: { sensors: true } }));
    writeFileSync(join(f.state, 'config/sensor-webhook-url'), `${HOOK.replace('B0000000', 'B0000001')}\n`, { mode: 0o600 });
    const record = delivery => {
      const file = join(f.state, 'config/watch-state.json');
      writeFileSync(file, `${JSON.stringify({ delivery })}\n`);
      utimesSync(file, new Date(now - 60 * 1000), new Date(now - 60 * 1000));
    };
    record({ 'sensors-slack': { lastError: null, lastHeartbeat: now } });
    assert.deepEqual(checkerWarnings(f.state, opts), [], 'cleared by a later success: silent');
    record({ 'sensors-slack': { lastError: { at: now - 2 * 60 * 60 * 1000, message: 'Slack answered HTTP 404' }, lastHeartbeat: null } });
    const warnings = checkerWarnings(f.state, opts);
    assert.equal(warnings.length, 1);
    assert.match(warnings[0], /last post to the sensor Slack webhook failed 120 minutes ago \(Slack answered HTTP 404\)/);
    record({ 'facility-slack': { lastError: { at: now - 60 * 1000, message: 'Slack answered HTTP 404' }, lastHeartbeat: null } });
    assert.deepEqual(checkerWarnings(f.state, opts), [], 'a facility failure is not a sensor warning');
  } finally { rmSync(f.base, { recursive: true, force: true }); }
});

test('doctor leaves out the sensor-webhook advice when setup.sh prints it itself, and keeps the other sensor webhook warnings', () => {
  const now = Date.now();
  const f = checkerState({ ran: now - 60 * 1000 });
  try {
    writeFileSync(join(f.state, 'public/instance.json'), JSON.stringify({ capabilities: { sensors: true } }));
    const opts = { now, timerActive: () => true };
    assert.deepEqual(checkerWarnings(f.state, opts), [NO_SENSOR_WEBHOOK_WARNING]);
    assert.deepEqual(checkerWarnings(f.state, { ...opts, skipSensorWebhookAdvice: true }), []);
    writeFileSync(join(f.state, 'config/sensor-webhook-url'), 'not a url\n', { mode: 0o600 });
    assert.deepEqual(checkerWarnings(f.state, { ...opts, skipSensorWebhookAdvice: true }), [INVALID_SENSOR_WEBHOOK_WARNING], 'an invalid file is still reported');
    writeFileSync(join(f.state, 'config/sensor-webhook-url'), `${HOOK}\n`, { mode: 0o600 });
    assert.deepEqual(checkerWarnings(f.state, { ...opts, skipSensorWebhookAdvice: true }), [SAME_SENSOR_WEBHOOK_WARNING], 'other warnings stay');
    const setup = readFileSync(new URL('../setup.sh', import.meta.url), 'utf8');
    assert.match(setup, /export WAREHOUSE_SETUP_SENSOR_NOTICE=yes\nnode "\$ROOT\/scripts\/doctor\.mjs" --local\nunset WAREHOUSE_SETUP_SENSOR_NOTICE/);
    assert.match(readFileSync(new URL('../scripts/doctor.mjs', import.meta.url), 'utf8'), /skipSensorWebhookAdvice: process\.env\.WAREHOUSE_SETUP_SENSOR_NOTICE === 'yes'/);
  } finally { rmSync(f.base, { recursive: true, force: true }); }
});

test('doctor warns when the alert record folder or file is not writable by the operator user, with the chown fix', { skip: process.getuid() === 0 && 'root can write anywhere' }, () => {
  const now = Date.now();
  const f = checkerState({ ran: now - 60 * 1000 });
  const opts = { now, timerActive: () => true };
  try {
    assert.deepEqual(checkerWarnings(f.state, opts), [], 'no logs folder yet: silent');
    mkdirSync(join(f.state, 'logs'), { mode: 0o700 });
    writeFileSync(join(f.state, 'logs/alerts.jsonl'), '', { mode: 0o600 });
    assert.deepEqual(checkerWarnings(f.state, opts), [], 'writable: silent');
    chmodSync(join(f.state, 'logs/alerts.jsonl'), 0o400);
    const file = checkerWarnings(f.state, opts);
    assert.equal(file.length, 1);
    assert.match(file[0], /alerts\.jsonl is not writable by this user/);
    const me = userInfo();
    const names = (cmd, args) => spawnSync(cmd, args, { encoding: 'utf8' }).stdout.trim();
    const expected = `sudo chown -R ${names('id', ['-un', String(me.uid)])}:${names('getent', ['group', String(me.gid)]).split(':')[0]} ${join(f.state, 'logs')}`;
    assert.ok(file[0].endsWith(`Fix it with: ${expected}`), file[0]);
    assert.doesNotMatch(file[0], /\$\(id/, 'the names are resolved, not left to the shell');
    chmodSync(join(f.state, 'logs/alerts.jsonl'), 0o600);
    chmodSync(join(f.state, 'logs'), 0o500);
    const dir = checkerWarnings(f.state, opts);
    assert.equal(dir.length, 1);
    assert.match(dir[0], /\/logs is not writable by this user/);
  } finally { try { chmodSync(join(f.state, 'logs'), 0o700); } catch { /* absent */ } rmSync(f.base, { recursive: true, force: true }); }
});

test('doctor warns when no external heartbeat is stored, unless the decision is recorded exactly', () => {
  const up = { now: Date.now(), timerActive: () => true };
  const none = checkerState({ ran: up.now - 60000, heartbeat: false });
  try {
    assert.deepEqual(checkerWarnings(none.state, up), [NO_HEARTBEAT_WARNING]);
    assert.match(NO_HEARTBEAT_WARNING, /^No external heartbeat: .*--heartbeat-url-file .*We have decided not to use an external heartbeat\./);
    const marker = join(none.state, 'config/heartbeat-declined');
    writeFileSync(marker, 'We have decided not to use an external heartbeat.\n', { mode: 0o600 });
    assert.deepEqual(checkerWarnings(none.state, up), [], 'a valid declined marker silences it');
    writeFileSync(marker, 'We have decided otherwise.\n', { mode: 0o600 });
    assert.deepEqual(checkerWarnings(none.state, up), [NO_HEARTBEAT_WARNING], 'other text is not a decision');
    writeFileSync(marker, 'We have decided not to use an external heartbeat.\n', { mode: 0o600 }); chmodSync(marker, 0o644);
    assert.deepEqual(checkerWarnings(none.state, up), [NO_HEARTBEAT_WARNING], 'a loose mode is not a decision');
    chmodSync(marker, 0o600);
    const url = join(none.state, 'config/heartbeat-url');
    writeFileSync(url, 'not a url\n', { mode: 0o600 });
    assert.deepEqual(checkerWarnings(none.state, up), [], 'the marker still holds');
    rmSync(marker);
    assert.deepEqual(checkerWarnings(none.state, up), [NO_HEARTBEAT_WARNING], 'a file that is not an https URL is no heartbeat');
    writeFileSync(url, '# comment\nhttps://hc-ping.example.test/abc\n', { mode: 0o600 });
    assert.deepEqual(checkerWarnings(none.state, up), [], 'a valid URL after a comment line');
    chmodSync(url, 0o644);
    assert.deepEqual(checkerWarnings(none.state, up), [NO_HEARTBEAT_WARNING], 'a loose mode: the checker would not send it');
    // A local-only facility (WH-146) has no outside alert channel: neither the Slack webhook nor the heartbeat is advised.
    const localOnlyWarnings = checkerWarnings(none.state, { ...up, localOnly: true });
    assert.ok(!localOnlyWarnings.includes(NO_WEBHOOK_WARNING) && !localOnlyWarnings.includes(NO_HEARTBEAT_WARNING), 'local-only: no webhook or heartbeat advice');
  } finally { rmSync(none.base, { recursive: true, force: true }); }
});

test('the release note is a Note line, never a Warning, and a failing lookup adds nothing', async () => {
  assert.equal(await releaseNote('/s', async () => 'v0.8.0 is available (this facility runs v0.7.0)'), '\nNote: v0.8.0 is available (this facility runs v0.7.0)');
  assert.equal(await releaseNote('/s', async () => null), '');
  assert.equal(await releaseNote('/s', async () => { throw new Error('boom'); }), '');
  const source = readFileSync(new URL('../scripts/doctor.mjs', import.meta.url), 'utf8');
  assert.match(source, /const releaseText = local && !localOnly \? await releaseNote\(state\) : ''/, 'only --local looks, and not a local-only facility (it has no internet to ask)');
  assert.match(source, /\(numbering \? `\\n\$\{numbering\}` : ''\) \+ releaseText;/, 'it is the last line of the note, after every warning');
});
