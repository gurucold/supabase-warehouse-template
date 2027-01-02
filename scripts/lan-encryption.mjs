// The encryption of the warehouse network (WH-701; docs/CONTAINER_SECURITY.md, "LAN fallback (gateway-lan)"): the server's own key pair, the switch,
// and what phones are told. A phone that has no session signs in during an outage with a message only the holder of the private key can open, and
// knows the server by the public key. In the state directory:
//
//   config/lan-encryption/private.key    the X25519 private key, 64 hexadecimal digits on one line. Setup and every upgrade make it once where
//       it is missing and never replace it: phones keep the public key, and one that has another refuses to type a code to this server until it has
//       reached it over the internet. Only rotate-keys.sh makes a new one. It is in every backup (lan-server.key).
//   config/lan-encryption/settings.json  there while the LAN signer is to encrypt: the instance id, the public key, and the facility's name and
//       address for the answer to a sign-in with a code. scripts/compose.sh gives the signer the public key from it, so that a change of the switch
//       or of the key recreates the container.
//   config/compose.env                   LAN_ENCRYPTION_OFF=true while the operator has turned the encryption off (scripts/lan.sh encryption off).
//   public/network-encryption.json      what phones are told (the functions read it at every answer): the instance id and the public key. It is
//       written only after the running signer has said itself that it encrypts under this key. A phone that has read it over the internet sends
//       nothing readable to this server any more, so it goes only when the encryption is off, and never because something did not answer.
//       A key that rotate-keys.sh made new is named in it at once, before any signer runs with it (correctStatement).
//
// The private key has mode 0640, in a directory that is 0750, inside the state (0700): on the host nobody but the operator reaches it. The one container
// that mounts the directory runs as a root without rights over other owners' files (docker-compose.yml, lan-signer) and reads it as a member of the
// operator's group. The key is never printed, never on a command line, never in an environment and never in the database.
//
//   node scripts/lan-encryption.mjs prepare STATE yes|no|unknown   (lan.sh, before the signer starts) decides whether it is to encrypt; the word says
//                                                      whether the database has migration 323. Prints why not, on stderr, when that is a fault
//   node scripts/lan-encryption.mjs publish STATE      (lan.sh, after it) reads the signer's own health answer on stdin and tells the phones. With
//                                                      WAREHOUSE_LAN_NEW_KEY=yes (rotate-keys.sh alone) it also says that the signer runs with the new key
//   node scripts/lan-encryption.mjs withdraw STATE     the signer is to run without the encryption, and phones are told so
//   node scripts/lan-encryption.mjs on|off STATE       the operator's choice (lan.sh encryption on|off)
//   node scripts/lan-encryption.mjs status STATE       one line (lan.sh status)
//   node scripts/lan-encryption.mjs renew STATE        (rotate-keys.sh) a new key in place of the old one
//   node scripts/lan-encryption.mjs correct STATE      (rotate-keys.sh, directly after it) phones that were told a key are told the state's own
//   node scripts/lan-encryption.mjs restore STATE FILE (restore.sh, restore-host.sh) the key of a backup, where the state has none
import { chmodSync, linkSync, lstatSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { createPrivateKey, createPublicKey, generateKeyPairSync, randomBytes } from 'node:crypto';
import { basename, dirname, isAbsolute, join } from 'node:path';
import { isMain } from './is-main.mjs';
import { setEnvLine } from './lan-common.mjs';

export const LAN_ENCRYPTION_DIR = 'config/lan-encryption';
export const SERVER_KEY_FILE = `${LAN_ENCRYPTION_DIR}/private.key`;
export const SIGNER_SETTINGS_FILE = `${LAN_ENCRYPTION_DIR}/settings.json`;
export const STATEMENT_FILE = 'public/network-encryption.json';
const HEX_KEY = /^[0-9a-f]{64}$/;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
// An X25519 private key as PKCS #8 (RFC 8410): these bytes, then the 32 of the key.
const PKCS8_START = Buffer.from('302e020100300506032b656e04220420', 'hex');
const stat = path => lstatSync(path, { throwIfNoEntry: false });

// ---------------------------------------------------------------- the key pair
const newPrivateKey = () => Buffer.from(generateKeyPairSync('x25519').privateKey.export({ format: 'jwk' }).d, 'base64url').toString('hex');

/** The public key (64 hexadecimal digits) of a private key as the file holds it. */
export function publicKeyOf(privateKey) {
  const key = createPrivateKey({ key: Buffer.concat([PKCS8_START, Buffer.from(privateKey, 'hex')]), format: 'der', type: 'pkcs8' });
  return Buffer.from(createPublicKey(key).export({ format: 'jwk' }).x, 'base64url').toString('hex');
}

/** The private key of the state, or null when it has none. Throws when what is there is not a key only this user can write. */
export function readServerKey(state) {
  const path = join(state, SERVER_KEY_FILE);
  const st = stat(path);
  if (!st) return null;
  if (!st.isFile() || st.uid !== process.getuid() || (st.mode & 0o027)) throw new Error(`${SERVER_KEY_FILE} must be a regular file of this user with mode 0640.`);
  const key = readFileSync(path, 'utf8').trim();
  if (!HEX_KEY.test(key)) throw new Error(`${SERVER_KEY_FILE} does not hold a key (64 hexadecimal digits on one line). Put back the copy of a backup (its file lan-server.key), or remove the file: a new key is then made at the next setup or upgrade.`);
  return key;
}

function ensureDirectory(state) {
  const directory = join(state, LAN_ENCRYPTION_DIR);
  if (!stat(directory)) mkdirSync(directory);
  const st = lstatSync(directory);
  if (!st.isDirectory() || st.uid !== process.getuid()) throw new Error(`${LAN_ENCRYPTION_DIR} must be a directory of this user.`);
  chmodSync(directory, 0o750);
}

// Written whole or not at all, and on the disk before it has its name. `keep`: fails instead of replacing a file that is there.
function store(path, text, mode, { keep = false } = {}) {
  const stage = join(dirname(path), `.${basename(path)}.${randomBytes(8).toString('hex')}`);
  try {
    writeFileSync(stage, text, { mode: 0o600, flag: 'wx', flush: true });
    chmodSync(stage, mode);
    if (keep) linkSync(stage, path); else renameSync(stage, path);
  } finally { rmSync(stage, { force: true }); }
}

function storeServerKey(state, key, options) {
  ensureDirectory(state);
  store(join(state, SERVER_KEY_FILE), `${key}\n`, 0o640, options);
}

/** Makes the key where the state has none; true when it did. */
export function createServerKey(state) {
  if (readServerKey(state)) {
    chmodSync(join(state, SERVER_KEY_FILE), 0o640);
    return false;
  }
  storeServerKey(state, newPrivateKey(), { keep: true });
  return true;
}

/** Puts the key of a backup into a state that has none; true when it did. The key of the state stays: it is the one the phones know. */
export function restoreServerKey(state, file) {
  if (readServerKey(state)) return false;
  if (!lstatSync(file).isFile()) throw new Error('The backup entry lan-server.key is not a regular file.');
  const key = readFileSync(file, 'utf8').trim();
  if (!HEX_KEY.test(key)) throw new Error('The backup entry lan-server.key does not hold a key.');
  storeServerKey(state, key, { keep: true });
  return true;
}

/** A new key in place of the old one. The signer gets it with its next recreate; phones that were told the old one are told this one by correctStatement. */
export function renewServerKey(state) {
  const key = newPrivateKey();
  storeServerKey(state, key);
  const settings = readJson(join(state, SIGNER_SETTINGS_FILE));
  if (settings) storeSettings(state, { ...settings, publicKey: publicKeyOf(key) });
}

// ---------------------------------------------------------------- the switch, and what phones are told
/** The object in a JSON file, or null when there is none or it cannot be read. */
function readJson(path) {
  try {
    const value = JSON.parse(readFileSync(path, 'utf8'));
    return value && typeof value === 'object' ? value : null;
  } catch { return null; }
}

function storeSettings(state, settings) {
  store(join(state, SIGNER_SETTINGS_FILE), `${JSON.stringify(settings, null, 2)}\n`, 0o640);
}

const OFF_LINE = /^LAN_ENCRYPTION_OFF=true$/m;
const readConfiguration = state => readFileSync(join(state, 'config/compose.env'), 'utf8');

/** The signer is to run without the encryption, and phones are told so first. */
export function withdrawEncryption(state) {
  for (const file of [STATEMENT_FILE, SIGNER_SETTINGS_FILE]) rmSync(join(state, file), { force: true });
}

/** Before the signer starts: writes its settings when it is to encrypt, or withdraws the encryption. `migrated`: 'yes', 'no' or 'unknown', whether
 * the database has migration 323; when it is not known, what was so far goes on. Returns { on, created, reason }. */
export function prepareEncryption(state, migrated) {
  ensureDirectory(state); // the container mounts it, whatever is decided here
  let created = false, reason = null, settings = null;
  try {
    created = createServerKey(state);
    const { instanceId, canonicalOrigin, displayName } = readJson(join(state, 'public/instance.json')) ?? {};
    if (typeof instanceId !== 'string' || !UUID.test(instanceId) || typeof canonicalOrigin !== 'string' || typeof displayName !== 'string') {
      throw new Error('public/instance.json does not give the facility\'s id, name and address as setup writes them.');
    }
    settings = { instanceId, publicKey: publicKeyOf(readServerKey(state)), origin: canonicalOrigin, name: displayName };
  } catch (error) { reason = error.message; }
  const before = Boolean(stat(join(state, SIGNER_SETTINGS_FILE)));
  if (!reason && migrated === 'no') reason = 'the database does not have migration 323 (sealed_sessions), which setup and upgrade apply.';
  if (!reason && migrated !== 'yes' && !before) reason = 'the database did not say whether it has migration 323 (sealed_sessions).';
  const off = OFF_LINE.test(readConfiguration(state));
  if (off || reason) withdrawEncryption(state); else storeSettings(state, settings);
  return { on: !off && !reason, created, reason: off ? null : reason };
}

/** After the signer started: `health` is its own answer. Tells the phones when it encrypts under the key of the settings, and withdraws the encryption when
 * it says that it does not. Any other answer changes nothing. Returns 'new', 'on', 'off' or 'unknown', or null when it was not to encrypt. */
export function publishEncryption(state, health) {
  const settings = readJson(join(state, SIGNER_SETTINGS_FILE));
  if (!settings) return null;
  const said = /^ok(?: encrypted ([0-9a-f]{64}))?\r?$/m.exec(health);
  if (!said) return 'unknown';
  if (said[1] !== settings.publicKey) {
    withdrawEncryption(state);
    return 'off';
  }
  const path = join(state, STATEMENT_FILE);
  const text = statementText(settings);
  const before = stat(path)?.isFile() ? readFileSync(path, 'utf8') : null;
  if (before !== text) store(path, text, 0o644);
  return before === null ? 'new' : 'on';
}

const statementText = ({ instanceId, publicKey }) => `${JSON.stringify({ instanceId, publicKey })}\n`;

/** Directly after a new key, before any signer runs with it: phones that were told a key are told the state's own, which the signer takes when it is made
 * new. Every phone has just been signed out, and one that signs in again over the internet must not take the old key with it: nothing here opens a message
 * for that one any more (WH-824). The statement is not removed until the signer has said the new key: a phone reads an answer without it as the end of the
 * encryption, and would send readable requests. Phones that were told nothing are told nothing. True when it was corrected. */
export function correctStatement(state) {
  const statement = readJson(join(state, STATEMENT_FILE)), key = readServerKey(state);
  if (!statement || !key || statement.publicKey === publicKeyOf(key)) return false;
  store(join(state, STATEMENT_FILE), statementText({ ...statement, publicKey: publicKeyOf(key) }), 0o644);
  return true;
}

/** The operator's choice, kept in compose.env and so in every backup. It takes effect when the signer starts next (lan.sh encryption does that at once). */
export function chooseEncryption(state, on) {
  const text = readConfiguration(state);
  const chosen = on ? text.replace(/^LAN_ENCRYPTION_OFF=.*\n?/m, '') : setEnvLine(text, 'LAN_ENCRYPTION_OFF', 'true');
  if (chosen !== text) store(join(state, 'config/compose.env'), chosen, 0o600);
  if (!on) withdrawEncryption(state);
}

/** What is so now, for `lan.sh status` and doctor: { state: 'on' | 'off' (the operator's choice) | 'fault', text }. */
export function encryptionStatus(state) {
  const fault = text => ({ state: 'fault', text });
  if (OFF_LINE.test(readConfiguration(state))) return { state: 'off', text: 'The encryption of the warehouse network is off: it was turned off on this server. To turn it on: bash scripts/lan.sh encryption on' };
  let key;
  try { key = readServerKey(state); } catch (error) { return fault(`The warehouse network is not encrypted as it should be: ${error.message}`); }
  if (!key) return fault(`The server key of the encrypted warehouse network, ${SERVER_KEY_FILE}, is missing. Put back the copy of a backup (its file lan-server.key), or make a new one with: bash scripts/lan.sh start (a phone then types a sign-in code during an outage only after it has reached this server over the internet once).`);
  const statement = readJson(join(state, STATEMENT_FILE));
  if (!statement) return fault('The warehouse network is not encrypted: what phones send there is signed, and can be read on the Wi-Fi. Run: bash scripts/lan.sh start, which turns the encryption on or says why it cannot.');
  if (statement.publicKey !== publicKeyOf(key)) return fault('Phones are told another server key than the one this server has, so it cannot read a sign-in code they send. Run: bash scripts/lan.sh start');
  return { state: 'on', text: 'The warehouse network is encrypted for every phone whose app supports it. To turn that off: bash scripts/lan.sh encryption off' };
}

// ---------------------------------------------------------------- command line
const USAGE = 'Usage: node scripts/lan-encryption.mjs prepare STATE yes|no|unknown | publish STATE | withdraw STATE | on STATE | off STATE | status STATE | renew STATE | correct STATE | restore STATE FILE';

if (isMain(import.meta.url)) {
  try {
    const [command, state, ...rest] = process.argv.slice(2);
    if (!state || !isAbsolute(state) || rest.length !== (command === 'prepare' || command === 'restore' ? 1 : 0)) throw new Error(USAGE);
    if (command === 'prepare') {
      const { created, reason } = prepareEncryption(state, rest[0]);
      if (created) console.log(`Made a server key for the encrypted warehouse network, ${SERVER_KEY_FILE}: the state had none.`);
      if (reason) console.error(`Warning: the warehouse network is not encrypted: ${reason} Phones go on as before, signed and readable.`);
    } else if (command === 'publish') {
      const now = publishEncryption(state, readFileSync(0, 'utf8'));
      if (now === 'on' && process.env.WAREHOUSE_LAN_NEW_KEY === 'yes') console.log('The LAN signer runs with the new server key.');
      if (now === 'new') console.log('The warehouse network is encrypted now, for every phone whose app supports it; an older app goes on as before (signed, readable). To turn that off: bash scripts/lan.sh encryption off');
      if (now === 'off') console.error('Warning: the warehouse network is not encrypted: the LAN signer could not use the server key (its log says why: bash scripts/compose.sh --profile lan logs lan-signer). Phones go on as before, signed and readable.');
      if (now === 'unknown') console.error('Warning: the LAN signer did not say whether it encrypts, so phones are told what they were told before. Check: node scripts/doctor.mjs --lan');
    } else if (command === 'withdraw') withdrawEncryption(state);
    else if (command === 'on' || command === 'off') chooseEncryption(state, command === 'on');
    else if (command === 'status') console.log(encryptionStatus(state).text);
    else if (command === 'renew') {
      renewServerKey(state);
      console.log('Made a new server key for the encrypted warehouse network.');
    } else if (command === 'correct') {
      if (correctStatement(state)) console.log('Phones are told the new server key from now on.');
    } else if (command === 'restore') {
      if (restoreServerKey(state, rest[0])) console.log('Restored the server key of the encrypted warehouse network from the backup.');
    } else throw new Error(USAGE);
  } catch (error) { console.error(`LAN encryption: ${error.message}`); process.exitCode = 1; }
}
