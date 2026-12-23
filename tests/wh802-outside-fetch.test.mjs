import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readdirSync, readFileSync, rmSync } from 'node:fs';
import { createServer as createHttpServer } from 'node:http';
import { createSecureServer } from 'node:http2';
import { tmpdir } from 'node:os';
import { join, relative } from 'node:path';
import { fileURLToPath } from 'node:url';
import { ask } from '../functions/read-grn-page/ask.ts';
import { ReadFailure } from '../functions/read-grn-page/errors.ts';
import { outsideFetch } from '../functions/_shared/outside-fetch.ts';
import { deliverOtp, Msg91DeliveryError } from '../functions/operator-otp/provider.ts';

const ROOT = fileURLToPath(new URL('..', import.meta.url));
const FUNCTIONS_DIR = join(ROOT, 'functions');

let importSeq = 0;
async function loadFreshOutsideFetch() {
  importSeq += 1;
  const mod = await import(`../functions/_shared/outside-fetch.ts?fresh=${importSeq}`);
  return mod.outsideFetch;
}

function generateSelfSignedCert() {
  const dir = mkdtempSync(join(tmpdir(), 'warehouse-wh802-tls-'));
  const keyPath = join(dir, 'key.pem');
  const certPath = join(dir, 'cert.pem');
  execFileSync('openssl', [
    'req', '-x509', '-newkey', 'rsa:2048', '-nodes',
    '-keyout', keyPath, '-out', certPath,
    '-days', '1', '-subj', '/CN=127.0.0.1',
  ], { stdio: 'ignore' });
  const key = readFileSync(keyPath);
  const cert = readFileSync(certPath);
  rmSync(dir, { recursive: true, force: true });
  return { key, cert };
}

function walkTsFiles(dir, out = []) {
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = join(dir, entry.name);
    if (entry.isDirectory()) {
      if (entry.name === 'vendor') continue;
      walkTsFiles(full, out);
    } else if (entry.isFile() && entry.name.endsWith('.ts')) {
      out.push(full);
    }
  }
  return out;
}

// ----- 1. Unit tests of functions/_shared/outside-fetch.ts -----

test('WH-802: outsideFetch creates HTTP/1.1 client once with exact options, reuses it for https, and enforces redirect error', async () => {
  const savedDeno = globalThis.Deno;
  const createCalls = [];
  const sent = [];
  const fakeClient = { kind: 'http1-only-client' };
  globalThis.Deno = {
    createHttpClient(options) {
      createCalls.push(options);
      return fakeClient;
    },
  };
  try {
    const freshOutsideFetch = await loadFreshOutsideFetch();
    const send = async (input, init) => {
      sent.push({ input, init });
      return new Response('ok', { status: 200 });
    };
    const wrapped = freshOutsideFetch(send);
    await wrapped('https://control.msg91.com/api/v5/flow/', { method: 'POST', redirect: 'follow', headers: { 'x-a': '1' } });
    await wrapped('https://api.anthropic.com/v1/messages', { method: 'POST', redirect: 'manual' });
    await wrapped(new URL('https://central.example/jwks.json'), { method: 'GET' });

    assert.equal(createCalls.length, 1, 'HTTP/1.1 client must be created once per worker');
    assert.deepEqual(createCalls[0], { http2: false, poolMaxIdlePerHost: 0 });
    assert.equal(sent.length, 3);
    for (const call of sent) {
      assert.equal(call.init.client, fakeClient, `client reused for ${String(call.input)}`);
      assert.equal(call.init.redirect, 'error', `redirect error enforced for ${String(call.input)}`);
    }
    assert.equal(sent[0].init.method, 'POST');
    assert.deepEqual(sent[0].init.headers, { 'x-a': '1' });
  } finally {
    if (savedDeno === undefined) delete globalThis.Deno;
    else globalThis.Deno = savedDeno;
  }
});

test('WH-802: outsideFetch does not create or pass client for plain http:// URLs and still enforces redirect error', async () => {
  const savedDeno = globalThis.Deno;
  let createCalls = 0;
  const sent = [];
  globalThis.Deno = {
    createHttpClient() {
      createCalls += 1;
      return { kind: 'should-not-be-created' };
    },
  };
  try {
    const freshOutsideFetch = await loadFreshOutsideFetch();
    const wrapped = freshOutsideFetch(async (input, init) => {
      sent.push({ input, init });
      return new Response('ok', { status: 200 });
    });
    await wrapped('http://127.0.0.1:8080/print/raw', { method: 'POST', redirect: 'follow', body: 'bytes' });
    await wrapped('HTTP://printer.local:9000/health', { method: 'GET' });

    assert.equal(createCalls, 0, 'plain http:// must not call Deno.createHttpClient');
    assert.equal(sent.length, 2);
    for (const call of sent) {
      assert.equal('client' in call.init, false, `no client passed for ${String(call.input)}`);
      assert.equal(call.init.redirect, 'error', `redirect error enforced for ${String(call.input)}`);
    }
    assert.equal(sent[0].init.method, 'POST');
    assert.equal(sent[0].init.body, 'bytes');
  } finally {
    if (savedDeno === undefined) delete globalThis.Deno;
    else globalThis.Deno = savedDeno;
  }
});

test('WH-802: outsideFetch falls back cleanly when Deno.createHttpClient throws or is absent and logs no secret or URL', async () => {
  const savedDeno = globalThis.Deno;
  const savedError = console.error;
  const logged = [];
  console.error = (...args) => logged.push(args.join(' '));
  const secretUrl = 'https://secret-host.example/api?token=TOP_SECRET_VALUE';

  try {
    // (a) Deno.createHttpClient throws
    globalThis.Deno = {
      createHttpClient() {
        throw new RangeError('unsupported option for https://secret-host.example TOP_SECRET_VALUE');
      },
    };
    const throwingFetch = await loadFreshOutsideFetch();
    const seenA = [];
    const resA = await throwingFetch(async (input, init) => {
      seenA.push({ input, init });
      return new Response('sent', { status: 200 });
    })(secretUrl, { method: 'POST', redirect: 'follow' });
    assert.equal(resA.status, 200);
    assert.equal(seenA.length, 1);
    assert.equal(seenA[0].init.redirect, 'error');
    assert.equal('client' in seenA[0].init, false);
    assert.equal(logged.length, 1);
    assert.match(logged[0], /^outside-fetch: no HTTP\/1\.1 client, the runtime's own is used: RangeError$/);
    assert.doesNotMatch(logged[0], /secret-host|TOP_SECRET_VALUE|token/i);

    // (b) Deno global absent
    delete globalThis.Deno;
    logged.length = 0;
    const absentFetch = await loadFreshOutsideFetch();
    const seenB = [];
    const resB = await absentFetch(async (input, init) => {
      seenB.push({ input, init });
      return new Response('sent', { status: 200 });
    })(secretUrl, { method: 'GET' });
    assert.equal(resB.status, 200);
    assert.equal(seenB.length, 1);
    assert.equal(seenB[0].init.redirect, 'error');
    assert.equal('client' in seenB[0].init, false);
    assert.equal(logged.length, 1);
    assert.doesNotMatch(logged[0], /secret-host|TOP_SECRET_VALUE|token/i);
  } finally {
    console.error = savedError;
    if (savedDeno === undefined) delete globalThis.Deno;
    else globalThis.Deno = savedDeno;
  }
});

// ----- 2. Anthropic ask() redirect refusal -----

test('WH-802: read-grn-page ask() enforces redirect error via outsideFetch and maps refused redirect to SERVER_NO_INTERNET with no retry', async () => {
  const savedFetch = globalThis.fetch;
  const apiKey = 'sk-ant-fictional-test-key-never-real';
  const calls = [];
  globalThis.fetch = async (input, init) => {
    calls.push({ url: String(input), redirect: init?.redirect });
    throw new TypeError('redirect refused to https://evil-redirect.example/steal-photo');
  };
  try {
    await assert.rejects(
      () => ask(new Uint8Array([0xff, 0xd8, 0xff, 0xd9]), apiKey, new AbortController().signal),
      error => {
        assert.ok(error instanceof ReadFailure);
        assert.equal(error.code, 'SERVER_NO_INTERNET');
        assert.equal(error.status, 503);
        assert.equal(error.message, 'The server could not reach the Claude API');
        assert.doesNotMatch(error.message, /evil-redirect|steal-photo|sk-ant-fictional/i);
        return true;
      },
    );
    assert.equal(calls.length, 1, 'must not retry on refused redirect');
    assert.equal(calls[0].url, 'https://api.anthropic.com/v1/messages');
    assert.equal(calls[0].redirect, 'error', 'ask() must enforce redirect: error via outsideFetch');
  } finally {
    globalThis.fetch = savedFetch;
  }
});

// ----- 3. Local HTTPS (HTTP/1.1 + cert refusal) & local HTTP (302 redirect refusal + timeout) -----

test('WH-802: local HTTPS server (self-signed) is refused by TLS check; local HTTP server verifies redirect refusal and timeout', async () => {
  const { key, cert } = generateSelfSignedCert();
  const tlsServer = createSecureServer({ key, cert, allowHTTP1: true });
  tlsServer.on('request', (req, res) => {
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ type: 'success', message: 'tls-ok', httpVersion: req.httpVersion }));
  });
  await new Promise(resolve => tlsServer.listen(0, '127.0.0.1', resolve));
  const tlsPort = tlsServer.address().port;

  let redirectFollowHit = false;
  const slowSockets = new Set();
  const httpServer = createHttpServer((req, res) => {
    if (req.url === '/redirect') {
      res.writeHead(302, { Location: 'http://127.0.0.1:' + httpServer.address().port + '/target' });
      res.end();
      return;
    }
    if (req.url === '/target') {
      redirectFollowHit = true;
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ ok: true }));
      return;
    }
    if (req.url === '/slow') {
      slowSockets.add(req.socket);
      req.socket.on('close', () => slowSockets.delete(req.socket));
      // Intentionally never respond before timeout.
      return;
    }
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ type: 'success', message: 'local-ok' }));
  });
  await new Promise(resolve => httpServer.listen(0, '127.0.0.1', resolve));
  const httpPort = httpServer.address().port;

  try {
    // Self-signed certificate is STILL refused by outsideFetch (certificate verification untouched).
    await assert.rejects(
      () => outsideFetch()(`https://127.0.0.1:${tlsPort}/ok`, { signal: AbortSignal.timeout(5000) }),
      error => error instanceof TypeError,
    );

    // 302 redirect is refused and never followed.
    await assert.rejects(
      () => outsideFetch()(`http://127.0.0.1:${httpPort}/redirect`, { redirect: 'follow', signal: AbortSignal.timeout(5000) }),
      error => error instanceof TypeError,
    );
    assert.equal(redirectFollowHit, false, 'redirect target must never be requested');

    // Time limit (AbortSignal.timeout) ends a stalled call cleanly.
    await assert.rejects(
      () => outsideFetch()(`http://127.0.0.1:${httpPort}/slow`, { signal: AbortSignal.timeout(100) }),
      error => error?.name === 'TimeoutError' || error?.name === 'AbortError',
    );

    // deliverOtp still fails cleanly with provider_unavailable against a refused certificate/redirect.
    await assert.rejects(
      () => deliverOtp('9888888801', '123456', 'unit-test-key', 'unit-test-template', async () => {
        return await outsideFetch()(`http://127.0.0.1:${httpPort}/redirect`);
      }),
      error => error instanceof Msg91DeliveryError && error.code === 'provider_unavailable' && error.attempts === 1,
    );
  } finally {
    for (const s of slowSockets) s.destroy();
    await new Promise(resolve => httpServer.close(resolve));
    await new Promise(resolve => tlsServer.close(resolve));
  }
});

// ----- 4. Point 4 static guard across ALL functions/**/*.ts -----

test('WH-802 point 4: every non-internal fetch in functions/**/*.ts goes through outsideFetch', () => {
  const files = walkTsFiles(FUNCTIONS_DIR);
  assert.ok(files.length > 10, 'expected to scan functions/**/*.ts files');

  const allowedLinePatterns = [
    /restBaseUrl\(/,
    /\.restUrl\(/,
    /\.storageUrl\(/,
    /PDF_RENDERER_URL/,
    /`\$\{base\}\/rpc\//,
    /\(input,\s*init\)\s*=>\s*fetch\(input,\s*init\)/,
    /\bworker\.fetch\(/,
  ];
  const violations = [];
  for (const file of files) {
    const rel = relative(ROOT, file).replace(/\\/g, '/');
    if (rel === 'functions/_shared/outside-fetch.ts') continue;
    const lines = readFileSync(file, 'utf8').split(/\r?\n/);
    for (let i = 0; i < lines.length; i += 1) {
      const line = lines[i];
      if (!/\b(?:deps\.)?fetch\(/.test(line)) continue;
      if (allowedLinePatterns.some(pattern => pattern.test(line))) continue;
      violations.push(`${rel}:${i + 1}: ${line.trim()}`);
    }
  }
  assert.deepEqual(violations, [], `direct fetch outside outsideFetch found:\n${violations.join('\n')}`);

  const requiredCallSites = [
    'functions/operator-otp/provider.ts',
    'functions/read-grn-page/ask.ts',
    'functions/central-exchange/handler.ts',
    'functions/_shared/print-transport.ts',
    'functions/get-printer-status/index.ts',
  ];
  for (const rel of requiredCallSites) {
    const content = readFileSync(join(ROOT, rel), 'utf8');
    assert.match(content, /import\s+\{\s*outsideFetch\s*\}\s+from\s+'[^']*outside-fetch\.ts'/, `${rel} must import outsideFetch`);
    assert.match(content, /\boutsideFetch\(/, `${rel} must call outsideFetch`);
  }
});
