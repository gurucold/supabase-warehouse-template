// The server's X25519 key pair as the LAN signer uses it (WH-701): a phone without a session seals its code sign-in to the public key, and only
// the holder of the private key can open it and answer. The agreement is the runtime's own WebCrypto and never a library in JavaScript, whose
// time would depend on the key. The pair is made and kept by scripts/lan-encryption.mjs.
import type { Bytes } from './envelope.ts';

export const PUBLIC_KEY_BYTES = 32;
const SECRET_INFO = new TextEncoder().encode('WH-LAN-2 code');
/** What stands before the 32 bytes of an X25519 private key in PKCS #8 (RFC 8410), the only form WebCrypto takes one in. */
const PKCS8_PREFIX = [0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x6e, 0x04, 0x22, 0x04, 0x20];

export type ServerKey = {
  publicKey: Bytes;
  /** The first 16 bytes of the SHA-256 of the public key: how a request names the key it was sealed to. */
  name: Bytes;
  /** The secret of one code sign-in, from the phone's one-time public key. For a public value that is refused (RFC 7748, section 6.1: a result
   * of only zeros; or the server's own key) it is a random one, under which nothing opens: the caller does the same work and gives the same
   * answer as for a message whose tag is wrong. */
  agree: (phoneKey: Bytes) => Promise<Bytes>;
};

const importPublic = (bytes: Bytes) => crypto.subtle.importKey('raw', bytes, 'X25519', false, []);

/** The key pair of a private key of 32 bytes. */
export async function importServerKey(privateBytes: Bytes): Promise<ServerKey> {
  const encoded = new Uint8Array(PKCS8_PREFIX.length + privateBytes.length);
  encoded.set(PKCS8_PREFIX);
  encoded.set(privateBytes, PKCS8_PREFIX.length);
  const privateKey = await crypto.subtle.importKey('pkcs8', encoded, 'X25519', false, ['deriveBits']);
  encoded.fill(0);
  const multiply = async (point: Bytes) =>
    new Uint8Array(await crypto.subtle.deriveBits({ name: 'X25519', public: await importPublic(point) }, privateKey, 256));

  const base = new Uint8Array(PUBLIC_KEY_BYTES);
  base[0] = 9;
  const publicKey = await multiply(base);
  const name = new Uint8Array(await crypto.subtle.digest('SHA-256', publicKey)).slice(0, 16);

  async function agree(phoneKey: Bytes): Promise<Bytes> {
    let shared: Bytes | null = null;
    try { shared = await multiply(phoneKey); } catch { /* the runtime refuses the value itself */ }
    let any = 0, differs = 0; // every byte is looked at, whatever the ones before it are
    for (const byte of shared ?? []) any |= byte;
    for (let i = 0; i < PUBLIC_KEY_BYTES; i += 1) differs |= phoneKey[i] ^ publicKey[i];
    if (!shared || any === 0 || differs === 0) shared = crypto.getRandomValues(new Uint8Array(PUBLIC_KEY_BYTES));
    const salt = new Uint8Array(2 * PUBLIC_KEY_BYTES);
    salt.set(phoneKey);
    salt.set(publicKey, PUBLIC_KEY_BYTES);
    const material = await crypto.subtle.importKey('raw', shared, 'HKDF', false, ['deriveBits']);
    return new Uint8Array(await crypto.subtle.deriveBits({ name: 'HKDF', hash: 'SHA-256', salt, info: SECRET_INFO }, material, 256));
  }
  return { publicKey, name, agree };
}
