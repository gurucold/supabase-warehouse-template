import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';

const functions = new URL('../functions/', import.meta.url).pathname;
const read = path => readFileSync(new URL(`../${path}`, import.meta.url), 'utf8');
const packageJson = JSON.parse(read('package.json'));
const vendorManifest = JSON.parse(read('scripts/edge-vendor/package.json'));
const vendorLock = JSON.parse(read('scripts/edge-vendor/package-lock.json'));

function specifiers() {
  const found = [];
  for (const entry of readdirSync(functions, { recursive: true })) {
    const file = String(entry);
    if (!file.endsWith('.ts')) continue;
    const source = readFileSync(join(functions, file), 'utf8')
      .replace(/\/\*[\s\S]*?\*\//g, ' ')
      .replace(/^\s*\/\/.*$/gm, '');
    for (const match of source.matchAll(/(?:\bfrom\s+|\bimport\s*\(\s*|\bimport\s+)(['"])([^'"\n]+)\1/g)) found.push({ file, specifier: match[2] });
  }
  return found;
}

test('the functions load no module from the network when a worker starts', () => {
  // Everything is a file in this repository: relative imports, with the three
  // libraries (anthropic, jose, ipp) built into functions/vendor. No function imports an npm:, jsr: or https: module.
  const all = specifiers();
  assert.ok(all.length > 40, 'function imports were read');
  const vendored = new Set();
  for (const { file, specifier } of all) {
    if (specifier.startsWith('node:')) continue;
    assert.doesNotMatch(specifier, /^(?:npm|jsr|https?):/, `${file}: ${specifier} is loaded from the network`);
    assert.match(specifier, /^\.{1,2}\//, `${file}: ${specifier} is not a file in this repository`);
    const vendor = /^\.\.\/vendor\/(.+)$/.exec(specifier)?.[1];
    if (vendor) vendored.add(vendor);
  }
  assert.deepEqual([...vendored].sort(), ['anthropic.mjs', 'ipp.mjs', 'jose.mjs']);
  // anthropic is loaded only by read-grn-page.
  assert.deepEqual(
    all.filter(({ specifier }) => specifier.endsWith('vendor/anthropic.mjs')).map(({ file }) => file).sort(),
    ['read-grn-page/ask.ts', 'read-grn-page/errors.ts'],
  );
  // ipp is loaded in one place; every other printing module goes through it.
  assert.deepEqual(all.filter(({ specifier }) => specifier.endsWith('vendor/ipp.mjs')).map(({ file }) => file), ['_shared/ipp-client.ts']);
  assert.doesNotMatch(read('functions/main/index.ts'), /importMapPath/);
});

test('functions/vendor holds exactly the files its checksum list names', () => {
  const sums = read('functions/vendor/SHA256SUMS').trim().split('\n').map(line => line.split(/\s+/));
  assert.deepEqual(sums.map(([, name]) => name), ['LICENSES.txt', 'anthropic.mjs', 'ipp.mjs', 'jose.mjs']);
  for (const [sum, name] of sums) {
    const actual = createHash('sha256').update(readFileSync(join(functions, 'vendor', name))).digest('hex');
    assert.equal(actual, sum, `${name} was changed without scripts/vendor-edge-modules.sh`);
  }
  assert.deepEqual(readdirSync(join(functions, 'vendor')).sort(), ['LICENSES.txt', 'SHA256SUMS', 'anthropic.mjs', 'ipp.mjs', 'jose.mjs']);
  // A vendored file must not reach out again.
  for (const [, name] of sums.filter(([, file]) => file.endsWith('.mjs'))) {
    const source = readFileSync(join(functions, 'vendor', name), 'utf8');
    // Only Node built-ins (ipp.mjs, an esbuild bundle of a CommonJS library, imports node:module for createRequire).
    for (const match of source.matchAll(/^\s*(?:import|export)\b[^\n]*?\bfrom\s*["']([^"']+)["']/gm)) {
      assert.match(match[1], /^node:[a-z_/]+$/, `${name} imports another module: ${match[1]}`);
    }
    // Ignore the literal error-message hint "`import('node:buffer').File`" inside @anthropic-ai/sdk.
    const dynamicImports = [...source.matchAll(/(?<!`)\bimport\s*\(\s*["']([^"']+)["']/g)].map(match => match[0]);
    assert.deepEqual(dynamicImports, [], `${name} imports another module on demand`);
    for (const match of source.matchAll(/\b(?:__)?require\d*\(\s*["']([^"']+)["']\s*\)/g)) {
      assert.match(match[1], /^(?:node:)?(?:http|https|url)$/, `${name} requires another module: ${match[1]}`);
    }
  }
});

test('the vendored library is built from exact, locked versions', () => {
  for (const [name, version] of Object.entries({ ...vendorManifest.dependencies, ...vendorManifest.devDependencies })) {
    assert.match(version, /^\d+\.\d+\.\d+$/, `${name} is not an exact version`);
    assert.equal(vendorLock.packages[`node_modules/${name}`]?.version, version, `${name} differs in the lock file`);
  }
  for (const [path, entry] of Object.entries(vendorLock.packages)) {
    if (path) assert.match(entry.integrity ?? '', /^sha512-/, `${path} has no integrity hash`);
  }
  assert.deepEqual(Object.keys(vendorManifest.dependencies).sort(), ['@anthropic-ai/sdk', 'ipp', 'jose']);
  assert.equal(vendorManifest.dependencies.ipp, '2.0.1');
});

test('the unit tests sign tokens with the jose release the functions verify with', async () => {
  assert.equal(packageJson.devDependencies.jose, vendorManifest.dependencies.jose, 'package.json jose differs from scripts/edge-vendor/package.json');
  const installed = JSON.parse(read('node_modules/jose/package.json')).version;
  assert.equal(installed, vendorManifest.dependencies.jose, 'installed jose differs; run npm ci');
  // A token signed with the installed package verifies with the vendored file.
  const { SignJWT } = await import('jose');
  const { jwtVerify } = await import('../functions/vendor/jose.mjs');
  const key = new TextEncoder().encode('unit-test-key-of-thirty-two-bytes');
  const token = await new SignJWT({ role: 'fixture' }).setProtectedHeader({ alg: 'HS256' }).sign(key);
  assert.equal((await jwtVerify(token, key)).payload.role, 'fixture');
});
