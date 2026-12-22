// WH-758 (S17) & WH-794: verify bundled program security checks, known-case Node.js 26.13.1 failure,
// exception ledger validation (including the live docker/program-exceptions.json), and fail-closed on unreachable feeds.
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { EXIT, main, nodeRepairs, readExceptions, shipped } from '../scripts/check-program-versions.mjs';

const REPO = fileURLToPath(new URL('..', import.meta.url));
const SHA = 'a'.repeat(64);

function makeFixtureRepo({ storageNode = '26.15.1', exceptions = [] } = {}) {
  const root = mkdtempSync(join(tmpdir(), 'warehouse-progver-'));
  for (const dir of ['cups', 'nginx', 'postgres', 'supavisor', 'edge-runtime', 'pdf-renderer', 'sensor-bridge', 'storage']) {
    mkdirSync(join(root, 'docker', dir), { recursive: true });
    writeFileSync(join(root, 'docker', dir, 'Dockerfile'), 'FROM scratch\n');
  }
  writeFileSync(join(root, 'docker/edge-runtime/Dockerfile'), `FROM supabase/edge-runtime:v1.83.0@sha256:${SHA}\n`);
  writeFileSync(join(root, 'docker/pdf-renderer/Dockerfile'), `FROM node:24.24.0-trixie@sha256:${SHA}\nARG CHS_VERSION=159.0.8154.112\n`);
  writeFileSync(join(root, 'docker/sensor-bridge/Dockerfile'), `FROM python:3.15.3-slim@sha256:${SHA}\n`);
  writeFileSync(join(root, 'docker/storage/Dockerfile'), `FROM node:${storageNode}-alpine3.24@sha256:${SHA}\n`);
  writeFileSync(join(root, 'docker/docker-compose.yml'), `services:\n  rest:\n    image: postgrest/postgrest:v16.6@sha256:${SHA}\n`);
  writeFileSync(join(root, 'docker/program-exceptions.json'), JSON.stringify({ schemaVersion: 1, exceptions }, null, 2));
  return { root, cleanup: () => rmSync(root, { recursive: true, force: true }) };
}

function makeFakeFetch({ failNode = false } = {}) {
  const okJson = body => ({ ok: true, status: 200, text: async () => JSON.stringify(body) });
  const okText = body => ({ ok: true, status: 200, text: async () => body });
  return async (url, options = {}) => {
    if (url.includes('nodejs.org/dist/index.json')) {
      if (failNode) throw new Error('network unreachable');
      return okJson([
        { version: 'v26.15.1', security: true },
        { version: 'v26.13.1', security: false },
        { version: 'v24.24.0', security: true },
      ]);
    }
    if (url.includes('raw.githubusercontent.com/supabase/edge-runtime/')) {
      return okText('DENO_VERSION=2.1.4\n');
    }
    if (url.includes('api.osv.dev/v1/query')) {
      const body = JSON.parse(options.body);
      if (body.package.name === 'python') {
        if (body.version === '3.15.0') {
          return okJson({ vulns: [{ affected: [{ package: { ecosystem: 'Bitnami', name: 'python' }, ranges: [{ type: 'SEMVER', events: [{ introduced: '3.15.0' }, { fixed: '3.15.3' }] }] }] }] });
        }
        return okJson({ vulns: [] });
      }
      if (body.package.name === 'deno') {
        return okJson({ vulns: [{ affected: [{ package: { ecosystem: 'crates.io', name: 'deno' }, ranges: [{ type: 'SEMVER', events: [{ introduced: '2.1.0' }, { fixed: '2.1.13' }] }] }] }] });
      }
    }
    if (url.includes('api.github.com/repos/PostgREST/postgrest/security-advisories')) {
      return okJson([]);
    }
    if (url.includes('last-known-good-versions.json')) {
      return okJson({ channels: { Stable: { version: '159.0.8154.112' } } });
    }
    if (url.includes('chromiumdash.appspot.com')) {
      return okJson([{ version: '159.0.8154.112', time: Date.parse('2026-12-20T00:00:00Z') }]);
    }
    throw new Error(`unexpected URL in fake fetch: ${url}`);
  };
}

test('the real docker/program-exceptions.json and shipped recipes pass validation', () => {
  const entries = readExceptions(readFileSync(join(REPO, 'docker/program-exceptions.json'), 'utf8'));
  const deno = entries.find(e => e.id === 'edge-runtime-deno-2.1.4');
  assert.ok(deno, 'WH-794 Deno 2.1.4 exception is present');
  assert.equal(deno.program, 'deno');
  assert.equal(deno.version, '2.1.4');
  assert.equal(deno.repairedIn, '2.1.13');
  assert.equal(deno.expires, '2027-03-23');
  const items = shipped(REPO);
  assert.equal(items.filter(item => item.why).length, 0, 'every Dockerfile recipe is known to RECIPES');
  assert.ok(items.some(item => item.program === 'node' && item.image === 'docker/storage/Dockerfile'));
});

test('readExceptions rejects missing fields, duplicate ids, bad program names and expiry > 90 days', () => {
  const valid = { id: 'ex-1', program: 'deno', image: 'docker/edge-runtime/Dockerfile', version: '2.1.4', repairedIn: '2.1.13', owner: 'abhiguru', reason: 'checked', reviewed: '2026-12-23', expires: '2027-03-23' };
  assert.equal(readExceptions(JSON.stringify({ schemaVersion: 1, exceptions: [valid] })).length, 1);
  assert.throws(() => readExceptions(JSON.stringify({ schemaVersion: 1, exceptions: [{ ...valid, reason: '' }] })), /"reason" is missing/);
  assert.throws(() => readExceptions(JSON.stringify({ schemaVersion: 1, exceptions: [{ ...valid, expires: '2027-03-24' }] })), /at most 90 days/);
  assert.throws(() => readExceptions(JSON.stringify({ schemaVersion: 1, exceptions: [valid, valid] })), /there twice/);
});

test('WH-758 S17: known hole Node.js 26.13.1 fails naming program, image and repair; active exception passes; expired or unreachable fails closed', async () => {
  const denoException = {
    id: 'edge-runtime-deno-2.1.4', program: 'deno', image: 'docker/edge-runtime/Dockerfile',
    version: '2.1.4', repairedIn: '2.1.13', owner: 'abhiguru', reason: 'not reachable',
    reviewed: '2026-12-23', expires: '2027-03-23',
  };
  const now = Date.parse('2026-12-23T12:00:00Z');

  // Known-case unit check on nodeRepairs directly.
  assert.deepEqual(nodeRepairs([{ version: 'v26.15.1', security: true }, { version: 'v26.13.1', security: false }], '26.13.1'), { repair: '26.15.1', elsewhere: 0 });
  assert.deepEqual(nodeRepairs([{ version: 'v26.15.1', security: true }], '26.15.1'), { repair: null, elsewhere: 0 });

  // (1) Red on known case: Node.js 26.13.1 in docker/storage/Dockerfile -> exit 1 naming program, image, version and repair.
  const red = makeFixtureRepo({ storageNode: '26.13.1', exceptions: [denoException] });
  try {
    const lines = [];
    const code = await main([], { root: red.root, fetchImpl: makeFakeFetch(), delays: [], now, out: l => lines.push(l), err: l => lines.push(l) });
    assert.equal(code, EXIT.failed);
    assert.ok(lines.some(l => /FAIL Node\.js 26\.13\.1 in docker\/storage\/Dockerfile: 26\.15\.1 is a newer security repair/.test(l)), lines.join('\n'));
  } finally { red.cleanup(); }

  // (2) Green when Node.js is 26.15.1 and Deno 2.1.4 has an active exception -> exit 0.
  const green = makeFixtureRepo({ storageNode: '26.15.1', exceptions: [denoException] });
  try {
    const lines = [];
    const code = await main([], { root: green.root, fetchImpl: makeFakeFetch(), delays: [], now, out: l => lines.push(l), err: l => lines.push(l) });
    assert.equal(code, EXIT.ok, lines.join('\n'));
    assert.ok(lines.some(l => /ACCEPTED Deno 2\.1\.4 in docker\/edge-runtime\/Dockerfile: 2\.1\.13.*accepted until 2027-03-23/.test(l)), lines.join('\n'));
  } finally { green.cleanup(); }

  // (3) Expired exception fails -> exit 1.
  const expired = makeFixtureRepo({ storageNode: '26.15.1', exceptions: [denoException] });
  try {
    const lines = [];
    const code = await main([], { root: expired.root, fetchImpl: makeFakeFetch(), delays: [], now: Date.parse('2027-03-24T00:00:00Z'), out: l => lines.push(l), err: l => lines.push(l) });
    assert.equal(code, EXIT.failed);
    assert.ok(lines.some(l => /FAIL Deno 2\.1\.4.*ended on 2027-03-23/.test(l)), lines.join('\n'));
  } finally { expired.cleanup(); }

  // (4) Unreachable feed says NOT CHECKED and exits 2, never 0 ("good").
  const offline = makeFixtureRepo({ storageNode: '26.15.1', exceptions: [denoException] });
  try {
    const lines = [];
    const code = await main([], { root: offline.root, fetchImpl: makeFakeFetch({ failNode: true }), delays: [], now, out: l => lines.push(l), err: l => lines.push(l) });
    assert.equal(code, EXIT.notChecked);
    assert.ok(lines.some(l => /NOT CHECKED Node\.js 26\.15\.1 in docker\/storage\/Dockerfile: network unreachable/.test(l)), lines.join('\n'));
  } finally { offline.cleanup(); }
});
