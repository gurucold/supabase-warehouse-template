// The encryption of the warehouse network on the host (WH-701 step 3; scripts/lan-encryption.mjs, f6d6783 and 91f6cd9): the server's key pair,
// when phones are told (public/network-encryption.json, only after the running signer's own word, never taken back by a passing fault), each missing
// part leaving today's answers, the operator's switch and an upgrade (setup's configure) keeping it, the restore cases and rotate-keys' new key, and
// that the private key is in no output. A state made by configure in a scratch directory; no Docker, no network. Every value is invented.
import test from 'node:test';
import assert from 'node:assert/strict';
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, symlinkSync, writeFileSync, existsSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { configure } from '../scripts/configure.mjs';
import {
  SERVER_KEY_FILE, SIGNER_SETTINGS_FILE, STATEMENT_FILE, chooseEncryption, createServerKey, encryptionStatus, prepareEncryption, publicKeyOf,
  publishEncryption, readServerKey, renewServerKey, restoreServerKey, withdrawEncryption,
} from '../scripts/lan-encryption.mjs';

const root = new URL('..', import.meta.url).pathname;
const cli = join(root, 'scripts/lan-encryption.mjs');
const INVENTED_KEY = '5f0e1d2c3b4a69788796a5b4c3d2e1f00f1e2d3c4b5a69788796a5b4c3d2e1f0';

function fixture() {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-lan-encryption-'));
  const state = join(scratch, 'state');
  const provider = join(scratch, 'provider.env');
  writeFileSync(provider, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=isolated-no-delivery-key\nMSG91_TEMPLATE_ID=000000000000000000000001\nMSG91_PE_ID=1\nMSG91_SENDER_ID=CHECK\n', { mode: 0o600 });
  const options = { stateDir: state, apiUrl: 'https://api.example.test', company: 'Acme', providerEnv: provider };
  configure(root, options);
  const manifest = JSON.parse(readFileSync(join(state, 'public/instance.json'), 'utf8'));
  return {
    scratch, state, options, manifest,
    key: () => readServerKey(state),
    publicKey: () => publicKeyOf(readServerKey(state)),
    said: () => (existsSync(join(state, STATEMENT_FILE)) ? JSON.parse(readFileSync(join(state, STATEMENT_FILE), 'utf8')) : null),
    settings: () => (existsSync(join(state, SIGNER_SETTINGS_FILE)) ? JSON.parse(readFileSync(join(state, SIGNER_SETTINGS_FILE), 'utf8')) : null),
    env: () => readFileSync(join(state, 'config/compose.env'), 'utf8'),
    run: (...args) => spawnSync(process.execPath, [cli, ...args], { encoding: 'utf8', timeout: 30000 }),
  };
}
const clean = f => rmSync(f.scratch, { recursive: true, force: true });
const healthOf = publicKey => `ok encrypted ${publicKey}\n`;

test('setup makes one key pair: 0640 in a 0750 directory, never replaced by a rerun; a damaged key is a warning of setup, never a stop', () => {
  const f = fixture();
  try {
    const key = f.key();
    assert.match(key, /^[0-9a-f]{64}$/);
    assert.equal(statSync(join(f.state, SERVER_KEY_FILE)).mode & 0o777, 0o640);
    assert.equal(statSync(join(f.state, 'config/lan-encryption')).mode & 0o777, 0o750);
    assert.equal(statSync(f.state).mode & 0o777, 0o700);
    const again = configure(root, f.options);
    assert.deepEqual([again.serverKeyCreated, again.serverKeyFault], [false, null]);
    assert.equal(f.key(), key, 'a rerun (an upgrade) keeps the key the phones know');
    assert.equal(createServerKey(f.state), false);
    // A key file with a loosened mode is put back to 0640 by the next setup, not replaced.
    chmodSync(join(f.state, SERVER_KEY_FILE), 0o600);
    assert.equal(configure(root, f.options).serverKeyCreated, false);
    assert.equal(statSync(join(f.state, SERVER_KEY_FILE)).mode & 0o777, 0o640);
    // Damaged: said, not replaced, and setup goes on.
    writeFileSync(join(f.state, SERVER_KEY_FILE), 'not a key\n', { mode: 0o640 });
    const damaged = configure(root, f.options);
    assert.equal(damaged.serverKeyCreated, false);
    assert.match(damaged.serverKeyFault, /^config\/lan-encryption\/private\.key does not hold a key \(64 hexadecimal digits on one line\)\./);
    assert.equal(readFileSync(join(f.state, SERVER_KEY_FILE), 'utf8'), 'not a key\n');
    // Group- or world-writable is refused as a key.
    writeFileSync(join(f.state, SERVER_KEY_FILE), `${key}\n`);
    chmodSync(join(f.state, SERVER_KEY_FILE), 0o660);
    assert.throws(() => readServerKey(f.state), /must be a regular file of this user with mode 0640/);
    // A missing key is made again.
    rmSync(join(f.state, SERVER_KEY_FILE));
    assert.equal(configure(root, f.options).serverKeyCreated, true);
    assert.notEqual(f.key(), key);
    assert.deepEqual(readdirSync(join(f.state, 'config/lan-encryption')), ['private.key'], 'no staging file is left');
  } finally { clean(f); }
});

test('phones are told only after the running signer said itself that it encrypts under this key', () => {
  const f = fixture();
  try {
    assert.deepEqual(prepareEncryption(f.state, 'yes'), { on: true, created: false, reason: null });
    assert.deepEqual(f.settings(), { instanceId: f.manifest.instanceId, publicKey: f.publicKey(), origin: 'https://api.example.test', name: f.manifest.displayName });
    assert.equal(f.said(), null, 'preparing the signer tells no phone');
    // The signer does not say it encrypts (its log names why): the encryption is withdrawn, nobody is told.
    assert.equal(publishEncryption(f.state, 'ok\n'), 'off');
    assert.deepEqual([f.said(), f.settings()], [null, null]);
    // It says so under another key: the same.
    prepareEncryption(f.state, 'yes');
    assert.equal(publishEncryption(f.state, healthOf('a'.repeat(64))), 'off');
    assert.deepEqual([f.said(), f.settings()], [null, null]);
    // Its own word under this key: told.
    prepareEncryption(f.state, 'yes');
    assert.equal(publishEncryption(f.state, healthOf(f.publicKey())), 'new');
    assert.deepEqual(f.said(), { instanceId: f.manifest.instanceId, publicKey: f.publicKey() });
    assert.equal(statSync(join(f.state, STATEMENT_FILE)).mode & 0o777, 0o644, 'the functions read it');
    assert.equal(publishEncryption(f.state, healthOf(f.publicKey())), 'on');
    // The answer as lan.sh reads it: inside an HTTP answer, with CRLF.
    assert.equal(publishEncryption(f.state, `HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\n\r\nok encrypted ${f.publicKey()}\r\n`), 'on');
    // Without settings (not to encrypt) nothing is told, whatever the signer says.
    withdrawEncryption(f.state);
    assert.equal(publishEncryption(f.state, healthOf(f.publicKey())), null);
    assert.equal(f.said(), null);
  } finally { clean(f); }
});

test('a passing fault never takes back what phones were told: no answer, a failed health check, a database that did not answer', () => {
  const f = fixture();
  try {
    prepareEncryption(f.state, 'yes');
    publishEncryption(f.state, healthOf(f.publicKey()));
    const told = f.said();
    for (const health of ['', 'key lookup failed\n', 'replay mark not stored\n', 'HTTP/1.1 503 Service Unavailable\r\n\r\n']) {
      assert.equal(publishEncryption(f.state, health), 'unknown', JSON.stringify(health));
      assert.deepEqual(f.said(), told, JSON.stringify(health));
    }
    // A start at which the database does not say whether it has migration 323: what was so goes on.
    assert.deepEqual(prepareEncryption(f.state, 'unknown'), { on: true, created: false, reason: null });
    assert.deepEqual(f.said(), told);
    assert.equal(f.settings().publicKey, f.publicKey());
  } finally { clean(f); }
});

test('each missing part leaves today\'s answers: no migration, a database that never said, a damaged key, a facility file that is not setup\'s', () => {
  const f = fixture();
  try {
    assert.deepEqual(prepareEncryption(f.state, 'no'), { on: false, created: false, reason: 'the database does not have migration 323 (sealed_sessions), which setup and upgrade apply.' });
    assert.deepEqual([f.said(), f.settings()], [null, null]);
    assert.deepEqual(prepareEncryption(f.state, 'unknown'), { on: false, created: false, reason: 'the database did not say whether it has migration 323 (sealed_sessions).' });
    assert.deepEqual([f.said(), f.settings()], [null, null]);
    // A database that has dropped the migration takes back what phones were told: that is a definite answer, not a passing fault.
    prepareEncryption(f.state, 'yes');
    publishEncryption(f.state, healthOf(f.publicKey()));
    assert.equal(prepareEncryption(f.state, 'no').on, false);
    assert.deepEqual([f.said(), f.settings()], [null, null]);
    // A damaged key.
    const key = f.key();
    writeFileSync(join(f.state, SERVER_KEY_FILE), 'zz\n', { mode: 0o640 });
    const damaged = prepareEncryption(f.state, 'yes');
    assert.equal(damaged.on, false);
    assert.match(damaged.reason, /private\.key does not hold a key/);
    assert.deepEqual([f.said(), f.settings()], [null, null]);
    writeFileSync(join(f.state, SERVER_KEY_FILE), `${key}\n`, { mode: 0o640 });
    // instance.json without the facility's id.
    const manifestPath = join(f.state, 'public/instance.json');
    const manifest = readFileSync(manifestPath, 'utf8');
    writeFileSync(manifestPath, JSON.stringify({ ...f.manifest, instanceId: 'not-a-uuid' }));
    assert.deepEqual(prepareEncryption(f.state, 'yes'), { on: false, created: false, reason: 'public/instance.json does not give the facility\'s id, name and address as setup writes them.' });
    writeFileSync(manifestPath, manifest);
    // A missing key is made, and the encryption goes on with it.
    rmSync(join(f.state, SERVER_KEY_FILE));
    assert.deepEqual(prepareEncryption(f.state, 'yes'), { on: true, created: true, reason: null });
    assert.notEqual(f.key(), key);
  } finally { clean(f); }
});

test('the operator\'s off is kept in compose.env, through an upgrade (setup\'s configure), and takes back what phones were told; on returns', () => {
  const f = fixture();
  try {
    prepareEncryption(f.state, 'yes');
    publishEncryption(f.state, healthOf(f.publicKey()));
    chooseEncryption(f.state, false);
    assert.equal(f.env().match(/^LAN_ENCRYPTION_OFF=.*$/gm).join(), 'LAN_ENCRYPTION_OFF=true');
    assert.equal(statSync(join(f.state, 'config/compose.env')).mode & 0o777, 0o600);
    assert.deepEqual([f.said(), f.settings()], [null, null]);
    chooseEncryption(f.state, false);
    assert.equal(f.env().match(/^LAN_ENCRYPTION_OFF=.*$/gm).length, 1, 'once');
    // An upgrade runs setup, which reruns configure: the choice stays.
    configure(root, f.options);
    assert.match(f.env(), /^LAN_ENCRYPTION_OFF=true$/m);
    // Every later start: not to encrypt, and not a fault (no warning).
    assert.deepEqual(prepareEncryption(f.state, 'yes'), { on: false, created: false, reason: null });
    assert.equal(publishEncryption(f.state, healthOf(f.publicKey())), null);
    assert.equal(f.said(), null);
    assert.equal(encryptionStatus(f.state).state, 'off');
    chooseEncryption(f.state, true);
    assert.doesNotMatch(f.env(), /LAN_ENCRYPTION_OFF/);
    assert.equal(prepareEncryption(f.state, 'yes').on, true);
    assert.equal(publishEncryption(f.state, healthOf(f.publicKey())), 'new');
  } finally { clean(f); }
});

test('what status and doctor say: off, not encrypted, a missing or damaged key, phones told another key, encrypted', () => {
  const f = fixture();
  try {
    assert.deepEqual(encryptionStatus(f.state), { state: 'fault', text: 'The warehouse network is not encrypted: what phones send there is signed, and can be read on the Wi-Fi. Run: bash scripts/lan.sh start, which turns the encryption on or says why it cannot.' });
    prepareEncryption(f.state, 'yes');
    publishEncryption(f.state, healthOf(f.publicKey()));
    assert.deepEqual(encryptionStatus(f.state), { state: 'on', text: 'The warehouse network is encrypted for every phone whose app supports it. To turn that off: bash scripts/lan.sh encryption off' });
    // A key replaced under a statement that names the old one (rotate-keys before the signer runs with the new one).
    renewServerKey(f.state);
    assert.deepEqual(encryptionStatus(f.state), { state: 'fault', text: 'Phones are told another server key than the one this server has, so it cannot read a sign-in code they send. Run: bash scripts/lan.sh start' });
    const key = f.key();
    rmSync(join(f.state, SERVER_KEY_FILE));
    assert.match(encryptionStatus(f.state).text, /^The server key of the encrypted warehouse network, config\/lan-encryption\/private\.key, is missing\./);
    writeFileSync(join(f.state, SERVER_KEY_FILE), 'nope\n', { mode: 0o640 });
    assert.match(encryptionStatus(f.state).text, /^The warehouse network is not encrypted as it should be: config\/lan-encryption\/private\.key does not hold a key/);
    for (const text of Object.values(encryptionStatus(f.state))) assert.equal(String(text).includes(key), false);
    chooseEncryption(f.state, false);
    assert.equal(encryptionStatus(f.state).state, 'off');
  } finally { clean(f); }
});

test('restore: the state\'s own key is kept; the backup\'s is taken only where there is none; an entry that is not a key file is refused', () => {
  const f = fixture();
  try {
    const own = f.key();
    const backup = join(f.scratch, 'lan-server.key');
    writeFileSync(backup, `${INVENTED_KEY}\n`, { mode: 0o600 });
    assert.equal(restoreServerKey(f.state, backup), false);
    assert.equal(f.key(), own, 'the phones know the state\'s own key');
    rmSync(join(f.state, SERVER_KEY_FILE));
    assert.equal(restoreServerKey(f.state, backup), true);
    assert.equal(f.key(), INVENTED_KEY);
    assert.equal(statSync(join(f.state, SERVER_KEY_FILE)).mode & 0o777, 0o640);
    // A lost host: no lan-encryption directory at all.
    rmSync(join(f.state, 'config/lan-encryption'), { recursive: true });
    assert.equal(restoreServerKey(f.state, backup), true);
    assert.equal(f.key(), INVENTED_KEY);
    assert.equal(statSync(join(f.state, 'config/lan-encryption')).mode & 0o777, 0o750);
    // Refused, and the state left without a key: garbage, a link, a directory.
    rmSync(join(f.state, SERVER_KEY_FILE));
    writeFileSync(backup, 'garbage\n');
    assert.throws(() => restoreServerKey(f.state, backup), /^Error: The backup entry lan-server\.key does not hold a key\.$/);
    const link = join(f.scratch, 'link.key');
    symlinkSync(join(f.scratch, 'elsewhere'), link);
    writeFileSync(join(f.scratch, 'elsewhere'), `${INVENTED_KEY}\n`);
    assert.throws(() => restoreServerKey(f.state, link), /is not a regular file/);
    mkdirSync(join(f.scratch, 'dir.key'));
    assert.throws(() => restoreServerKey(f.state, join(f.scratch, 'dir.key')), /is not a regular file/);
    assert.equal(existsSync(join(f.state, SERVER_KEY_FILE)), false);
    // The command restore.sh and restore-host.sh run: says what it did, never the key.
    writeFileSync(backup, `${INVENTED_KEY}\n`);
    const run = f.run('restore', f.state, backup);
    assert.equal(run.status, 0, run.stderr);
    assert.equal(run.stdout, 'Restored the server key of the encrypted warehouse network from the backup.\n');
    assert.equal(f.run('restore', f.state, backup).stdout, '', 'kept: nothing to say');
    assert.equal(`${run.stdout}${run.stderr}`.includes(INVENTED_KEY), false);
  } finally { clean(f); }
});

test('rotate-keys\' renew: a new key in place and in the signer\'s settings, leaving what phones are told for correct (and refusing a signer still on the old key)', () => {
  const f = fixture();
  try {
    prepareEncryption(f.state, 'yes');
    publishEncryption(f.state, healthOf(f.publicKey()));
    const before = f.key();
    const run = f.run('renew', f.state);
    assert.equal(run.status, 0, run.stderr);
    assert.equal(run.stdout, 'Made a new server key for the encrypted warehouse network.\n');
    assert.notEqual(f.key(), before);
    assert.equal(statSync(join(f.state, SERVER_KEY_FILE)).mode & 0o777, 0o640);
    assert.equal(f.settings().publicKey, f.publicKey());
    assert.notEqual(f.said().publicKey, f.publicKey(), 'renew itself leaves the statement for correct to update directly after it');
    // The signer recreated with the new key says so: phones are told the new key in place of the old.
    assert.equal(publishEncryption(f.state, healthOf(f.publicKey())), 'on');
    assert.equal(f.said().publicKey, f.publicKey());
    // A signer still on the old key is not believed: the encryption is withdrawn rather than phones told a key the signer does not use.
    renewServerKey(f.state);
    assert.equal(publishEncryption(f.state, healthOf(publicKeyOf(before))), 'off');
    assert.deepEqual([f.said(), f.settings()], [null, null]);
    for (const text of [run.stdout, run.stderr]) assert.equal(text.includes(before) || text.includes(f.key()), false);
  } finally { clean(f); }
});

test('correct CLI tells phones the new key at once (leaving nothing when already current or told nothing); publish announces the new key only with WAREHOUSE_LAN_NEW_KEY=yes and an existing statement', () => {
  const f = fixture();
  try {
    // Phones told nothing stay told nothing.
    const nothing = f.run('correct', f.state);
    assert.deepEqual([nothing.status, nothing.stdout, nothing.stderr, f.said()], [0, '', '', null]);
    // With a statement naming the old key, correct updates it to the new key and prints the single sentence.
    prepareEncryption(f.state, 'yes');
    publishEncryption(f.state, healthOf(f.publicKey()));
    const oldKey = f.key();
    const before = f.said();
    assert.equal(f.run('renew', f.state).status, 0);
    const corrected = f.run('correct', f.state);
    assert.deepEqual([corrected.status, corrected.stdout, corrected.stderr], [0, 'Phones are told the new server key from now on.\n', '']);
    assert.deepEqual(f.said(), { instanceId: before.instanceId, publicKey: f.publicKey() });
    assert.equal(statSync(join(f.state, STATEMENT_FILE)).mode & 0o777, 0o644);
    assert.equal(corrected.stdout.includes(oldKey) || corrected.stdout.includes(f.key()), false);
    // Running correct again is a quiet no-op and does not rewrite the file.
    const ino = statSync(join(f.state, STATEMENT_FILE)).ino;
    const again = f.run('correct', f.state);
    assert.deepEqual([again.status, again.stdout, again.stderr], [0, '', '']);
    assert.equal(statSync(join(f.state, STATEMENT_FILE)).ino, ino);
    // publish CLI with an existing statement ('on'): announces the new key only when WAREHOUSE_LAN_NEW_KEY=yes.
    const publishWith = (input, extraEnv = {}) => spawnSync(process.execPath, [cli, 'publish', f.state], {
      input, encoding: 'utf8', timeout: 30000, env: { ...process.env, ...extraEnv },
    });
    const okNew = publishWith(healthOf(f.publicKey()), { WAREHOUSE_LAN_NEW_KEY: 'yes' });
    assert.deepEqual([okNew.status, okNew.stdout, okNew.stderr], [0, 'The LAN signer runs with the new server key.\n', '']);
    for (const extraEnv of [{ WAREHOUSE_LAN_NEW_KEY: 'no' }, { WAREHOUSE_LAN_NEW_KEY: '' }, {}]) {
      const env = { ...process.env, ...extraEnv };
      if (!('WAREHOUSE_LAN_NEW_KEY' in extraEnv)) delete env.WAREHOUSE_LAN_NEW_KEY;
      const quiet = spawnSync(process.execPath, [cli, 'publish', f.state], { input: healthOf(f.publicKey()), encoding: 'utf8', timeout: 30000, env });
      assert.deepEqual([quiet.status, quiet.stdout, quiet.stderr], [0, '', ''], JSON.stringify(extraEnv));
    }
    // Signer does not answer: 'unknown' warning, never the closing ok sentence.
    const unknown = publishWith('', { WAREHOUSE_LAN_NEW_KEY: 'yes' });
    assert.equal(unknown.status, 0);
    assert.equal(unknown.stdout, '');
    assert.match(unknown.stderr, /Warning: the LAN signer did not say whether it encrypts/);
    // First-time statement ('new'): prints the new-encryption line, never the new-key closing line.
    rmSync(join(f.state, STATEMENT_FILE));
    const first = publishWith(healthOf(f.publicKey()), { WAREHOUSE_LAN_NEW_KEY: 'yes' });
    assert.equal(first.status, 0);
    assert.equal(first.stdout, 'The warehouse network is encrypted now, for every phone whose app supports it; an older app goes on as before (signed, readable). To turn that off: bash scripts/lan.sh encryption off\n');
    // Signer says off ('off'): warning, never the closing ok sentence.
    const off = publishWith('ok\n', { WAREHOUSE_LAN_NEW_KEY: 'yes' });
    assert.equal(off.status, 0);
    assert.equal(off.stdout, '');
    assert.match(off.stderr, /Warning: the warehouse network is not encrypted: the LAN signer could not use the server key/);
  } finally { clean(f); }
});

test('the private key is in no output of the commands, and in neither file the signer\'s settings or the functions read', () => {
  const f = fixture();
  try {
    const key = f.key();
    const outputs = [];
    for (const args of [['prepare', f.state, 'yes'], ['status', f.state], ['off', f.state], ['on', f.state], ['prepare', f.state, 'no'], ['withdraw', f.state], ['prepare', f.state, 'yes']]) {
      const run = f.run(...args);
      outputs.push(run.stdout, run.stderr);
    }
    const publish = spawnSync(process.execPath, [cli, 'publish', f.state], { input: healthOf(f.publicKey()), encoding: 'utf8' });
    outputs.push(publish.stdout, publish.stderr);
    assert.equal(publish.stdout, 'The warehouse network is encrypted now, for every phone whose app supports it; an older app goes on as before (signed, readable). To turn that off: bash scripts/lan.sh encryption off\n');
    outputs.push(readFileSync(join(f.state, STATEMENT_FILE), 'utf8'), readFileSync(join(f.state, SIGNER_SETTINGS_FILE), 'utf8'));
    // A damaged key: the message names the file, never what it holds.
    writeFileSync(join(f.state, SERVER_KEY_FILE), `${key}0\n`, { mode: 0o640 });
    const damaged = f.run('prepare', f.state, 'yes');
    outputs.push(damaged.stdout, damaged.stderr);
    assert.match(damaged.stderr, /^Warning: the warehouse network is not encrypted: config\/lan-encryption\/private\.key does not hold a key/);
    for (const text of outputs) assert.equal(text.includes(key), false, text);
  } finally { clean(f); }
});
