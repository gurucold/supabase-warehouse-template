// The LAN signer's clock (WH-700, spec step 2c): the wall time at its start plus the monotonic time since, so a server clock set back or
// forward after the start locks no phone out and weakens nothing of WH-133. No network: the key lookup and the inner server are stubs.
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, createHmac } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { REMEMBER_MS, canonicalRequest, createSigner } from '../docker/lan-signer/signer.ts';

const KEY = 'ab'.repeat(32);
const KEY_ID = '11111111-2222-4333-8444-555555555555';
const START = Date.UTC(2026, 0, 5, 6, 0, 0);
const HOUR = 3600 * 1000;

function signer() {
  const clock = { wall: START, mono: 1000 };
  const handle = createSigner({
    env: name => ({ LAN_SIGNER_REST_URL: 'http://rest.invalid', SUPABASE_SERVICE_ROLE_KEY: 'unit.service.key', LAN_SIGNER_UPSTREAM: 'http://inner.invalid' })[name],
    fetch: async url => new Response(String(url).startsWith('http://rest.invalid') ? JSON.stringify(KEY) : '[]', { status: 200, headers: { 'content-type': 'application/json' } }),
    now: () => clock.wall,
    monotonic: () => clock.mono,
    log: () => {},
  });
  let next = 0;
  const request = (atMs, requestId = String(next += 1).padStart(32, '0')) => {
    const time = String(Math.floor(atMs / 1000));
    const bodyHash = createHash('sha256').update('').digest('hex');
    const text = canonicalRequest({ method: 'GET', target: '/rest/v1/goods', keyId: KEY_ID, time, requestId, bodyHash, header: () => null });
    return new Request('http://lan-signer:9000/rest/v1/goods', {
      headers: {
        'x-lan-client-addr': '192.168.1.20', 'x-lan-request-uri': '/rest/v1/goods', 'x-lan-key-id': KEY_ID, 'x-lan-time': time,
        'x-lan-request-id': requestId, 'x-lan-signature': createHmac('sha256', Buffer.from(KEY, 'hex')).update(text).digest('hex'),
      },
    });
  };
  const send = async req => {
    const response = await handle(req);
    return { status: response.status, code: response.status === 200 ? null : (await response.json()).code, serverTime: response.headers.get('x-lan-server-time') };
  };
  return { clock, request, send, pass: ms => { clock.mono += ms; } };
}
const seconds = ms => String(Math.floor(ms / 1000));

test('the server clock set back an hour after the start: signed requests are still accepted and a repeated one is still refused', async () => {
  const s = signer();
  s.pass(60_000);
  s.clock.wall = START + 60_000 - HOUR;
  const at = START + 60_000;
  assert.deepEqual(await s.send(s.request(at, 'a'.repeat(32))), { status: 200, code: null, serverTime: seconds(at) });
  assert.deepEqual(await s.send(s.request(at, 'a'.repeat(32))), { status: 403, code: 'lan_replayed', serverTime: seconds(at) });
  // Still nothing from before the start, and nothing outside the window: the time the set-back wall clock shows is refused.
  assert.equal((await s.send(s.request(START - 1000))).code, 'lan_time');
  assert.equal((await s.send(s.request(s.clock.wall))).code, 'lan_time');
});

test('the server clock set forward an hour: the signer keeps its own time and tells it, so a phone that reads it is accepted', async () => {
  const s = signer();
  s.pass(60_000);
  s.clock.wall = START + 60_000 + HOUR;
  const refused = await s.send(s.request(s.clock.wall));
  assert.deepEqual(refused, { status: 403, code: 'lan_time', serverTime: seconds(START + 60_000) });
  assert.equal((await s.send(s.request(Number(refused.serverTime) * 1000))).status, 200);
});

test('an id is remembered for real time: after the memory ends the captured request is refused for its time', async () => {
  const s = signer();
  const captured = () => s.request(START + 1000, 'b'.repeat(32));
  assert.equal((await s.send(captured())).status, 200);
  s.clock.wall = START - HOUR; // a wall clock set back must not bring the old request into the window again
  s.pass(REMEMBER_MS + 2000);
  assert.equal((await s.send(captured())).code, 'lan_time');
});

test('the deployed service gives the signer a monotonic clock', () => {
  // index.ts is the Deno entry and cannot be loaded here.
  assert.match(readFileSync(new URL('../docker/lan-signer/index.ts', import.meta.url), 'utf8'), /^\s*monotonic: \(\) => performance\.now\(\),$/m);
});
