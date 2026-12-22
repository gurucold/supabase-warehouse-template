// The LAN signer's replay mark (WH-700, spec step 2c): the latest request time accepted is stored, so a restart, with the server's clock
// set back or not, never accepts an earlier request again. No network: the key lookup and the inner server are stubs; the file calls of
// the Deno entry run against node:fs through a stand-in Deno.
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, createHmac } from 'node:crypto';
import { closeSync, existsSync, fsyncSync, mkdirSync, mkdtempSync, openSync, readFileSync, renameSync, rmSync, statSync, writeFileSync, writeSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { canonicalAnswer, canonicalRequest, createSigner } from '../docker/lan-signer/signer.ts';

const KEY = 'ab'.repeat(32);
const KEY_ID = '11111111-2222-4333-8444-555555555555';
const T = Date.UTC(2026, 0, 5, 6, 0, 0);
const S = T / 1000;
const HOUR = 3600 * 1000;
const ENV = { LAN_SIGNER_REST_URL: 'http://rest.invalid', SUPABASE_SERVICE_ROLE_KEY: 'unit.service.key', LAN_SIGNER_UPSTREAM: 'http://inner.invalid' };
const sha = text => createHash('sha256').update(text).digest('hex');
const hmac = text => createHmac('sha256', Buffer.from(KEY, 'hex')).update(text).digest('hex');
const id = n => String(n).padStart(32, '0');

function request(seconds, requestId) {
  const text = canonicalRequest({ method: 'GET', target: '/rest/v1/goods', keyId: KEY_ID, time: String(seconds), requestId, bodyHash: sha(''), header: () => null });
  return new Request('http://lan-signer:9000/rest/v1/goods', {
    headers: { 'x-lan-client-addr': '192.168.1.20', 'x-lan-request-uri': '/rest/v1/goods', 'x-lan-key-id': KEY_ID, 'x-lan-time': String(seconds),
      'x-lan-request-id': requestId, 'x-lan-signature': hmac(text) },
  });
}
const health = () => new Request('http://127.0.0.1:9000/__health');
const stubFetch = passed => async url => {
  if (String(url).startsWith(ENV.LAN_SIGNER_REST_URL)) return new Response(JSON.stringify(KEY), { status: 200 });
  passed.push(String(url));
  return new Response('[]', { status: 200, headers: { 'content-type': 'application/json' } });
};

// A store as the volume gives it: what is written stays for the next signer. `fail` makes a write throw.
function memoryStore(text = null) {
  const store = { text, writes: [], fail: false,
    read: () => store.text,
    write: next => { if (store.fail) throw new Error('disk full'); store.writes.push(next); store.text = next; } };
  return store;
}

// One run of the service: a restart is a second call with the same store.
function start(store, wall = T) {
  const clock = { wall, mono: 1000 };
  const passed = [];
  const logs = [];
  const handle = createSigner({ env: name => ENV[name], fetch: stubFetch(passed), now: () => clock.wall, monotonic: () => clock.mono, store, log: line => logs.push(line) });
  const send = async (seconds, requestId) => {
    const response = await handle(request(seconds, requestId));
    const body = await response.text();
    return { status: response.status, code: response.status === 200 ? null : JSON.parse(body).code, serverTime: Number(response.headers.get('x-lan-server-time')), response, body };
  };
  return { clock, passed, logs, handle, send };
}

test('an accepted request time is stored before the request is passed on; the mark only grows', async () => {
  const store = memoryStore();
  const order = [];
  const handle = createSigner({
    env: name => ENV[name],
    fetch: async url => {
      if (String(url).startsWith(ENV.LAN_SIGNER_REST_URL)) return new Response(JSON.stringify(KEY));
      order.push(`passed with mark ${store.text?.trim()}`);
      return new Response('[]');
    },
    now: () => T, monotonic: () => 0, store, log: () => {},
  });
  for (const [offset, n] of [[10, 1], [10, 2], [5, 3], [11, 4]]) assert.equal((await handle(request(S + offset, id(n)))).status, 200);
  assert.deepEqual(order, [`passed with mark ${S + 10}`, `passed with mark ${S + 10}`, `passed with mark ${S + 10}`, `passed with mark ${S + 11}`]);
  assert.deepEqual(store.writes, [`${S + 10}\n`, `${S + 11}\n`], 'written only when the time is later than the mark');
});

test('a refused request (wrong signature, outside the window) leaves no mark', async () => {
  const store = memoryStore();
  const s = start(store);
  const forged = request(S + 1, id(1));
  forged.headers.set('x-lan-signature', '0'.repeat(64));
  assert.equal((await s.handle(forged)).status, 403);
  assert.equal((await s.send(S + 301, id(2))).code, 'lan_time');
  assert.equal((await s.send(S - 1, id(3))).code, 'lan_time');
  assert.deepEqual(store.writes, []);
});

test('restart after the server clock was set back an hour: the replay is refused and a phone that reads the time is accepted', async () => {
  const store = memoryStore();
  const first = start(store);
  assert.equal((await first.send(S + 30, id(1))).status, 200);
  const second = start(store, T + 30_000 - HOUR);
  const replay = await second.send(S + 30, id(1));
  assert.deepEqual([replay.status, replay.code, replay.serverTime], [403, 'lan_time', S + 31]);
  assert.deepEqual(second.passed, [], 'the replay reaches nothing behind the signer');
  assert.equal((await second.send(replay.serverTime, id(2))).status, 200);
  assert.deepEqual(store.writes, [`${S + 30}\n`, `${S + 31}\n`]);
});

test('restart within the same second as the last accepted request refuses that request again', async () => {
  const store = memoryStore();
  assert.equal((await start(store).send(S, id(1))).status, 200);
  assert.equal((await start(store).send(S, id(1))).code, 'lan_time');
});

test('a mark behind the wall clock does not move the clock of the next run', async () => {
  const s = start(memoryStore(`${S - 3600}\n`));
  const answer = await s.send(S, id(1));
  assert.deepEqual([answer.status, answer.serverTime], [200, S]);
});

test('a mark that cannot be stored: signed 503 lan_state, nothing passed on, and the same request is accepted once it can be', async () => {
  const store = memoryStore();
  const s = start(store);
  store.fail = true;
  const refused = await s.send(S + 1, id(1));
  assert.deepEqual([refused.status, refused.code], [503, 'lan_state']);
  const headers = refused.response.headers;
  assert.equal(headers.get('x-lan-signature'), hmac(canonicalAnswer({ keyId: KEY_ID, requestId: id(1), serverTime: headers.get('x-lan-server-time'), status: 503, bodyHash: sha(refused.body), header: name => headers.get(name) })));
  assert.deepEqual(s.passed, []);
  assert.ok(s.logs.includes('lan-signer: the replay mark could not be stored (Error)'), s.logs.join('\n'));
  store.fail = false;
  assert.equal((await s.send(S + 1, id(1))).status, 200, 'the failed try did not use up the request id, and the mark is not taken as stored');
  assert.deepEqual(store.writes, [`${S + 1}\n`]);
});

test('the health check stores the clock\'s time, never lowers the mark, and fails when it cannot store', async () => {
  const store = memoryStore();
  const s = start(store);
  s.clock.mono += 90_000;
  assert.equal((await s.handle(health())).status, 200);
  assert.equal(store.text, `${S + 90}\n`);
  assert.equal((await s.send(S + 200, id(1))).status, 200);
  assert.equal((await s.handle(health())).status, 200);
  assert.equal(store.text, `${S + 200}\n`);
  store.fail = true;
  const sick = await s.handle(health());
  assert.deepEqual([sick.status, await sick.text()], [503, 'replay mark not stored\n']);
});

test('a stored mark that cannot be read stops the start', () => {
  for (const text of ['', '\n', 'garbage', '-1', '1.5', '007', `${S} `, `${S}\n${S}\n`, '1'.repeat(13)]) {
    assert.throws(() => start(memoryStore(text)), /^Error: lan-signer: the stored replay mark is not a number of seconds/, JSON.stringify(text));
  }
  assert.throws(() => start({ read: () => { throw new Error('EIO'); }, write: () => {} }), /^Error: EIO$/);
  for (const text of [`${S}`, `${S}\n`, '0\n', null]) assert.doesNotThrow(() => start(memoryStore(text)), String(text));
});

// ---- the Deno entry: its file calls, on a real directory through a stand-in Deno (the real runtime is checked by hand, WH-700) -------
let imports = 0;
async function entry(stateDir, { calls = [] } = {}) {
  const saved = { Deno: globalThis.Deno, fetch: globalThis.fetch, error: console.error };
  class NotFound extends Error {}
  const missing = action => { try { return action(); } catch (error) { if (error.code === 'ENOENT') throw new NotFound(); throw error; } };
  let handle;
  globalThis.Deno = {
    env: { get: name => ({ ...ENV, LAN_SIGNER_STATE_DIR: stateDir })[name] },
    errors: { NotFound },
    readTextFileSync: path => missing(() => readFileSync(path, 'utf8')),
    openSync: (path, options) => {
      const fd = openSync(path, 'w', options.mode);
      calls.push(`open ${path.slice(stateDir.length + 1)}`);
      // A short write, as the real call may make.
      return { writeSync: bytes => writeSync(fd, bytes.subarray(0, 3)), syncSync: () => { calls.push('sync'); fsyncSync(fd); }, close: () => { calls.push('close'); closeSync(fd); } };
    },
    renameSync: (from, to) => { calls.push(`rename to ${to.slice(stateDir.length + 1)}`); renameSync(from, to); },
    serve: handler => { handle = handler; },
  };
  globalThis.fetch = stubFetch([]);
  console.error = () => {};
  const restore = () => { globalThis.Deno = saved.Deno; globalThis.fetch = saved.fetch; console.error = saved.error; };
  try { await import(`../docker/lan-signer/index.ts?run=${imports += 1}`); } catch (error) { restore(); throw error; }
  return { handle, restore };
}

test('the deployed entry keeps the mark in LAN_SIGNER_STATE_DIR: new file, flushed, then renamed; a restart reads it', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'lan-mark-'));
  try {
    const calls = [];
    const first = await entry(dir, { calls });
    const now = Math.floor(Date.now() / 1000);
    try { assert.equal((await first.handle(request(now + 2, id(1)))).status, 200); } finally { first.restore(); }
    assert.equal(readFileSync(join(dir, 'replay-mark'), 'utf8'), `${now + 2}\n`);
    assert.equal(statSync(join(dir, 'replay-mark')).mode & 0o777, 0o600);
    assert.equal(existsSync(join(dir, 'replay-mark.new')), false);
    assert.deepEqual(calls, ['open replay-mark.new', 'sync', 'close', 'rename to replay-mark']);
    const second = await entry(dir);
    try {
      const replay = await second.handle(request(now + 2, id(1)));
      assert.deepEqual([replay.status, (await replay.json()).code], [403, 'lan_time']);
    } finally { second.restore(); }
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('the deployed entry does not start on a corrupt mark or one it cannot read', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'lan-mark-'));
  try {
    writeFileSync(join(dir, 'replay-mark'), 'garbage\n');
    await assert.rejects(entry(dir), /the stored replay mark is not a number of seconds/);
    rmSync(join(dir, 'replay-mark'));
    mkdirSync(join(dir, 'replay-mark')); // reading it fails with something other than "not found"
    await assert.rejects(entry(dir), error => error.code === 'EISDIR');
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('the lan-signer service keeps its state directory in a named volume', () => {
  const compose = readFileSync(new URL('../docker/docker-compose.yml', import.meta.url), 'utf8');
  const service = compose.slice(compose.indexOf('\n  lan-signer:\n'), compose.indexOf('\n  rest:\n'));
  assert.match(service, /^ {6}LAN_SIGNER_STATE_DIR: \/var\/lib\/lan-signer$/m);
  assert.match(service, /^ {6}- lan-signer-state:\/var\/lib\/lan-signer$/m);
  assert.match(compose.slice(compose.indexOf('\nvolumes:\n')), /^ {2}lan-signer-state:$/m);
});
