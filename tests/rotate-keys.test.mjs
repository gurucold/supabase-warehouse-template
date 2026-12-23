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
      *' ps -a -q gateway-lan') if [ "$FAKE_LAN" = yes ]; then printf 'a00000000007\\n'; fi ;;
      *'up -d --force-recreate'*' gateway-lan') if [ "$FAKE_DOCKER_FAIL" = lan ]; then echo 'fake: gateway-lan did not start' >&2; exit 4; fi ;;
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
