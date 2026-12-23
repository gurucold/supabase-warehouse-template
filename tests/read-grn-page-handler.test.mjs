import { test } from 'node:test';
import assert from 'node:assert/strict';
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { APIConnectionError, APIError, APIUserAbortError } from '../functions/vendor/anthropic.mjs';
import { apiFailure, ReadFailure, SPEND_TEXTS } from '../functions/read-grn-page/errors.ts';
import { handle, PHOTO_MAX_BYTES } from '../functions/read-grn-page/handler.ts';
import { ask } from '../functions/read-grn-page/ask.ts';
import { HEADER_FIELDS, LINE_FIELDS } from '../functions/read-grn-page/prompt.ts';
import { workerEnv, workerEnvNames } from '../functions/main/worker-env.ts';
import { setCapability } from '../scripts/set-capability.mjs';

const FAKE_KEY = 'sk-ant-fictional-test-key-0000000000';
const BASE_ENV = {
  ANTHROPIC_API_KEY: FAKE_KEY,
  SUPABASE_URL: 'http://gateway:8000',
  SUPABASE_REST_URL: 'http://rest:3000',
  SUPABASE_SERVICE_ROLE_KEY: 'fictional-service-key',
};

function makeJpeg(width = 640, height = 480) {
  return Uint8Array.from([
    0xff, 0xd8,
    0xff, 0xc0, 0x00, 0x0b, 0x08, (height >> 8) & 0xff, height & 0xff, (width >> 8) & 0xff, width & 0xff, 0x01, 0x01, 0x11, 0x00,
    0xff, 0xda, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00, 0x3f, 0x00,
    0x11, 0x22, 0x33,
    0xff, 0xd9,
  ]);
}

function emptyField() { return { value: '', doubt: false, reason: '' }; }
function field(value, doubt = false, reason = '') { return { value, doubt, reason }; }

function makePageJson({ page = {}, header = {}, lines = [] } = {}) {
  const h = Object.fromEntries(HEADER_FIELDS.map(k => [k, emptyField()]));
  for (const [k, v] of Object.entries(header)) h[k] = typeof v === 'string' ? field(v) : v;
  return JSON.stringify({
    page: { is_register_page: true, grn_count_on_page: 1, cut_off: false, cut_off_fields: [], unreadable: false, ...page },
    header: h,
    lines: lines.map(raw => {
      const l = Object.fromEntries(LINE_FIELDS.map(k => [k, emptyField()]));
      for (const [k, v] of Object.entries(raw)) if (k !== 'struck_out') l[k] = typeof v === 'string' ? field(v) : v;
      return { ...l, struck_out: Boolean(raw.struck_out) };
    }),
  });
}

function makeReq(body = makeJpeg(), { method = 'POST', contentType = 'image/jpeg', headers = {} } = {}) {
  return new Request('https://api.example.test/functions/v1/read-grn-page', {
    method,
    headers: { Authorization: 'Bearer fictional-jwt', ...(contentType ? { 'Content-Type': contentType } : {}), ...headers },
    body: method === 'POST' ? body : undefined,
  });
}

function jsonResp(body, status = 200) {
  return new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });
}

function makeDeps({
  envOverrides = {},
  signedIn = async () => ({ id: 'u-1' }),
  rpcHandlers = {},
  askFn = async () => makePageJson(),
  logs = [],
  order = [],
} = {}) {
  const envMap = { ...BASE_ENV, ...envOverrides };
  return {
    env: name => envMap[name],
    fetch: async (url, init) => {
      const name = new URL(String(url)).pathname.split('/rpc/')[1];
      const args = init?.body ? JSON.parse(String(init.body)) : {};
      order.push(`rpc:${name}`);
      if (rpcHandlers[name]) return rpcHandlers[name](args, init);
      if (name === 'register_photo_check') return jsonResp({ success: true, data: { limit: 60, used: 0, reached: false, number_used: args.p_gr_no ? false : null } });
      if (name === 'register_photo_take') return jsonResp({ success: true, data: { taken: true, limit: 60, used: 1 } });
      if (name === 'search_customers') {
        return jsonResp({
          success: true,
          data: [
            { id: 'c-active', name: 'Sample Farms', active: true, deleted: false },
            { id: 'c-inactive', name: 'Closed Farms', active: false, deleted: false },
            { id: 'c-deleted', name: 'Deleted Farms', active: true, deleted: true },
          ],
        });
      }
      if (name === 'search_items_autocomplete') return jsonResp({ items: [{ id: 'i-1', name: 'Potato', packaging: '50 kg Bag', track_weight: true }] });
      if (name === 'get_supervisors') return jsonResp({ success: true, data: [{ id: 's-1', name: 'Arjun Mehta', display_name: 'A. Mehta' }] });
      // The rack lists as migration 131 starts them (docs/API_CONTRACT.md, "Rack presets"); WH-810 reads them at each reading.
      if (name === 'get_rack_presets') {
        return jsonResp({
          success: true, floor: ['BASE', 'F1', 'F2', 'F3', 'F4'], chamber: ['C4', 'C7', 'C2', 'Anti-Ch'],
          version: 1, updated_at: '2026-12-01T00:00:00Z', max_label_length: 12, max_per_list: 20,
        });
      }
      return jsonResp({ code: '404' }, 404);
    },
    log: line => logs.push(line),
    now: () => new Date('2026-12-22T06:00:00Z'),
    timeLimitMs: 10000,
    signedIn,
    ask: async (...args) => {
      order.push('ask');
      return askFn(...args);
    },
  };
}

// ----- errors.ts ------------------------------------------------------------------------------------------------------------------------

test('apiFailure maps every Anthropic error shape cleanly without leaking Anthropic text', () => {
  const abort = apiFailure(new APIUserAbortError());
  assert.equal(abort.code, 'TOOK_TOO_LONG');
  assert.equal(abort.status, 504);

  const conn = apiFailure(new APIConnectionError({ message: 'ENOTFOUND api.anthropic.com' }));
  assert.equal(conn.code, 'SERVER_NO_INTERNET');
  assert.equal(conn.status, 503);
  assert.equal(conn.message.includes('ENOTFOUND'), false);

  const billing = apiFailure(new APIError(402, { error: { type: 'billing_error', message: 'secret billing detail' } }, 'secret billing detail', new Headers()));
  assert.equal(billing.code, 'LIMIT_FACILITY');
  assert.equal(billing.status, 503);
  assert.equal(billing.message.includes('secret'), false);

  for (const text of SPEND_TEXTS) {
    const spent = apiFailure(new APIError(400, { error: { type: 'invalid_request_error', message: text } }, text, new Headers()));
    assert.equal(spent.code, 'LIMIT_FACILITY');
    assert.equal(spent.status, 503);
  }

  const rate = apiFailure(new APIError(429, { error: { type: 'rate_limit_error', message: 'rate limit secret' } }, 'rate limit secret', new Headers()));
  assert.equal(rate.code, 'READ_FAILED');
  assert.equal(rate.status, 502);
  assert.equal(rate.message.includes('rate limit secret'), false);

  const imgLarge = apiFailure(new APIError(413, { error: { type: 'invalid_request_error', message: 'too big' } }, 'too big', new Headers()));
  assert.equal(imgLarge.code, 'PHOTO_REFUSED');
  assert.equal(imgLarge.status, 413);

  const imgDims = apiFailure(new APIError(400, { error: { type: 'invalid_request_error', details: { error_code: 'image_dimensions_too_large' }, message: 'bad dims' } }, 'bad dims', new Headers()));
  assert.equal(imgDims.code, 'PHOTO_REFUSED');
  assert.equal(imgDims.status, 400);

  const unknown = apiFailure(new Error('unexpected boom secret'));
  assert.equal(unknown.code, 'READ_FAILED');
  assert.equal(unknown.status, 502);
  assert.equal(unknown.message.includes('secret'), false);
});

// ----- handler.ts: auth, capability, limits, ordering -----------------------------------------------------------------------------------

test('handler refuses with REGISTER_PHOTO_OFF (503) when ANTHROPIC_API_KEY is missing (criterion 1)', async () => {
  const order = [];
  const res = await handle(makeReq(), makeDeps({ envOverrides: { ANTHROPIC_API_KEY: '' }, order }));
  assert.equal(res.status, 503);
  assert.equal((await res.json()).code, 'REGISTER_PHOTO_OFF');
  assert.deepEqual(order, []);
});

test('handler refuses non-POST with 405 and invalid JWT with 401 without counting (criterion 2)', async () => {
  const methodRes = await handle(makeReq(undefined, { method: 'GET' }), makeDeps());
  assert.equal(methodRes.status, 405);

  const order = [];
  const authRes = await handle(makeReq(), makeDeps({
    order,
    signedIn: async () => { throw { status: 401, message: 'Unauthorized' }; },
  }));
  assert.equal(authRes.status, 401);
  assert.deepEqual(order, []);
});

test('handler refuses disallowed role with NOT_ALLOWED (403) without calling register_photo_take (criterion 2)', async () => {
  const order = [];
  const res = await handle(makeReq(), makeDeps({
    order,
    rpcHandlers: { register_photo_check: () => jsonResp({ code: '42501', message: 'Staff access required' }, 403) },
  }));
  assert.equal(res.status, 403);
  assert.equal((await res.json()).code, 'NOT_ALLOWED');
  assert.equal(order.includes('rpc:register_photo_take'), false);
  assert.equal(order.includes('ask'), false);
});

test('handler refuses bad photos WITHOUT calling register_photo_take', async () => {
  const withSegments = (segments) => Uint8Array.from([
    0xff, 0xd8,
    ...segments.flat(),
    0xff, 0xc0, 0x00, 0x0b, 0x08, 0x01, 0xe0, 0x02, 0x80, 0x01, 0x01, 0x11, 0x00,
    0xff, 0xda, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00, 0x3f, 0x00,
    0x11, 0x22, 0x33,
    0xff, 0xd9,
  ]);
  const cases = [
    ['wrong content-type', makeReq(makeJpeg(), { contentType: 'image/png' }), 400],
    ['oversized Content-Length', makeReq(makeJpeg(), { headers: { 'Content-Length': String(PHOTO_MAX_BYTES + 1) } }), 413],
    ['non-JPEG bytes', makeReq(Uint8Array.from([1, 2, 3, 4])), 400],
    ['dimensions > 8000', makeReq(makeJpeg(8001, 100)), 400],
    ['lone marker 0x01 outside SOS', makeReq(withSegments([[0xff, 0x01]])), 400],
    ['restart marker 0xD0 outside SOS', makeReq(withSegments([[0xff, 0xd0]])), 400],
    ['flood of >1000 kept 4-byte segments', makeReq(withSegments(Array(1001).fill([0xff, 0xdb, 0x00, 0x02]))), 400],
    ['flood of >1000 skipped 4-byte COM segments', makeReq(withSegments(Array(1001).fill([0xff, 0xfe, 0x00, 0x02]))), 400],
  ];
  for (const [label, req, expectedStatus] of cases) {
    const order = [];
    const res = await handle(req, makeDeps({ order }));
    assert.equal(res.status, expectedStatus, label);
    assert.equal((await res.json()).code, 'PHOTO_REFUSED', label);
    assert.equal(order.includes('rpc:register_photo_take'), false, `${label}: must not take quota`);
    assert.equal(order.includes('ask'), false, `${label}: must not call Anthropic`);
  }
});

test('handler checks limit and takes count BEFORE calling Anthropic; hit limit refuses with LIMIT_PERSON 429 (criterion 9)', async () => {
  // Already reached in check
  const order1 = [];
  const r1 = await handle(makeReq(), makeDeps({
    order: order1,
    rpcHandlers: { register_photo_check: () => jsonResp({ success: true, data: { limit: 60, used: 60, reached: true, number_used: null } }) },
  }));
  assert.equal(r1.status, 429);
  assert.equal((await r1.json()).code, 'LIMIT_PERSON');
  assert.deepEqual(order1, ['rpc:register_photo_check']);

  // Race caught by atomic register_photo_take
  const order2 = [];
  const r2 = await handle(makeReq(), makeDeps({
    order: order2,
    rpcHandlers: { register_photo_take: () => jsonResp({ success: true, data: { taken: false, limit: 60, used: 60 } }) },
  }));
  assert.equal(r2.status, 429);
  assert.equal((await r2.json()).code, 'LIMIT_PERSON');
  assert.deepEqual(order2, ['rpc:register_photo_check', 'rpc:register_photo_take']);

  // Happy path ordering: check -> take -> ask -> lists + number check
  const order3 = [];
  const r3 = await handle(makeReq(), makeDeps({
    order: order3,
    askFn: async () => makePageJson({ header: { grn_number: '101', from: 'Closed Farms' } }),
    rpcHandlers: {
      register_photo_check: args => jsonResp({ success: true, data: { limit: 60, used: 0, reached: false, number_used: args.p_gr_no === '101' ? true : null } }),
    },
  }));
  assert.equal(r3.status, 200);
  assert.equal(r3.headers.get('Cache-Control'), 'no-store');
  const body = await r3.json();
  assert.equal(body.success, true);
  assert.deepEqual(body.reading.grnNumber.marks, [{ reason: 'numberUsed' }]);
  // Inactive customer "Closed Farms" MUST NOT be matched!
  assert.equal(body.reading.customer.value, null);
  assert.deepEqual(body.reading.customer.marks, [{ reason: 'notInList' }]);
  const takeIdx = order3.indexOf('rpc:register_photo_take');
  const askIdx = order3.indexOf('ask');
  assert.ok(takeIdx >= 0 && askIdx > takeIdx, 'register_photo_take must run before calling Anthropic');
});

test('handler maps malformed JSON, page refusals, and ReadFailure codes cleanly (criterion 7)', async () => {
  const cases = [
    ['malformed JSON', async () => '{not json', 502, 'READ_FAILED'],
    ['not a page', async () => makePageJson({ page: { is_register_page: false } }), 422, 'NOT_A_PAGE'],
    ['unreadable', async () => makePageJson({ page: { unreadable: true } }), 422, 'UNREADABLE'],
    ['several grns', async () => makePageJson({ page: { grn_count_on_page: 2 } }), 422, 'SEVERAL_GRNS'],
    ['timeout', async () => { throw new ReadFailure('TOOK_TOO_LONG'); }, 504, 'TOOK_TOO_LONG'],
    ['facility limit', async () => { throw new ReadFailure('LIMIT_FACILITY'); }, 503, 'LIMIT_FACILITY'],
    ['no internet', async () => { throw new ReadFailure('SERVER_NO_INTERNET'); }, 503, 'SERVER_NO_INTERNET'],
    ['photo refused by api', async () => { throw new ReadFailure('PHOTO_REFUSED'); }, 400, 'PHOTO_REFUSED'],
  ];
  for (const [label, askFn, status, code] of cases) {
    const res = await handle(makeReq(), makeDeps({ askFn }));
    assert.equal(res.status, status, label);
    const body = await res.json();
    assert.equal(body.success, false, label);
    assert.equal(body.code, code, label);
  }
});

// ----- privacy (criterion 8) ------------------------------------------------------------------------------------------------------------

test('privacy: logs and error responses leak ZERO key, photo bytes, read names or Anthropic error text (criterion 8)', async (t) => {
  const logs = [];
  const consoleLines = [];
  t.mock.method(console, 'log', (...args) => consoleLines.push(args.join(' ')));
  t.mock.method(console, 'warn', (...args) => consoleLines.push(args.join(' ')));
  t.mock.method(console, 'error', (...args) => consoleLines.push(args.join(' ')));

  const secretPhotoMarker = 'SECRET-JPEG-MARKER-XYZ';
  const secretCustomer = 'Sample Secret Farms';
  const secretAnthropicText = 'ANTHROPIC-INTERNAL-ERROR-SECRET';
  const photo = Uint8Array.from([
    ...makeJpeg().slice(0, -2),
    ...Buffer.from(secretPhotoMarker),
    0xff, 0xd9,
  ]);
  const res = await handle(makeReq(photo), makeDeps({
    logs,
    askFn: async () => {
      throw apiFailure(new APIError(500, { error: { type: 'api_error', message: `${secretAnthropicText} ${FAKE_KEY} ${secretCustomer}` } }, secretAnthropicText, new Headers()));
    },
  }));
  assert.equal(res.status, 502);
  const bodyText = await res.text();
  const combined = [...logs, ...consoleLines, bodyText].join('\n');
  for (const secret of [FAKE_KEY, secretPhotoMarker, Buffer.from(photo).toString('base64'), secretCustomer, secretAnthropicText]) {
    assert.equal(combined.includes(secret), false, `leaked secret: ${secret.slice(0, 12)}...`);
  }
});

test('ask sends ANTHROPIC_API_KEY only in header to api.anthropic.com with no customer list', async () => {
  const realFetch = globalThis.fetch;
  const seen = [];
  try {
    globalThis.fetch = async (url, init) => {
      const reqHeaders = new Headers(url instanceof Request ? url.headers : init?.headers);
      const reqUrl = url instanceof Request ? url.url : String(url);
      const reqBody = url instanceof Request ? await url.text() : String(init?.body ?? '');
      seen.push({ url: reqUrl, headers: reqHeaders, body: reqBody });
      const sse = [
        'event: message_start\ndata: {"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","content":[],"model":"claude-haiku-5-5","stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":1,"output_tokens":1}}}\n\n',
        'event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n',
        'event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"{}"}}\n\n',
        'event: content_block_stop\ndata: {"type":"content_block_stop","index":0}\n\n',
        'event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":1}}\n\n',
        'event: message_stop\ndata: {"type":"message_stop"}\n\n',
      ].join('');
      return new Response(sse, { status: 200, headers: { 'Content-Type': 'text/event-stream' } });
    };
    const reply = await ask(makeJpeg(), FAKE_KEY, AbortSignal.timeout(5000));
    assert.equal(reply, '{}');
    assert.equal(seen.length, 1);
    assert.equal(new URL(seen[0].url).origin, 'https://api.anthropic.com');
    assert.equal(seen[0].headers.get('authorization'), `Bearer ${FAKE_KEY}`);
    assert.equal(seen[0].body.includes(FAKE_KEY), false);
    assert.equal(seen[0].body.includes('Sample Farms'), false);
    assert.equal(seen[0].body.includes('Alpha Traders'), false);
    // WH-810 criterion 27: the question carries none of the rack lists' labels.
    for (const label of ['Anti-Ch', 'BASE']) assert.equal(seen[0].body.includes(label), false, label);
  } finally {
    globalThis.fetch = realFetch;
  }
});

// ----- worker-env.ts & set-capability.mjs -----------------------------------------------------------------------------------------------

test('worker-env injects ANTHROPIC_API_KEY ONLY into read-grn-page', () => {
  const withKey = Object.entries(workerEnvNames).filter(([, names]) => names.includes('ANTHROPIC_API_KEY')).map(([fn]) => fn);
  assert.deepEqual(withKey, ['read-grn-page']);
  const env = { ANTHROPIC_API_KEY: FAKE_KEY, SUPABASE_URL: 'http://gateway:8000' };
  assert.deepEqual(workerEnv('get-public-config', env, { REGISTER_PHOTO_READY: 'true' }), [
    ['SUPABASE_URL', 'http://gateway:8000'],
    ['REGISTER_PHOTO_READY', 'true'],
  ]);
  assert.deepEqual(workerEnv('hello', env), []);
  assert.ok(workerEnv('read-grn-page', env).some(([k, v]) => k === 'ANTHROPIC_API_KEY' && v === FAKE_KEY));
});

test('set-capability toggles registerPhoto on and off cleanly', () => {
  const stateDir = mkdtempSync(join(tmpdir(), 'wh706-cap-'));
  try {
    mkdirSync(join(stateDir, 'public'), { mode: 0o700 });
    chmodSync(stateDir, 0o700);
    const manifestPath = join(stateDir, 'public', 'instance.json');
    writeFileSync(manifestPath, JSON.stringify({
      schemaVersion: 1,
      instanceId: '99999999-aaaa-bbbb-cccc-dddddddddddd',
      displayName: 'Demo Cold',
      companyName: 'Demo Cold Storage',
      canonicalOrigin: 'https://api.example.test',
      capabilities: { sensors: false, printing: false },
      supportedApiVersions: ['1'],
    }, null, 2) + '\n', { mode: 0o644 });

    const on = setCapability(stateDir, 'registerPhoto', 'on');
    assert.equal(on.changed, true);
    assert.equal(on.enabled, true);
    assert.equal(JSON.parse(readFileSync(manifestPath, 'utf8')).capabilities.registerPhoto, true);

    const same = setCapability(stateDir, 'registerPhoto', 'on');
    assert.equal(same.changed, false);

    const off = setCapability(stateDir, 'registerPhoto', 'off');
    assert.equal(off.changed, true);
    assert.equal(off.enabled, false);
    assert.equal(JSON.parse(readFileSync(manifestPath, 'utf8')).capabilities.registerPhoto, false);
  } finally {
    rmSync(stateDir, { recursive: true, force: true });
  }
});

// ----- WH-809: the extra letter on the paper, the function's side (spec register-number-letter.md, criteria 1, 5, 7, 12; upgrade order) ---
// register_photo_check of a database with migration "register_number_letter" adds `fill` where the paper prints an extra letter; one before it,
// or one without a letter, answers as before. The function sends what was read and fills in what comes back.
async function readWith(checkData, header = { grn_prefix: 'AA', grn_number: '283' }) {
  const order = [];
  const sent = [];
  const asked = [];
  const res = await handle(makeReq(), makeDeps({
    order,
    askFn: async (...args) => { asked.push(args); return makePageJson({ header }); },
    rpcHandlers: {
      register_photo_check: args => {
        sent.push(args);
        if (!('p_gr_no' in args)) return jsonResp({ success: true, data: { limit: 60, used: 0, reached: false, number_used: null } });
        return jsonResp({ success: true, data: { limit: 60, used: 0, reached: false, ...checkData(args.p_gr_no) } });
      },
    },
  }));
  assert.equal(res.status, 200);
  const body = await res.json();
  return { number: body.reading.grnNumber, order, sent, asked };
}

test('WH-809: a database before the rule (no fill): the number is filled in as read and number_used is about it', async () => {
  const before = await readWith(() => ({ number_used: false }));
  assert.deepEqual(before.number, { value: 'AA283', read: null, marks: [] });
  const used = await readWith(no => ({ number_used: no === 'AA283' }));
  assert.deepEqual(used.number, { value: 'AA283', read: null, marks: [{ reason: 'numberUsed' }] });
  assert.deepEqual(before.sent.map(a => a.p_gr_no ?? null), [null, 'AA283'], 'the number is sent as read');
});

test('WH-809: a database with the rule: the number of fill is filled in, onPage without a mark, read with one', async () => {
  const plain = await readWith(() => ({ number_used: false, fill: { number: 'A0283', mark: false, number_used: false } }));
  assert.deepEqual(plain.number, { value: 'A0283', read: null, marks: [], onPage: 'AA283' });
  const marked = await readWith(() => ({ number_used: false, fill: { number: 'B0283', mark: true, number_used: false } }), { grn_prefix: 'AB', grn_number: '283' });
  assert.deepEqual(marked.number, { value: 'B0283', read: 'AB283', marks: [{ reason: 'hardToRead' }] });
  const hyphen = await readWith(() => ({ number_used: false, fill: { number: 'A0283', mark: false, number_used: false } }), { grn_prefix: 'AA-', grn_number: '283' });
  assert.deepEqual(hyphen.sent.at(-1), { p_gr_no: 'AA-283' }, 'the hyphen goes to the database as read');
  assert.deepEqual(hyphen.number, { value: 'A0283', read: null, marks: [], onPage: 'AA-283' });
});

test('WH-809: "already used" is about the number filled in, not about what was read', async () => {
  const filledUsed = await readWith(() => ({ number_used: false, fill: { number: 'A0283', mark: false, number_used: true } }));
  assert.deepEqual(filledUsed.number, { value: 'A0283', read: 'AA283', marks: [{ reason: 'numberUsed' }] });
  const readUsed = await readWith(() => ({ number_used: true, fill: { number: 'A0283', mark: false, number_used: false } }));
  assert.deepEqual(readUsed.number, { value: 'A0283', read: null, marks: [], onPage: 'AA283' });
});

test('WH-809: a fill that is not one (no text number) is passed over: the number as read', async () => {
  for (const fill of [null, 'A0283', { number: 283, mark: false }, { mark: true }, []]) {
    const odd = await readWith(() => ({ number_used: true, fill }));
    assert.deepEqual(odd.number, { value: 'AA283', read: null, marks: [{ reason: 'numberUsed' }] }, JSON.stringify(fill));
  }
});

test('WH-809: the letter never reaches the reader: the question is asked before the number is checked, with the photo and the key only', async () => {
  const run = await readWith(() => ({ number_used: false, fill: { number: 'A0283', mark: false, number_used: false } }));
  assert.equal(run.asked.length, 1);
  assert.equal(run.asked[0].length, 3);
  assert.ok(run.asked[0][0] instanceof Uint8Array);
  assert.equal(run.asked[0][1], FAKE_KEY);
  assert.ok(run.asked[0][2] instanceof AbortSignal);
  assert.ok(run.order.indexOf('ask') < run.order.lastIndexOf('rpc:register_photo_check'), run.order.join(','));
});

// ----- WH-810: the facility's own rack lists (spec grn-register-photo.md 3b, steps 1 and 7, criteria 23 and 27) ------------------------

const placePage = () => makePageJson({ lines: [{ particulars: 'Potato', quantity: '2', rack: 'R12', floor: 'upper', chamber: 'room 2' }] });

test('WH-810: the lines are divided by the lists get_rack_presets answers, read with the caller\'s own token (criterion 23)', async () => {
  const seen = [];
  const res = await handle(makeReq(), makeDeps({
    askFn: async () => placePage(),
    rpcHandlers: {
      get_rack_presets: (args, init) => {
        seen.push({ args, authorization: new Headers(init.headers).get('Authorization') });
        return jsonResp({ success: true, floor: ['Ground', 'Upper'], chamber: ['Room 1', 'Room 2'], version: 3 });
      },
    },
  }));
  assert.equal(res.status, 200);
  const { reading } = await res.json();
  assert.deepEqual(reading.lines[0].rack, { value: 'R12', read: null, marks: [] });
  assert.deepEqual(reading.lines[0].floor, { value: 'Upper', read: null, marks: [] });
  assert.deepEqual(reading.lines[0].chamber, { value: 'Room 2', read: null, marks: [] });
  assert.deepEqual(seen, [{ args: {}, authorization: 'Bearer fictional-jwt' }], 'read once, with the caller\'s token and no arguments');
});

// What becomes of words in the floor or chamber box that match no label (rack, mark) is open: High review Medium M1, WH-810 rework 1. These
// two tests pin only that such words are no floor or chamber.
test('WH-810: with the starting lists the same line has no floor or chamber of its own', async () => {
  const res = await handle(makeReq(), makeDeps({ askFn: async () => placePage() }));
  assert.equal(res.status, 200);
  const { reading } = await res.json();
  assert.equal(reading.lines[0].floor.value, null);
  assert.equal(reading.lines[0].chamber.value, null);
});

test('WH-810: lists that cannot be read fail the page as the customer list does (step 7)', async () => {
  const cases = [
    ['older backend, PGRST202', () => jsonResp({ code: 'PGRST202', message: 'not found' }, 404), 502, 'READ_FAILED'],
    ['refused', () => jsonResp({ success: false, error: 'Customer access denied' }), 502, 'READ_FAILED'],
    ['floor not a list', () => jsonResp({ success: true, floor: 'BASE', chamber: [] }), 502, 'READ_FAILED'],
    ['chamber missing', () => jsonResp({ success: true, floor: ['F1'] }), 502, 'READ_FAILED'],
    ['not JSON', () => new Response('<html>', { status: 200 }), 502, 'READ_FAILED'],
    ['permission refused', () => jsonResp({ code: '42501', message: 'Staff access required' }, 403), 403, 'NOT_ALLOWED'],
  ];
  for (const [label, reply, status, code] of cases) {
    // The customer list failing the same way gives the same answer: the lists are one step.
    for (const failing of ['get_rack_presets', 'search_customers']) {
      const res = await handle(makeReq(), makeDeps({ askFn: async () => placePage(), rpcHandlers: { [failing]: reply } }));
      assert.equal(res.status, status, `${failing}: ${label}`);
      const body = await res.json();
      assert.equal(body.success, false, `${failing}: ${label}`);
      assert.equal(body.code, code, `${failing}: ${label}`);
      assert.equal('reading' in body, false, `${failing}: ${label}`);
    }
  }
});

test('WH-810: empty lists are read, not refused: no floor or chamber is found (both lists emptied)', async () => {
  const res = await handle(makeReq(), makeDeps({
    askFn: async () => placePage(),
    rpcHandlers: { get_rack_presets: () => jsonResp({ success: true, floor: [], chamber: [] }) },
  }));
  assert.equal(res.status, 200);
  const { reading } = await res.json();
  assert.equal(reading.lines[0].floor.value, null);
  assert.equal(reading.lines[0].chamber.value, null);
});

test('WH-810: the lists are never sent to the reader: it is asked with the photo and key only, before they are read (criterion 27)', async () => {
  const order = [];
  const asked = [];
  const res = await handle(makeReq(), makeDeps({
    order,
    askFn: async (...args) => { asked.push(args); return placePage(); },
    rpcHandlers: { get_rack_presets: () => jsonResp({ success: true, floor: ['Upper Deck Zq'], chamber: ['Room Zq 2'] }) },
  }));
  assert.equal(res.status, 200);
  assert.equal(asked.length, 1);
  assert.equal(asked[0].length, 3);
  assert.ok(asked[0][0] instanceof Uint8Array);
  assert.equal(asked[0][1], FAKE_KEY);
  assert.ok(asked[0][2] instanceof AbortSignal);
  assert.ok(order.indexOf('ask') >= 0 && order.indexOf('ask') < order.indexOf('rpc:get_rack_presets'), order.join(','));
  const photoText = Buffer.from(asked[0][0]).toString('latin1');
  assert.equal(photoText.includes('Zq'), false);
});
