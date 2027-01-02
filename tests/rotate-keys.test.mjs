import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, readdirSync, statSync, existsSync, rmSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createHmac } from 'node:crypto';
import { configure } from '../scripts/configure.mjs';
import { readEnv } from '../scripts/doctor-common.mjs';
import { validateOperatorEnv } from '../scripts/doctor.mjs';
import { stageRotatedEnv } from '../scripts/rotate-keys.mjs';
import { prepareEncryption, publicKeyOf, publishEncryption, readServerKey } from '../scripts/lan-encryption.mjs';

const root = new URL('..', import.meta.url).pathname;
const SERVER_KEY = 'config/lan-encryption/private.key';
const script = join(root, 'rotate-keys.sh');

// Fake Docker: records every invocation, answers the health and ownership
// probes (the list refresh status of migration 91 included), captures the psql
// standard input and can fail the SQL step.
const fakeDocker = `#!/bin/sh
printf '%s\\n' "$*" >> "$FAKE_DOCKER_LOG"
case "$1" in
  ps) exit 0 ;;
  run) printf '18\\n' ;;   # the version preflight reads PG_VERSION of the data directory
  info) printf '28.0.0\\n' ;;
  inspect)
    case "$3" in
      # The health check of scripts/watch.mjs (INSPECT_FORMAT): one line per container id given.
      *com.docker.compose.service*) shift 3
        for id in "$@"; do
          case "$id" in a00000000001) n=db ;; a00000000002) n=gateway ;; a00000000003) n=rest ;; a00000000004) n=storage ;; a00000000005) n=functions ;; *) n=pdf-renderer ;; esac
          printf '%s|%s|running|healthy|0|false|2026-10-18T00:00:00Z|False\\n' "$id" "$n"
        done ;;
      *State.Status*) printf 'running healthy\\n' ;;
      *State.Health.Status*) printf 'healthy\\n' ;;
      *State.Running*) printf 'true\\n' ;;
    esac ;;
  compose)
    case "$*" in
      'compose version') printf 'Docker Compose version v2.39.0\\n' ;;
      'compose up --help') printf '      --wait-timeout int   Maximum duration to wait\\n' ;;
      *' config --services') printf 'db\\ngateway\\nrest\\nstorage\\nfunctions\\npdf-renderer\\n' ;;
      *' ps -a -q') printf 'a00000000001\\na00000000002\\na00000000003\\na00000000004\\na00000000005\\na00000000006\\n' ;;
      *' exec -T storage node '*) cat >/dev/null; printf 'OK REST\\nOK configuration\\n' ;;
      *' ps -q supavisor') : ;;
      *' exec -T db psql '*pg_database_collation_actual_version*) printf '%s\\n' "\${FAKE_COLLATION:-2.41|2.41}" ;;   # the collation check: recorded|actual, equal unless FAKE_COLLATION says otherwise
      # WH-821: the database has migration 323 (FAKE_MIGRATED), and the signer's health answer: nothing, or "current", its own word that it encrypts
      # under the key the state has at that moment.
      *' exec -T db psql '*lan_mark_sealed*) printf '%s\\n' "\${FAKE_MIGRATED:-}" ;;
      *' exec -T lan-signer '*) if [ "\${FAKE_SIGNER:-}" = current ]; then node --input-type=module -e "$FAKE_SIGNER_SCRIPT"; fi ;;
      *' ps -a -q gateway-lan') if [ "$FAKE_LAN" = yes ]; then printf 'a00000000007\\n'; fi ;;
      *'--profile * up -d --force-recreate'*)
        if [ -n "\${FAKE_AT_PUBLIC_UP:-}" ]; then
          if [ -e "$WAREHOUSE_STATE_DIR/public/network-encryption.json" ]; then
            cat "$WAREHOUSE_STATE_DIR/public/network-encryption.json" > "$FAKE_AT_PUBLIC_UP"
          else
            printf 'ABSENT\\n' > "$FAKE_AT_PUBLIC_UP"
          fi
        fi
        if [ "\${FAKE_KILL_AT_PUBLIC_UP:-}" = yes ]; then echo 'fake: interrupted while starting public services' >&2; exit 143; fi ;;
      *'up -d --force-recreate'*' gateway-lan')
        if [ -n "\${FAKE_AT_LAN_UP:-}" ]; then
          if [ -e "$WAREHOUSE_STATE_DIR/public/network-encryption.json" ]; then
            cat "$WAREHOUSE_STATE_DIR/public/network-encryption.json" > "$FAKE_AT_LAN_UP"
          else
            printf 'ABSENT\\n' > "$FAKE_AT_LAN_UP"
          fi
        fi
        if [ "$FAKE_DOCKER_FAIL" = lan ]; then echo 'fake: gateway-lan did not start' >&2; exit 4; fi ;;
      *' ps -q '*) printf 'cccccccccccc\\n' ;;
      *'exec -T db psql'*) cat >> "$FAKE_PSQL_INPUT"; if [ "$FAKE_DOCKER_FAIL" = psql ]; then exit 3; fi ;;
      *'exec -T '*) cat >/dev/null ;;
    esac ;;
esac
`;

function fixture(prefix) {
  const scratch = mkdtempSync(join(tmpdir(), prefix));
  const state = join(scratch, 'state');
  const bin = join(scratch, 'bin');
  const providerEnv = join(scratch, 'provider.env');
  mkdirSync(bin);
  writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=rotation-test-key\nMSG91_TEMPLATE_ID=000000000000000000000001\nMSG91_PE_ID=1\nMSG91_SENDER_ID=ROTATE\n', { mode: 0o600 });
  configure(root, { stateDir: state, apiUrl: 'https://api.example.com', company: 'Acme', providerEnv });
  writeFileSync(join(state, 'public/app-compat.json'), readFileSync(join(root, 'app-compat.json'))); // setup.sh writes it; doctor checks it
  writeFileSync(join(bin, 'docker'), fakeDocker, { mode: 0o700 });
  const log = join(scratch, 'docker.log');
  const psqlInput = join(scratch, 'psql-input.sql');
  const env = { ...process.env, PATH: `${bin}:${process.env.PATH}`, WAREHOUSE_STATE_DIR: state, FAKE_DOCKER_LOG: log, FAKE_PSQL_INPUT: psqlInput };
  delete env.NODE_TEST_CONTEXT;
  return { scratch, state, envPath: join(state, 'config/compose.env'), log, psqlInput, env };
}

const verifies = (token, secret) => {
  const [header, payload, signature] = token.split('.');
  return signature === createHmac('sha256', secret).update(`${header}.${payload}`).digest('base64url');
};

test('rotation refuses without --yes and touches neither Docker nor the configuration', () => {
  const f = fixture('warehouse-rotate-refuse-');
  try {
    const before = readFileSync(f.envPath);
    for (const args of [[], ['--help'], ['--yes', 'extra'], ['yes']]) {
      const result = spawnSync('bash', [script, ...args], { encoding: 'utf8', env: f.env });
      assert.notEqual(result.status, 0);
      assert.match(result.stderr, /--yes/);
      assert.match(result.stderr, /sign in again/);
    }
    assert.deepEqual(readFileSync(f.envPath), before);
    assert.equal(existsSync(f.log), false, 'no docker invocation without confirmation');
    const unset = spawnSync('bash', [script, '--yes'], { encoding: 'utf8', env: { ...f.env, WAREHOUSE_STATE_DIR: '' } });
    assert.notEqual(unset.status, 0);
    assert.match(unset.stderr, /WAREHOUSE_STATE_DIR/);
    assert.equal(existsSync(f.log), false);
  } finally { rmSync(f.scratch, { recursive: true, force: true }); }
});

test('rotation stages new keys, applies SQL over stdin, swaps the file and recreates running consumers', () => {
  const f = fixture('warehouse-rotate-flow-');
  try {
    const before = readEnv(f.envPath);
    const beforeText = readFileSync(f.envPath, 'utf8');
    const serverKeyBefore = readFileSync(join(f.state, SERVER_KEY), 'utf8');
    const result = spawnSync('bash', [script, '--yes'], { encoding: 'utf8', env: f.env, timeout: 120000 });
    assert.equal(result.status, 0, `${result.stdout}\n${result.stderr}`);
    assert.match(result.stdout, /sign in again/);
    const after = readEnv(f.envPath);
    assert.equal(statSync(f.envPath).mode & 0o777, 0o600);
    // setup made the server key of the encrypted warehouse network (WH-701, f6d6783); the rotation makes it new, in place, with no staging file left.
    assert.deepEqual(readdirSync(join(f.state, 'config')).sort(), ['backup.key', 'compose.env', 'lan-encryption', 'operator.lock']);
    assert.deepEqual(readdirSync(join(f.state, 'config/lan-encryption')), ['private.key']);
    const serverKeyAfter = readFileSync(join(f.state, SERVER_KEY), 'utf8');
    assert.match(serverKeyAfter, /^[0-9a-f]{64}\n$/);
    assert.notEqual(serverKeyAfter, serverKeyBefore, 'rotate-keys makes a new server key');
    assert.equal(statSync(join(f.state, SERVER_KEY)).mode & 0o777, 0o640);
    for (const text of [result.stdout, result.stderr, readFileSync(f.log, 'utf8')]) {
      assert.equal(text.includes(serverKeyAfter.trim()) || text.includes(serverKeyBefore.trim()), false, 'the server key is never printed or passed to Docker');
    }
    assert.match(after.JWT_SECRET, /^[0-9a-f]{96}$/);
    assert.notEqual(after.JWT_SECRET, before.JWT_SECRET);
    assert.notEqual(after.ANON_KEY, before.ANON_KEY);
    assert.notEqual(after.SERVICE_ROLE_KEY, before.SERVICE_ROLE_KEY);
    assert.ok(verifies(after.ANON_KEY, after.JWT_SECRET) && verifies(after.SERVICE_ROLE_KEY, after.JWT_SECRET));
    assert.equal(validateOperatorEnv(after, f.state).origin, 'https://api.example.com');
    for (const key of Object.keys(before)) if (!['JWT_SECRET', 'ANON_KEY', 'SERVICE_ROLE_KEY'].includes(key)) assert.equal(after[key], before[key], key);
    const afterText = readFileSync(f.envPath, 'utf8');
    const changed = beforeText.split('\n').filter((line, index) => line !== afterText.split('\n')[index]).map(line => line.split('=')[0]);
    assert.deepEqual(changed.sort(), ['ANON_KEY', 'JWT_SECRET', 'SERVICE_ROLE_KEY']);

    // The SQL script arrived on psql's standard input with the staged secret set first.
    const sql = readFileSync(f.psqlInput, 'utf8');
    assert.ok(sql.startsWith(`\\set new_secret ${after.JWT_SECRET}\n\\set ON_ERROR_STOP on\n`), 'secret precedes the rotation script');
    assert.equal(sql.slice(sql.indexOf('\n') + 1), readFileSync(join(root, 'scripts/rotate-auth.sql'), 'utf8'));
    const calls = readFileSync(f.log, 'utf8');
    assert.equal(calls.includes(after.JWT_SECRET), false, 'secret never appears in Docker arguments');
    assert.equal(calls.includes(before.JWT_SECRET), false);
    assert.ok(calls.indexOf('exec -T db psql') < calls.indexOf('--force-recreate'), 'SQL before recreation');
    assert.match(calls, /--profile \* up -d --force-recreate --wait --wait-timeout 180 db gateway rest storage functions\n/);
    assert.equal(/--force-recreate[^\n]*supavisor/.test(calls), false, 'stopped optional consumer is not started');
    assert.ok(calls.indexOf('--force-recreate') < calls.indexOf('pg_isready'), 'doctor runs after recreation');
  } finally { rmSync(f.scratch, { recursive: true, force: true }); }
});

test('rotation recreates the LAN fallback with the new keys whenever a container of it exists, after the others and before the doctor (H1 of the review of WS-L)', () => {
  const f = fixture('warehouse-rotate-lan-');
  try {
    const result = spawnSync('bash', [script, '--yes'], { encoding: 'utf8', env: { ...f.env, FAKE_LAN: 'yes' }, timeout: 120000 });
    assert.equal(result.status, 0, `${result.stdout}\n${result.stderr}`);
    const calls = readFileSync(f.log, 'utf8');
    // gateway-lan holds the keys in its configuration (the map of the apikey header), so it is recreated; it is a profile service, hence the explicit profile.
    assert.match(calls, /--profile lan up -d --force-recreate --no-deps --wait --wait-timeout 180 lan-signer gateway-lan\n/);
    assert.match(calls, /--profile lan ps -a -q gateway-lan\n/, 'looked up whatever COMPOSE_PROFILES says, and also when it is not running');
    assert.ok(calls.indexOf('--profile * up -d --force-recreate') < calls.indexOf('--profile lan up -d --force-recreate'), 'after the others');
    assert.ok(calls.indexOf('--profile lan up -d --force-recreate') < calls.indexOf('pg_isready'), 'the doctor runs after it');
    assert.doesNotMatch(result.stderr, /Warning: the LAN fallback/);
    // The main recreate line is the same as without the fallback: it never waits on gateway-lan.
    assert.match(calls, /--profile \* up -d --force-recreate --wait --wait-timeout 180 db gateway rest storage functions\n/);
  } finally { rmSync(f.scratch, { recursive: true, force: true }); }
});

test('without a gateway-lan container nothing of the fallback is touched; one that cannot be recreated is a warning, the rotation stands', () => {
  const f = fixture('warehouse-rotate-lan-fault-');
  try {
    const plain = spawnSync('bash', [script, '--yes'], { encoding: 'utf8', env: f.env, timeout: 120000 });
    assert.equal(plain.status, 0, `${plain.stdout}\n${plain.stderr}`);
    assert.doesNotMatch(readFileSync(f.log, 'utf8'), /force-recreate[^\n]*gateway-lan/);
  } finally { rmSync(f.scratch, { recursive: true, force: true }); }
  const g = fixture('warehouse-rotate-lan-fault2-');
  try {
    const before = readEnv(g.envPath);
    const result = spawnSync('bash', [script, '--yes'], { encoding: 'utf8', env: { ...g.env, FAKE_LAN: 'yes', FAKE_DOCKER_FAIL: 'lan' }, timeout: 120000 });
    // A fault of the fallback does not undo or fail a rotation that has been applied to the database and to compose.env.
    assert.equal(result.status, 0, `${result.stdout}\n${result.stderr}`);
    assert.notEqual(readEnv(g.envPath).ANON_KEY, before.ANON_KEY, 'the new keys are in compose.env');
    assert.match(result.stderr, /Warning: the LAN fallback \(gateway-lan and lan-signer\) was not recreated and still holds the OLD keys: every request over the LAN path is refused until it is\. The rotation itself is complete\. Repair: bash scripts\/lan\.sh on auto/);
    assert.match(result.stdout, /Signing keys rotated/);
    const calls = readFileSync(g.log, 'utf8');
    assert.ok(calls.indexOf('--profile lan up -d --force-recreate') < calls.indexOf('pg_isready'), 'the doctor still runs');
  } finally { rmSync(g.scratch, { recursive: true, force: true }); }
});

test('a failing SQL step leaves the configuration untouched and recreates nothing', () => {
  const f = fixture('warehouse-rotate-fail-');
  try {
    const before = readFileSync(f.envPath);
    const serverKeyBefore = readFileSync(join(f.state, SERVER_KEY), 'utf8');
    const result = spawnSync('bash', [script, '--yes'], { encoding: 'utf8', env: { ...f.env, FAKE_DOCKER_FAIL: 'psql' }, timeout: 120000 });
    assert.notEqual(result.status, 0);
    assert.deepEqual(readFileSync(f.envPath), before);
    // setup's server key (WH-701, f6d6783) is there and is not replaced by a rotation that failed.
    assert.deepEqual(readdirSync(join(f.state, 'config')).sort(), ['backup.key', 'compose.env', 'lan-encryption', 'operator.lock']);
    assert.deepEqual(readdirSync(join(f.state, 'config/lan-encryption')), ['private.key']);
    assert.equal(readFileSync(join(f.state, SERVER_KEY), 'utf8'), serverKeyBefore);
    const calls = readFileSync(f.log, 'utf8');
    assert.match(calls, /exec -T db psql/);
    assert.equal(calls.includes('--force-recreate'), false);
    assert.equal(calls.includes('pg_isready'), false);
  } finally { rmSync(f.scratch, { recursive: true, force: true }); }
});

test('stageRotatedEnv rewrites only the three signing lines into a private sibling file', () => {
  const f = fixture('warehouse-rotate-stage-');
  try {
    const staged = join(f.state, 'config/compose.env.rotating');
    const original = readFileSync(f.envPath, 'utf8');
    const result = stageRotatedEnv(f.envPath, staged);
    assert.deepEqual(result, { staged, replaced: ['JWT_SECRET', 'ANON_KEY', 'SERVICE_ROLE_KEY'] });
    assert.equal(readFileSync(f.envPath, 'utf8'), original, 'live file untouched');
    assert.equal(statSync(staged).mode & 0o777, 0o600);
    const stagedEnv = readEnv(staged);
    assert.notEqual(stagedEnv.JWT_SECRET, readEnv(f.envPath).JWT_SECRET);
    assert.ok(verifies(stagedEnv.ANON_KEY, stagedEnv.JWT_SECRET));
    stageRotatedEnv(f.envPath, staged); // a leftover staged file is replaced
    assert.throws(() => stageRotatedEnv(f.envPath, join(f.scratch, 'elsewhere')), /same|compose\.env directory/);
    assert.throws(() => stageRotatedEnv(f.envPath, f.envPath), /different file/);
    assert.throws(() => stageRotatedEnv('config/compose.env', staged), /absolute/);
    assert.throws(() => stageRotatedEnv(join(f.scratch, 'missing.env'), join(f.scratch, 'missing.rotating')), /owned regular file/);
  } finally { rmSync(f.scratch, { recursive: true, force: true }); }
});

test('a collation mismatch refuses the key rotation before anything is changed or recreated', () => {
  const f = fixture('warehouse-rotate-collation-');
  try {
    const before = readFileSync(f.envPath);
    const serverKeyBefore = readFileSync(join(f.state, SERVER_KEY), 'utf8');
    const result = spawnSync('bash', [script, '--yes'], { encoding: 'utf8', env: { ...f.env, FAKE_COLLATION: '2.36|2.41' }, timeout: 120000 });
    assert.equal(result.status, 1, result.stdout + result.stderr);
    assert.match(result.stderr, /collation version changed; REINDEX required before use/);
    assert.match(result.stderr, /Refusing: nothing was changed\. Fix what the collation check above reports first/);
    assert.deepEqual(readFileSync(f.envPath), before);
    // setup's server key (WH-701, f6d6783) is there and a refused rotation leaves it as it was.
    assert.deepEqual(readdirSync(join(f.state, 'config')).sort(), ['backup.key', 'compose.env', 'lan-encryption', 'operator.lock']);
    assert.deepEqual(readdirSync(join(f.state, 'config/lan-encryption')), ['private.key']);
    assert.equal(readFileSync(join(f.state, SERVER_KEY), 'utf8'), serverKeyBefore);
    assert.equal(existsSync(f.psqlInput), false, 'the database was not asked to change a key');
    assert.equal(readFileSync(f.log, 'utf8').includes('--force-recreate'), false);
  } finally { rmSync(f.scratch, { recursive: true, force: true }); }
});

test('rotation deletes the unused break-glass codes inside its transaction, guarded for a database without the table, and the docs say they are voided', () => {
  const sql = readFileSync(join(root, 'scripts/rotate-auth.sql'), 'utf8');
  const guarded = /IF to_regclass\('warehouse_security\.break_glass_codes'\) IS NOT NULL THEN DELETE FROM warehouse_security\.break_glass_codes; END IF;/;
  assert.match(sql, guarded);
  const begin = sql.indexOf('\nBEGIN;'), commit = sql.lastIndexOf('COMMIT;');
  assert.ok(begin !== -1 && begin < sql.search(guarded) && sql.search(guarded) < commit, 'between BEGIN and COMMIT');
  const docs = readFileSync(join(root, 'docs/OPERATOR_INSTALL.md'), 'utf8');
  assert.match(docs, /Break-glass sign-in codes and pairing codes that were issued and\s+not used are \*\*voided\*\* by a rotation/);
  assert.match(docs, /\n## Retire or lose a host\n/);
  for (const row of ['The MSG91 key', 'The backup key', 'The Cloudflare Tunnel credential']) assert.ok(docs.includes(`| ${row}`), row);
});

// ---------------------------------------------------------------- WH-821 no. 3 & WH-824 no. 2: what phones are told after a rotation
const STATEMENT = 'public/network-encryption.json';
const REPAIR = 'Warning: phones may still be told the old server key of the encrypted warehouse network (message above). Repair: bash scripts/lan.sh start';
const TOLD_NOW = 'Phones are told the new server key from now on.';
const SIGNER_NEW_KEY = 'The LAN signer runs with the new server key.';
const NO_CONTAINER_WARNING = 'Warning: phones are told the new server key of the encrypted warehouse network, but there is no container of the LAN signer that could use it. Start it: bash scripts/lan.sh start';
const STALE_LAN_WARNING = 'Warning: the LAN fallback (gateway-lan and lan-signer) was not recreated and still holds the OLD keys: every request over the LAN path is refused until it is. The rotation itself is complete. Repair: bash scripts/lan.sh on auto (or: bash scripts/compose.sh --profile lan up -d --force-recreate --no-deps lan-signer gateway-lan), then node scripts/doctor.mjs --lan.';
const SIGNER_UNKNOWN_WARNING = 'Warning: the LAN signer did not say whether it encrypts, so phones are told what they were told before. Check: node scripts/doctor.mjs --lan';
const SIGNER_SCRIPT = `const { publicKeyOf, readServerKey } = await import(${JSON.stringify(new URL('../scripts/lan-encryption.mjs', import.meta.url).href)});
process.stdout.write('HTTP/1.1 200 OK\\r\\n\\r\\nok encrypted ' + publicKeyOf(readServerKey(process.env.WAREHOUSE_STATE_DIR)) + '\\n');`;

// A facility with the LAN fallback on; `told` gives its phones the server key it has now, as a start of the listener does.
function lanFixture({ told = true } = {}) {
  const f = fixture('warehouse-rotate-said-');
  const set = { LAN_ENABLED: 'true', LAN_BIND_IP: '192.168.77.5', LAN_HTTP_PORT: '8080', LAN_CIDR: '192.168.77.0/24' };
  let text = readFileSync(f.envPath, 'utf8');
  for (const [name, value] of Object.entries(set)) text = text.replace(new RegExp(`^${name}=.*$`, 'm'), `${name}=${value}`);
  writeFileSync(f.envPath, `${text}COMPOSE_PROFILES=lan\n`, { mode: 0o600 });
  f.env.WAREHOUSE_LAN_INTERFACES = JSON.stringify([{ name: 'ens33', address: '192.168.77.5', prefix: 24, defaultRoute: true }]);
  f.env.FAKE_MIGRATED = 't';
  f.env.FAKE_SIGNER_SCRIPT = SIGNER_SCRIPT;
  delete f.env.COMPOSE_PROFILES;
  if (told) {
    prepareEncryption(f.state, 'yes');
    assert.equal(publishEncryption(f.state, `ok encrypted ${publicKeyOf(readServerKey(f.state))}\n`), 'new');
  }
  return f;
}
const said = f => (existsSync(join(f.state, STATEMENT)) ? readFileSync(join(f.state, STATEMENT), 'utf8') : null);
const snapshot = path => {
  const raw = readFileSync(path, 'utf8');
  return raw === 'ABSENT\n' ? null : JSON.parse(raw);
};

// The ways a rotation can end, by what the stand-in for Docker does.
const ENDINGS = {
  'no container of the two': { env: {}, hasContainer: false, signerOk: false, warning: NO_CONTAINER_WARNING },
  'containers that do not start': { env: { FAKE_LAN: 'yes', FAKE_DOCKER_FAIL: 'lan' }, hasContainer: true, signerOk: false, warning: STALE_LAN_WARNING },
  'a signer that does not answer': { env: { FAKE_LAN: 'yes' }, hasContainer: true, signerOk: false, warning: SIGNER_UNKNOWN_WARNING },
  'a signer that has said the new key': { env: { FAKE_LAN: 'yes', FAKE_SIGNER: 'current' }, hasContainer: true, signerOk: true, warning: null },
};

function rotate(f, env) {
  const result = spawnSync('bash', [script, '--yes'], { encoding: 'utf8', env: { ...f.env, ...env }, timeout: 120000 });
  assert.equal(result.status, 0, `${result.stdout}\n${result.stderr}`);
  assert.match(result.stdout, /Signing keys rotated/);
  return result;
}

function assertNoPrivateKey(f, result, ...keys) {
  for (const [where, text] of [['stdout', result.stdout], ['stderr', result.stderr], ['the Docker arguments', readFileSync(f.log, 'utf8')], ['the public file', said(f) ?? '']]) {
    for (const key of keys) assert.equal(text.includes(key), false, `the private key is in ${where}`);
  }
}

for (const [name, ending] of Object.entries(ENDINGS)) {
  test(`after a rotation with ${name}, phones that were told a key are told the state's new one before services restart, with the right closing sentence`, () => {
    const f = lanFixture();
    try {
      const before = JSON.parse(said(f));
      const oldKey = readServerKey(f.state);
      const atPublic = join(f.scratch, 'at-public-up');
      const atLan = join(f.scratch, 'at-lan-up');
      const result = rotate(f, { ...ending.env, FAKE_AT_PUBLIC_UP: atPublic, FAKE_AT_LAN_UP: atLan });
      const key = readServerKey(f.state);
      const expected = { instanceId: before.instanceId, publicKey: publicKeyOf(key) };
      assert.notEqual(key, oldKey);
      // Directly after renew, before public services and LAN services start again, phones already see the new key.
      assert.deepEqual(snapshot(atPublic), expected, 'new key is already published when public services start');
      if (ending.hasContainer) assert.deepEqual(snapshot(atLan), expected, 'new key stays published when LAN services start');
      else assert.equal(existsSync(atLan), false);
      assert.deepEqual(JSON.parse(said(f)), expected);
      assert.equal(statSync(join(f.state, STATEMENT)).mode & 0o777, 0o644, 'the functions read it');
      const outLines = result.stdout.split('\n');
      const errLines = result.stderr.split('\n');
      assert.equal(outLines.filter(line => line === TOLD_NOW).length, 1, 'told directly after renew');
      assert.equal(outLines.filter(line => line === SIGNER_NEW_KEY).length, ending.signerOk ? 1 : 0, 'closing ok line only after signer answers');
      assert.equal(result.stderr.includes(REPAIR), false);
      for (const warning of [NO_CONTAINER_WARNING, STALE_LAN_WARNING, SIGNER_UNKNOWN_WARNING]) {
        assert.equal(errLines.includes(warning), warning === ending.warning, warning);
      }
      const calls = readFileSync(f.log, 'utf8');
      assert.equal(/exec -T lan-signer /.test(calls), name.startsWith('a signer'), 'the signer is asked only after it was started');
      assertNoPrivateKey(f, result, oldKey, key);
      // Again, by hand: nothing left to change, the file is not written again and nothing is printed.
      const file = statSync(join(f.state, STATEMENT));
      const text = said(f);
      const again = spawnSync(process.execPath, [join(root, 'scripts/lan-encryption.mjs'), 'correct', f.state], { encoding: 'utf8', timeout: 30000 });
      assert.deepEqual([again.status, again.stdout, again.stderr], [0, '', '']);
      assert.equal(said(f), text);
      assert.equal(statSync(join(f.state, STATEMENT)).ino, file.ino);
    } finally { rmSync(f.scratch, { recursive: true, force: true }); }
  });

  test(`after a rotation with ${name}, phones that were told nothing are told nothing`, () => {
    const f = lanFixture({ told: false });
    try {
      const oldKey = readServerKey(f.state);
      const atPublic = join(f.scratch, 'at-public-up');
      const atLan = join(f.scratch, 'at-lan-up');
      // A signer that has said the new key is what first tells phones; that is its start, not the correction.
      const result = rotate(f, { ...ending.env, FAKE_AT_PUBLIC_UP: atPublic, FAKE_AT_LAN_UP: atLan });
      assert.equal(snapshot(atPublic), null, 'nothing told when public services start');
      if (ending.hasContainer) assert.equal(snapshot(atLan), null, 'nothing told when LAN services start');
      if (ending.signerOk) {
        assert.equal(JSON.parse(said(f)).publicKey, publicKeyOf(readServerKey(f.state)));
        assert.match(result.stdout, /The warehouse network is encrypted now,/);
      } else {
        assert.equal(said(f), null);
      }
      assert.equal(result.stdout.includes(TOLD_NOW), false);
      assert.equal(result.stdout.includes(SIGNER_NEW_KEY), false);
      assert.equal(result.stderr.includes(NO_CONTAINER_WARNING), false);
      assertNoPrivateKey(f, result, oldKey, readServerKey(f.state));
    } finally { rmSync(f.scratch, { recursive: true, force: true }); }
  });
}

test('a rotation interrupted while public services start still leaves phones told the new server key, never withdrawn or reverted', () => {
  const f = lanFixture();
  try {
    const before = JSON.parse(said(f));
    const oldKey = readServerKey(f.state);
    const result = spawnSync('bash', [script, '--yes'], { encoding: 'utf8', env: { ...f.env, FAKE_LAN: 'yes', FAKE_KILL_AT_PUBLIC_UP: 'yes' }, timeout: 120000 });
    assert.equal(result.status, 143, `${result.stdout}\n${result.stderr}`);
    const key = readServerKey(f.state);
    assert.notEqual(key, oldKey);
    assert.deepEqual(JSON.parse(said(f)), { instanceId: before.instanceId, publicKey: publicKeyOf(key) });
    assert.equal(statSync(join(f.state, STATEMENT)).mode & 0o777, 0o644);
    assert.ok(result.stdout.split('\n').includes(TOLD_NOW));
    assert.equal(result.stdout.includes(SIGNER_NEW_KEY), false);
    assert.doesNotMatch(readFileSync(f.log, 'utf8'), /--profile lan up -d --force-recreate|pg_isready/);
    assertNoPrivateKey(f, result, oldKey, key);
  } finally { rmSync(f.scratch, { recursive: true, force: true }); }
  const untold = lanFixture({ told: false });
  try {
    const result = spawnSync('bash', [script, '--yes'], { encoding: 'utf8', env: { ...untold.env, FAKE_LAN: 'yes', FAKE_KILL_AT_PUBLIC_UP: 'yes' }, timeout: 120000 });
    assert.equal(result.status, 143, `${result.stdout}\n${result.stderr}`);
    assert.equal(said(untold), null);
  } finally { rmSync(untold.scratch, { recursive: true, force: true }); }
});

test('a server key that cannot be renewed does not claim the signer runs with a new key or warn of a missing container', () => {
  const f = lanFixture();
  try {
    writeFileSync(join(f.scratch, 'bin/node'), `#!/bin/sh\ncase "$1 $2" in *scripts/lan-encryption.mjs' renew') echo 'fake: key not renewed' >&2; exit 1 ;; esac\nexec '${process.execPath}' "$@"\n`, { mode: 0o700 });
    const withSigner = rotate(f, { FAKE_LAN: 'yes', FAKE_SIGNER: 'current' });
    assert.equal(withSigner.stdout.includes(SIGNER_NEW_KEY), false);
    assert.match(withSigner.stderr, /Warning: the server key of the encrypted warehouse network was not replaced/);
  } finally { rmSync(f.scratch, { recursive: true, force: true }); }
  const g = lanFixture();
  try {
    writeFileSync(join(g.scratch, 'bin/node'), `#!/bin/sh\ncase "$1 $2" in *scripts/lan-encryption.mjs' renew') echo 'fake: key not renewed' >&2; exit 1 ;; esac\nexec '${process.execPath}' "$@"\n`, { mode: 0o700 });
    const noContainer = rotate(g, {});
    assert.equal(noContainer.stderr.includes(NO_CONTAINER_WARNING), false);
    assert.match(noContainer.stderr, /Warning: the server key of the encrypted warehouse network was not replaced/);
  } finally { rmSync(g.scratch, { recursive: true, force: true }); }
});

test('a statement that cannot be corrected is a warning with the repair, and the rotation goes on to the doctor', () => {
  const f = lanFixture();
  try {
    // node as it is, except that this one command of this one script fails.
    writeFileSync(join(f.scratch, 'bin/node'), `#!/bin/sh\ncase "$1 $2" in *scripts/lan-encryption.mjs' correct') echo 'fake: the statement was not written' >&2; exit 1 ;; esac\nexec '${process.execPath}' "$@"\n`, { mode: 0o700 });
    const oldKey = readServerKey(f.state);
    const before = said(f);
    const result = rotate(f, {});
    assert.equal(said(f), before);
    assert.ok(result.stderr.split('\n').includes(REPAIR), result.stderr);
    assert.equal(result.stderr.includes(NO_CONTAINER_WARNING), false);
    assert.equal(result.stdout.includes(TOLD_NOW), false);
    assert.equal(result.stdout.includes(SIGNER_NEW_KEY), false);
    assert.ok(result.stderr.indexOf('fake: the statement was not written') < result.stderr.indexOf(REPAIR));
    assert.match(readFileSync(f.log, 'utf8'), /pg_isready/, 'the doctor still runs');
    assertNoPrivateKey(f, result, oldKey, readServerKey(f.state));
  } finally { rmSync(f.scratch, { recursive: true, force: true }); }
});
