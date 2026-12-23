// The memory of the LAN signer (WH-701, condition 7): whatever is sent to it, by phones or by strangers, it stays within its container. The key
// is looked up before a body is read; bodies wait in two rooms (120 MB arriving, 160 MB passed on), at most 32 waiting and 6 of one session,
// 10 s at most; an upload has 2 minutes and must keep pace after 20 s; an unproved sender's sealed body is read for 4 MB at most and only 8
// refused bodies are read away at once; wrong lengths are malformed; and no refusal keeps any room. Also the two container settings. The
// signer runs in-process with stand-ins at its network edge (tests/lan-signer-v2-helpers.mjs). No network, no Docker.
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { ARRIVING_BYTES, PASSING_BYTES, MAX_WAITING, MAX_WAITING_OF_SESSION, UPLOAD_WAIT_MS, UPLOAD_LIMIT_MS, UPLOAD_GRACE_MS, DISCARD_UNKNOWN_BYTES,
  MAX_DISCARDING } from '../docker/lan-signer/signer.ts';
import {
  MB, answerOf, deferred, harness, metaOf, newRid, pieceStream, requestHeader, requestPlain, sameBytes, seal, sealedRequest, sha, signedRequest, vectors,
} from './lan-signer-v2-helpers.mjs';

const T = vectors.time;
const sessionOf = n => ({ keyId: `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`, key: createHash('sha256').update(`key ${n}`).digest('hex') });
const sessionsOf = (count, sealed = false) => new Map(Array.from({ length: count }, (_, i) => { const s = sessionOf(i + 1); return [s.keyId, { key: s.key, sealed }]; }));
const settle = promise => { const box = { done: false }; box.promise = promise.then(value => { box.done = true; box.value = value; return value; }); return box; };
const until = async (check, label, rounds = 3000) => {
  for (let i = 0; i < rounds; i += 1) { if (check()) return; await new Promise(resolve => setImmediate(resolve)); }
  assert.fail(`never happened: ${label}`);
};
const ticks = async (n = 200) => { for (let i = 0; i < n; i += 1) await new Promise(resolve => setImmediate(resolve)); };

/** A readable upload of session `n` that declares `declared` bytes, hands out `pieces` and then waits until `end()` (or is complete). */
function upload(s, n, declared, pieces, { stall = true, signedBody } = {}) {
  const who = sessionOf(n);
  const source = pieceStream(pieces, { stall });
  const body = signedBody ?? Buffer.concat(pieces);
  const answer = settle(s.handle(signedRequest({ key: who.key, keyId: who.keyId, seconds: T, method: 'POST', target: '/storage/v1/object/grn-images/a.jpg',
    body: source.stream, bodyHash: sha(body), contentLength: declared, headers: { 'content-type': 'image/jpeg' } })));
  return { source, answer, who };
}
const codeOf = async box => { const a = await answerOf(await box.promise, null); return [a.status, a.code]; };

test('the limits are the ones the card states', () => {
  assert.deepEqual([ARRIVING_BYTES, PASSING_BYTES, MAX_WAITING, MAX_WAITING_OF_SESSION, UPLOAD_WAIT_MS, UPLOAD_LIMIT_MS, UPLOAD_GRACE_MS, DISCARD_UNKNOWN_BYTES, MAX_DISCARDING],
    [120 * MB, 160 * MB, 32, 6, 10_000, 120_000, 20_000, 4 * MB, 8]);
});

test('the key is looked up before any of the body is read, readable and sealed; an unknown key\'s body is read away, not kept', async () => {
  let pulledAtLookup = [];
  const sources = [];
  const s = harness({ sessions: sessionsOf(1), lookup: async () => { pulledAtLookup.push(sources.at(-1).pulled); return null; } });
  const stranger = sessionOf(99);
  const v1 = pieceStream(sameBytes(2 * MB));
  sources.push(v1);
  const refused = await answerOf(await s.handle(signedRequest({ key: stranger.key, keyId: stranger.keyId, seconds: T, method: 'POST', target: '/rest/v1/rpc/x',
    body: v1.stream, bodyHash: sha(Buffer.alloc(0)), contentLength: 2 * MB })), null);
  assert.deepEqual([refused.status, refused.code], [403, 'lan_key_unknown']);
  assert.equal(v1.bytes, 2 * MB, 'the readable body is read away to its end so gateway-lan can send the refusal');
  const rid = newRid();
  const sealed = pieceStream([requestHeader(stranger.keyId, T, rid), ...sameBytes(MB)]);
  sources.push(sealed);
  const answer = await answerOf(await s.handle(sealedRequest(sealed.stream, { contentLength: null })), null);
  assert.deepEqual([answer.sealed, answer.status, answer.code], [false, 403, 'lan_key_unknown']);
  assert.deepEqual(pulledAtLookup, [0, 1], 'readable: nothing read; sealed: the 45 bytes of the header only');
  assert.equal(s.passed.length, 0);
});

test('an unproved sender\'s sealed body is read for 4 MB at most and then cut off; a proved sender\'s refused body is read to its end', async () => {
  const s = harness({ sessions: sessionsOf(1) });
  const stranger = sessionOf(99);
  const unknown = pieceStream([requestHeader(stranger.keyId, T, newRid()), ...sameBytes(12 * MB, 64 * 1024)]);
  const a = await answerOf(await s.handle(sealedRequest(unknown.stream, { contentLength: null })), null);
  assert.deepEqual([a.status, a.code], [403, 'lan_key_unknown']);
  assert.ok(unknown.bytes <= 45 + 4 * MB + 64 * 1024, `read ${unknown.bytes}`);
  assert.ok(unknown.bytes >= 4 * MB, `read ${unknown.bytes}`);
  assert.equal(unknown.cancelled, true);
  // A live key, but chunk 0 does not open: not proved either.
  const who = sessionOf(1);
  const garbage = pieceStream([requestHeader(who.keyId, T, newRid()), ...sameBytes(12 * MB, 64 * 1024)]);
  const g = await answerOf(await s.handle(sealedRequest(garbage.stream, { contentLength: null })), null);
  assert.deepEqual([g.sealed, g.status, g.code], [false, 403, 'lan_seal']);
  assert.ok(garbage.bytes <= 45 + 1048592 + 17 + 4 * MB + 64 * 1024, `read ${garbage.bytes}`);
  assert.equal(garbage.cancelled, true);
  // Proved (chunk 0 opens) but too old: the sealed refusal comes after the whole request was read.
  const rid = newRid();
  const old = seal({ key: who.key, keyId: who.keyId, time: T - 301, rid, plain: requestPlain(metaOf('POST', '/storage/v1/object/x'), Buffer.alloc(6 * MB, 3)) });
  const proved = pieceStream(sameBytes(old.length, 64 * 1024).map((piece, i) => old.subarray(i * 64 * 1024, i * 64 * 1024 + piece.length)));
  const p = await answerOf(await s.handle(sealedRequest(proved.stream, { contentLength: old.length })), { ...who, rid });
  assert.deepEqual([p.sealed, p.status, p.code], [true, 403, 'lan_time']);
  assert.equal(proved.bytes, old.length);
});

test('at most 8 refused bodies are read away at once; the next one is cut off at once, and the count comes back', async () => {
  const s = harness({ sessions: sessionsOf(1) });
  const stranger = sessionOf(99);
  const open = Array.from({ length: MAX_DISCARDING }, () => {
    const source = pieceStream([requestHeader(stranger.keyId, T, newRid()), Buffer.alloc(1024)], { stall: true });
    return { source, answer: settle(s.handle(sealedRequest(source.stream, { contentLength: null }))) };
  });
  await until(() => open.every(o => o.source.asked >= 3), 'eight bodies are being read away');
  const ninth = pieceStream([requestHeader(stranger.keyId, T, newRid()), Buffer.alloc(1024)], { stall: true });
  const cut = await answerOf(await s.handle(sealedRequest(ninth.stream, { contentLength: null })), null);
  assert.deepEqual([cut.status, cut.code], [403, 'lan_key_unknown']);
  assert.equal(ninth.cancelled, true);
  assert.ok(open.every(o => !o.answer.done), 'the eight are still being read');
  for (const o of open) o.source.end();
  for (const o of open) assert.deepEqual(await codeOf(o.answer), [403, 'lan_key_unknown']);
  const tenth = pieceStream([requestHeader(stranger.keyId, T, newRid()), ...sameBytes(MB, 64 * 1024)]);
  await answerOf(await s.handle(sealedRequest(tenth.stream, { contentLength: null })), null);
  assert.equal(tenth.bytes, 45 + MB, 'read away again once the others are done');
  assert.equal(tenth.cancelled, false);
});

test('waiting for room: 6 of one session and 32 in all; the rest is refused 503 lan_busy at once, the waiting ones after 10 s', async t => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const s = harness({ sessions: sessionsOf(40) });
  // Session 1 takes the whole arriving room: 50 + 50 + 20 MB.
  const fillers = [50, 50, 20].map(size => upload(s, 1, size * MB, [Buffer.alloc(1)]));
  await until(() => fillers.every(f => f.source.asked >= 2), 'the fillers have their room');
  const own = Array.from({ length: MAX_WAITING_OF_SESSION }, () => upload(s, 2, MB, [Buffer.alloc(MB)], { stall: false }));
  await until(() => own.every(w => w.source.pulled === 1), 'session 2 waits six times');
  const seventh = upload(s, 2, MB, [Buffer.alloc(MB)], { stall: false });
  assert.deepEqual(await codeOf(seventh.answer), [503, 'lan_busy']);
  const others = Array.from({ length: MAX_WAITING - MAX_WAITING_OF_SESSION }, (_, i) => upload(s, 3 + i, MB, [Buffer.alloc(MB)], { stall: false }));
  await until(() => others.every(w => w.source.pulled === 1), 'twenty-six more sessions wait');
  const over = upload(s, 39, MB, [Buffer.alloc(MB)], { stall: false });
  assert.deepEqual(await codeOf(over.answer), [503, 'lan_busy']);
  const waiting = [...own, ...others];
  assert.ok(waiting.every(w => !w.answer.done), 'the 32 still wait');
  t.mock.timers.tick(UPLOAD_WAIT_MS - 1);
  await ticks();
  assert.ok(waiting.every(w => !w.answer.done), 'nobody gives up before 10 s');
  t.mock.timers.tick(1);
  for (const w of waiting) assert.deepEqual(await codeOf(w.answer), [503, 'lan_busy']);
  for (const f of fillers) f.source.end();
  for (const f of fillers) await f.answer.promise;
});

test('a waiting upload gets the room as soon as it is given back, and goes through', async () => {
  const s = harness({ sessions: sessionsOf(3) });
  const fillers = [50, 50, 20].map(size => upload(s, 1, size * MB, [Buffer.alloc(1)]));
  await until(() => fillers.every(f => f.source.asked >= 2), 'the fillers have their room');
  const body = Buffer.alloc(MB, 5);
  const waiter = upload(s, 2, MB, [body], { stall: false });
  await until(() => waiter.source.pulled === 1, 'the waiter reads its first piece');
  await ticks();
  assert.equal(waiter.answer.done, false);
  fillers[2].source.end();
  const a = await answerOf(await waiter.answer.promise, null);
  assert.equal(a.status, 200);
  assert.ok(s.passed.some(p => p.sha === sha(body)));
  for (const f of fillers.slice(0, 2)) f.source.end();
  for (const f of fillers) await f.answer.promise;
});

test('an upload must keep pace after 20 s: refused 503 lan_busy when it falls behind, and cut off', async t => {
  let now = 0;
  t.mock.method(performance, 'now', () => now);
  t.mock.timers.enable({ apis: ['setInterval'] });
  const s = harness({ sessions: sessionsOf(1) });
  const idle = upload(s, 1, 10 * MB, []);
  const behind = upload(s, 1, 10 * MB, [Buffer.alloc(MB)]);
  await until(() => idle.source.asked >= 1 && behind.source.asked >= 2, 'both are reading');
  const at = async ms => { now = ms; t.mock.timers.tick(1000); await ticks(); };
  await at(UPLOAD_GRACE_MS);
  assert.equal(idle.answer.done, false, 'nothing is asked before 20 s');
  await at(UPLOAD_GRACE_MS + 1000);
  assert.deepEqual(await codeOf(idle.answer), [503, 'lan_busy']);
  assert.equal(idle.source.cancelled, true);
  await at(30_000); // 10 % of the time after the grace, 10 % of the body
  assert.equal(behind.answer.done, false, 'one that keeps pace goes on');
  await at(31_000);
  assert.deepEqual(await codeOf(behind.answer), [503, 'lan_busy']);
  assert.equal(behind.source.cancelled, true);
  assert.equal(s.passed.length, 0);
});

test('an upload has 2 minutes in all, also when it keeps pace', async t => {
  let now = 0;
  t.mock.method(performance, 'now', () => now);
  t.mock.timers.enable({ apis: ['setInterval'] });
  const s = harness({ sessions: sessionsOf(1) });
  const nearly = upload(s, 1, 10 * MB, [...sameBytes(10 * MB - 1)]);
  // No length given: nothing to keep pace with, so only the 2 minutes end it.
  const unsized = upload(s, 1, null, [Buffer.alloc(1)]);
  await until(() => nearly.source.pulled === 10 && unsized.source.asked >= 2, 'all but one byte has come');
  now = UPLOAD_LIMIT_MS - 1000; t.mock.timers.tick(1000); await ticks();
  assert.equal(nearly.answer.done, false);
  assert.equal(unsized.answer.done, false);
  now = UPLOAD_LIMIT_MS; t.mock.timers.tick(1000);
  assert.deepEqual(await codeOf(nearly.answer), [503, 'lan_busy']);
  assert.deepEqual(await codeOf(unsized.answer), [503, 'lan_busy']);
  assert.equal(nearly.source.cancelled, true);
  assert.equal(unsized.source.cancelled, true);
});

test('wrong lengths of a sealed request are malformed: not chunk-shaped, more or less than sent; none is a 500', async () => {
  const s = harness({ sessions: sessionsOf(1) });
  const who = sessionOf(1);
  const make = () => { const rid = newRid(); return { rid, env: seal({ key: who.key, keyId: who.keyId, time: T, rid, plain: requestPlain(metaOf('POST', '/rest/v1/rpc/x'), Buffer.from('{"a":1}')) }) }; };
  const shapeless = make();
  const before = s.calls.length;
  const notChunk = await answerOf(await s.handle(sealedRequest(shapeless.env, { contentLength: 45 + 10 })), null);
  assert.deepEqual([notChunk.sealed, notChunk.status, notChunk.code], [false, 403, 'lan_malformed']);
  assert.equal(s.calls.length, before, 'refused before the key lookup');
  for (const [label, delta] of [['more', 50 * MB], ['more by a chunk', 1048592], ['less', -40], ['less by one', -1], ['more by one', 1]]) {
    const m = make();
    const answer = await answerOf(await s.handle(sealedRequest(m.env, { contentLength: m.env.length + delta })), { ...who, rid: m.rid });
    assert.deepEqual([answer.sealed, answer.status, answer.code], [false, 403, 'lan_malformed'], label);
  }
  const fine = make();
  assert.equal((await answerOf(await s.handle(sealedRequest(fine.env)), { ...who, rid: fine.rid })).status, 200);
  const none = make();
  assert.equal((await answerOf(await s.handle(sealedRequest(none.env, { contentLength: null })), { ...who, rid: none.rid })).status, 200);
  assert.equal(s.passed.length, 2);
  assert.ok(!s.logs.some(line => /internal error/.test(line)), s.logs.join('\n'));
});

test('nothing is held after any refusal: the rooms take exactly their size again afterwards', async () => {
  const gate = deferred();
  let stallInner = false;
  const held = [];
  const s = harness({
    sessions: sessionsOf(30),
    mark: keyId => keyId === sessionOf(20).keyId ? 'fail' : 'ok',
    inner: async (url, init, bytes) => {
      if (url.endsWith('/throws')) throw new TypeError('fetch failed');
      if (url.endsWith('/huge')) return new Response(new Uint8Array(10), { headers: { 'content-length': String(60 * MB) } });
      if (stallInner) { held.push(bytes.length); await gate.promise; }
      return new Response('{"ok":true}', { headers: { 'content-type': 'application/json' } });
    },
  });
  const who = sessionOf(1);
  const v1 = (extra) => s.handle(signedRequest({ key: who.key, keyId: who.keyId, seconds: T, method: 'POST', target: '/rest/v1/rpc/x', ...extra }));
  const body = Buffer.alloc(2 * MB, 9);
  const refusals = [
    ['readable, unknown key', () => s.handle(signedRequest({ ...sessionOf(99), seconds: T, method: 'POST', target: '/rest/v1/rpc/x', body })), 'lan_key_unknown'],
    ['readable, forged', () => v1({ body, signature: '0'.repeat(64) }), 'lan_signature'],
    ['readable, too old', () => s.handle(signedRequest({ ...who, seconds: T - 301, method: 'POST', target: '/rest/v1/rpc/x', body })), 'lan_time'],
    ['readable, declared too large', () => v1({ body: Buffer.alloc(10), contentLength: 60 * MB }), 'lan_body_too_large'],
    ['readable, more than declared', () => v1({ body, contentLength: MB }), 'lan_body_too_large'],
    ['readable, inner server fails', () => s.handle(signedRequest({ ...who, seconds: T, method: 'POST', target: '/rest/v1/rpc/throws', body })), 'lan_upstream'],
    ['readable, answer too large', () => s.handle(signedRequest({ ...who, seconds: T, method: 'GET', target: '/rest/v1/huge' })), 'lan_answer_too_large'],
    ['readable, body breaks off', () => { const src = pieceStream([Buffer.alloc(MB)], { stall: true }); setImmediate(() => setImmediate(() => src.fail())); return v1({ body: src.stream, bodyHash: sha(body), contentLength: 2 * MB }); }, 'lan_body_too_large'],
  ];
  const sealedOf = (n, { time = T, method = 'POST', target = '/rest/v1/rpc/x', payload = body } = {}) => {
    const p = sessionOf(n); const rid = newRid();
    return { rid, to: { ...p, rid }, env: seal({ key: p.key, keyId: p.keyId, time, rid, plain: requestPlain(metaOf(method, target), payload) }) };
  };
  const first = sealedOf(2);
  const sealedRefusals = [
    ['sealed, unknown key', () => { const m = sealedOf(99); return [s.handle(sealedRequest(m.env)), null]; }, 'lan_key_unknown'],
    ['sealed, wrong seal', () => { const m = sealedOf(3); m.env[60] ^= 1; return [s.handle(sealedRequest(m.env)), null]; }, 'lan_seal'],
    ['sealed, too old', () => { const m = sealedOf(4, { time: T - 301 }); return [s.handle(sealedRequest(m.env)), m.to]; }, 'lan_time'],
    ['sealed, first time', () => [s.handle(sealedRequest(first.env)), first.to], null],
    ['sealed, replayed', () => [s.handle(sealedRequest(first.env)), first.to], 'lan_replayed'],
    ['sealed, cut', () => { const m = sealedOf(5); return [s.handle(sealedRequest(m.env.subarray(0, m.env.length - 1), { contentLength: null })), null]; }, 'lan_seal'],
    ['sealed, inflated length', () => { const m = sealedOf(6); return [s.handle(sealedRequest(m.env, { contentLength: m.env.length + 40 * MB })), null]; }, 'lan_malformed'],
    ['sealed, understated length', () => { const m = sealedOf(7); return [s.handle(sealedRequest(m.env, { contentLength: m.env.length - 100 })), null]; }, 'lan_malformed'],
    ['sealed, GET with a body', () => { const m = sealedOf(8, { method: 'GET' }); return [s.handle(sealedRequest(m.env)), null]; }, 'lan_malformed'],
    ['sealed, declared too large', () => { const m = sealedOf(9); return [s.handle(sealedRequest(m.env, { contentLength: 60 * MB })), null]; }, 'lan_body_too_large'],
    ['sealed, mark not writable', () => { const m = sealedOf(20); return [s.handle(sealedRequest(m.env)), m.to]; }, 'lan_state'],
    ['sealed, inner server fails', () => { const m = sealedOf(10, { target: '/rest/v1/rpc/throws' }); return [s.handle(sealedRequest(m.env)), m.to]; }, 'lan_upstream'],
    ['sealed, answer too large', () => { const m = sealedOf(11, { method: 'GET', target: '/rest/v1/huge', payload: Buffer.alloc(0) }); return [s.handle(sealedRequest(m.env)), m.to]; }, 'lan_answer_too_large'],
  ];
  for (const [label, send, code] of refusals) assert.equal((await answerOf(await send(), null)).code, code, label);
  for (const [label, send, code] of sealedRefusals) {
    const [pending, recipient] = send();
    assert.equal((await answerOf(await pending, recipient)).code, code, label);
  }

  // Arriving: 50 + 50 + 20 MB take the room exactly; one byte more waits.
  const fillers = [[21, 50], [22, 50], [23, 20]].map(([n, size]) => upload(s, n, size * MB, [Buffer.alloc(1)]));
  await until(() => fillers.every(f => f.source.asked >= 2), 'the arriving room has 120 MB free again', 5000);
  const oneMore = upload(s, 24, 1, [Buffer.alloc(1)], { stall: false });
  await until(() => oneMore.source.pulled === 1, 'one more reads its first piece');
  await ticks();
  assert.equal(oneMore.source.asked, 1, 'the arriving room is really full');
  for (const f of fillers) f.source.end();
  for (const f of fillers) assert.equal((await answerOf(await f.answer.promise, null)).status, 200);
  assert.equal((await answerOf(await oneMore.answer.promise, null)).status, 200);

  // Passed on: 50 MB and 30 MB, each counted twice, take the 160 MB exactly while the inner server holds them.
  stallInner = true;
  const big = [[25, 50], [26, 30]].map(([n, size]) => { const bytes = Buffer.alloc(size * MB, n); return upload(s, n, bytes.length, sameBytes(bytes.length).map(() => bytes.subarray(0, MB)), { stall: false, signedBody: bytes }); });
  await until(() => held.length === 2, 'the passing room has 160 MB free again', 20000);
  const small = Buffer.from('x');
  const third = upload(s, 27, 1, [small], { stall: false });
  await ticks(300);
  assert.equal(held.length, 2, 'the passing room is really full');
  gate.resolve();
  for (const b of big) assert.equal((await answerOf(await b.answer.promise, null)).status, 200);
  assert.equal((await answerOf(await third.answer.promise, null)).status, 200);
});

test('the lan-signer container gives freed memory back and limits its connections\' kernel buffers (docker-compose.yml)', () => {
  const compose = readFileSync(new URL('../docker/docker-compose.yml', import.meta.url), 'utf8');
  const start = compose.indexOf('\n  lan-signer:\n');
  assert.ok(start > 0);
  const end = compose.slice(start + 1).search(/\n {2}[a-z][a-z0-9-]*:\n/);
  const service = compose.slice(start, start + 1 + end);
  assert.match(service, /\n {4}sysctls:\n {6}net\.ipv4\.tcp_rmem: "4096 131072 262144"\n {6}net\.ipv4\.tcp_wmem: "4096 16384 262144"\n/);
  assert.match(service, /\n {6}MALLOC_MMAP_THRESHOLD_: "65536"\n/);
  assert.match(service, /\n {10}memory: 512M\n/);
  // Only this container: no other service sets them.
  const rest = compose.slice(0, start) + compose.slice(start + 1 + end);
  assert.doesNotMatch(rest, /tcp_rmem|tcp_wmem|MALLOC_MMAP_THRESHOLD_/);
});
