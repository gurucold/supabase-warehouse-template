// The LAN signer's encrypted messages, "version 2" (WH-701 steps 1 and 2): the fixed vectors of the format (tests/fixtures/lan-v2-vectors.json,
// made without the signer's code) open and are refused as stated there, the key proof, the switch (off: both addresses answer as today and
// only lan_signing_key is asked), and the mark of a session that has sent an encrypted message (migration "sealed_sessions"): from then on
// no readable request under its key. The phone's side is tests/lan-signer-v2-helpers.mjs (node:crypto). No network.
import test from 'node:test';
import assert from 'node:assert/strict';
import { createSigner } from '../docker/lan-signer/signer.ts';
import {
  CLIENT, ENV, INSTANCE_ID, answerOf, deferred, harness, newRid, metaOf, pieceStream, requestPlain, ruleBody, seal, sealParts, sealedRequest, sha,
  signedRequest, vectors,
} from './lan-signer-v2-helpers.mjs';

const KEY = vectors.key;
const KEY_ID = vectors.keyId;
const T = vectors.time;
const to = rid => ({ key: KEY, keyId: KEY_ID, rid });
const live = (sealed = false) => new Map([[KEY_ID, { key: KEY, sealed }]]);
const byName = name => vectors.requests.find(r => r.name === name);
const until = async (check, label) => {
  for (let i = 0; i < 2000; i += 1) { if (check()) return; await new Promise(resolve => setImmediate(resolve)); }
  assert.fail(`never happened: ${label}`);
};

/** The envelope of a request vector: as given, or made from its rule and checked against the vector's length and SHA-256. */
function envelopeOf(r) {
  if (r.envelope) return Buffer.from(r.envelope, 'hex');
  const body = r.body !== undefined ? Buffer.from(r.body, 'hex') : ruleBody(r.bodyLength);
  const env = seal({ key: r.key, keyId: r.keyId, time: r.time, rid: r.rid, plain: requestPlain(r.meta, body) });
  assert.equal(env.length, r.envelopeLength, `${r.name}: length`);
  assert.equal(sha(env), r.envelopeSha256, `${r.name}: the helper does not make the vector's envelope`);
  return env;
}
const partsOf = r => sealParts({ key: r.key, keyId: r.keyId, time: r.time, rid: r.rid, plain: requestPlain(r.meta, r.body !== undefined ? Buffer.from(r.body, 'hex') : ruleBody(r.bodyLength)) });
const ridOf = env => env.length >= 45 ? env.subarray(29, 45).toString('hex') : null;

/** A readable request of version 1 under the vector's key, at the server's clock. */
const readable = (extra = {}) => signedRequest({ key: KEY, keyId: KEY_ID, seconds: T, ...extra });

test('every request vector opens: the inner server gets exactly its method, target, headers and body, and the answer is sealed to it', async () => {
  const s = harness({ sessions: live() });
  for (const r of vectors.requests) {
    const env = envelopeOf(r);
    const before = s.passed.length;
    const answer = await answerOf(await s.handle(sealedRequest(env)), to(r.rid));
    assert.equal(answer.sealed, true, r.name);
    assert.equal(answer.http, 200, r.name);
    assert.equal(answer.status, 200, r.name);
    assert.equal(answer.opened.time, T, `${r.name}: the answer carries the server's clock`);
    assert.equal(answer.opened.body.toString('utf8'), '{"ok":true}', r.name);
    assert.equal(answer.opened.headers['x-request-id'], 'inner-1', r.name);
    assert.equal(answer.opened.headers['content-type'], 'application/json', r.name);
    assert.equal(s.passed.length, before + 1, r.name);
    const got = s.passed.at(-1);
    assert.equal(got.method, r.method, r.name);
    assert.equal(got.url, r.target, r.name);
    assert.equal(got.sha, r.bodySha256, `${r.name}: body`);
    assert.equal(got.length, r.bodyLength, `${r.name}: body length`);
    const sent = Object.fromEntries(Object.entries(r.headers).filter(([, value]) => value !== ''));
    assert.deepEqual(got.headers, { ...sent, 'accept-encoding': 'identity', 'x-lan-client-addr': CLIENT }, `${r.name}: headers`);
  }
  assert.ok(s.logs.every(line => !line.includes('refused')), s.logs.join('\n'));
});

test('two answers to the same request are never sealed under one key: every answer has its own sid', async () => {
  const s = harness({ sessions: live() });
  const r = byName('one-chunk');
  const first = await answerOf(await s.handle(sealedRequest(envelopeOf(r))), to(r.rid));
  const second = await answerOf(await s.handle(sealedRequest(envelopeOf(r))), to(r.rid));
  assert.equal(first.status, 200);
  assert.deepEqual([second.sealed, second.status, second.code], [true, 403, 'lan_replayed']);
  assert.notEqual(first.opened.sid, second.opened.sid);
});

/** The broken vectors whose envelope is too long for the file, made here from the vectors they name (checked by SHA-256 when given). */
function brokenEnvelope(b) {
  const made = (() => {
    switch (b.name) {
      case 'five-bytes-after-a-full-chunk': return Buffer.concat([envelopeOf(byName('exactly-one-full-chunk')), Buffer.alloc(5)]);
      case 'meta-too-long': {
        const plain = Buffer.concat([Buffer.from([0, 0, 0x40, 0x01]), Buffer.alloc(20000, 0x78)]);
        return seal({ key: KEY, keyId: KEY_ID, time: b.time, rid: b.rid, plain });
      }
      case 'second-chunk-cut-off': { const p = partsOf(byName('two-chunks')); return Buffer.concat([p.header, p.chunks[0]]); }
      case 'second-chunk-changed': { const p = partsOf(byName('two-chunks')); const c1 = Buffer.from(p.chunks[1]); c1[0] ^= 1; return Buffer.concat([p.header, p.chunks[0], c1]); }
      case 'chunks-swapped': { const p = partsOf(byName('two-full-chunks')); return Buffer.concat([p.header, p.chunks[1], p.chunks[0]]); }
      case 'chunk-of-another-message': {
        const a = partsOf(byName('two-chunks'));
        const other = partsOf(byName('two-full-chunks'));
        return Buffer.concat([a.header, a.chunks[0], other.chunks[1]]);
      }
      default: return null;
    }
  })();
  if (b.envelope !== undefined) return Buffer.from(b.envelope, 'hex');
  assert.ok(made, `no way to make ${b.name}`);
  assert.equal(made.length, b.envelopeLength, `${b.name}: length`);
  if (b.envelopeSha256) assert.equal(sha(made), b.envelopeSha256, `${b.name}: the helper does not make the vector's envelope`);
  return made;
}

test('every broken request vector gets the refusal the file states, sealed or not as stated, and nothing reaches the inner server', async () => {
  for (const b of vectors.brokenRequests.filter(x => x.name !== 'sent-twice')) {
    const s = harness({ sessions: live() });
    const env = brokenEnvelope(b);
    const answer = await answerOf(await s.handle(sealedRequest(env)), to(ridOf(env)));
    assert.deepEqual({ status: answer.status, code: answer.code, sealed: answer.sealed }, b.expect, `${b.name}: ${b.how}`);
    assert.equal(s.passed.length, 0, `${b.name} reached the inner server`);
    assert.ok(!s.calls.some(call => call.startsWith('lan_mark_sealed')), `${b.name} marked the session`);
    if (!answer.sealed) assert.equal(answer.headers.get('cache-control'), 'no-store', b.name);
  }
});

test('a request sent twice is refused, sealed, the second time; a good chunk 0 counts its rid as used even when a later chunk is broken', async () => {
  const s = harness({ sessions: live() });
  const once = byName('one-chunk');
  assert.equal((await answerOf(await s.handle(sealedRequest(envelopeOf(once))), to(once.rid))).status, 200);
  const twice = await answerOf(await s.handle(sealedRequest(envelopeOf(once))), to(once.rid));
  assert.deepEqual({ status: twice.status, code: twice.code, sealed: twice.sealed }, vectors.brokenRequests.find(b => b.name === 'sent-twice').expect);
  const changed = brokenEnvelope(vectors.brokenRequests.find(b => b.name === 'second-chunk-changed'));
  const two = byName('two-chunks');
  assert.equal((await answerOf(await s.handle(sealedRequest(changed)), to(two.rid))).code, 'lan_seal');
  const after = await answerOf(await s.handle(sealedRequest(envelopeOf(two))), to(two.rid));
  assert.deepEqual([after.sealed, after.status, after.code], [true, 403, 'lan_replayed']);
  assert.equal(s.passed.length, 1, 'only the first one-chunk was passed on');
});

test('the key proof of version 2 is the vector\'s, covers the instance id, needs no inner server, and is refused for an unknown key', async () => {
  const p = vectors.proof;
  const s = harness({ sessions: live(), time: Number(p.serverTime) });
  const ask = headers => s.handle(new Request('http://lan-signer:9000/lan/2/proof', { headers: { 'x-lan-client-addr': CLIENT, 'x-lan-request-uri': '/lan/2/proof', ...headers } }));
  const ok = await ask(p.request.headers);
  assert.equal(ok.status, 200);
  assert.equal(ok.headers.get('x-lan-proof'), p.proof);
  assert.equal(ok.headers.get('x-lan-server-time'), p.serverTime);
  assert.equal(ok.headers.get('cache-control'), 'no-store');
  assert.equal((await ok.arrayBuffer()).byteLength, 0);
  const other = harness({ sessions: live(), time: Number(p.serverTime), sealed: '3d5b7f91-2c4e-4a60-8b72-94a6b8cad0e2' });
  const otherProof = await other.handle(new Request('http://lan-signer:9000/lan/2/proof', { headers: { 'x-lan-client-addr': CLIENT, 'x-lan-request-uri': '/lan/2/proof', ...p.request.headers } }));
  assert.notEqual(otherProof.headers.get('x-lan-proof'), p.proof, 'the proof does not cover the instance id');
  const unknown = await answerOf(await ask({ 'X-Lan-Key-Id': '7a1c2e90-5b3d-4f68-9a07-c1d2e3f40517', 'X-Lan-Challenge': p.challenge }), null);
  assert.deepEqual([unknown.sealed, unknown.status, unknown.code], [false, 403, 'lan_key_unknown']);
  const bad = await answerOf(await ask({ 'X-Lan-Key-Id': KEY_ID, 'X-Lan-Challenge': p.challenge.slice(2) }), null);
  assert.deepEqual([bad.status, bad.code], [403, 'lan_malformed']);
  assert.equal(s.passed.length, 0);
});

test('switched off: both addresses of version 2 answer 403 lan_not_signed as today, and only lan_signing_key is ever asked', async () => {
  const s = harness({ sessions: live(), sealed: null });
  const r = byName('one-chunk');
  const sealedAnswer = await answerOf(await s.handle(sealedRequest(envelopeOf(r))), null);
  assert.deepEqual([sealedAnswer.sealed, sealedAnswer.status, sealedAnswer.code], [false, 403, 'lan_not_signed']);
  const proof = await answerOf(await s.handle(new Request('http://lan-signer:9000/lan/2/proof',
    { headers: { 'x-lan-client-addr': CLIENT, 'x-lan-request-uri': '/lan/2/proof', ...vectors.proof.request.headers } })), null);
  assert.deepEqual([proof.status, proof.code], [403, 'lan_not_signed']);
  assert.equal(proof.headers.get('x-lan-proof'), null);
  const signed = await s.handle(readable());
  assert.equal(signed.status, 200);
  assert.match(signed.headers.get('x-lan-signature') ?? '', /^[0-9a-f]{64}$/);
  const challenge = 'c'.repeat(64);
  const config = await s.handle(new Request('http://lan-signer:9000/functions/v1/get-public-config', { headers: {
    'x-lan-client-addr': CLIENT, 'x-lan-request-uri': '/functions/v1/get-public-config', 'x-lan-key-id': KEY_ID, 'x-lan-challenge': challenge } }));
  assert.equal(config.status, 200);
  assert.match(config.headers.get('x-lan-proof') ?? '', /^[0-9a-f]{64}$/);
  assert.equal((await s.handle(new Request('http://127.0.0.1:9000/__health'))).status, 200);
  assert.deepEqual([...new Set(s.calls.map(call => call.split(' ')[0]))], ['lan_signing_key']);
  assert.equal(s.calls.length, 3);
  assert.deepEqual(s.passed.map(p => p.url), ['/rest/v1/goods', '/functions/v1/get-public-config']);
});

test('the instance id is taken in lower case only (the proof covers it as text)', () => {
  const make = instanceId => createSigner({ env: name => ENV[name], fetch: async () => new Response('null'), now: () => 0, sealed: { instanceId }, log: () => {} });
  assert.equal(typeof make(INSTANCE_ID), 'function');
  for (const id of [INSTANCE_ID.toUpperCase(), '3D5b7f91-2c4e-4a60-8b72-94a6b8cad0e1', ` ${INSTANCE_ID}`, INSTANCE_ID.replace(/-/g, ''), '']) {
    assert.throws(() => make(id), /instance id for the sealed messages is not a UUID/, JSON.stringify(id));
  }
});

// ---------------------------------------------------------------- step 2: the mark
test('the first accepted encrypted message marks the session, before it is passed on; from then on a readable request is refused, unsigned', async () => {
  const s = harness({ sessions: live() });
  assert.equal((await s.handle(readable())).status, 200, 'readable before');
  const r = byName('one-chunk');
  assert.equal((await answerOf(await s.handle(sealedRequest(envelopeOf(r))), to(r.rid))).status, 200);
  assert.deepEqual(s.calls.slice(1), [`lan_session_key ${KEY_ID}`, `lan_mark_sealed ${KEY_ID}`]);
  const e = byName('empty-body');
  assert.equal((await answerOf(await s.handle(sealedRequest(envelopeOf(e))), to(e.rid))).status, 200);
  assert.equal(s.calls.filter(call => call.startsWith('lan_mark_sealed')).length, 1, 'a marked session is not marked again');
  const passedBefore = s.passed.length;
  const refused = await s.handle(readable());
  const answer = await answerOf(refused, null);
  assert.deepEqual([answer.sealed, answer.status, answer.code], [false, 403, 'lan_sealed_only']);
  assert.equal(refused.headers.get('x-lan-signature'), null, 'the refusal is never signed');
  assert.equal(s.passed.length, passedBefore);
});

test('after a restart the database\'s mark holds: readable refused, encrypted passes without a new mark', async () => {
  const s = harness({ sessions: live(true) });
  const answer = await answerOf(await s.handle(readable()), null);
  assert.deepEqual([answer.status, answer.code], [403, 'lan_sealed_only']);
  const r = byName('one-chunk');
  assert.equal((await answerOf(await s.handle(sealedRequest(envelopeOf(r))), to(r.rid))).status, 200);
  assert.ok(!s.calls.some(call => call.startsWith('lan_mark_sealed')));
});

test('a refused encrypted message marks nothing: the session stays readable', async () => {
  const s = harness({ sessions: live() });
  for (const name of ['time-too-old', 'target-not-canonical', 'token-of-another-session', 'ciphertext-changed']) {
    const b = vectors.brokenRequests.find(x => x.name === name);
    const env = Buffer.from(b.envelope, 'hex');
    assert.equal((await answerOf(await s.handle(sealedRequest(env)), to(ridOf(env)))).code, b.expect.code, name);
  }
  assert.ok(!s.calls.some(call => call.startsWith('lan_mark_sealed')));
  assert.equal((await s.handle(readable())).status, 200);
});

test('two first messages at once: both wait for the mark, nothing is passed on before it, both pass, and the readable way is closed', async () => {
  const gate = deferred();
  let marks = 0;
  const s = harness({ sessions: live(), lookup: async name => { if (name === 'lan_mark_sealed') { marks += 1; await gate.promise; } return null; } });
  const a = byName('one-chunk');
  const b = byName('empty-body');
  const first = s.handle(sealedRequest(envelopeOf(a)));
  const second = s.handle(sealedRequest(envelopeOf(b)));
  await until(() => marks === 2, 'both messages ask for the mark');
  assert.equal(s.passed.length, 0, 'passed on before the mark was written');
  gate.resolve();
  const answers = [await answerOf(await first, to(a.rid)), await answerOf(await second, to(b.rid))];
  assert.deepEqual(answers.map(x => [x.sealed, x.status]), [[true, 200], [true, 200]]);
  assert.equal(s.passed.length, 2);
  assert.equal((await answerOf(await s.handle(readable()), null)).code, 'lan_sealed_only');
});

test('a lookup that still says "not sealed" does not open the readable way once this service took an encrypted message', async () => {
  // The database's answer is stale (its mark not seen yet): the service's own memory of the mark decides.
  const s = harness({ sessions: live(), lookup: async name => name === 'lan_session_key' ? Response.json({ key: KEY, sealed: false }) : null });
  const r = byName('one-chunk');
  assert.equal((await answerOf(await s.handle(sealedRequest(envelopeOf(r))), to(r.rid))).status, 200);
  assert.equal((await answerOf(await s.handle(readable()), null)).code, 'lan_sealed_only');
  const proof = await answerOf(await s.handle(new Request('http://lan-signer:9000/functions/v1/get-public-config', { headers: {
    'x-lan-client-addr': CLIENT, 'x-lan-request-uri': '/functions/v1/get-public-config', 'x-lan-key-id': KEY_ID, 'x-lan-challenge': 'd'.repeat(64) } })), null);
  assert.deepEqual([proof.status, proof.code], [403, 'lan_sealed_only']);
  assert.equal(s.passed.length, 1);
});

test('a readable request whose key was looked up before the first encrypted message is refused when its body has come', async () => {
  const s = harness({ sessions: live() });
  const body = Buffer.from('{"p_note":"crates"}');
  const source = pieceStream([body], { stall: true });
  const pending = s.handle(readable({ method: 'POST', target: '/rest/v1/rpc/save_goods', body: source.stream, bodyHash: sha(body), contentLength: body.length,
    headers: { 'content-type': 'application/json' } }));
  await until(() => source.pulled === 1, 'the readable request reads its body');
  const r = byName('one-chunk');
  assert.equal((await answerOf(await s.handle(sealedRequest(envelopeOf(r))), to(r.rid))).status, 200);
  source.end();
  const answer = await answerOf(await pending, null);
  assert.deepEqual([answer.sealed, answer.status, answer.code], [false, 403, 'lan_sealed_only']);
  assert.deepEqual(s.passed.map(p => p.url), [r.target]);
});

test('a mark that cannot be written refuses that message (sealed 503 lan_state) and nothing falls back; an ended session is not known', async () => {
  const failing = harness({ sessions: live(), mark: () => 'fail' });
  const r = byName('one-chunk');
  const answer = await answerOf(await failing.handle(sealedRequest(envelopeOf(r))), to(r.rid));
  assert.deepEqual([answer.sealed, answer.status, answer.code], [true, 503, 'lan_state']);
  assert.equal(failing.passed.length, 0);
  assert.ok(failing.logs.some(line => /a session could not be marked/.test(line)), failing.logs.join('\n'));
  assert.equal((await answerOf(await failing.handle(readable()), null)).code, 'lan_sealed_only', 'the readable way stays closed after a failed mark');

  const ended = harness({ sessions: live(), mark: () => 'ended' });
  const gone = await answerOf(await ended.handle(sealedRequest(envelopeOf(r))), to(r.rid));
  assert.deepEqual([gone.sealed, gone.status, gone.code], [false, 403, 'lan_key_unknown']);
  assert.equal(ended.passed.length, 0);
});

test('the exempt identity proof is refused for a marked session and given for an unmarked one', async () => {
  const ask = s => s.handle(new Request('http://lan-signer:9000/functions/v1/get-public-config', { headers: {
    'x-lan-client-addr': CLIENT, 'x-lan-request-uri': '/functions/v1/get-public-config', 'x-lan-key-id': KEY_ID, 'x-lan-challenge': 'e'.repeat(64) } }));
  const marked = harness({ sessions: live(true) });
  const refused = await ask(marked);
  const answer = await answerOf(refused, null);
  assert.deepEqual([answer.status, answer.code], [403, 'lan_sealed_only']);
  assert.equal(refused.headers.get('x-lan-proof'), null);
  assert.equal(marked.passed.length, 0);
  const open = harness({ sessions: live(false) });
  const given = await ask(open);
  assert.equal(given.status, 200);
  assert.match(given.headers.get('x-lan-proof') ?? '', /^[0-9a-f]{64}$/);
  // The plain configuration, without key and challenge, stays as it is.
  const plainConfig = await marked.handle(new Request('http://lan-signer:9000/functions/v1/get-public-config', { headers: { 'x-lan-client-addr': CLIENT, 'x-lan-request-uri': '/functions/v1/get-public-config' } }));
  assert.equal(plainConfig.status, 200);
});

test('a forged readable request under a marked session\'s key is refused lan_sealed_only before its body or signature counts', async () => {
  const body = Buffer.alloc(256 * 1024, 1);
  const marked = harness({ sessions: live(true) });
  const forged = await answerOf(await marked.handle(readable({ method: 'POST', target: '/rest/v1/rpc/save_goods', body, signature: '0'.repeat(64) })), null);
  assert.deepEqual([forged.sealed, forged.status, forged.code], [false, 403, 'lan_sealed_only']);
  assert.equal(marked.passed.length, 0);
  const open = harness({ sessions: live(false) });
  const plainForged = await answerOf(await open.handle(readable({ method: 'POST', target: '/rest/v1/rpc/save_goods', body, signature: '0'.repeat(64) })), null);
  assert.deepEqual([plainForged.status, plainForged.code], [403, 'lan_signature']);
});

test('a sealed request with a body under GET or HEAD is malformed; under POST the same body passes', async () => {
  const s = harness({ sessions: live() });
  for (const method of ['GET', 'HEAD', 'POST']) {
    const rid = newRid();
    const env = seal({ key: KEY, keyId: KEY_ID, time: T, rid, plain: requestPlain(metaOf(method, '/rest/v1/items', { accept: 'application/json' }), Buffer.from('x')) });
    const answer = await answerOf(await s.handle(sealedRequest(env)), to(rid));
    if (method === 'POST') assert.deepEqual([answer.sealed, answer.status], [true, 200]);
    else assert.deepEqual([answer.sealed, answer.status, answer.code], [false, 403, 'lan_malformed'], method);
  }
  assert.deepEqual(s.passed.map(p => p.method), ['POST']);
});

// ---------------------------------------------------------------- step 3: condition 8 (WH-814 no. 1, a135906) and the switch turned off
test('condition 8: a session marked while its exempt identity proof is on its way gets no proof; the answer is the unsigned refusal', async () => {
  // The exempt request has passed its first question (not sealed) and waits for the inner server; meanwhile a sealed message of the same session
  // is accepted. The proof is asked again right before it is signed, so the readable way does not reopen for an app that got it.
  const gate = deferred();
  const s = harness({ sessions: live(), inner: async (url, init, entry) => {
    if (entry.url === '/functions/v1/get-public-config') await gate.promise;
    return Response.json({ ok: true }, { headers: { 'x-request-id': 'inner-1' } });
  } });
  const pending = s.handle(new Request('http://lan-signer:9000/functions/v1/get-public-config', { headers: {
    'x-lan-client-addr': CLIENT, 'x-lan-request-uri': '/functions/v1/get-public-config', 'x-lan-key-id': KEY_ID, 'x-lan-challenge': 'f'.repeat(64) } }));
  await until(() => s.passed.length === 1, 'the exempt request reached the inner server');
  const r = byName('one-chunk');
  assert.equal((await answerOf(await s.handle(sealedRequest(envelopeOf(r))), to(r.rid))).status, 200, 'the sealed message is accepted in the gap');
  gate.resolve();
  const response = await pending;
  assert.equal(response.headers.get('x-lan-proof'), null, 'no version 1 proof for a session that has sent an encrypted message');
  assert.equal(response.headers.get('x-lan-server-time'), null);
  const answer = await answerOf(response, null);
  assert.deepEqual([answer.sealed, answer.status, answer.code], [false, 403, 'lan_sealed_only']);
  // Without the sealed message in the gap the same request gets its proof (the first question alone does not refuse it).
  const open = harness({ sessions: live() });
  const given = await open.handle(new Request('http://lan-signer:9000/functions/v1/get-public-config', { headers: {
    'x-lan-client-addr': CLIENT, 'x-lan-request-uri': '/functions/v1/get-public-config', 'x-lan-key-id': KEY_ID, 'x-lan-challenge': 'f'.repeat(64) } }));
  assert.equal(given.status, 200);
  assert.match(given.headers.get('x-lan-proof') ?? '', /^[0-9a-f]{64}$/);
});

test('encryption turned off: a session the database marked as sealed is served readable again, signed, and gets its exempt proof', async () => {
  // `lan.sh encryption off` starts the signer without `sealed`; a phone that used the encryption then comes back over version 1 (after one contact
  // over the internet), and must not be locked out by the mark of the encrypted time.
  const s = harness({ sessions: live(true), sealed: null });
  const signed = await s.handle(readable());
  assert.equal(signed.status, 200);
  assert.match(signed.headers.get('x-lan-signature') ?? '', /^[0-9a-f]{64}$/);
  const proof = await s.handle(new Request('http://lan-signer:9000/functions/v1/get-public-config', { headers: {
    'x-lan-client-addr': CLIENT, 'x-lan-request-uri': '/functions/v1/get-public-config', 'x-lan-key-id': KEY_ID, 'x-lan-challenge': 'a'.repeat(64) } }));
  assert.equal(proof.status, 200);
  assert.match(proof.headers.get('x-lan-proof') ?? '', /^[0-9a-f]{64}$/);
  assert.deepEqual(s.passed.map(p => p.url), ['/rest/v1/goods', '/functions/v1/get-public-config']);
  // The same session with the encryption on: readable refused, as before.
  const on = harness({ sessions: live(true) });
  assert.equal((await answerOf(await on.handle(readable()), null)).code, 'lan_sealed_only');
});
