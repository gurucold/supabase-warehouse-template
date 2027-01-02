// The LAN signer's sealed code sign-in, POST /lan/2/code (WH-701 step 3, 79f4b1a; product WH-701-format.md section 8 and amendments 2 and 3): the
// phone's side is written in tests/lan-signer-v2-helpers.mjs from the format with node:crypto, the server's key is the real server-key.ts, the inner
// server (the break-glass function) is a stand-in at the network edge. What passes, what is refused and how (sealed or not), what reaches the
// function, the replay memory and mark, the health answer that scripts/lan.sh reads, and that the private key is in no log or plain answer.
// Every key, id, number and code is invented. No network.
import test from 'node:test';
import assert from 'node:assert/strict';
import { importServerKey } from '../docker/lan-signer/server-key.ts';
import {
  CLIENT, INSTANCE_ID, OTHER_SERVER_PRIVATE, SERVER_PRIVATE, answerOf, harness, metaOf, requestPlain, sealCode, sealedRequest, serverKeyName,
  vectors, x25519PublicOf,
} from './lan-signer-v2-helpers.mjs';

const T = vectors.time;
const SERVER_PUBLIC = x25519PublicOf(SERVER_PRIVATE);
const OTHER_PUBLIC = x25519PublicOf(OTHER_SERVER_PRIVATE);
const FACILITY = { origin: 'https://api.example.test', name: 'Example Cold Store', instance_id: INSTANCE_ID };
const BREAK_GLASS = '/functions/v1/operator-otp/break-glass';
const SIGN_IN = Buffer.from('{"phone":"9000000077","code":"482913"}');
const signInPlain = (target = BREAK_GLASS, method = 'POST', body = SIGN_IN) =>
  requestPlain(metaOf(method, target, { 'content-type': 'application/json', accept: 'application/json' }), body);
const codeRequest = envelope => sealedRequest(envelope, { target: '/lan/2/code' });
const toCode = sealed => ({ key: sealed.secret, keyId: sealed.name, rid: sealed.rid, code: true });

/** The function's answers, in order (default: a good sign-in); every call is recorded by the harness in `passed`. */
const functionAnswers = (...answers) => {
  let i = 0;
  return () => {
    const [status, body] = answers[Math.min(i, answers.length - 1)] ?? [200, { success: true, data: { access_token: 'tok-invented-1', lan_key: { id: 'k-invented' } } }];
    i += 1;
    return Response.json(body, { status, headers: { 'x-request-id': `fn-${i}` } });
  };
};

async function codeSigner({ facility = () => FACILITY, inner = functionAnswers(), store } = {}) {
  const key = await importServerKey(Buffer.from(SERVER_PRIVATE, 'hex'));
  return harness({ code: { key, facility }, inner, store });
}

test('the server key of server-key.ts is the one the format names: its public key and its 16-byte name', async () => {
  const key = await importServerKey(Buffer.from(SERVER_PRIVATE, 'hex'));
  assert.equal(Buffer.from(key.publicKey).toString('hex'), SERVER_PUBLIC);
  assert.equal(Buffer.from(key.name).toString('hex'), serverKeyName(SERVER_PUBLIC));
});

test('a good code sign-in: the function gets exactly the request, with the phone\'s address; the answer is sealed under its secret and names the facility', async () => {
  const s = await codeSigner();
  const sealed = sealCode({ serverPublic: SERVER_PUBLIC, time: T, plain: signInPlain() });
  const answer = await answerOf(await s.handle(codeRequest(sealed.envelope)), toCode(sealed));
  assert.deepEqual([answer.sealed, answer.http, answer.status], [true, 200, 200]);
  assert.equal(answer.opened.time, T);
  assert.deepEqual(JSON.parse(answer.opened.body.toString('utf8')), { success: true, data: { access_token: 'tok-invented-1', lan_key: { id: 'k-invented' }, facility: FACILITY } });
  assert.equal(s.passed.length, 1);
  const got = s.passed[0];
  assert.deepEqual([got.method, got.url, got.body.toString('utf8')], ['POST', BREAK_GLASS, SIGN_IN.toString('utf8')]);
  assert.deepEqual(got.headers, { 'accept': 'application/json', 'content-type': 'application/json', 'accept-encoding': 'identity', 'x-lan-client-addr': CLIENT });
  // No session is asked for: the phone has none.
  assert.deepEqual(s.calls, []);
});

test('a refusal of the function goes back sealed, as it came, without a facility; wrong codes up to its limit each reach it with the phone\'s address', async () => {
  const wrong = [401, { success: false, code: 'invalid_code', message: 'Wrong code' }];
  const limit = [429, { success: false, code: 'too_many_attempts', message: 'Too many tries' }];
  const s = await codeSigner({ inner: functionAnswers(wrong, wrong, wrong, wrong, wrong, limit) });
  const seen = [];
  for (let i = 0; i < 6; i += 1) {
    const sealed = sealCode({ serverPublic: SERVER_PUBLIC, time: T, plain: signInPlain() });
    const answer = await answerOf(await s.handle(codeRequest(sealed.envelope)), toCode(sealed));
    assert.equal(answer.sealed, true, `try ${i + 1}`);
    seen.push([answer.status, JSON.parse(answer.opened.body.toString('utf8')).code, 'facility' in (JSON.parse(answer.opened.body.toString('utf8')).data ?? {})]);
  }
  assert.deepEqual(seen, [...Array(5).fill([401, 'invalid_code', false]), [429, 'too_many_attempts', false]]);
  assert.equal(s.passed.length, 6);
  assert.ok(s.passed.every(p => p.headers['x-lan-client-addr'] === CLIENT), 'the function counts wrong codes by the phone\'s address');
});

test('a message for another server key: by its name, an unencrypted 403 lan_key_unknown; under our name but sealed to another key, 403 lan_seal; nothing reaches the function', async () => {
  const s = await codeSigner();
  const other = sealCode({ serverPublic: OTHER_PUBLIC, time: T, plain: signInPlain() });
  const unknown = await answerOf(await s.handle(codeRequest(other.envelope)), null);
  assert.deepEqual([unknown.sealed, unknown.status, unknown.code], [false, 403, 'lan_key_unknown']);
  const misnamed = sealCode({ serverPublic: OTHER_PUBLIC, time: T, plain: signInPlain(), name: serverKeyName(SERVER_PUBLIC) });
  const seal = await answerOf(await s.handle(codeRequest(misnamed.envelope)), null);
  assert.deepEqual([seal.sealed, seal.status, seal.code], [false, 403, 'lan_seal']);
  assert.equal(s.passed.length, 0);
});

test('a changed message does not open (403 lan_seal, unencrypted): a byte of the ciphertext, of the one-time key, of the time, of the rid; another type is malformed', async () => {
  const s = await codeSigner();
  const at = { ciphertext: 45 + 32 + 3, 'one-time key': 45 + 5, time: 28, rid: 30 };
  for (const [what, offset] of Object.entries(at)) {
    const sealed = sealCode({ serverPublic: SERVER_PUBLIC, time: T, plain: signInPlain() });
    const changed = Buffer.from(sealed.envelope);
    changed[offset] ^= 0x01;
    const answer = await answerOf(await s.handle(codeRequest(changed)), null);
    assert.deepEqual([answer.sealed, answer.status, answer.code], [false, 403, 'lan_seal'], what);
  }
  // A session's type (0x01) at the code address, and the code type cut short.
  const fields = ({ sealed, status, code }) => [sealed, status, code];
  const session = sealCode({ serverPublic: SERVER_PUBLIC, time: T, plain: signInPlain(), type: 0x01 });
  assert.deepEqual(fields(await answerOf(await s.handle(codeRequest(session.envelope)), null)), [false, 403, 'lan_malformed']);
  const cut = sealCode({ serverPublic: SERVER_PUBLIC, time: T, plain: signInPlain() }).envelope.subarray(0, 45 + 32 + 16);
  assert.deepEqual(fields(await answerOf(await s.handle(codeRequest(cut)), null)), [false, 403, 'lan_malformed']);
  assert.equal(s.passed.length, 0);
});

test('an old time (301 s) and one ahead (301 s) are refused sealed lan_time, the code is not used; the same sign-in with the server\'s time then passes', async () => {
  const s = await codeSigner();
  for (const time of [T - 301, T + 301]) {
    const sealed = sealCode({ serverPublic: SERVER_PUBLIC, time, plain: signInPlain() });
    const answer = await answerOf(await s.handle(codeRequest(sealed.envelope)), toCode(sealed));
    assert.deepEqual([answer.sealed, answer.status, answer.code, answer.opened.time], [true, 403, 'lan_time', T], String(time - T));
  }
  assert.equal(s.passed.length, 0, 'nothing reached the function, so the code is not used up');
  // At the edge of the window it passes.
  const edge = sealCode({ serverPublic: SERVER_PUBLIC, time: T - 300, plain: signInPlain() });
  assert.equal((await answerOf(await s.handle(codeRequest(edge.envelope)), toCode(edge))).status, 200);
  assert.equal(s.passed.length, 1);
});

test('the same message twice: the second is refused sealed lan_replayed and does not reach the function', async () => {
  const s = await codeSigner();
  const sealed = sealCode({ serverPublic: SERVER_PUBLIC, time: T, plain: signInPlain() });
  assert.equal((await answerOf(await s.handle(codeRequest(sealed.envelope)), toCode(sealed))).status, 200);
  const again = await answerOf(await s.handle(codeRequest(sealed.envelope)), toCode(sealed));
  assert.deepEqual([again.sealed, again.status, again.code], [true, 403, 'lan_replayed']);
  // Another one-time key under the same rid is the same request id: refused too.
  const sameRid = sealCode({ serverPublic: SERVER_PUBLIC, time: T, plain: signInPlain(), rid: sealed.rid });
  assert.equal((await answerOf(await s.handle(codeRequest(sameRid.envelope)), toCode(sameRid))).code, 'lan_replayed');
  assert.equal(s.passed.length, 1);
});

test('only the break-glass sign-in may be inside: another target or method is refused sealed lan_request_target; nothing reaches the inner server', async () => {
  const s = await codeSigner();
  for (const [target, method] of [['/rest/v1/goods', 'POST'], ['/functions/v1/operator-otp', 'POST'], [`${BREAK_GLASS}?x=1`, 'POST'], [BREAK_GLASS, 'PUT']]) {
    const sealed = sealCode({ serverPublic: SERVER_PUBLIC, time: T, plain: signInPlain(target, method) });
    const answer = await answerOf(await s.handle(codeRequest(sealed.envelope)), toCode(sealed));
    assert.deepEqual([answer.sealed, answer.status, answer.code], [true, 403, 'lan_request_target'], `${method} ${target}`);
  }
  assert.equal(s.passed.length, 0);
});

test('a facility that cannot be read is a sealed 503 lan_state before the code is passed on (it is not used up)', async () => {
  const s = await codeSigner({ facility: () => { throw new SyntaxError('settings.json'); } });
  const sealed = sealCode({ serverPublic: SERVER_PUBLIC, time: T, plain: signInPlain() });
  const answer = await answerOf(await s.handle(codeRequest(sealed.envelope)), toCode(sealed));
  assert.deepEqual([answer.sealed, answer.status, answer.code], [true, 503, 'lan_state']);
  assert.equal(s.passed.length, 0);
});

test('a code sign-in never moves the stored replay mark (amendment 2): a stranger\'s message must not decide what the next start refuses', async () => {
  const writes = [];
  const store = { read: () => String(T - 10), write: text => { writes.push(text); } };
  const s = await codeSigner({ store });
  const sealed = sealCode({ serverPublic: SERVER_PUBLIC, time: T + 200, plain: signInPlain() });
  assert.equal((await answerOf(await s.handle(codeRequest(sealed.envelope)), toCode(sealed))).status, 200);
  assert.deepEqual(writes, []);
});

test('each missing part answers as today: without the code part, or switched off, /lan/2/code is 403 lan_not_signed and nothing is passed on', async () => {
  const sealed = sealCode({ serverPublic: SERVER_PUBLIC, time: T, plain: signInPlain() });
  for (const s of [harness(), harness({ sealed: null })]) {
    const answer = await answerOf(await s.handle(codeRequest(sealed.envelope)), null);
    assert.deepEqual([answer.sealed, answer.status, answer.code], [false, 403, 'lan_not_signed']);
    assert.equal(s.passed.length, 0);
  }
});

test('the health answer says "encrypted" with the public key only while the code part is there; scripts/lan.sh tells phones only on it', async () => {
  const health = async s => (await s.handle(new Request('http://127.0.0.1:9000/__health'))).text();
  assert.equal(await health(await codeSigner()), `ok encrypted ${SERVER_PUBLIC}\n`);
  assert.equal(await health(harness()), 'ok\n');
  assert.equal(await health(harness({ sealed: null })), 'ok\n');
});

test('the private key is in no log line and no unencrypted answer, whatever is refused', async () => {
  const s = await codeSigner({ facility: () => { throw new Error(`broken ${SERVER_PRIVATE}`); } });
  const texts = [];
  const send = async envelope => {
    const response = await s.handle(codeRequest(envelope));
    texts.push(Buffer.from(await response.arrayBuffer()).toString('latin1'), JSON.stringify([...response.headers]));
  };
  await send(sealCode({ serverPublic: SERVER_PUBLIC, time: T, plain: signInPlain() }).envelope);
  await send(sealCode({ serverPublic: OTHER_PUBLIC, time: T, plain: signInPlain() }).envelope);
  await send(Buffer.alloc(200, 3));
  texts.push((await (await s.handle(new Request('http://127.0.0.1:9000/__health'))).text()));
  const all = [...s.logs, ...texts].join('\n');
  assert.ok(s.logs.length > 0, 'something was logged');
  assert.equal(all.includes(SERVER_PRIVATE), false);
  assert.equal(all.includes(Buffer.from(SERVER_PRIVATE, 'hex').toString('base64')), false);
  assert.equal(all.includes(Buffer.from(SERVER_PRIVATE, 'hex').toString('latin1')), false);
});
