// The server's own key pair for the encrypted warehouse network (WH-701; docs/CONTAINER_SECURITY.md, "LAN fallback (gateway-lan)"). A phone that
// has no session signs in during an outage with a message only the holder of the private key can open, and knows the server by the public key.
//
//   <state>/config/lan-encryption/private.key   the X25519 private key, 64 hexadecimal digits on one line. Setup and every upgrade make it once
//       where it is missing and never replace it: phones keep the public key, and one that has another refuses to type a code to this server
//       until it has reached it over the internet. Only rotate-keys.sh makes a new one. It is in every backup (lan-server.key).
//
// Mode 0640, in a directory that is 0750, inside the state (0700): on the host nobody but the operator reaches it. The one container that mounts the
// directory runs as a root without rights over other owners' files (docker-compose.yml, lan-signer) and reads the file as a member of the
// operator's group. The key is never printed, never on a command line, never in an environment and never in the database.
//
//   node scripts/lan-encryption.mjs renew STATE          (rotate-keys.sh) a new key in place of the old one
//   node scripts/lan-encryption.mjs restore STATE FILE   (restore.sh, restore-host.sh) the key of a backup, where the state has none
import { chmodSync, linkSync, lstatSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { createPrivateKey, createPublicKey, generateKeyPairSync, randomBytes } from 'node:crypto';
import { isAbsolute, join } from 'node:path';
import { isMain } from './is-main.mjs';

export const LAN_ENCRYPTION_DIR = 'config/lan-encryption';
export const SERVER_KEY_FILE = `${LAN_ENCRYPTION_DIR}/private.key`;
const HEX_KEY = /^[0-9a-f]{64}$/;
// An X25519 private key as PKCS #8 (RFC 8410): these bytes, then the 32 of the key.
const PKCS8_START = Buffer.from('302e020100300506032b656e04220420', 'hex');

const newPrivateKey = () => Buffer.from(generateKeyPairSync('x25519').privateKey.export({ format: 'jwk' }).d, 'base64url').toString('hex');

/** The public key (64 hexadecimal digits) of a private key as the file holds it. */
export function publicKeyOf(privateKey) {
  const key = createPrivateKey({ key: Buffer.concat([PKCS8_START, Buffer.from(privateKey, 'hex')]), format: 'der', type: 'pkcs8' });
  return Buffer.from(createPublicKey(key).export({ format: 'jwk' }).x, 'base64url').toString('hex');
}

/** The private key of the state, or null when it has none. Throws when what is there is not a key only this user can write. */
export function readServerKey(state) {
  const path = join(state, SERVER_KEY_FILE);
  const st = lstatSync(path, { throwIfNoEntry: false });
  if (!st) return null;
  if (!st.isFile() || st.uid !== process.getuid() || (st.mode & 0o027)) throw new Error(`${SERVER_KEY_FILE} must be a regular file of this user with mode 0640.`);
  const key = readFileSync(path, 'utf8').trim();
  if (!HEX_KEY.test(key)) throw new Error(`${SERVER_KEY_FILE} does not hold a key (64 hexadecimal digits on one line). Put back the copy of a backup (its file lan-server.key), or remove the file: a new key is then made at the next setup or upgrade.`);
  return key;
}

// Written whole or not at all, and on the disk before it has its name.
function storeServerKey(state, key, { replace = false } = {}) {
  const directory = join(state, LAN_ENCRYPTION_DIR);
  if (!lstatSync(directory, { throwIfNoEntry: false })) mkdirSync(directory);
  const st = lstatSync(directory);
  if (!st.isDirectory() || st.uid !== process.getuid()) throw new Error(`${LAN_ENCRYPTION_DIR} must be a directory of this user.`);
  chmodSync(directory, 0o750);
  const path = join(state, SERVER_KEY_FILE);
  const stage = join(directory, `.private.key.${randomBytes(8).toString('hex')}`);
  try {
    writeFileSync(stage, `${key}\n`, { mode: 0o600, flag: 'wx', flush: true });
    chmodSync(stage, 0o640);
    // link fails instead of replacing a key that appeared in the meantime.
    if (replace) renameSync(stage, path); else linkSync(stage, path);
  } finally { rmSync(stage, { force: true }); }
}

/** Makes the key where the state has none; true when it did. */
export function createServerKey(state) {
  if (readServerKey(state)) {
    chmodSync(join(state, SERVER_KEY_FILE), 0o640);
    return false;
  }
  storeServerKey(state, newPrivateKey());
  return true;
}

/** Puts the key of a backup into a state that has none; true when it did. The key of the state stays: it is the one the phones know. */
export function restoreServerKey(state, file) {
  if (readServerKey(state)) return false;
  if (!lstatSync(file).isFile()) throw new Error('The backup entry lan-server.key is not a regular file.');
  const key = readFileSync(file, 'utf8').trim();
  if (!HEX_KEY.test(key)) throw new Error('The backup entry lan-server.key does not hold a key.');
  storeServerKey(state, key);
  return true;
}

export function renewServerKey(state) {
  storeServerKey(state, newPrivateKey(), { replace: true });
}

if (isMain(import.meta.url)) {
  try {
    const [command, state, ...rest] = process.argv.slice(2);
    if (!state || !isAbsolute(state)) throw new Error('Usage: node scripts/lan-encryption.mjs renew STATE | restore STATE FILE');
    if (command === 'renew' && !rest.length) {
      renewServerKey(state);
      console.log('Made a new server key for the encrypted warehouse network.');
    } else if (command === 'restore' && rest.length === 1) {
      if (restoreServerKey(state, rest[0])) console.log('Restored the server key of the encrypted warehouse network from the backup.');
    } else throw new Error('Usage: node scripts/lan-encryption.mjs renew STATE | restore STATE FILE');
  } catch (error) { console.error(`LAN encryption: ${error.message}`); process.exitCode = 1; }
}
