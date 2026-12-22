import { test } from 'node:test';
import assert from 'node:assert/strict';
import { cpSync, existsSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

// tests/rpc_callers_exist.sql lists the functions that the edge functions and the app call and proves, on the migrated database, that
// none was dropped. This keeps those lists equal to the code.
const root = fileURLToPath(new URL('..', import.meta.url));
const sql = readFileSync(join(root, 'tests/rpc_callers_exist.sql'), 'utf8');
const listed = (heading) => {
  const start = sql.indexOf(heading);
  const block = sql.slice(start, sql.indexOf(']) AS n', start));
  return new Set([...block.matchAll(/'([a-z_0-9]+)'/g)].map(m => m[1]));
};
const edgeListed = new Set([
  ...listed('-- The edge functions'),
  ...listed('-- Edge functions (caller token)'),
]);
const appListed = listed('-- The app (src/ and app/)');

function sources(dir) {
  return readdirSync(dir, { withFileTypes: true }).flatMap(entry => {
    const path = join(dir, entry.name);
    if (entry.isDirectory()) return entry.name === 'vendor' ? [] : sources(path);
    return /\.ts$/.test(entry.name) && !/\.test\./.test(entry.name) ? [path] : [];
  });
}

test('every RPC an edge function calls is in the list of rpc_callers_exist.sql', () => {
  const called = new Set();
  for (const file of sources(join(root, 'functions'))) {
    const text = readFileSync(file, 'utf8');
    for (const m of text.matchAll(/\brpc\((?:deps,\s*)?'([a-z_0-9]+)'/g)) called.add(m[1]);
    for (const m of text.matchAll(/\/rpc\/([a-z_0-9]+)/g)) called.add(m[1]);
  }
  assert.ok(called.has('record_sensor_batch'), 'the direct-path call (restBaseUrl(...)/rpc/record_sensor_batch) was found');
  assert.ok(called.size >= 10, 'the edge calls were found: ' + [...called]);
  assert.deepEqual([...called].filter(name => !edgeListed.has(name)), []);
});

// Set MOBILE_CHECKOUT to an app checkout (with its node_modules: the scanner uses the app's TypeScript) to compare the app's literal
// RPC names too. The contract job of ci.yml sets it. MOBILE_MIN_CHECKOUT is the app at MOBILE_MIN_REF, the oldest build the backend still
// answers (app-compat.json): the same two checks run on it, so a function it calls cannot be dropped without raising the minimum.
const apps = [
  ['the app', 'MOBILE_CHECKOUT'],
  ['the oldest supported app (MOBILE_MIN_REF)', 'MOBILE_MIN_CHECKOUT'],
];
for (const [label, variable] of apps) {
  const skip = !process.env[variable] || !existsSync(process.env[variable] || '');
  const checkout = process.env[variable];

  test(`every RPC ${label} calls is in the list of rpc_callers_exist.sql and defined by the migrations`, { skip }, () => {
    const scratch = mkdtempSync(join(tmpdir(), 'rpc-callers-'));
    try {
      const report = join(scratch, 'report.json');
      // The scanner exits 1 when a name is missing from the migrations; the report is written either way.
      const run = spawnSync(process.execPath, [join(root, 'scripts/check-mobile-contract.mjs'), checkout, '--output', report], { encoding: 'utf8' });
      assert.ok(existsSync(report), `the contract scanner wrote no report: ${run.stderr}`);
      const parsed = JSON.parse(readFileSync(report, 'utf8'));
      assert.deepEqual(parsed.rpc.missing, [], `${label} calls a function the migrations do not define`);
      const names = new Set(parsed.calls.map(call => call.name).filter(Boolean));
      assert.ok(names.size > 50, 'the scanner found the app\'s calls');
      assert.deepEqual([...names].filter(name => !appListed.has(name)), []);
    } finally { rmSync(scratch, { recursive: true, force: true }); }
  });

  // The scanner cannot see a call made with fetch to `/rest/v1/rpc/<name>` (the print-job calls do): read those paths from the app's own files.
  test(`every RPC ${label} reaches by a fetch path is in the list of rpc_callers_exist.sql`, { skip }, () => {
    const called = new Set();
    const walk = (dir) => {
      if (!existsSync(dir)) return;
      for (const entry of readdirSync(dir, { withFileTypes: true })) {
        const path = join(dir, entry.name);
        if (entry.isDirectory()) { if (entry.name !== '__tests__' && entry.name !== 'node_modules') walk(path); continue; }
        if (!/\.(ts|tsx|js|jsx)$/.test(entry.name) || /\.test\./.test(entry.name)) continue;
        for (const m of readFileSync(path, 'utf8').matchAll(/\/rest\/v1\/rpc\/([a-z_0-9]+)/g)) called.add(m[1]);
      }
    };
    for (const dir of ['src', 'app']) walk(join(checkout, dir));
    if (variable === 'MOBILE_CHECKOUT') assert.ok(called.has('get_print_jobs'), 'the fetch-path calls were found: ' + [...called]);
    assert.deepEqual([...called].filter(name => !appListed.has(name)), []);
  });

  // The scanner reads DROP FUNCTION: a migration that drops a function the app calls makes it exit 1 and name the function. (It used to
  // read CREATE statements only, so such a drop passed.) Same gate as above: needs the app's TypeScript.
  test(`the contract scanner reports a function ${label} calls that a later migration drops`, { skip }, () => {
    const scratch = mkdtempSync(join(tmpdir(), 'rpc-callers-drop-'));
    try {
      const scan = (migrations, output) => spawnSync(process.execPath, [join(root, 'scripts/check-mobile-contract.mjs'), checkout, '--migrations', migrations, '--output', output], { encoding: 'utf8' });
      const migrations = join(scratch, 'migrations');
      cpSync(join(root, 'migrations'), migrations, { recursive: true });
      const before = scan(migrations, join(scratch, 'before.json'));
      const called = JSON.parse(readFileSync(join(scratch, 'before.json'), 'utf8')).rpc.called;
      assert.deepEqual(JSON.parse(readFileSync(join(scratch, 'before.json'), 'utf8')).rpc.missing, [], `the unchanged migrations define every name the app calls: ${before.stderr}`);
      const victim = called.find(name => name === 'get_next_grn_number') ?? called[0];
      // A DROP removes the function's definition file in the same commit; mirror that so the scanner does not see it defined by the file.
      rmSync(join(migrations, 'definitions', `${victim}.sql`), { force: true });
      writeFileSync(join(migrations, '99999999999999_drop_probe.sql'), `DROP FUNCTION public.${victim};\n`);
      const after = scan(migrations, join(scratch, 'after.json'));
      assert.equal(after.status, 1, after.stdout);
      assert.deepEqual(JSON.parse(readFileSync(join(scratch, 'after.json'), 'utf8')).rpc.missing, [victim]);
      assert.match(after.stdout, /"missingNames": 1/);
    } finally { rmSync(scratch, { recursive: true, force: true }); }
  });
}
