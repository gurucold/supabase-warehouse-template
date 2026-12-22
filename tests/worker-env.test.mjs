import { test } from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, readFileSync, readdirSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { workerEnv, workerEnvNames } from '../functions/main/worker-env.ts';
import { HELLO_TEXT, PROOF_LASTS_MS, WORKER_PROOF_PATH, helloAnswerer } from '../functions/main/hello.ts';

const functions = new URL('../functions/', import.meta.url).pathname;
const router = readFileSync(join(functions, 'main/index.ts'), 'utf8');
const compose = readFileSync(new URL('../docker/docker-compose.yml', import.meta.url), 'utf8');

// Every environment name a function can read: its own files and, transitively,
// each relative module they import (static or dynamic).
function namesRead(entry) {
  const seen = new Set();
  const names = new Set();
  const visit = file => {
    if (seen.has(file)) return;
    seen.add(file);
    // operator-otp and central-exchange wrap the lookup for their unit tests and read through deps.env('NAME').
    let source = readFileSync(file, 'utf8').replace('env: name => Deno.env.get(name)', '')
      // pairing-redeem and app-download (WH-146) take the lookup as a parameter whose default is the adapter, and read through env('NAME').
      .replace(/env: \(name: string\) => string \| undefined = name => Deno\.env\.get\(name\)/g, '');
    // The print modules take the environment as a function (print-config.ts: `get('PRINT_TRANSPORT')`). The adapter
    // `name => Deno.env.get(name)` is allowed only as the argument of those functions, and the names they read are the ones
    // print-config.ts spells out, counted below as read by every file that imports it.
    const adapter = /\b(?:printTransportName|bridgeBaseUrl|cupsQueueUrl|cancelCupsJob|printerName)\(((?:[^()]|\([^()]*\))*?,\s*)?name => Deno\.env\.get\(name\)(?:,\s*\w+)?\)/g;
    source = source.replace(adapter, '').replace('const get: EnvGet = name => Deno.env.get(name);', '');
    assert.doesNotMatch(source, /Deno\.env\.(?:toObject|get\((?!['"][A-Z0-9_]+['"]\)))/, `${file} reads the environment by a computed name`);
    for (const match of source.matchAll(/(?:Deno\.env\.get|deps\.env|(?<![.\w])env)\(\s*['"]([A-Z0-9_]+)['"]\s*\)/g)) names.add(match[1]);
    // print-config.ts functions read the environment through the function they are given; the names each one asks for:
    if (!file.endsWith('/_shared/print-config.ts') && /from\s+['"]\.\/print-config\.ts['"]|from\s+['"]\.\.\/_shared\/print-config\.ts['"]/.test(source)) {
      if (/\b(?:printTransportName|printerName)\b/.test(source)) names.add('PRINT_TRANSPORT');
      if (/\b(?:printerName|cupsQueueUrl|configuredPrinterName)\b/.test(source)) names.add('PRINTER_NAME');
      if (/\bbridgeBaseUrl\b/.test(source)) names.add('PRINTBRIDGE_URL');
    }
    for (const match of source.matchAll(/(?:from\s+|import\s*\(\s*|import\s+)['"](\.{1,2}\/[^'"]+)['"]/g)) visit(resolve(dirname(file), match[1]));
  };
  visit(entry);
  return [...names].sort();
}

const container = {
  JWT_SECRET: 'unit-test-signing-secret-0123456789abcdef', SUPABASE_URL: 'http://gateway:8000', SUPABASE_REST_URL: 'http://rest:3000', SUPABASE_STORAGE_URL: 'http://storage:5000', SUPABASE_ANON_KEY: 'unit-anon',
  SUPABASE_SERVICE_ROLE_KEY: 'unit-service', SUPABASE_PUBLIC_URL: 'https://api.example.test', PDF_RENDERER_URL: 'http://pdf-renderer:3000',
  APP_ENV: 'production', AUTH_MODE: 'operator', VERIFY_JWT: 'true', INSTANCE_MANIFEST_PATH: '/etc/warehouse/instance.json',
  CENTRAL_ISSUER: 'https://login.example.test', CENTRAL_JWKS_URL: 'https://login.example.test/jwks.json',
  SUPABASE_DB_URL: 'postgresql://postgres:unit-db-password@db:5432/postgres', PATH: '/usr/bin', HOME: '/root', HOSTNAME: 'abc',
};

test('each worker list is exactly what the function and its shared modules read', () => {
  for (const [name, listed] of Object.entries(workerEnvNames)) {
    // sweep-print-jobs imports only the STUCK_AFTER_MS constant of print-cancel.ts and never calls its CUPS code, so the queue name it
    // reaches by import (not by call) is not read.
    const reads = namesRead(join(functions, name, 'index.ts')).filter(variable => name !== 'sweep-print-jobs' || !/^PRINT/.test(variable));
    assert.deepEqual([...listed].sort(), reads, name);
  }
});

test('cancel-print-job reaches CUPS only (no bridge address or token) and both REST-client functions go direct (SUPABASE_STORAGE_URL)', () => {
  assert.deepEqual([...workerEnvNames['cancel-print-job']].filter(name => name.startsWith('PRINT')).sort(), ['PRINTER_NAME', 'PRINT_TRANSPORT']);
  for (const name of ['cancel-print-job', 'sweep-print-jobs']) assert.ok(workerEnvNames[name].includes('SUPABASE_STORAGE_URL'), name);
});

test('every function the router can start has a list, and the router passes only that list', () => {
  const allowed = [...router.matchAll(/'([a-z][a-z-]+)'/g)].map(match => match[1]).filter(name => existsSync(join(functions, name, 'index.ts')));
  assert.ok(allowed.includes('hello') && allowed.includes('generate-invoice-pdf'), 'router names were read');
  // Sign-in endpoints are reachable with the anon key only, and the sensor
  // bridge's endpoint with its own ingest key: they are in the router's public set.
  const publicSet = /const publicFunctions = new Set\(\[([^\]]+)\]\)/.exec(router)[1];
  assert.deepEqual([...publicSet.matchAll(/'([a-z-]+)'/g)].map(match => match[1]),
    ['hello', 'get-public-config', 'operator-otp', 'central-exchange', 'ingest-sensor-readings', 'pairing-redeem', 'app-download']);
  // pairing-redeem and app-download (WH-146) are reached before the phone has a key or a session; both answer 404 unless INGRESS is local-only.
  assert.match(router, /const allowed = new Set\(\[\.\.\.publicFunctions, \.\.\.serviceFunctions, /);
  // Print routes (refused with PRINTING_OFF while the capability is off), the service-key route, and cancel-print-job, which stays
  // open while printing is off.
  const setOf = variable => [...new RegExp(`const ${variable} = new Set\\(\\[([^\\]]+)\\]\\)`).exec(router)[1].matchAll(/'([a-z-]+)'/g)].map(match => match[1]);
  assert.deepEqual(setOf('printFunctions'), ['get-printer-status', 'print-grn-preprinted', 'print-dispatch-preprinted', 'print-invoice-preprinted']);
  assert.equal(existsSync(join(functions, 'print-via-ipp/index.ts')), false, 'WH-734: print-via-ipp is removed');
  assert.ok(!allowed.includes('print-via-ipp'), 'WH-734: print-via-ipp is not routable');
  assert.equal(workerEnvNames['print-via-ipp'], undefined, 'WH-734: print-via-ipp has no worker env list');
  assert.deepEqual(setOf('serviceFunctions'), ['sweep-print-jobs']);
  assert.match(router, /\.\.\.printFunctions, 'cancel-print-job'/);
  for (const name of [...setOf('printFunctions'), 'cancel-print-job', 'sweep-print-jobs']) {
    assert.ok(allowed.includes(name), `${name} is routable`);
  }
  assert.match(router, /!publicFunctions\.has\(name\) && !serviceFunctions\.has\(name\)\) await verifySignedInRequest/);
  assert.match(router, /printFunctions\.has\(name\) && !\(await printingEnabled\(\)\)/);
  assert.doesNotMatch(router, /Printing is not configured for this operator instance/, 'the old 503 is gone');
  for (const name of allowed) {
    assert.ok(workerEnvNames[name], `${name} has no environment list`);
  }
  // PRINTBRIDGE_TOKEN reaches the workers that send to the bridge, and no other.
  const withToken = Object.keys(workerEnvNames).filter(name => workerEnvNames[name].includes('PRINTBRIDGE_TOKEN')).sort();
  assert.deepEqual(withToken, ['get-printer-status', 'print-dispatch-preprinted', 'print-grn-preprinted', 'print-invoice-preprinted']);
  assert.deepEqual(Object.fromEntries(workerEnv('print-grn-preprinted', { ...container, PRINT_TRANSPORT: 'bridge', PRINTER_NAME: 'LQ1310_RAW', PRINTBRIDGE_URL: 'http://192.0.2.1:6632', PRINTBRIDGE_TOKEN: 'unit-token' }))
    .PRINTBRIDGE_TOKEN, 'unit-token');
  assert.ok(!workerEnv('get-config', { ...container, PRINTBRIDGE_TOKEN: 'unit-token' }).some(([key]) => key === 'PRINTBRIDGE_TOKEN'));
  // The container environment is read once, as the source the list selects from.
  assert.equal(router.match(/Deno\.env\.toObject/g).length, 1, 'router must not copy the whole environment');
  assert.match(router, /envVars: workerEnv\(name, Deno\.env\.toObject\(\), extra\),/);
  assert.throws(() => workerEnv('not-a-function', container), /No environment list/);
});

test('public workers get no signing secret, and no worker gets a database address or an unlisted value', () => {
  assert.deepEqual(workerEnv('hello', container), []);
  for (const name of ['hello', 'get-public-config', 'operator-otp', 'central-exchange', 'ingest-sensor-readings']) {
    assert.ok(!workerEnv(name, container).some(([key]) => key === 'JWT_SECRET'), `${name} holds JWT_SECRET`);
  }
  // The sensor ingest worker gets the RPC address and the server key, nothing else.
  assert.deepEqual(Object.fromEntries(workerEnv('ingest-sensor-readings', container)), {
    SUPABASE_URL: 'http://gateway:8000', SUPABASE_SERVICE_ROLE_KEY: 'unit-service', SUPABASE_REST_URL: 'http://rest:3000',
  });
  assert.deepEqual(Object.fromEntries(workerEnv('operator-otp', container)), {
    APP_ENV: 'production', AUTH_MODE: 'operator', SUPABASE_URL: 'http://gateway:8000', SUPABASE_SERVICE_ROLE_KEY: 'unit-service', SUPABASE_REST_URL: 'http://rest:3000',
  });
  // The central settings reach the exchange and the public configuration, not the SMS sign-in or a signed-in function.
  assert.deepEqual(Object.fromEntries(workerEnv('central-exchange', container)), {
    APP_ENV: 'production', AUTH_MODE: 'operator', SUPABASE_URL: 'http://gateway:8000', SUPABASE_SERVICE_ROLE_KEY: 'unit-service',
    SUPABASE_PUBLIC_URL: 'https://api.example.test', CENTRAL_ISSUER: 'https://login.example.test', CENTRAL_JWKS_URL: 'https://login.example.test/jwks.json',
    SUPABASE_REST_URL: 'http://rest:3000',
  });
  // The key file's text is passed by the router to the exchange only; its name also tells get-public-config that keys are configured.
  const withKeys = name => Object.fromEntries(workerEnv(name, { ...container, CENTRAL_JWKS_FILE: 'central-jwks.json', CENTRAL_JWKS_DIR: '/etc/warehouse/public' }, { CENTRAL_JWKS_JSON: '{"keys":[]}' }));
  assert.equal(withKeys('central-exchange').CENTRAL_JWKS_JSON, '{"keys":[]}');
  assert.equal(withKeys('central-exchange').CENTRAL_JWKS_FILE, 'central-jwks.json');
  assert.equal(withKeys('get-public-config').CENTRAL_JWKS_FILE, 'central-jwks.json');
  for (const name of Object.keys(workerEnvNames)) {
    if (name !== 'central-exchange') assert.ok(!('CENTRAL_JWKS_JSON' in withKeys(name)), `${name} received the key set`);
    assert.ok(!('CENTRAL_JWKS_DIR' in withKeys(name)), `${name} received the key directory`);
  }
  // The router reads the file only for the exchange, only by a plain file name, and survives a missing file.
  assert.match(router, /if \(name === 'central-exchange'\) \{\n      const file = Deno\.env\.get\('CENTRAL_JWKS_FILE'\);/);
  assert.match(router, /\/\^\[A-Za-z0-9\]\[A-Za-z0-9\._-\]\{0,99\}\$\/\.test\(file\)/);
  assert.match(router, /try \{\n          extra\.CENTRAL_JWKS_JSON = await Deno\.readTextFile\(`\$\{directory\}\/\$\{file\}`\);\n        \} catch \{/);
  assert.ok(workerEnv('get-public-config', container).some(([key]) => key === 'CENTRAL_ISSUER'));
  for (const name of ['operator-otp', 'get-config', 'generate-grn-pdf', 'ingest-sensor-readings']) {
    assert.ok(!workerEnv(name, container).some(([key]) => key.startsWith('CENTRAL_')), `${name} holds a central setting`);
  }
  for (const name of Object.keys(workerEnvNames)) {
    const pairs = workerEnv(name, container, { INSTANCE_MANIFEST_JSON: '{}' });
    for (const [key, value] of pairs) {
      assert.ok(workerEnvNames[name].includes(key), `${name} received ${key}`);
      assert.doesNotMatch(value, /unit-db-password/);
    }
    assert.ok(!pairs.some(([key]) => ['SUPABASE_DB_URL', 'PATH', 'HOME', 'HOSTNAME', 'VERIFY_JWT', 'INSTANCE_MANIFEST_PATH'].includes(key)), name);
  }
  // Functions that verify a user token need the secret (get-config, the PDFs).
  for (const name of ['get-config', 'generate-grn-pdf']) {
    assert.ok(workerEnv(name, container).some(([key]) => key === 'JWT_SECRET'), `${name} cannot verify tokens`);
  }
  // The manifest text reaches get-public-config only.
  assert.ok(workerEnv('get-public-config', container, { INSTANCE_MANIFEST_JSON: '{"a":1}' }).some(([key, value]) => key === 'INSTANCE_MANIFEST_JSON' && value === '{"a":1}'));
  assert.ok(!workerEnv('get-config', container, { INSTANCE_MANIFEST_JSON: '{"a":1}' }).some(([key]) => key === 'INSTANCE_MANIFEST_JSON'));
  // An unset variable is left out rather than passed as the text "undefined".
  assert.deepEqual(workerEnv('get-config', { JWT_SECRET: 'x' }), [['JWT_SECRET', 'x']]);
});

test('the functions container holds no database address', () => {
  const block = compose.slice(compose.indexOf('\n  functions:\n'), compose.indexOf('\n  db:\n'));
  assert.ok(block.includes('SUPABASE_SERVICE_ROLE_KEY'), 'functions block was read');
  // Central sign-in settings are optional: a state written before they existed must still render.
  assert.ok(block.includes('CENTRAL_ISSUER: ${CENTRAL_ISSUER:-}') && block.includes('CENTRAL_JWKS_URL: ${CENTRAL_JWKS_URL:-}'));
  assert.ok(block.includes('CENTRAL_JWKS_FILE: ${CENTRAL_JWKS_FILE:-}') && block.includes('CENTRAL_JWKS_DIR: /etc/warehouse/public'));
  assert.ok(block.includes('- ${WAREHOUSE_PUBLIC_PATH:?Run through scripts/compose.sh}:/etc/warehouse/public:ro'), 'the key file directory is mounted read-only');
  // The database container has no central setting: adding one would recreate it on upgrade.
  assert.doesNotMatch(compose.slice(compose.indexOf('\n  db:\n')), /CENTRAL_/);
  assert.doesNotMatch(block, /SUPABASE_DB_URL|POSTGRES_PASSWORD/);
  for (const dir of readdirSync(functions, { recursive: true })) {
    if (String(dir).endsWith('.ts')) assert.doesNotMatch(readFileSync(join(functions, String(dir)), 'utf8'), /SUPABASE_DB_URL/, String(dir));
  }
});

test('get-public-config runs with the anon key only, never the service-role key (migration 123: get_public_config)', () => {
  assert.ok(!workerEnvNames['get-public-config'].includes('SUPABASE_SERVICE_ROLE_KEY'));
  assert.ok(!workerEnv('get-public-config', container, { INSTANCE_MANIFEST_JSON: '{}' }).some(([key]) => key === 'SUPABASE_SERVICE_ROLE_KEY'));
  assert.ok(workerEnv('get-public-config', container).some(([key]) => key === 'SUPABASE_ANON_KEY'));
  const source = readFileSync(new URL('../functions/get-public-config/index.ts', import.meta.url), 'utf8');
  assert.match(source, /rpc\('get_public_config'/);
  assert.doesNotMatch(source, /SERVICE_ROLE/);
});

test('WH-753 r2: router passes incoming req to answerHello and tags the clean worker Request with EdgeRuntime.applySupabaseTag; helloAnswerer coalesces concurrent /hello/worker calls', async () => {
  // Router wiring: passes req into answerHello(path, req) and tags the fresh Request with EdgeRuntime.applySupabaseTag(asker, question) before worker.fetch(question).
  assert.match(router, /if \(name === 'hello'\) return await answerHello\(path, req\);/);
  assert.match(router, /const question = new Request\('http:\/\/localhost\/hello'\);\s*EdgeRuntime\.applySupabaseTag\(asker, question\);\s*return await worker\.fetch\(question\);/);

  // Coalescing, caching, asker forwarding, and failure handling in helloAnswerer.
  let clock = 1000;
  const startedWith = [];
  let release;
  const gate = new Promise(resolve => { release = resolve; });
  const answer = helloAnswerer({
    now: () => clock,
    start: async asker => {
      startedWith.push(asker);
      await gate;
      return new Response(HELLO_TEXT, { status: 200 });
    },
  });

  // Plain /hello does not start a worker.
  const plain = await answer('/hello', new Request('http://localhost/hello'));
  assert.equal(plain.status, 200);
  assert.equal(await plain.text(), HELLO_TEXT);
  assert.equal(startedWith.length, 0);

  // 20 concurrent /hello/worker requests coalesce into ONE start receiving the first asker Request.
  const askers = Array.from({ length: 20 }, (_, i) => new Request(`http://localhost/hello/worker?n=${i}`));
  const pending = askers.map(req => answer(WORKER_PROOF_PATH, req));
  release();
  const responses = await Promise.all(pending);
  assert.equal(startedWith.length, 1, '20 concurrent probes start only 1 worker');
  assert.equal(startedWith[0], askers[0], 'first asker Request is forwarded for EdgeRuntime.applySupabaseTag');
  for (const res of responses) {
    assert.equal(res.status, 200);
    assert.equal(await res.text(), HELLO_TEXT);
  }

  // Within PROOF_LASTS_MS (5 min), cached: no second start.
  clock += PROOF_LASTS_MS - 1;
  const cached = await answer(WORKER_PROOF_PATH, new Request('http://localhost/hello/worker'));
  assert.equal(cached.status, 200);
  assert.equal(startedWith.length, 1);

  // After PROOF_LASTS_MS, probes start again; a non-200 answer yields 503 and does not cache.
  let failCalls = 0;
  const failing = helloAnswerer({
    now: () => clock,
    start: async () => { failCalls += 1; return new Response('err', { status: 500 }); },
  });
  const bad1 = await failing(WORKER_PROOF_PATH, new Request('http://localhost/hello/worker'));
  assert.equal(bad1.status, 503);
  const bad2 = await failing(WORKER_PROOF_PATH, new Request('http://localhost/hello/worker'));
  assert.equal(bad2.status, 503);
  assert.equal(failCalls, 2, 'a failed probe is not cached');
});
