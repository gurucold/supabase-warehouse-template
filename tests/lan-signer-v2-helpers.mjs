// Shared pieces of the tests of the LAN signer's encrypted messages, "version 2" (WH-701): a phone's side of the envelope written here with
// node:crypto from the format (product WH-701-format.md, sections 4 to 7), not with docker/lan-signer/envelope.ts, and checked against the
// fixed vectors in tests/fixtures/lan-v2-vectors.json (made by a script of their own); a signer whose key lookup, database calls and inner
// server are stand-ins at the network edge. Every key, id and value is invented. No network.
import { createCipheriv, createDecipheriv, createHash, createHmac, createPrivateKey, createPublicKey, diffieHellman, hkdfSync, randomBytes } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { canonicalRequest, createSigner } from '../docker/lan-signer/signer.ts';

export const vectors = JSON.parse(readFileSync(new URL('./fixtures/lan-v2-vectors.json', import.meta.url), 'utf8'));
export const CHUNK = 1_048_576;
export const TAG = 16;
export const MB = 1024 * 1024;
export const INSTANCE_ID = '3d5b7f91-2c4e-4a60-8b72-94a6b8cad0e1';
export const HEADER_NAMES = ['accept', 'accept-profile', 'apikey', 'authorization', 'cache-control', 'content-profile', 'content-type', 'prefer', 'range', 'x-upsert'];
const ANSWER_HEADER_NAMES = ['content-disposition', 'content-range', 'content-type', 'location', 'preference-applied', 'retry-after', 'www-authenticate', 'x-request-id'];
const REST = 'http://rest.invalid';
const INNER = 'http://inner.invalid';
export const ENV = { LAN_SIGNER_REST_URL: REST, SUPABASE_SERVICE_ROLE_KEY: 'unit.service.key', LAN_SIGNER_UPSTREAM: INNER };

export const sha = bytes => createHash('sha256').update(bytes).digest('hex');
const uuidBytes = uuid => Buffer.from(uuid.replace(/-/g, ''), 'hex');
export const ruleBody = length => { const out = Buffer.alloc(length); for (let i = 0; i < length; i += 1) out[i] = i % 251; return out; };

/** The header of a request: "WHL2" | 0x01 | key id | time (uint64) | rid. */
export function requestHeader(keyId, time, rid, type = 0x01) {
  const out = Buffer.alloc(45);
  out.write('WHL2', 0, 'latin1');
  out[4] = type;
  uuidBytes(keyId).copy(out, 5);
  out.writeBigUInt64BE(BigInt(time), 21);
  Buffer.from(rid, 'hex').copy(out, 29);
  return out;
}

function sealChunk(key, header, index, last, plain) {
  const iv = Buffer.alloc(12);
  iv.writeUInt32BE(index, 7);
  iv[11] = last ? 1 : 0;
  const cipher = createCipheriv('aes-256-gcm', key, iv);
  cipher.setAAD(header);
  return Buffer.concat([cipher.update(plain), cipher.final(), cipher.getAuthTag()]);
}

/** The plaintext of a request: uint32 length of the meta, the meta, the body. */
export const requestPlain = (meta, body) => {
  const metaBytes = Buffer.from(meta, 'utf8');
  const length = Buffer.alloc(4);
  length.writeUInt32BE(metaBytes.length);
  return Buffer.concat([length, metaBytes, body]);
};
export const metaOf = (method, target, headers = {}) =>
  JSON.stringify({ m: method, t: target, h: Object.fromEntries(HEADER_NAMES.map(name => [name, headers[name] ?? ''])) });

/** A whole sealed request, or its parts (header and chunks) to be put together otherwise. `lastFlag` and `firstIndex` break the framing. */
export function sealParts({ key, keyId, time, rid, plain, lastFlag = true, firstIndex = 0 }) {
  const header = requestHeader(keyId, time, rid);
  const messageKey = Buffer.from(hkdfSync('sha256', Buffer.from(key, 'hex'), Buffer.from(rid, 'hex'), 'WH-LAN-2 req', 32));
  const count = Math.max(1, Math.ceil(plain.length / CHUNK));
  const chunks = [];
  for (let i = 0; i < count; i += 1) chunks.push(sealChunk(messageKey, header, firstIndex + i, lastFlag && i === count - 1, plain.subarray(i * CHUNK, (i + 1) * CHUNK)));
  return { header, chunks };
}
export const seal = options => { const { header, chunks } = sealParts(options); return Buffer.concat([header, ...chunks]); };
export const newRid = () => randomBytes(16).toString('hex');

/** Opens a sealed answer with the session's key, checking its header against the request; throws when anything does not hold. For the code
 * sign-in (`code: true`) `key` is the secret of that message and `keyId` the server key's name (32 hex digits). */
export function openAnswer(bytes, { key, keyId, rid, code = false }) {
  const buf = Buffer.from(bytes);
  if (buf.length < 61 + TAG + 1) throw new Error(`answer too short: ${buf.length}`);
  const header = buf.subarray(0, 61);
  if (header.toString('latin1', 0, 4) !== 'WHL2' || header[4] !== (code ? 0x12 : 0x02)) throw new Error('not an answer header');
  if (!header.subarray(5, 21).equals(uuidBytes(keyId))) throw new Error('answer for another key');
  if (header.subarray(29, 45).toString('hex') !== rid) throw new Error('answer for another request');
  const sid = header.subarray(45, 61);
  const salt = Buffer.concat([Buffer.from(rid, 'hex'), sid]);
  const messageKey = Buffer.from(hkdfSync('sha256', Buffer.from(key, 'hex'), salt, code ? 'WH-LAN-2 code ans' : 'WH-LAN-2 ans', 32));
  const sealed = buf.subarray(61);
  const whole = CHUNK + TAG;
  const count = Math.ceil(sealed.length / whole);
  const plain = [];
  for (let i = 0; i < count; i += 1) {
    const chunk = sealed.subarray(i * whole, (i + 1) * whole);
    const iv = Buffer.alloc(12);
    iv.writeUInt32BE(i, 7);
    iv[11] = i === count - 1 ? 1 : 0;
    const decipher = createDecipheriv('aes-256-gcm', messageKey, iv);
    decipher.setAAD(header);
    decipher.setAuthTag(chunk.subarray(chunk.length - TAG));
    plain.push(Buffer.concat([decipher.update(chunk.subarray(0, chunk.length - TAG)), decipher.final()]));
  }
  const all = Buffer.concat(plain);
  const metaLength = all.readUInt32BE(0);
  const meta = JSON.parse(all.subarray(4, 4 + metaLength).toString('utf8'));
  if (Object.keys(meta.h).sort().join() !== [...ANSWER_HEADER_NAMES].sort().join()) throw new Error(`answer headers: ${Object.keys(meta.h)}`);
  return { status: meta.s, headers: meta.h, body: all.subarray(4 + metaLength), time: Number(header.readBigUInt64BE(21)), sid: sid.toString('hex') };
}

// ---------------------------------------------------------------- the sealed code sign-in (WH-701 step 3; format section 8)
// The phone's side, from the format: header "WHL2" | 0x11 | first 16 bytes of SHA-256(P) | time | rid, then the one-time public key E, then one
// chunk; dh = X25519(e, P); S = HKDF(dh, salt E | P, "WH-LAN-2 code"); k_req = HKDF(S, rid, "WH-LAN-2 code req"); additional data = header | E.
const X25519_PKCS8 = Buffer.from('302e020100300506032b656e04220420', 'hex');
const X25519_SPKI = Buffer.from('302a300506032b656e032100', 'hex');
const x25519Private = hex => createPrivateKey({ key: Buffer.concat([X25519_PKCS8, Buffer.from(hex, 'hex')]), format: 'der', type: 'pkcs8' });
const x25519Public = hex => createPublicKey({ key: Buffer.concat([X25519_SPKI, Buffer.from(hex, 'hex')]), format: 'der', type: 'spki' });
/** The public key (hex) of an X25519 private key (hex). */
export const x25519PublicOf = hex => Buffer.from(createPublicKey(x25519Private(hex)).export({ format: 'jwk' }).x, 'base64url').toString('hex');
/** The name a code request gives a server key by: the first 16 bytes of its SHA-256. */
export const serverKeyName = publicHex => sha(Buffer.from(publicHex, 'hex')).slice(0, 32);
/** An invented server key pair (fixed, so a failure can be read again), and a second one. */
export const SERVER_PRIVATE = '6b9e1f2a3c4d5e6f708192a3b4c5d6e7f8091a2b3c4d5e6f708192a3b4c5d6e7';
export const OTHER_SERVER_PRIVATE = '1d2c3b4a59687766554433221100ffeeddccbbaa99887766554433221100ff0e';

/**
 * A code request as the phone seals it. `plain`: the meta and the body (requestPlain). `ephemeral`: the phone's one-time private key (hex), new
 * by default. `name` overrides the key name in the header, `type` its type. Returns the envelope and the secret S (hex) its answer is sealed under.
 */
export function sealCode({ serverPublic, time, rid = newRid(), plain, ephemeral = randomBytes(32).toString('hex'), name = serverKeyName(serverPublic), type = 0x11 }) {
  const e = Buffer.from(x25519PublicOf(ephemeral), 'hex');
  const p = Buffer.from(serverPublic, 'hex');
  const dh = diffieHellman({ privateKey: x25519Private(ephemeral), publicKey: x25519Public(serverPublic) });
  const secret = Buffer.from(hkdfSync('sha256', dh, Buffer.concat([e, p]), 'WH-LAN-2 code', 32));
  const header = Buffer.alloc(45);
  header.write('WHL2', 0, 'latin1');
  header[4] = type;
  Buffer.from(name, 'hex').copy(header, 5);
  header.writeBigUInt64BE(BigInt(time), 21);
  Buffer.from(rid, 'hex').copy(header, 29);
  const key = Buffer.from(hkdfSync('sha256', secret, Buffer.from(rid, 'hex'), 'WH-LAN-2 code req', 32));
  const chunk = sealChunk(key, Buffer.concat([header, e]), 0, true, plain);
  return { envelope: Buffer.concat([header, e, chunk]), secret: secret.toString('hex'), rid, name: header.subarray(5, 21).toString('hex') };
}

/** A request body that hands out the given pieces one at a time, as asked for; `stall` keeps it open after them until `end()`. */
export function pieceStream(pieces, { stall = false } = {}) {
  const state = { asked: 0, pulled: 0, bytes: 0, cancelled: false, end: () => {}, fail: () => {} };
  let index = 0;
  let wake = null;
  state.stream = new ReadableStream({
    async pull(controller) {
      state.asked += 1;
      if (index < pieces.length) {
        const piece = typeof pieces[index] === 'function' ? pieces[index]() : pieces[index];
        index += 1;
        state.pulled += 1;
        state.bytes += piece.length;
        controller.enqueue(new Uint8Array(piece.buffer, piece.byteOffset, piece.length));
        return;
      }
      if (stall) await new Promise(resolve => { wake = resolve; state.end = () => { wake = null; resolve(); }; state.fail = () => controller.error(new Error('gone')); });
      if (!state.cancelled) controller.close();
    },
    cancel() { state.cancelled = true; if (wake) wake(); },
  }, { highWaterMark: 0 });
  return state;
}
/** `length` bytes in pieces of `size`, all the same buffer (nothing large is made twice). */
export function sameBytes(length, size = MB) {
  const piece = Buffer.alloc(Math.min(size, length), 7);
  const out = [];
  for (let left = length; left > 0; left -= piece.length) out.push(left >= piece.length ? piece : piece.subarray(0, left));
  return out;
}

const LAN = 'http://lan-signer:9000';
export const CLIENT = '192.168.1.20';

/** A sealed request as gateway-lan passes it on. `contentLength`: null leaves the header out. */
export function sealedRequest(body, { contentLength, target = '/lan/2', method = 'POST' } = {}) {
  const headers = { 'x-lan-client-addr': CLIENT, 'x-lan-request-uri': target, 'content-type': 'application/octet-stream' };
  const stream = body instanceof ReadableStream;
  const length = contentLength === undefined ? (stream ? null : body.length) : contentLength;
  if (length !== null) headers['content-length'] = String(length);
  return new Request(`${LAN}${target}`, { method, headers, body, ...(stream ? { duplex: 'half' } : {}) });
}

/** A version 1 (signed, readable) request. `body`: bytes or a stream of them; `bodyHash` is that of the bytes it will carry. */
export function signedRequest({ key, keyId, seconds, requestId = newRid(), method = 'GET', target = '/rest/v1/goods', body, bodyHash, contentLength, signature, headers = {} }) {
  const hash = bodyHash ?? sha(body instanceof ReadableStream || body === undefined ? Buffer.alloc(0) : body);
  const text = canonicalRequest({ method, target, keyId, time: String(seconds), requestId, bodyHash: hash, header: name => headers[name] ?? null });
  const all = { ...headers, 'x-lan-client-addr': CLIENT, 'x-lan-request-uri': target, 'x-lan-key-id': keyId, 'x-lan-time': String(seconds),
    'x-lan-request-id': requestId, 'x-lan-signature': signature ?? createHmac('sha256', Buffer.from(key, 'hex')).update(text).digest('hex') };
  if (contentLength !== undefined && contentLength !== null) all['content-length'] = String(contentLength);
  else if (body && !(body instanceof ReadableStream)) all['content-length'] = String(body.length);
  return new Request(`${LAN}${target}`, { method, headers: all, body, ...(body instanceof ReadableStream ? { duplex: 'half' } : {}) });
}

const deferred = () => { let resolve; const promise = new Promise(r => { resolve = r; }); return { promise, resolve }; };
export { deferred };

/**
 * `code`: the sealed code sign-in ({ key: ServerKey of server-key.ts, facility }); `store`: where the replay mark is kept (WH-700).
 * A signer with stand-ins at its network edge. `sessions`: key id -> { key, sealed } (the database's view; lan_mark_sealed sets `sealed`).
 * `sealed`: the instance id, or null for the switch off. `mark`: what lan_mark_sealed answers ('ok' | 'ended' | 'fail'). `inner`: the
 * inner server, (url, init, entry of `passed`) -> Response. Every call is recorded in `calls` (rpc name and key id) and `passed` (inner server).
 */
export function harness({ sessions = new Map(), sealed = INSTANCE_ID, code, store, mark = () => 'ok', inner, lookup, time = vectors.time, log } = {}) {
  const calls = [];
  const passed = [];
  const logs = [];
  const clock = { wall: (time - 400) * 1000, mono: 0 };
  const fetch = async (url, init) => {
    const text = String(url);
    if (text.startsWith(`${REST}/rpc/`)) {
      const name = text.slice(`${REST}/rpc/`.length);
      const keyId = JSON.parse(init.body).p_key_id;
      calls.push(`${name} ${keyId}`);
      if (lookup) { const answer = await lookup(name, keyId); if (answer) return answer; }
      const session = sessions.get(keyId);
      if (name === 'lan_signing_key') return Response.json(session ? session.key : null);
      if (name === 'lan_session_key') return Response.json(session ? { key: session.key, sealed: session.sealed } : null);
      if (name === 'lan_mark_sealed') {
        const how = mark(keyId);
        if (how === 'fail') return new Response('{"message":"no"}', { status: 500 });
        if (how === 'ended' || !session) return Response.json(false);
        session.sealed = true;
        return Response.json(true);
      }
      return new Response('unknown rpc', { status: 404 });
    }
    // Read at once: the signer gives the body's memory back as soon as fetch has it. Large bodies are kept by length and hash only.
    const view = init.body ? Buffer.from(init.body.buffer, init.body.byteOffset, init.body.byteLength) : Buffer.alloc(0);
    const entry = { method: init.method, url: text.slice(INNER.length), headers: Object.fromEntries(new Headers(init.headers)),
      body: view.length <= 4 * MB ? Buffer.from(view) : null, length: view.length, sha: sha(view) };
    passed.push(entry);
    if (inner) return inner(text, init, entry);
    return new Response('{"ok":true}', { status: 200, headers: { 'content-type': 'application/json', 'x-request-id': 'inner-1', 'set-cookie': 'secret=1' } });
  };
  const handle = createSigner({ env: name => ENV[name], fetch, now: () => clock.wall, monotonic: () => clock.mono,
    ...(sealed ? { sealed: { instanceId: sealed, ...(code ? { code } : {}) } } : {}), ...(store ? { store } : {}), log: line => { logs.push(line); log?.(line); } });
  clock.mono = 400_000; // the service started 400 s before `time`, so a request 301 s old is outside the window, not before the start
  return { handle, calls, passed, logs, clock };
}

/** The answer as the phone sees it: a sealed one opened with the session's key, a plain one read as JSON. */
export async function answerOf(response, to) {
  const bytes = Buffer.from(await response.arrayBuffer());
  const type = response.headers.get('content-type') ?? '';
  if (type === 'application/octet-stream') {
    const opened = openAnswer(bytes, to);
    const code = opened.status === 200 ? null : JSON.parse(opened.body.toString('utf8')).code;
    return { sealed: true, status: opened.status, code, opened, http: response.status };
  }
  const code = type.startsWith('application/json') && bytes.length ? JSON.parse(bytes.toString('utf8')).code ?? null : null;
  return { sealed: false, status: response.status, code, bytes, http: response.status, headers: response.headers };
}
