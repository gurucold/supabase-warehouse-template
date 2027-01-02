// The sealed envelope of the LAN path, "version 2" (WH-701): one encrypted message per request and per answer. This file holds the
// format only (bytes in, bytes out): no state, no network, no log. Who may send what, the order of the checks and the refusals are in
// signer.ts. The wire contract is docs/API_CONTRACT.md, "Encryption on the LAN path"; the app mirrors it.
//
//   header   = "WHL2" | type (1) | key id (16, the UUID's bytes) | time (8, Unix seconds) | rid (16) [ | sid (16), answers only ]
//   envelope = header | chunk 0 | chunk 1 | ... ; each chunk = AES-256-GCM ciphertext | tag (16)
//   plain    = uint32 length of meta | meta (JSON, UTF-8) | the HTTP body
//
// All numbers are big-endian. Every chunk but the last holds exactly CHUNK_BYTES of plaintext, the last 1 to CHUNK_BYTES. The chunk's
// index and the last-chunk flag are in the nonce and the header is the additional data of every chunk, so chunks that were cut off,
// reordered, joined or moved to another message do not open. A key seals one message only: `rid` is new for every request and `sid` for
// every answer, so the counting nonce never repeats under a key.
//
// The code sign-in (kind CODE) is the same envelope with types of its own, the server key's name in place of the key id and exactly one
// chunk. Between the header and the chunk of its request stands the phone's one-time public key (32 bytes), which belongs to the
// additional data of that chunk. The secret its keys come from is made in server-key.ts.

/** Bytes held in an ordinary ArrayBuffer (what WebCrypto and Response take). */
export type Bytes = Uint8Array<ArrayBuffer>;

export const CHUNK_BYTES = 1_048_576;
export const TAG_BYTES = 16;
/** A whole chunk as sent. */
export const SEALED_CHUNK_BYTES = CHUNK_BYTES + TAG_BYTES;
export const MAX_META_BYTES = 16_384;
export const REQUEST_HEADER_BYTES = 45;
export const ANSWER_HEADER_BYTES = 61;
/** The length of meta in front of it. */
export const META_LENGTH_BYTES = 4;

const MAGIC = [0x57, 0x48, 0x4c, 0x32]; // WHL2
const encoder = new TextEncoder();

/** The two kinds of message: their types, and the names their keys are derived under, so that nothing of one kind opens as the other. */
export type Kind = { request: number; answer: number; requestInfo: string; answerInfo: string };
/** Under the key of a session. */
export const SESSION: Kind = { request: 0x01, answer: 0x02, requestInfo: 'WH-LAN-2 req', answerInfo: 'WH-LAN-2 ans' };
/** The code sign-in of a phone that has no session. */
export const CODE: Kind = { request: 0x11, answer: 0x12, requestInfo: 'WH-LAN-2 code req', answerInfo: 'WH-LAN-2 code ans' };

/** The length of the envelope that holds `plain` bytes of plaintext (the meta with its length, and the HTTP body). */
export function envelopeBytes(headerBytes: number, plain: number): number {
  return headerBytes + plain + TAG_BYTES * Math.ceil(plain / CHUNK_BYTES);
}

/** Whether chunks can add up to `length` bytes: whole ones, and a last one that holds at least one byte. */
export function isChunkedLength(length: number): boolean {
  const last = length % SEALED_CHUNK_BYTES;
  return length > 0 && (last === 0 || last > TAG_BYTES);
}

/** The length of the HTTP body in chunks of `length` bytes together (isChunkedLength) whose meta is `meta` bytes long. */
export function bodyBytesIn(length: number, meta: number): number {
  return length - TAG_BYTES * Math.ceil(length / SEALED_CHUNK_BYTES) - META_LENGTH_BYTES - meta;
}

export type RequestHeader = { bytes: Bytes; keyId: Bytes; time: number; rid: Bytes };

/** The header of a sealed request of this kind, or null for anything else: another version, an answer, the other kind. */
export function readRequestHeader(bytes: Bytes, kind = SESSION): RequestHeader | null {
  if (bytes.length !== REQUEST_HEADER_BYTES || MAGIC.some((byte, i) => bytes[i] !== byte) || bytes[4] !== kind.request) return null;
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.length);
  // A time past 2^53 loses its last digits here; it is centuries outside the accepted window either way.
  return { bytes, keyId: bytes.slice(5, 21), time: view.getUint32(21) * 2 ** 32 + view.getUint32(25), rid: bytes.slice(29, 45) };
}

export function writeAnswerHeader(keyId: Bytes, time: number, rid: Bytes, sid: Bytes, kind = SESSION): Bytes {
  const bytes = new Uint8Array(ANSWER_HEADER_BYTES);
  bytes.set(MAGIC);
  bytes[4] = kind.answer;
  bytes.set(keyId, 5);
  const view = new DataView(bytes.buffer);
  view.setUint32(21, Math.floor(time / 2 ** 32));
  view.setUint32(25, time % 2 ** 32);
  bytes.set(rid, 29);
  bytes.set(sid, 45);
  return bytes;
}

/** HKDF-SHA256 (RFC 5869) of the secret both sides hold (the session's key, or the code sign-in's secret) to one AES-256-GCM key, for one
 * message in one direction. */
async function messageKey(secret: Bytes, salt: Bytes, info: string, usage: 'encrypt' | 'decrypt'): Promise<CryptoKey> {
  const base = await crypto.subtle.importKey('raw', secret, 'HKDF', false, ['deriveKey']);
  return crypto.subtle.deriveKey({ name: 'HKDF', hash: 'SHA-256', salt, info: encoder.encode(info) }, base,
    { name: 'AES-GCM', length: 256 }, false, [usage]);
}

export const requestKey = (secret: Bytes, rid: Bytes, kind = SESSION): Promise<CryptoKey> => messageKey(secret, rid, kind.requestInfo, 'decrypt');

export function answerKey(secret: Bytes, rid: Bytes, sid: Bytes, kind = SESSION): Promise<CryptoKey> {
  const salt = new Uint8Array(rid.length + sid.length);
  salt.set(rid);
  salt.set(sid, rid.length);
  return messageKey(secret, salt, kind.answerInfo, 'encrypt');
}

/** nonce of chunk `index` = 7 zero bytes | uint32(index) | 0x01 for the last chunk, else 0x00; additional data = the header. */
function chunkCipher(header: Bytes, index: number, last: boolean) {
  const iv = new Uint8Array(12);
  new DataView(iv.buffer).setUint32(7, index);
  iv[11] = last ? 1 : 0;
  return { name: 'AES-GCM', iv, additionalData: header, tagLength: TAG_BYTES * 8 };
}

/** The plaintext of a chunk, or null when its tag does not match. */
export async function openChunk(key: CryptoKey, header: Bytes, index: number, last: boolean, sealed: Bytes): Promise<Bytes | null> {
  try {
    return new Uint8Array(await crypto.subtle.decrypt(chunkCipher(header, index, last), key, sealed));
  } catch {
    return null;
  }
}

export async function sealChunk(key: CryptoKey, header: Bytes, index: number, last: boolean, plain: Bytes): Promise<Bytes> {
  return new Uint8Array(await crypto.subtle.encrypt(chunkCipher(header, index, last), key, plain));
}

/** The meta and the first bytes of the body in chunk 0's plaintext, or null when the meta is too long or not wholly in it. */
export function splitMeta(plain: Bytes): { meta: Bytes; body: Bytes } | null {
  if (plain.length < META_LENGTH_BYTES) return null;
  const length = new DataView(plain.buffer, plain.byteOffset, plain.length).getUint32(0);
  const end = META_LENGTH_BYTES + length;
  if (length > MAX_META_BYTES || end > plain.length) return null;
  return { meta: plain.slice(META_LENGTH_BYTES, end), body: plain.subarray(end) };
}

const hasExactly = (value: unknown, names: string[]): value is Record<string, unknown> => {
  if (value === null || typeof value !== 'object' || Array.isArray(value)) return false;
  const keys = Object.keys(value);
  return keys.length === names.length && names.every(name => keys.includes(name));
};

/** A request's meta: `{"m": method, "t": target, "h": {...}}` with exactly these keys, and in `h` exactly `headerNames`, each a string
 * (empty: the header is not sent). Null for anything else; the values themselves are checked by the caller. */
export function readRequestMeta(bytes: Bytes, headerNames: string[]): { method: string; target: string; headers: Record<string, string> } | null {
  let value: unknown;
  try { value = JSON.parse(new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(bytes)); } catch { return null; }
  if (!hasExactly(value, ['m', 't', 'h']) || typeof value.m !== 'string' || typeof value.t !== 'string') return null;
  if (!hasExactly(value.h, headerNames) || Object.values(value.h).some(entry => typeof entry !== 'string')) return null;
  return { method: value.m, target: value.t, headers: value.h as Record<string, string> };
}

/** The start of an answer's plaintext: the length of the meta and the meta, `{"s": status, "h": {...}}` with every name of `headerNames`
 * in `h` (empty: the header is absent). Null when the meta would be longer than a receiver takes. */
export function writeAnswerMeta(status: number, headerNames: string[], header: (name: string) => string): Bytes | null {
  const meta = encoder.encode(JSON.stringify({ s: status, h: Object.fromEntries(headerNames.map(name => [name, header(name)])) }));
  if (meta.length > MAX_META_BYTES) return null;
  const bytes = new Uint8Array(META_LENGTH_BYTES + meta.length);
  new DataView(bytes.buffer).setUint32(0, meta.length);
  bytes.set(meta, META_LENGTH_BYTES);
  return bytes;
}
