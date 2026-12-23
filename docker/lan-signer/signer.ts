// The LAN signer (WH-133): the step of the LAN fallback that checks every request a phone sends over the plain-http warehouse network
// and signs every answer it gets back. The wire contract is docs/API_CONTRACT.md, "Signing on the LAN path"; the app mirrors it.
//
// Where it sits (docs/CONTAINER_SECURITY.md, "LAN fallback (gateway-lan)"):
//   phone -> gateway-lan :8080 (Host pin, allow list, body limit; nothing else) -> this service (lan-signer :9000)
//         -> gateway-lan's inner server (gateway-lan-back :8081, reachable on the lan-hop network only: the routes, the key check, the
//            limits of docker/nginx/api-locations.conf) -> PostgREST, Storage, the functions.
// A request is refused here, before the inner server and so before the database, the functions or Storage, when its signature is
// missing or wrong, its key is unknown or ended, its time is more than 5 minutes from this server's clock, its request id was used in
// the last 10 minutes, or its time is not after the last one accepted before this service started (the replay mark, WH-700). The
// refusal is HTTP 403; gateway-lan adds `X-Warehouse-Path: lan` to every answer.
//
// What is never written anywhere: the key, a signature, a token, a body, a query string. A log line names the refusal code, the method
// and the client address only.
//
// Encrypted messages ("version 2", WH-701; envelope.ts, server-key.ts, docs/API_CONTRACT.md, "Encryption on the LAN path") are here as well, for a
// service that is made with `sealed` (SignerDeps): index.ts gives it while the encryption is on. Without it their addresses are answered as any
// address the service does not know. Both versions use the same keys, the same memory of request ids, the same replay mark and the same clock.
//
// Plain TypeScript with no Deno API, so the module also loads in Node (type stripping); index.ts is the Deno entry of the edge runtime.
import { createHash } from 'node:crypto';
import {
  ANSWER_HEADER_BYTES, CHUNK_BYTES, CODE, MAX_META_BYTES, META_LENGTH_BYTES, REQUEST_HEADER_BYTES, SEALED_CHUNK_BYTES, SESSION, TAG_BYTES,
  answerKey, bodyBytesIn, envelopeBytes, isChunkedLength, openChunk, readRequestHeader, readRequestMeta, requestKey, sealChunk, splitMeta,
  writeAnswerHeader, writeAnswerMeta,
} from './envelope.ts';
import type { Bytes, Kind } from './envelope.ts';
import { PUBLIC_KEY_BYTES } from './server-key.ts';
import type { ServerKey } from './server-key.ts';

// ---------------------------------------------------------------- the contract
export const REQUEST_LABEL = 'WH-LAN-REQ-1';
export const ANSWER_LABEL = 'WH-LAN-ANS-1';
export const PROOF_LABEL = 'WH-LAN-PROOF-1';
/** Version 2 (WH-701): the address of every sealed request, the address of its key proof, and the label of that proof. */
export const SEALED_TARGET = '/lan/2';
export const SEALED_PROOF_TARGET = '/lan/2/proof';
export const SEALED_PROOF_LABEL = 'WH-LAN-PROOF-2';
/** The address of the sealed code sign-in, and the one request that may be inside. */
export const CODE_TARGET = '/lan/2/code';
export const CODE_INNER_TARGET = '/functions/v1/operator-otp/break-glass';
/** Signed request headers, in this order, lower-case; an absent one is signed as an empty value. Only these reach the inner server. */
export const SIGNED_REQUEST_HEADERS = ['accept', 'accept-profile', 'apikey', 'authorization', 'cache-control', 'content-profile',
  'content-type', 'prefer', 'range', 'x-upsert'];
/** Signed answer headers, in this order; only these (and the X-Lan-* headers) are passed on to the phone. */
export const SIGNED_ANSWER_HEADERS = ['content-disposition', 'content-range', 'content-type', 'location', 'preference-applied',
  'retry-after', 'www-authenticate', 'x-request-id'];

/** The request time may differ from this server's clock by at most this much. */
export const TIME_WINDOW_MS = 5 * 60 * 1000;
/** A request id is remembered this long: twice the window, and a second more, so a replay is caught by its id or by its time. */
export const REMEMBER_MS = 2 * TIME_WINDOW_MS + 1000;
/** At most this many ids are remembered; when full, new requests are refused (503) rather than an id forgotten early. */
export const MAX_REMEMBERED = 200_000;
/** The largest request body (the 50 MB photo limit of the Storage route; gateway-lan refuses more first). */
export const MAX_REQUEST_BYTES = 50 * 1024 * 1024;
/** The largest answer body (a 50 MB file plus room). A larger answer is refused, signed, with 502. */
export const MAX_ANSWER_BYTES = 52 * 1024 * 1024;
// The memory (WH-701, condition 7). The container has 512 MB, and nobody who sends to this service may make it need more. There are two rooms,
// so that bodies whose sender is not proved yet never take from the rest: one for the bodies that arrive, and one for what is passed on,
// bodies to the inner server (counted twice, because fetch copies a body twice) and answers until the phone has taken them. What is over
// is refused with 503 lan_busy, a request with a live key only after a short wait. The runtime itself, its garbage and the sockets take up
// to 150 MB more.
export const ARRIVING_BYTES = 120 * 1024 * 1024;
export const PASSING_BYTES = 160 * 1024 * 1024;
/** How long a request waits for room: before its body is read, before it is passed on, and for its answer (the app looks for another way
 * when a read has no answer after 4 s). At most so many wait in one room, and so many of one session. */
export const UPLOAD_WAIT_MS = 10_000;
export const ANSWER_WAIT_MS = 3000;
export const MAX_WAITING = 32;
export const MAX_WAITING_OF_SESSION = 6;
/** How long an upload may take in all (the app gives up after the same time), and how long it may take before it has to keep up with that:
 * one that would not be done in time loses its room, so a length that is only claimed holds none for long. */
export const UPLOAD_LIMIT_MS = 120_000;
export const UPLOAD_GRACE_MS = 20_000;
/** How much is read, and not kept, of a refused sealed request whose sender is not known; and how many refused bodies are read at once:
 * every one costs memory while it comes, so in a crowd the rest is cut off. */
export const DISCARD_UNKNOWN_BYTES = 4 * 1024 * 1024;
export const MAX_DISCARDING = 8;
/** An answer up to this length is given to the runtime at once: gateway-lan's one buffer takes it whole. A longer one is sent as it is taken. */
const AT_ONCE_BYTES = 64 * 1024;
/** The longest sealed request: the largest meta and the largest body. */
const MAX_SEALED_REQUEST_BYTES = envelopeBytes(REQUEST_HEADER_BYTES, META_LENGTH_BYTES + MAX_META_BYTES + MAX_REQUEST_BYTES);
/** The code sign-in: the most plaintext (meta and body) in its request and in its answer, and how many of its ids are remembered. They have a
 * memory of their own: anybody who knows the server's public key can write a good one, and must not use up the room of the sessions'. */
const MAX_CODE_REQUEST_PLAIN = 4096;
const MAX_CODE_ANSWER_PLAIN = 65_536;
export const MAX_CODES_REMEMBERED = 20_000;
/** How long the inner server may take to answer (a PDF takes up to 60 s in the functions). */
export const UPSTREAM_TIMEOUT_MS = 180_000;
/** How long a streamed answer (the app package, a sealed answer of more than one chunk) may take in all. */
export const STREAM_TIMEOUT_MS = 15 * 60 * 1000;
/** How long a key lookup may take. */
export const LOOKUP_TIMEOUT_MS = 5000;

export const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const HEX32 = /^[0-9a-f]{32}$/;
const HEX64 = /^[0-9a-f]{64}$/;
const SECONDS = /^[1-9][0-9]{0,11}$/;
const VISIBLE = /^[\x20-\x7e]*$/;
const TARGET = /^\/[\x21-\x7e]*$/;
const MAX_TARGET_LENGTH = 8192;
const METHOD = /^[A-Z]{1,10}$/;
const NIL_UUID = '00000000-0000-0000-0000-000000000000';

// Requests that need no signature: they carry no credential and get nothing a stranger on the internet could not get from the public
// address. Matched on the method and the raw request target exactly (no query, no other spelling). `forward` lists the only headers
// passed on; `body` is the largest body accepted. The answers are not signed (there is no key to sign with), except the proof of
// get-public-config when the phone sends a challenge.
// `stream`: the answer is passed on as it comes, not held (the app package is larger than MAX_ANSWER_BYTES); `answer` names more answer
// headers passed on (never signed).
type Exempt = { forward: string[]; body: number; proof: boolean; stream?: boolean; answer?: string[] };
const EXEMPT = new Map<string, Exempt>([
  // The phone's liveness probe, and the check of doctor and watch that the listener reaches the functions.
  ['GET /functions/v1/hello', { forward: ['accept'], body: 0, proof: false }],
  // The public configuration. With X-Lan-Key-Id and X-Lan-Challenge it is the phone's identity check: the answer carries a proof
  // keyed with that session's key. Without them it is what doctor and watch read (the public address answers it to anyone).
  ['GET /functions/v1/get-public-config', { forward: ['accept'], body: 0, proof: true }],
  // The key check of doctor and watch (scripts/lan-common.mjs, probeLanKeys): the anon key, no token, PostgREST's root.
  ['GET /rest/v1/', { forward: ['accept', 'apikey'], body: 0, proof: false }],
  // Break-glass sign-in during an outage: the phone has no session and so no key yet. Its answer (and so that session's key) crosses
  // the Wi-Fi in plain text; that session lasts 24 hours at most (migration 132). docs/CONTAINER_SECURITY.md says so.
  ['POST /functions/v1/operator-otp/break-glass', { forward: ['accept', 'content-type', 'user-agent'], body: 4096, proof: false }],
  // Pairing a phone with a local-only facility (WH-146): the phone has no session and so no key yet. Its answer is protected by the
  // function's own proof and encryption (docs/API_CONTRACT.md, "Pairing"), and the function limits tries per address (the inner server
  // passes the phone's address on).
  ['POST /functions/v1/pairing-redeem', { forward: ['accept', 'content-type'], body: 1024, proof: false }],
  // The app download page of a local-only facility (WH-146): public by nature, no credential forwarded. The package is checked by the
  // app against X-Apk-Sha256. A download that broke off goes on where it stopped (range, if-range).
  ['GET /app', { forward: ['accept'], body: 0, proof: false, stream: true, answer: ['cache-control'] }],
  ['GET /app/warehouse.apk', { forward: ['range', 'if-range'], body: 0, proof: false, stream: true,
    answer: ['accept-ranges', 'cache-control', 'content-length', 'etag', 'x-apk-sha256'] }],
]);

/** The facility as the sealed code sign-in names it beside the session. */
export type Facility = { origin: string; name: string; instance_id: string };

export type SignerDeps = {
  env: (name: string) => string | undefined;
  fetch: (input: string, init: RequestInit) => Promise<Response>;
  /** Milliseconds since the epoch: read once, when the service starts. */
  now: () => number;
  /** Milliseconds from any fixed point that only moves forward, at the rate of real time (performance.now): the clock of the service is
   * the wall time at its start plus the time this has moved since, so a wall clock set back or forward after the start changes nothing
   * here (WH-700, spec step 2c). Without it the service reads `now` each time, as before. */
  monotonic?: () => number;
  /** Where the replay mark is kept across restarts (WH-700, spec step 2c): `read` gives the text written last, or null when there is
   * none yet; `write` replaces it durably before it returns, and throws when it cannot. Without it, a restart starts with no mark. */
  store?: { read: () => string | null; write: (text: string) => void };
  /** The switch of version 2 (WH-701): given, the service takes sealed requests and gives their key proof; left out, its addresses are
   * answered as any address the service does not know, and nothing of version 2 runs. `instanceId` is the facility's, exactly as
   * get-public-config gives it: the proof covers it. `code` is the sealed code sign-in: the server's key, and what its answer says of the
   * facility, read at each sign-in (it may throw). */
  sealed?: { instanceId: string; code?: { key: ServerKey; facility: () => Facility } };
  log: (line: string) => void;
};

/** The replay mark as stored: whole seconds since the epoch, as the X-Lan-Time of a request. */
const MARK = /^(0|[1-9][0-9]{0,11})\n?$/;

// ---------------------------------------------------------------- helpers
const encoder = new TextEncoder();

export function toHex(bytes: ArrayBuffer | Uint8Array): string {
  const view = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  let out = '';
  for (const byte of view) out += byte.toString(16).padStart(2, '0');
  return out;
}

export function fromHex(hex: string): Bytes {
  const out = new Uint8Array(hex.length / 2);
  for (let i = 0; i < out.length; i += 1) out[i] = parseInt(hex.slice(i * 2, i * 2 + 2), 16);
  return out;
}

export async function sha256Hex(bytes: Bytes): Promise<string> {
  return toHex(await crypto.subtle.digest('SHA-256', bytes));
}

function importKey(hex: string, usage: 'sign' | 'verify'): Promise<CryptoKey> {
  return crypto.subtle.importKey('raw', fromHex(hex), { name: 'HMAC', hash: 'SHA-256' }, false, [usage]);
}

/** A header value as it is signed: leading and trailing spaces and tabs removed; absent is empty. */
function signedValue(value: string | null): string {
  return (value ?? '').replace(/^[ \t]+|[ \t]+$/g, '');
}

export type RequestParts = { method: string; target: string; keyId: string; time: string; requestId: string; bodyHash: string;
  header: (name: string) => string | null };

/** The string a request signature covers (UTF-8, lines joined with \n, no newline at the end). */
export function canonicalRequest(parts: RequestParts): string {
  return [REQUEST_LABEL, parts.method, parts.target, parts.keyId, parts.time, parts.requestId, parts.bodyHash,
    ...SIGNED_REQUEST_HEADERS.map(name => `${name}:${signedValue(parts.header(name))}`)].join('\n');
}

export type AnswerParts = { keyId: string; requestId: string; serverTime: string; status: number; bodyHash: string;
  header: (name: string) => string | null };

/** The string an answer signature covers. */
export function canonicalAnswer(parts: AnswerParts): string {
  return [ANSWER_LABEL, parts.keyId, parts.requestId, parts.serverTime, String(parts.status), parts.bodyHash,
    ...SIGNED_ANSWER_HEADERS.map(name => `${name}:${signedValue(parts.header(name))}`)].join('\n');
}

/** The string the identity proof covers. */
export function canonicalProof(parts: { keyId: string; challenge: string; serverTime: string; status: number; bodyHash: string }): string {
  return [PROOF_LABEL, parts.keyId, parts.challenge, parts.serverTime, String(parts.status), parts.bodyHash].join('\n');
}

/** The string the key proof of version 2 covers. */
export function canonicalSealedProof(parts: { keyId: string; challenge: string; serverTime: string; instanceId: string }): string {
  return [SEALED_PROOF_LABEL, parts.keyId, parts.challenge, parts.serverTime, parts.instanceId].join('\n');
}

type LimitReason = 'too_large' | 'busy' | 'broken';
class BodyLimit extends Error {
  reason: LimitReason;
  constructor(reason: LimitReason) { super(reason); this.reason = reason; }
}

/** The bytes one message holds in a room, and the buffer they are for, which goes with them. */
type Hold = { room: Room; bytes: number; buffer?: Bytes };
type Waiter = { hold: Hold; bytes: number; session: string; done: (given: boolean) => void };

/** One of the two rooms. A message that does not fit waits when it has a live key (`session`), for a short time only; what is let go of
 * goes to the first that came of those it is enough for. */
class Room {
  size: number;
  used = 0;
  waiting: Waiter[] = [];

  constructor(size: number) { this.size = size; }
  hold(): Hold { return { room: this, bytes: 0 }; }
  take(hold: Hold, bytes: number): boolean {
    if (this.used + bytes > this.size) return false;
    this.used += bytes;
    hold.bytes += bytes;
    return true;
  }
  async wait(hold: Hold, bytes: number, session: string | null, ms: number): Promise<boolean> {
    if (this.take(hold, bytes)) return true;
    if (session === null || this.waiting.length >= MAX_WAITING
      || this.waiting.filter(other => other.session === session).length >= MAX_WAITING_OF_SESSION) return false;
    return new Promise(resolve => {
      const waiter: Waiter = { hold, bytes, session, done: given => {
        clearTimeout(limit);
        this.waiting.splice(this.waiting.indexOf(waiter), 1);
        resolve(given);
      } };
      const limit = setTimeout(() => waiter.done(false), ms);
      this.waiting.push(waiter);
    });
  }
}
/** Gives back the memory of bytes that nobody needs any more: until the runtime collects them by itself, several bodies would lie about. */
const free = (bytes: Bytes): void => { bytes.buffer.transfer(0); };

function release(hold: Hold, bytes = hold.bytes): void {
  const room = hold.room;
  room.used -= bytes;
  hold.bytes -= bytes;
  if (hold.bytes === 0 && hold.buffer) {
    free(hold.buffer);
    hold.buffer = undefined;
  }
  for (const waiter of [...room.waiting]) if (room.take(waiter.hold, waiter.bytes)) waiter.done(true);
}

/** Status, code and message of a refusal. */
type Refusal = [number, string, string];
/** The key (hex) of a live session, and whether the session has sent sealed messages before (never asked while version 2 is off). */
type LiveKey = { hex: string; sealed: boolean };

/** Bytes that came in pieces, taken out in parts of any length; a piece is let go of as soon as it was taken. */
class Pieces {
  length = 0;
  list: Uint8Array[] = [];
  // The runtime hands out 16 KB pieces that each lie in a buffer of 64 KB. Kept as they are, a body would take four times the memory that
  // is counted for it, so such a piece is copied to its own size.
  push(piece: Uint8Array): void {
    this.list.push(piece.byteLength < piece.buffer.byteLength ? piece.slice() : piece);
    this.length += piece.length;
  }
  pushFront(piece: Uint8Array): void { this.list.unshift(piece); this.length += piece.length; }
  /** The next piece as it came; there must be one. */
  next(): Uint8Array {
    const piece = this.list.shift()!;
    this.length -= piece.length;
    return piece;
  }
  clear(): void { this.list = []; this.length = 0; }
  /** The next `count` bytes; there must be as many. */
  take(count: number): Bytes {
    const out = new Uint8Array(count);
    let filled = 0;
    while (filled < count) {
      const part = this.list[0].subarray(0, count - filled);
      out.set(part, filled);
      filled += part.length;
      if (part.length === this.list[0].length) this.list.shift();
      else this.list[0] = this.list[0].subarray(part.length);
    }
    this.length -= count;
    return out;
  }
}

/** Whether the inner server gets exactly this target: one the URL parser would rewrite is not in canonical form. */
function isCanonicalTarget(target: string): boolean {
  const parsed = new URL(target, 'http://lan.invalid');
  return parsed.pathname + parsed.search === target;
}

/** The session id a bearer token names, or null when there is none or it cannot be read (the inner server checks the token itself). */
function tokenSession(authorization: string): string | null {
  const match = /^Bearer\s+([A-Za-z0-9_-]+)\.([A-Za-z0-9_-]+)\.([A-Za-z0-9_-]+)$/i.exec(authorization);
  if (!match) return null;
  try {
    const text = atob(match[2].replace(/-/g, '+').replace(/_/g, '/').padEnd(Math.ceil(match[2].length / 4) * 4, '='));
    const payload = JSON.parse(text);
    return payload && typeof payload === 'object' && typeof payload.session_id === 'string' ? payload.session_id : null;
  } catch {
    return null;
  }
}

/** Whether the request carries a token of another session: it must not ride on this session's key. */
function isForeignToken(authorization: string | null, keyId: string): boolean {
  const session = authorization ? tokenSession(signedValue(authorization)) : null;
  return session !== null && session !== keyId;
}

/** The length of the body as the request or the answer gives it, or null. */
function declaredLength(headers: Headers): number | null {
  const value = headers.get('content-length');
  return value !== null && /^[0-9]+$/.test(value) ? Number(value) : null;
}

/** A request body as it arrives, for UPLOAD_LIMIT_MS at most. Whoever makes one closes it. */
class Upload {
  static discarding = 0;
  declared: number | null;
  received = 0;
  ended: boolean;
  late = false;
  reader: ReadableStreamDefaultReader<Uint8Array> | undefined;
  timer: ReturnType<typeof setInterval> | undefined;

  constructor(req: Request) {
    this.declared = declaredLength(req.headers);
    this.reader = req.body?.getReader();
    this.ended = !this.reader;
    if (this.ended) return;
    const start = performance.now();
    this.timer = setInterval(() => {
      const due = (performance.now() - start - UPLOAD_GRACE_MS) / (UPLOAD_LIMIT_MS - UPLOAD_GRACE_MS);
      if (due < 1 && this.received >= due * (this.declared ?? 0)) return;
      this.late = true;
      this.close();
    }, 1000);
  }
  /** The next piece, or null at the end. */
  async next(): Promise<Uint8Array | null> {
    if (this.late) throw new BodyLimit('busy');
    if (this.ended) return null;
    let part;
    try { part = await this.reader!.read(); } catch { this.close(); throw new BodyLimit('broken'); }
    if (this.late) throw new BodyLimit('busy');
    if (part.done) { this.close(); return null; }
    this.received += part.value.length;
    return part.value;
  }
  /** Reads what is left of a request that is refused, `max` bytes at most, and keeps nothing of it: gateway-lan passes a body on as it comes
   * and would answer 502 instead of the refusal if the connection were closed while it still sends. */
  async discard(max: number): Promise<void> {
    if (Upload.discarding < MAX_DISCARDING) {
      Upload.discarding += 1;
      const end = this.received + max;
      try { while (this.received < end && await this.next()); } catch { /* the phone has left, or is too slow */ }
      Upload.discarding -= 1;
    }
    this.close();
  }
  close(): void {
    clearInterval(this.timer);
    if (!this.ended) this.reader!.cancel().catch(() => {});
    this.ended = true;
  }
}

const uuidOf = (bytes: Bytes): string => toHex(bytes).replace(/^(.{8})(.{4})(.{4})(.{4})(.{12})$/, '$1-$2-$3-$4-$5');

// ---------------------------------------------------------------- the service
export function createSigner(deps: SignerDeps): (req: Request) => Promise<Response> {
  const restUrl = deps.env('LAN_SIGNER_REST_URL');
  const serviceKey = deps.env('SUPABASE_SERVICE_ROLE_KEY');
  const upstream = deps.env('LAN_SIGNER_UPSTREAM');
  if (!restUrl || !serviceKey || !upstream) throw new Error('lan-signer: LAN_SIGNER_REST_URL, SUPABASE_SERVICE_ROLE_KEY and LAN_SIGNER_UPSTREAM are required');
  const sealed = deps.sealed;
  // The proof covers the id as text, so only the form that setup writes and get-public-config gives (lower case) is taken.
  if (sealed && !UUID.test(sealed.instanceId)) throw new Error('lan-signer: the instance id for the sealed messages is not a UUID');
  // The replay mark (WH-700, spec step 2c): the latest request time this service, or an earlier run of it, accepted, kept in the store.
  // A request is accepted only once its time is in the store, so after a restart, whatever the wall clock says then, every request
  // accepted before it is refused (its time is at most the mark, below the start). The mark only grows. A stored mark that cannot be
  // read stops the start: the service never runs without the guard it was given.
  const store = deps.store;
  let mark = 0;
  if (store) {
    const text = store.read();
    if (text !== null) {
      if (!MARK.test(text)) throw new Error('lan-signer: the stored replay mark is not a number of seconds; see docs/CONTAINER_SECURITY.md, "LAN fallback"');
      mark = Number(text.trim());
    }
  }
  const keep = (seconds: number) => {
    store!.write(`${seconds}\n`);
    mark = seconds;
  };
  // The service's clock (WH-700, spec step 2c): the start time plus the monotonic time elapsed since. The start time is the wall clock,
  // or a second after the stored mark when the wall clock is behind it (it was set back): the clock goes on from where the last run
  // left it and never back, so a request captured before the restart stays outside the window and before the start. With the wall
  // clock set back after the start, the monotonic time keeps the window, the start check and the memory of ids working as WH-133 has
  // them; nothing is weakened: a request stamped before the start is still refused, and an id is still remembered for REMEMBER_MS of
  // real time. The phone's time follows this clock (every proof and signed answer carries it), so no phone is locked out. A wall clock
  // corrected forward is followed at the next start; one corrected back is followed when it passes the mark.
  const startWall = Math.max(deps.now(), mark ? (mark + 1) * 1000 : 0);
  const monotonic = deps.monotonic;
  const startMonotonic = monotonic ? monotonic() : 0;
  const clock = monotonic ? () => startWall + Math.max(0, monotonic() - startMonotonic) : () => deps.now();
  // Ids remembered before a restart are gone, so a request stamped before this service started is refused: a request captured earlier
  // cannot be sent again after a restart.
  const startedSeconds = Math.floor(startWall / 1000);
  const remembered = new Map<string, number>();
  const codesRemembered = new Map<string, number>();
  const lookups = new Map<string, Promise<LiveKey | null>>();
  // The sessions whose sealed message this service accepted (one short text each). It holds from the moment of the first one: a lookup that
  // was on its way then still says "not sealed", and the mark in the database may not be writable.
  const sealedHere = new Set<string>();
  const arrivingRoom = new Room(ARRIVING_BYTES);
  const passingRoom = new Room(PASSING_BYTES);

  /** A request body in one buffer, and its hash. The room for the whole of it is reserved first: uploads that took it as they come would
   * all stop halfway once it is full. `session`: the live key id, whose request may wait for room. */
  async function readBody(upload: Upload, max: number, hold: Hold, session: string | null): Promise<{ body: Bytes; hash: string }> {
    if ((upload.declared ?? 0) > max) throw new BodyLimit('too_large');
    // The first piece says whether there is a body at all; one of no given length may become as large as allowed.
    let piece = await upload.next();
    const length = piece ? upload.declared ?? max : 0;
    if (!(await hold.room.wait(hold, length, session, UPLOAD_WAIT_MS))) {
      piece = null;
      await upload.discard(max);
      throw new BodyLimit('busy');
    }
    const hash = createHash('sha256');
    const buffer = hold.buffer = new Uint8Array(length);
    for (; piece; piece = await upload.next()) {
      if (upload.received > length) throw new BodyLimit('too_large');
      buffer.set(piece, upload.received - piece.length);
      hash.update(piece);
    }
    const body = buffer.subarray(0, upload.received);
    release(hold, length - upload.received);
    return { body, hash: hash.digest('hex') };
  }

  /** An answer of the inner server, in pieces. A request that got this far has run there, whatever comes of its answer. */
  async function readAnswer(response: Response, hold: Hold, session: string | null): Promise<Pieces> {
    const pieces = new Pieces();
    const reader = response.body?.getReader();
    const reserve = async (length: number) => {
      if (length > MAX_ANSWER_BYTES) throw new BodyLimit('too_large');
      if (reader && length > hold.bytes && !(await hold.room.wait(hold, length - hold.bytes, session, ANSWER_WAIT_MS))) throw new BodyLimit('busy');
    };
    try {
      await reserve(declaredLength(response.headers) ?? 0);
      for (let part = await reader?.read(); part && !part.done; part = await reader!.read()) {
        await reserve(pieces.length + part.value.length);
        pieces.push(part.value);
      }
    } catch (error) {
      await reader?.cancel().catch(() => {});
      throw error;
    }
    release(hold, hold.bytes - pieces.length);
    return pieces;
  }

  async function askDatabase(name: string, keyId: string): Promise<unknown> {
    const response = await deps.fetch(`${restUrl}/rpc/${name}`, {
      method: 'POST',
      headers: { apikey: serviceKey!, authorization: `Bearer ${serviceKey}`, 'content-type': 'application/json', accept: 'application/json' },
      body: JSON.stringify({ p_key_id: keyId }),
      redirect: 'error',
      signal: AbortSignal.timeout(LOOKUP_TIMEOUT_MS),
    });
    if (!response.ok) {
      await response.body?.cancel().catch(() => {});
      throw new Error(`HTTP ${response.status}`);
    }
    return response.json();
  }

  // With version 2 off the key alone is asked for, as before, so nothing here needs migration 323.
  async function fetchKey(keyId: string): Promise<LiveKey | null> {
    const value = await askDatabase(sealed ? 'lan_session_key' : 'lan_signing_key', keyId);
    if (value === null) return null;
    const found = (sealed ? value : { key: value, sealed: false }) as { key?: unknown; sealed?: unknown };
    if (typeof found.key === 'string' && HEX64.test(found.key) && typeof found.sealed === 'boolean') return { hex: found.key, sealed: found.sealed };
    throw new Error('unexpected answer');
  }

  // No cache: a key ended by a sign-out or a revocation is refused from the next request on. Requests for the same key that arrive
  // while a lookup runs share it.
  function lookup(keyId: string): Promise<LiveKey | null> {
    let pending = lookups.get(keyId);
    if (!pending) {
      pending = fetchKey(keyId).finally(() => lookups.delete(keyId));
      lookups.set(keyId, pending);
    }
    return pending;
  }

  /** The key of a live session, or the refusal, which cannot be signed or sealed. */
  async function liveKey(keyId: string): Promise<LiveKey | Refusal> {
    let live: LiveKey | null;
    try { live = await lookup(keyId); } catch (error) {
      deps.log(`lan-signer: key lookup failed (${error instanceof Error ? error.message : 'error'})`);
      return [503, 'lan_key_lookup', 'The warehouse network key could not be checked'];
    }
    return live ?? [403, 'lan_key_unknown', 'This warehouse network key is not known here'];
  }

  /** The refusal of version 1 under the key of a session that has sent a sealed message (WH-701). It is never signed. */
  const sealedOnly = (keyId: string, live: LiveKey): Refusal | null => live.sealed || sealedHere.has(keyId)
    ? [403, 'lan_sealed_only', 'This session sends encrypted requests only'] : null;

  /** Marks the session at its first accepted sealed message, here at once and in the database, or gives the refusal of that message: with no
   * mark there, a restart would take readable requests under this key again. Later messages find the mark with the key. */
  async function markSealed(keyId: string): Promise<Refusal | null> {
    sealedHere.add(keyId);
    try {
      return await askDatabase('lan_mark_sealed', keyId) === true ? null : [403, 'lan_key_unknown', 'This warehouse network key is not known here'];
    } catch (error) {
      deps.log(`lan-signer: a session could not be marked (${error instanceof Error ? error.message : 'error'})`);
      return [503, 'lan_state', 'The warehouse network listener cannot record the request'];
    }
  }

  /** The refusal of a request time outside the window or before this service started. */
  const timeRefusal = (seconds: number, now: number): Refusal | null =>
    Math.abs(now - seconds * 1000) > TIME_WINDOW_MS || seconds < startedSeconds
      ? [403, 'lan_time', 'The request time is outside the accepted window'] : null;

  /** The refusal of an id that is in `ids` already, or for which there is no room there. */
  function seenBefore(ids: Map<string, number>, most: number, id: string, now: number): Refusal | null {
    for (const [old, expires] of ids) {
      if (expires > now) break;
      ids.delete(old);
    }
    if (ids.has(id)) return [403, 'lan_replayed', 'This request was already received'];
    return ids.size >= most ? busy : null;
  }

  /** Remembers the request, one memory for both versions, or refuses it: received before, no room left, or its time could not be stored.
   * Nothing is awaited here, so of two copies that arrive together only one passes. */
  function remember(keyId: string, requestId: string, seconds: number, now: number): Refusal | null {
    const seen = `${keyId}:${requestId}`;
    const refusal = seenBefore(remembered, MAX_REMEMBERED, seen, now);
    if (refusal) return refusal;
    // The time goes into the store before the request is passed on (at most one write a second: times are whole seconds).
    if (store && seconds > mark) {
      try { keep(seconds); } catch (error) {
        deps.log(`lan-signer: the replay mark could not be stored (${error instanceof Error ? error.name : 'error'})`);
        return [503, 'lan_state', 'The warehouse network listener cannot record the request'];
      }
    }
    remembered.set(seen, now + REMEMBER_MS);
    return null;
  }

  /** The same for a code sign-in, in its own memory. It never moves the stored mark: a stranger's message must not decide what the next start
   * refuses. Every one of them names the same key, so its `rid` alone is remembered. */
  function rememberCode(rid: string, now: number): Refusal | null {
    const refusal = seenBefore(codesRemembered, MAX_CODES_REMEMBERED, rid, now);
    if (!refusal) codesRemembered.set(rid, now + REMEMBER_MS);
    return refusal;
  }

  const json = (status: number, code: string, message: string) =>
    ({ status, body: encoder.encode(JSON.stringify({ message, code })), contentType: 'application/json; charset=utf-8' });

  // An answer without a signature: a refusal before the key is known and checked, and the answers of the exempt requests.
  function plain(status: number, code: string, message: string, method: string, client: string): Response {
    deps.log(`lan-signer: refused ${status} ${code} (${method} from ${client})`);
    const answer = json(status, code, message);
    return new Response(answer.body, { status, headers: { 'content-type': answer.contentType, 'cache-control': 'no-store' } });
  }

  function passedHeaders(source: Headers): Headers {
    const out = new Headers();
    for (const name of SIGNED_ANSWER_HEADERS) {
      const value = source.get(name);
      if (value !== null && VISIBLE.test(value)) out.set(name, signedValue(value));
    }
    return out;
  }

  const emptyBodyStatus = (status: number) => status === 204 || status === 205 || status === 304;

  /** The body of an answer that is sent as the phone takes it: what was sent is let go of, and the rest when the phone has left or takes too
   * long. `part` takes the next part out of `body`. */
  function inParts(body: Pieces, hold: Hold, first: Bytes | null, part: () => Uint8Array | Promise<Uint8Array>): ReadableStream<Uint8Array> {
    const limit = AbortSignal.timeout(STREAM_TIMEOUT_MS);
    let expire = () => {};
    let open = true;
    const finish = () => {
      open = false;
      limit.removeEventListener('abort', expire);
      body.clear();
      release(hold);
    };
    return new ReadableStream<Uint8Array>({
      start(controller) {
        expire = () => { finish(); controller.error(new Error('the answer was not taken in time')); };
        limit.addEventListener('abort', expire);
        if (first) controller.enqueue(first);
      },
      async pull(controller) {
        try {
          const before = body.length;
          const bytes = await part();
          if (!open) return;
          release(hold, Math.min(hold.bytes, before - body.length));
          controller.enqueue(bytes);
          if (body.length === 0) { finish(); controller.close(); }
        } catch (error) {
          finish();
          throw error;
        }
      },
      cancel: finish,
    }, { highWaterMark: 0 });
  }

  // From here `body` and `hold` belong to the answer.
  async function signedAnswer(key: CryptoKey, keyId: string, requestId: string, status: number, headers: Headers, body: Pieces, hold: Hold): Promise<Response> {
    if (emptyBodyStatus(status)) body.clear();
    const hash = createHash('sha256');
    for (const piece of body.list) hash.update(piece);
    const serverTime = String(Math.floor(clock() / 1000));
    const text = canonicalAnswer({ keyId, requestId, serverTime, status, bodyHash: hash.digest('hex'), header: name => headers.get(name) });
    const signature = toHex(await crypto.subtle.sign('HMAC', key, encoder.encode(text)));
    headers.set('x-lan-request-id', requestId);
    headers.set('x-lan-server-time', serverTime);
    headers.set('x-lan-signature', signature);
    if (body.length > AT_ONCE_BYTES) {
      headers.set('content-length', String(body.length));
      return new Response(inParts(body, hold, null, () => body.next()), { status, headers });
    }
    const bytes = body.take(body.length);
    release(hold);
    return new Response(emptyBodyStatus(status) ? null : bytes, { status, headers });
  }

  async function signedRefusal(key: CryptoKey, keyId: string, requestId: string, status: number, code: string, message: string,
    method: string, client: string): Promise<Response> {
    deps.log(`lan-signer: refused ${status} ${code} (${method} from ${client}, signed)`);
    const answer = json(status, code, message);
    const headers = new Headers({ 'content-type': answer.contentType });
    const body = new Pieces();
    body.push(answer.body);
    return signedAnswer(key, keyId, requestId, status, headers, body, passingRoom.hold());
  }

  /** The headers the inner server gets: the phone's address and the ten of the contract that were sent. */
  function innerHeaders(client: string, header: (name: string) => string | null): Headers {
    const headers = new Headers({ 'x-lan-client-addr': client, 'accept-encoding': 'identity' });
    for (const name of SIGNED_REQUEST_HEADERS) {
      const value = signedValue(header(name));
      if (value !== '') headers.set(name, value);
    }
    return headers;
  }

  /** Passes a request on. fetch copies the body when it is called, so from then on `arriving`, the body with it, is let go of; `sending`,
   * the room of the two copies, goes over to the answer when that comes. */
  async function forward(method: string, target: string, headers: Headers, body: Bytes, arriving: Hold, sending: Hold, answer: Hold, session: string | null) {
    const sent = deps.fetch(`${upstream}${target}`, {
      method, headers, body: body.byteLength ? body : (method === 'GET' || method === 'HEAD' ? undefined : new Uint8Array(0)),
      redirect: 'manual', signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
    });
    release(arriving);
    const response = await sent;
    [answer.bytes, sending.bytes] = [sending.bytes, 0];
    return { status: response.status, headers: response.headers, pieces: await readAnswer(response, answer, session) };
  }

  const busy: Refusal = [503, 'lan_busy', 'The warehouse network listener is busy'];
  const tooLarge: Refusal = [413, 'lan_body_too_large', 'Request size limit exceeded'];

  // ------------------------------------------------------------ exempt requests
  async function exempt(req: Request, target: string, client: string, rule: Exempt): Promise<Response> {
    const keyId = req.headers.get('x-lan-key-id');
    const challenge = req.headers.get('x-lan-challenge');
    const proving = keyId !== null || challenge !== null;
    if (proving && (!rule.proof || keyId === null || challenge === null || !UUID.test(keyId) || !HEX64.test(challenge))) {
      return plain(403, 'lan_malformed', 'The identity check is malformed', req.method, client);
    }
    let proof: { live: LiveKey; key: CryptoKey } | null = null;
    if (proving) {
      const live = await liveKey(keyId!);
      if (Array.isArray(live)) return plain(...live, req.method, client);
      // An app that got this proof would send its next request, token and all, readable.
      const refusal = sealedOnly(keyId!, live);
      if (refusal) return plain(...refusal, req.method, client);
      proof = { live, key: await importKey(live.hex, 'sign') };
    }
    // Nobody is known here, so nothing waits for room.
    const upload = new Upload(req);
    const arriving = arrivingRoom.hold(), sending = passingRoom.hold(), held = passingRoom.hold();
    try {
      let body: Bytes;
      try { ({ body } = await readBody(upload, rule.body, arriving, null)); } catch (error) {
        return plain(...(error instanceof BodyLimit && error.reason === 'busy' ? busy : tooLarge), req.method, client);
      }
      const headers = new Headers({ 'x-lan-client-addr': client, 'accept-encoding': 'identity' });
      for (const name of rule.forward) {
        const value = req.headers.get(name);
        if (value !== null) headers.set(name, value);
      }
      if (rule.stream) {
        let response: Response;
        try {
          response = await deps.fetch(`${upstream}${target}`, { method: req.method, headers, redirect: 'manual', signal: AbortSignal.timeout(STREAM_TIMEOUT_MS) });
        } catch (error) {
          return upstreamFailure(error, req.method, client, null);
        }
        const out = passedHeaders(response.headers);
        for (const name of rule.answer ?? []) {
          const value = response.headers.get(name);
          if (value !== null && VISIBLE.test(value)) out.set(name, signedValue(value));
        }
        return new Response(emptyBodyStatus(response.status) ? null : response.body, { status: response.status, headers: out });
      }
      let answer;
      try {
        if (!passingRoom.take(sending, 2 * body.length)) return plain(...busy, req.method, client);
        answer = await forward(req.method, target, headers, body, arriving, sending, held, null);
      } catch (error) {
        return upstreamFailure(error, req.method, client, null);
      }
      const out = passedHeaders(answer.headers);
      for (const name of rule.answer ?? []) {
        const value = answer.headers.get(name);
        if (value !== null && VISIBLE.test(value)) out.set(name, signedValue(value));
      }
      const bytes = emptyBodyStatus(answer.status) ? new Uint8Array(0) : answer.pieces.take(answer.pieces.length);
      if (proof) {
        const bodyHash = await sha256Hex(bytes);
        // Asked again, with nothing awaited from here until the proof is signed: a sealed message of this session may have been accepted while
        // this request was on its way.
        const refusal = sealedOnly(keyId!, proof.live);
        if (refusal) return plain(...refusal, req.method, client);
        const serverTime = String(Math.floor(clock() / 1000));
        const text = canonicalProof({ keyId: keyId!, challenge: challenge!, serverTime, status: answer.status, bodyHash });
        out.set('x-lan-server-time', serverTime);
        out.set('x-lan-proof', toHex(await crypto.subtle.sign('HMAC', proof.key, encoder.encode(text))));
      }
      return new Response(emptyBodyStatus(answer.status) ? null : bytes, { status: answer.status, headers: out });
    } finally {
      upload.close();
      for (const hold of [arriving, sending, held]) release(hold);
    }
  }

  function upstreamRefusal(error: unknown): Refusal {
    const timedOut = error instanceof Error && (error.name === 'TimeoutError' || error.name === 'AbortError');
    const over = error instanceof BodyLimit && error.reason === 'too_large';
    return error instanceof BodyLimit && error.reason === 'busy' ? busy
      : over ? [502, 'lan_answer_too_large', 'The answer is too large for the warehouse network']
        : timedOut ? [504, 'lan_timeout', 'The upstream server is timing out']
          : [502, 'lan_upstream', 'An invalid response was received from the upstream server'];
  }

  async function upstreamFailure(error: unknown, method: string, client: string,
    signer: { key: CryptoKey; keyId: string; requestId: string } | null): Promise<Response> {
    const refusal = upstreamRefusal(error);
    if (!signer) return plain(...refusal, method, client);
    return signedRefusal(signer.key, signer.keyId, signer.requestId, ...refusal, method, client);
  }

  // ------------------------------------------------------------ signed requests
  async function signed(req: Request, target: string, client: string): Promise<Response> {
    const method = req.method;
    const keyId = req.headers.get('x-lan-key-id') ?? '';
    const time = req.headers.get('x-lan-time') ?? '';
    const requestId = req.headers.get('x-lan-request-id') ?? '';
    const signature = req.headers.get('x-lan-signature') ?? '';
    if (!UUID.test(keyId) || !SECONDS.test(time) || !HEX32.test(requestId) || !HEX64.test(signature) || !METHOD.test(method)
      || SIGNED_REQUEST_HEADERS.some(name => !VISIBLE.test(req.headers.get(name) ?? ''))) {
      return plain(403, 'lan_malformed', 'The request signature headers are malformed', method, client);
    }
    const upload = new Upload(req);
    const arriving = arrivingRoom.hold(), sending = passingRoom.hold(), held = passingRoom.hold();
    try {
      if ((upload.declared ?? 0) > MAX_REQUEST_BYTES) return plain(...tooLarge, method, client);
      // The key is looked up before the body is read, so a stranger's body is never kept.
      const live = await liveKey(keyId);
      const unknown = Array.isArray(live) ? live : sealedOnly(keyId, live);
      if (Array.isArray(live) || unknown) {
        await upload.discard(MAX_REQUEST_BYTES);
        return plain(...unknown!, method, client);
      }
      let read;
      try { read = await readBody(upload, MAX_REQUEST_BYTES, arriving, keyId); } catch (error) {
        return plain(...(error instanceof BodyLimit && error.reason === 'busy' ? busy : tooLarge), method, client);
      }
      const text = canonicalRequest({ method, target, keyId, time, requestId, bodyHash: read.hash, header: name => req.headers.get(name) });
      // WebCrypto's verify compares in constant time.
      const valid = await crypto.subtle.verify('HMAC', await importKey(live.hex, 'verify'), fromHex(signature), encoder.encode(text));
      if (!valid) return plain(403, 'lan_signature', 'The request signature is not valid', method, client);
      const key = await importKey(live.hex, 'sign');
      const refuse = (status: number, code: string, message: string) => signedRefusal(key, keyId, requestId, status, code, message, method, client);
      const room = await passingRoom.wait(sending, 2 * read.body.length, keyId, UPLOAD_WAIT_MS);
      // Asked again because nothing is awaited from here until the request is passed on: a sealed message accepted before that counts.
      const readable = sealedOnly(keyId, live);
      if (readable) return plain(...readable, method, client);

      // From here the request is the key holder's own: every answer, a refusal included, is signed.
      const now = clock();
      const seconds = Number(time);
      const late = timeRefusal(seconds, now);
      if (late) return refuse(...late);
      // The inner server must get exactly the target that was signed.
      if (!isCanonicalTarget(target)) return refuse(403, 'lan_request_target', 'The request target is not in canonical form');
      if (!room) return refuse(...busy);
      const refusal = remember(keyId, requestId, seconds, now);
      if (refusal) return refuse(...refusal);
      if (isForeignToken(req.headers.get('authorization'), keyId)) return refuse(403, 'lan_session_mismatch', 'The token belongs to another session');

      const headers = innerHeaders(client, name => req.headers.get(name));
      try {
        const answer = await forward(method, target, headers, read.body, arriving, sending, held, keyId);
        return await signedAnswer(key, keyId, requestId, answer.status, passedHeaders(answer.headers), answer.pieces, held);
      } catch (error) {
        release(held);
        return upstreamFailure(error, method, client, { key, keyId, requestId });
      }
    } finally {
      upload.close();
      release(arriving);
      release(sending);
    }
  }

  // ------------------------------------------------------------ sealed requests (version 2, WH-701)
  /** Who a sealed answer is for: the kind of the request, the secret it came under, the id (or name) of that key, and its `rid`. */
  type Recipient = { kind: Kind; key: Bytes; keyId: Bytes; rid: Bytes };

  // The answer is all here before its first byte is sent, so an inner server that breaks off is a sealed refusal and never half an answer.
  // From here `body` and `hold` belong to the answer.
  async function sealedAnswer(to: Recipient, status: number, headers: Headers, body: Pieces, hold: Hold): Promise<Response> {
    const meta = writeAnswerMeta(status, SIGNED_ANSWER_HEADERS, name => headers.get(name) ?? '');
    if (!meta) throw new BodyLimit('too_large');
    if (emptyBodyStatus(status)) body.clear();
    body.pushFront(meta);
    if (to.kind === CODE && body.length > MAX_CODE_ANSWER_PLAIN) throw new BodyLimit('too_large');
    // Fresh for every answer, a refusal included: a repeated request must not get two answers under one key.
    const sid = crypto.getRandomValues(new Uint8Array(16));
    const header = writeAnswerHeader(to.keyId, Math.floor(clock() / 1000), to.rid, sid, to.kind);
    const key = await answerKey(to.key, to.rid, sid, to.kind);
    let index = 0;
    const seal = async () => {
      const plain = body.take(Math.min(CHUNK_BYTES, body.length));
      const chunk = await sealChunk(key, header, index++, body.length === 0, plain);
      free(plain);
      return chunk;
    };
    const out = { 'content-type': 'application/octet-stream', 'cache-control': 'no-store',
      'content-length': String(envelopeBytes(ANSWER_HEADER_BYTES, body.length)) };
    if (body.length > AT_ONCE_BYTES) return new Response(inParts(body, hold, header, seal), { headers: out });
    const chunk = await seal();
    release(hold);
    const bytes = new Uint8Array(header.length + chunk.length);
    bytes.set(header);
    bytes.set(chunk, header.length);
    return new Response(bytes, { headers: out });
  }

  // The log line names the address of the request (always POST), never the method inside.
  function sealedRefusal(to: Recipient, [status, code, message]: Refusal, client: string): Promise<Response> {
    deps.log(`lan-signer: refused ${status} ${code} (POST from ${client}, sealed)`);
    const answer = json(status, code, message);
    const body = new Pieces();
    body.push(answer.body);
    return sealedAnswer(to, status, new Headers({ 'content-type': answer.contentType }), body, passingRoom.hold());
  }

  // The order of the checks is the contract's: form, key, chunk 0 (which proves the sender), time and replay, the other chunks, what is
  // inside. Nothing reaches the inner server before the last tag was good.
  async function sealedRequest(req: Request, client: string): Promise<Response> {
    const upload = new Upload(req);
    const arriving = arrivingRoom.hold(), sending = passingRoom.hold(), held = passingRoom.hold();
    const input = new Pieces(); // the envelope as it arrives, a chunk or so at a time
    let body: Bytes = new Uint8Array(0);
    let to: Recipient | null = null;
    let proved = false;

    // Reads on until `count` bytes are here or the request ends.
    const fill = async (count: number) => {
      while (input.length < count) {
        const piece = await upload.next();
        if (!piece) return;
        if (upload.received > MAX_SEALED_REQUEST_BYTES) throw new BodyLimit('too_large');
        input.push(piece);
      }
    };
    const letGo = () => {
      input.clear();
      release(arriving);
      release(sending);
    };
    const refuse = async (refusal: Refusal): Promise<Response> => {
      letGo();
      await upload.discard(proved ? MAX_SEALED_REQUEST_BYTES : DISCARD_UNKNOWN_BYTES);
      return to ? sealedRefusal(to, refusal, client) : plain(...refusal, 'POST', client);
    };
    const malformed = () => {
      to = null; // never sealed, whenever it is found
      return refuse([403, 'lan_malformed', 'The sealed request is malformed']);
    };
    const wrongSeal = () => {
      to = null;
      return refuse([403, 'lan_seal', 'The sealed request does not open with this key']);
    };

    try {
      // Only a claim: a request that turns out longer or shorter is malformed.
      const declared = upload.declared;
      if (declared !== null && declared > MAX_SEALED_REQUEST_BYTES) throw new BodyLimit('too_large');
      await fill(REQUEST_HEADER_BYTES);
      if (input.length < REQUEST_HEADER_BYTES) return await malformed();
      const header = readRequestHeader(input.take(REQUEST_HEADER_BYTES));
      if (!header || (declared !== null && !isChunkedLength(declared - REQUEST_HEADER_BYTES))) return await malformed();

      const keyId = uuidOf(header.keyId);
      const live = await liveKey(keyId);
      if (Array.isArray(live)) return await refuse(live);
      const room = async (hold: Hold, bytes: number) => {
        if (!(await hold.room.wait(hold, bytes, keyId, UPLOAD_WAIT_MS))) throw new BodyLimit('busy');
      };
      const sessionKey = fromHex(live.hex);
      const key = await requestKey(sessionKey, header.rid);

      // Room for one chunk until chunk 0 has proved the sender, and then for the body, which goes into one buffer.
      await room(arriving, Math.min(declared ?? SEALED_CHUNK_BYTES, SEALED_CHUNK_BYTES));
      let size = 0;
      let meta: Bytes | null = null;
      for (let index = 0, last = false; !last; index += 1) {
        // One chunk, and as much of the next as shows that there is one.
        await fill(SEALED_CHUNK_BYTES + TAG_BYTES + 1);
        if (upload.ended && !isChunkedLength(input.length)) return await malformed();
        last = input.length <= SEALED_CHUNK_BYTES;
        const chunk = input.take(Math.min(SEALED_CHUNK_BYTES, input.length));
        let part = await openChunk(key, header.bytes, index, last, chunk);
        free(chunk);
        if (!part) return await wrongSeal();
        if (index === 0) {
          // The sender holds the key and the header is its own: from here a refusal is sealed. Time and replay come before anything else is
          // opened, and the id stays remembered whatever happens next.
          to = { kind: SESSION, key: sessionKey, keyId: header.keyId, rid: header.rid };
          proved = true;
          const now = clock();
          const refusal = timeRefusal(header.time, now) ?? remember(keyId, toHex(header.rid), header.time, now);
          if (refusal) return await refuse(refusal);
          const start = splitMeta(part);
          if (!start) return await malformed();
          meta = start.meta;
          part = start.body;
          const length = last ? part.length : declared === null ? MAX_REQUEST_BYTES : bodyBytesIn(declared - REQUEST_HEADER_BYTES, meta.length);
          if (length < part.length) return await malformed();
          if (length > MAX_REQUEST_BYTES) throw new BodyLimit('too_large');
          await room(arriving, length);
          body = arriving.buffer = new Uint8Array(length);
        }
        if (size + part.length > body.length) {
          if (declared === null) throw new BodyLimit('too_large');
          return await malformed();
        }
        body.set(part, size);
        size += part.length;
        free(part);
      }
      if (declared !== null && upload.received !== declared) return await malformed();
      body = body.subarray(0, size);
      release(arriving, arriving.bytes - size);

      const request = readRequestMeta(meta!, SIGNED_REQUEST_HEADERS);
      if (!request || !METHOD.test(request.method) || request.target.length > MAX_TARGET_LENGTH || !TARGET.test(request.target)
        || Object.values(request.headers).some(value => !VISIBLE.test(value))
        || (size > 0 && (request.method === 'GET' || request.method === 'HEAD'))) return await malformed();
      if (!URL.canParse(request.target, 'http://lan.invalid') || !isCanonicalTarget(request.target)) {
        return await refuse([403, 'lan_request_target', 'The request target is not in canonical form']);
      }
      if (isForeignToken(request.headers.authorization, keyId)) return await refuse([403, 'lan_session_mismatch', 'The token belongs to another session']);
      await room(sending, 2 * size);
      if (!live.sealed) {
        const refusal = await markSealed(keyId);
        if (refusal?.[1] === 'lan_key_unknown') to = null; // the session ended meanwhile: as if the lookup had said so
        if (refusal) return await refuse(refusal);
      }

      const headers = innerHeaders(client, name => request.headers[name]);
      try {
        const answer = await forward(request.method, request.target, headers, body, arriving, sending, held, keyId);
        return await sealedAnswer(to!, answer.status, passedHeaders(answer.headers), answer.pieces, held);
      } catch (error) {
        release(held);
        return await refuse(upstreamRefusal(error));
      }
    } catch (error) {
      if (!(error instanceof BodyLimit)) throw error;
      if (error.reason === 'broken') return await malformed();
      if (error.reason === 'busy') return await refuse(busy);
      to = null; // 413 is never sealed
      return await refuse(tooLarge);
    } finally {
      upload.close();
      letGo();
    }
  }

  // ------------------------------------------------------------ the sealed code sign-in (WH-701)
  /** The answer of a good sign-in with the facility beside the session, any other as it came. */
  function withFacility(status: number, bytes: Bytes, facility: Facility): Bytes {
    if (status !== 200) return bytes;
    const answer = JSON.parse(new TextDecoder().decode(bytes));
    if (answer?.success !== true || !answer.data || typeof answer.data !== 'object') return bytes;
    answer.data.facility = facility;
    return encoder.encode(JSON.stringify(answer));
  }

  // A phone without a session: the message is sealed under a secret that its one-time key and the server's key agree on. Whoever knows the
  // server's public key can write a good one, so what proves the person is the code inside, checked by the function, with its own limit on
  // wrong tries for the phone's address; gateway-lan allows few of these an address. The order of the checks is that of a sealed request.
  // A refusal before the request is passed on leaves the code unused.
  async function codeRequest(req: Request, client: string, code: NonNullable<NonNullable<SignerDeps['sealed']>['code']>): Promise<Response> {
    const upload = new Upload(req);
    const arriving = arrivingRoom.hold(), sending = passingRoom.hold(), held = passingRoom.hold();
    let to: Recipient | null = null;
    const refuse = async (refusal: Refusal): Promise<Response> => to ? sealedRefusal(to, refusal, client) : plain(...refusal, 'POST', client);
    const malformed = () => {
      to = null;
      return refuse([403, 'lan_malformed', 'The sealed request is malformed']);
    };
    try {
      const { body } = await readBody(upload, REQUEST_HEADER_BYTES + PUBLIC_KEY_BYTES + MAX_CODE_REQUEST_PLAIN + TAG_BYTES, arriving, null);
      const start = REQUEST_HEADER_BYTES + PUBLIC_KEY_BYTES;
      const header = body.length > start + TAG_BYTES ? readRequestHeader(body.slice(0, REQUEST_HEADER_BYTES), CODE) : null;
      if (!header) return await malformed();
      if (toHex(header.keyId) !== toHex(code.key.name)) return await refuse([403, 'lan_key_unknown', 'This warehouse network key is not known here']);

      // A public value that is refused gives a secret under which nothing opens, so it ends here like a wrong tag, after the same work.
      const secret = await code.key.agree(body.slice(REQUEST_HEADER_BYTES, start));
      const opened = await openChunk(await requestKey(secret, header.rid, CODE), body.subarray(0, start), 0, true, body.subarray(start));
      if (!opened) return await refuse([403, 'lan_seal', 'The sealed request does not open with this key']);
      to = { kind: CODE, key: secret, keyId: header.keyId, rid: header.rid };
      const now = clock();
      const refusal = timeRefusal(header.time, now) ?? rememberCode(toHex(header.rid), now);
      if (refusal) return await refuse(refusal);

      const parts = splitMeta(opened);
      const request = parts && readRequestMeta(parts.meta, SIGNED_REQUEST_HEADERS);
      if (!request || Object.values(request.headers).some(value => !VISIBLE.test(value))) return await malformed();
      if (request.method !== 'POST' || request.target !== CODE_INNER_TARGET) {
        return await refuse([403, 'lan_request_target', 'Only the sign-in with a code is taken here']);
      }
      // Before the request is passed on: a sign-in whose answer cannot be given would use the code up.
      let facility: Facility;
      try { facility = code.facility(); } catch (error) {
        deps.log(`lan-signer: the facility could not be read (${error instanceof Error ? error.name : 'error'})`);
        return await refuse([503, 'lan_state', 'The warehouse network listener cannot name the facility']);
      }
      if (!passingRoom.take(sending, 2 * parts.body.length)) return await refuse(busy);
      const headers = innerHeaders(client, name => name === 'accept' || name === 'content-type' ? request.headers[name] : null);
      try {
        const answer = await forward('POST', CODE_INNER_TARGET, headers, parts.body, arriving, sending, held, null);
        const out = new Pieces();
        out.push(withFacility(answer.status, answer.pieces.take(answer.pieces.length), facility));
        return await sealedAnswer(to, answer.status, passedHeaders(answer.headers), out, held);
      } catch (error) {
        release(held);
        return await refuse(upstreamRefusal(error));
      }
    } catch (error) {
      if (!(error instanceof BodyLimit)) throw error;
      return error.reason === 'busy' ? await refuse(busy) : error.reason === 'broken' ? await malformed() : await refuse(tooLarge);
    } finally {
      upload.close();
      for (const hold of [arriving, sending, held]) release(hold);
    }
  }

  // The proof covers the instance id, so it needs no body and nothing from the inner server.
  async function sealedProof(req: Request, client: string, instanceId: string): Promise<Response> {
    const keyId = req.headers.get('x-lan-key-id') ?? '';
    const challenge = req.headers.get('x-lan-challenge') ?? '';
    await req.body?.cancel().catch(() => {}); // it needs none
    if (!UUID.test(keyId) || !HEX64.test(challenge)) return plain(403, 'lan_malformed', 'The identity check is malformed', req.method, client);
    const live = await liveKey(keyId);
    if (Array.isArray(live)) return plain(...live, req.method, client);
    const serverTime = String(Math.floor(clock() / 1000));
    const text = canonicalSealedProof({ keyId, challenge, serverTime, instanceId });
    const proof = toHex(await crypto.subtle.sign('HMAC', await importKey(live.hex, 'sign'), encoder.encode(text)));
    return new Response(null, { status: 200, headers: { 'cache-control': 'no-store', 'x-lan-server-time': serverTime, 'x-lan-proof': proof } });
  }

  // ------------------------------------------------------------ entry
  return async function handle(req: Request): Promise<Response> {
    const client = req.headers.get('x-lan-client-addr');
    if (client === null) {
      // Not through gateway-lan: only the container's own health check, which also proves the key lookup works (it fails with old keys
      // after a rotation, and while PostgREST is down).
      if (req.method === 'GET' && new URL(req.url).pathname === '/__health') {
        try {
          await fetchKey(NIL_UUID);
          // And that the replay mark can be stored: the clock's time is written, so the next start goes on from at least here.
          if (store) {
            try { keep(Math.max(mark, Math.floor(clock() / 1000))); } catch (error) {
              deps.log(`lan-signer: health check: the replay mark could not be stored (${error instanceof Error ? error.name : 'error'})`);
              return new Response('replay mark not stored\n', { status: 503, headers: { 'content-type': 'text/plain' } });
            }
          }
          // scripts/lan.sh tells phones that the network is encrypted only after this answer said so, and with which key.
          const encrypts = sealed?.code ? ` encrypted ${toHex(sealed.code.key.publicKey)}` : '';
          return new Response(`ok${encrypts}\n`, { status: 200, headers: { 'content-type': 'text/plain' } });
        } catch (error) {
          deps.log(`lan-signer: health check: key lookup failed (${error instanceof Error ? error.message : 'error'})`);
          return new Response('key lookup failed\n', { status: 503, headers: { 'content-type': 'text/plain' } });
        }
      }
      return plain(403, 'lan_not_signed', 'Not through the warehouse network listener', req.method, '-');
    }
    if (!VISIBLE.test(client) || client.length > 45) return plain(403, 'lan_malformed', 'Bad client address', req.method, '-');
    const target = req.headers.get('x-lan-request-uri') ?? '';
    if (target.length > MAX_TARGET_LENGTH || !TARGET.test(target)) return plain(403, 'lan_malformed', 'The request target is malformed', req.method, client);
    try {
      if (sealed && target === SEALED_TARGET && req.method === 'POST') return await sealedRequest(req, client);
      if (sealed && target === SEALED_PROOF_TARGET && req.method === 'GET') return await sealedProof(req, client, sealed.instanceId);
      if (sealed?.code && target === CODE_TARGET && req.method === 'POST') return await codeRequest(req, client, sealed.code);
      if (req.headers.has('x-lan-signature')) {
        if (req.headers.has('x-lan-challenge')) return plain(403, 'lan_malformed', 'A request is either signed or a challenge', req.method, client);
        return await signed(req, target, client);
      }
      const rule = EXEMPT.get(`${req.method} ${target}`);
      if (!rule) return plain(403, 'lan_not_signed', 'This request was not signed with the warehouse network key', req.method, client);
      return await exempt(req, target, client, rule);
    } catch (error) {
      deps.log(`lan-signer: internal error (${error instanceof Error ? error.name : 'error'})`);
      return plain(500, 'lan_internal', 'The warehouse network listener failed', req.method, client);
    }
  };
}
