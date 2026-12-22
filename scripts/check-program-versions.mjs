#!/usr/bin/env node
// Compares the main programs of the shipped images with their published security repairs. Trivy lists the packages of an image, not these
// five, which do the real work: Node.js, Python, Deno (inside the edge runtime), chrome-headless-shell and PostgREST (WH-758; the hole of
// WH-708, Node.js 26.13.1, was in no check).
//
//   node scripts/check-program-versions.mjs     prints one line per program and image, then a summary
//
//   OK           no newer security repair in the program's line
//   FAIL         there is one: the line names program, image, version and repair
//   ACCEPTED     there is one, and docker/program-exceptions.json accepts it with a reason and an end date
//   NOT CHECKED  the version or the list of repairs could not be read, or the list no longer knows a hole that is known to be in it
//   WARN         a published hole has no repair in the program's line, only in a newer line or none; or an exception covers nothing
//
//   Exit 0 everything was checked and nothing failed; 1 at least one FAIL (NOT CHECKED lines are printed as well); 2 no FAIL, but
//   something was not checked, which is never "good". A wrong exceptions file is 2 too. ACCEPTED and WARN change no exit code.
//
// GITHUB_TOKEN, when set, is sent to api.github.com only (a higher request limit). Nothing else is needed: no Docker, no built image.
//
// "Line" is the part of a version that gets its own repairs: Node.js 26, Python 3.15, Deno 2.1, PostgREST 16. Chrome has one line,
// Stable, whose releases nearly all carry security repairs; the limit is the one the owner set for it, 14 days behind
// (check-cft-freshness.mjs).
//
// Where the repairs come from:
//   Node.js    https://nodejs.org/dist/index.json, which marks each security release
//   Python     osv.dev, ecosystem Bitnami, package python: the fixed version of each line
//   Deno       osv.dev, ecosystem crates.io, package deno
//   PostgREST  the published security advisories of its GitHub repository (none so far)
//   Chrome     the Stable releases of Chrome for Testing and chromiumdash
// Where the version comes from: the FROM tag when it is a full version; else what the pinned digest says of itself (NODE_VERSION,
// PYTHON_VERSION in the image's configuration, read from Docker Hub without a pull); Deno from the edge runtime's source at our tag.
import { readFileSync, readdirSync, existsSync } from 'node:fs';
import { setDefaultAutoSelectFamilyAttemptTimeout } from 'node:net';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { isMain } from './is-main.mjs';
import { compareVersions, evaluate as chromeAge, pinnedVersion, MAX_DAYS, RELEASES_URL, STABLE_URL } from './check-cft-freshness.mjs';

export const EXIT = { ok: 0, failed: 1, notChecked: 2 };
/** Every image recipe and which of the five programs it ships. A recipe that is not here is reported as not checked, so a new one cannot be forgotten. */
export const RECIPES = {
  cups: [], nginx: [], postgres: [], supavisor: [],
  'edge-runtime': ['deno'], 'pdf-renderer': ['node', 'chrome'], 'sensor-bridge': ['python'], storage: ['node'],
};
export const PROGRAMS = {
  node: { label: 'Node.js', line: 1, known: '26.13.1' },
  python: { label: 'Python', line: 2, known: '3.15.0' },
  deno: { label: 'Deno', line: 2, known: '2.1.4' },
  postgrest: { label: 'PostgREST', line: 1 },
  chrome: { label: 'chrome-headless-shell', line: 0 },
};
const COMPOSE = 'docker/docker-compose.yml';
const NODE_URL = 'https://nodejs.org/dist/index.json';
const OSV_URL = 'https://api.osv.dev/v1/query';
const OSV_PACKAGES = { python: { ecosystem: 'Bitnami', name: 'python' }, deno: { ecosystem: 'crates.io', name: 'deno' } };
const POSTGREST_URL = 'https://api.github.com/repos/PostgREST/postgrest/security-advisories?state=published&per_page=100';
const MAX_EXCEPTION_DAYS = 90;
const DAY = 86_400_000;
const FULL = /^\d+\.\d+\.\d+$/;

const lineOf = (program, version) => version.split('.').slice(0, PROGRAMS[program].line).join('.');
const sameLine = (program, a, b) => lineOf(program, a) === lineOf(program, b);
const newest = versions => versions.reduce((best, version) => (best === null || compareVersions(version, best) > 0 ? version : best), null);

// ---- the network ------------------------------------------------------------------------------------------------------------
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

async function request(url, options, { fetchImpl, delays }) {
  let last;
  for (let attempt = 0; attempt <= delays.length; attempt += 1) {
    try {
      const response = await fetchImpl(url, { signal: AbortSignal.timeout(30_000), ...options });
      if (!response.ok) throw new Error(`${new URL(url).host} answered HTTP ${response.status}`);
      return await response.text();
    } catch (error) {
      last = error;
      if (attempt < delays.length) await sleep(delays[attempt]);
    }
  }
  throw last;
}
const json = async (url, options, deps) => {
  const text = await request(url, options, deps);
  try { return JSON.parse(text); } catch { throw new Error(`${new URL(url).host} answered something that is not JSON`); }
};

// ---- what we ship -----------------------------------------------------------------------------------------------------------
// The reference of the last FROM that names `name`: { tag, digest }.
function fromPin(text, name) {
  const pins = [...text.matchAll(/^\s*FROM\s+(?:--\S+\s+)*(\S+)/gim)].map(match => match[1])
    .map(reference => /^(?:(?:index\.)?docker\.io\/)?(?:library\/)?([a-z0-9._/-]+):([\w.-]+)@(sha256:[0-9a-f]{64})$/.exec(reference))
    .filter(match => match?.[1] === name);
  if (!pins.length) throw new Error(`the recipe has no "FROM ${name}:<tag>@sha256:<digest>" line`);
  const [, , tag, digest] = pins.at(-1);
  return { tag, digest };
}

// One variable of an official image's configuration, by the pinned digest (Docker Hub, a few small reads, no pull).
async function imageVariable(name, digest, variable, deps) {
  const { token } = await json(`https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/${name}:pull`, {}, deps);
  const base = `https://registry-1.docker.io/v2/library/${name}`;
  const headers = { Authorization: `Bearer ${token}`, Accept: ['application/vnd.oci.image.index.v1+json', 'application/vnd.docker.distribution.manifest.list.v2+json',
    'application/vnd.oci.image.manifest.v1+json', 'application/vnd.docker.distribution.manifest.v2+json'].join(', ') };
  let manifest = await json(`${base}/manifests/${digest}`, { headers }, deps);
  if (Array.isArray(manifest.manifests)) {
    const amd64 = manifest.manifests.find(item => item.platform?.os === 'linux' && item.platform?.architecture === 'amd64');
    if (!amd64) throw new Error(`${name}@${digest.slice(0, 19)} has no linux/amd64 image`);
    manifest = await json(`${base}/manifests/${amd64.digest}`, { headers }, deps);
  }
  const config = await json(`${base}/blobs/${manifest.config?.digest}`, { headers: { Authorization: headers.Authorization } }, deps);
  const value = (config.config?.Env ?? []).find(item => item.startsWith(`${variable}=`))?.slice(variable.length + 1);
  if (!FULL.test(value ?? '')) throw new Error(`${name}@${digest.slice(0, 19)} does not name its ${variable}`);
  return value;
}

async function officialVersion(name, text, deps) {
  const { tag, digest } = fromPin(text, name);
  const full = /^(\d+\.\d+\.\d+)(?:-|$)/.exec(tag);
  return full ? full[1] : await imageVariable(name, digest, `${name.toUpperCase()}_VERSION`, deps);
}

const VERSION_OF = {
  node: (text, deps) => officialVersion('node', text, deps),
  python: (text, deps) => officialVersion('python', text, deps),
  chrome: async text => pinnedVersion(text),
  deno: async (text, deps) => {
    const { tag } = fromPin(text, 'supabase/edge-runtime');
    const env = await request(`https://raw.githubusercontent.com/supabase/edge-runtime/${tag}/.env`, {}, deps);
    const version = /^DENO_VERSION=(\d+\.\d+\.\d+)\s*$/m.exec(env)?.[1];
    if (!version) throw new Error(`the source of supabase/edge-runtime ${tag} does not name its Deno version`);
    return version;
  },
  postgrest: async text => {
    const version = /^ {4}image:\s*["']?postgrest\/postgrest:v(\d+(?:\.\d+)+)@sha256:/m.exec(text)?.[1];
    if (!version) throw new Error(`${COMPOSE} has no "image: postgrest/postgrest:v<version>@sha256:" line`);
    return version;
  },
};

/** [{ program, image, text } | { image, why }] for every program we ship. */
export function shipped(root) {
  const found = [];
  const docker = join(root, 'docker');
  for (const name of readdirSync(docker).sort()) {
    const file = join(docker, name, 'Dockerfile');
    if (!existsSync(file)) continue;
    const image = `docker/${name}/Dockerfile`;
    if (!Object.hasOwn(RECIPES, name)) { found.push({ image, why: 'this recipe is not in the list RECIPES of scripts/check-program-versions.mjs: add it with the programs it ships' }); continue; }
    for (const program of RECIPES[name]) found.push({ program, image, text: readFileSync(file, 'utf8') });
  }
  for (const name of Object.keys(RECIPES)) {
    if (!existsSync(join(docker, name, 'Dockerfile'))) found.push({ image: `docker/${name}/Dockerfile`, why: 'this recipe is gone: take it out of the list RECIPES of scripts/check-program-versions.mjs' });
  }
  found.push({ program: 'postgrest', image: COMPOSE, text: readFileSync(join(root, COMPOSE), 'utf8') });
  return found;
}

// ---- the repairs ------------------------------------------------------------------------------------------------------------
// Each answers { repair, elsewhere }: the newest security repair above `version` in its line (null: none), and how many published holes
// of `version` are repaired only in another line, or nowhere.
export function nodeRepairs(releases, version) {
  if (!Array.isArray(releases) || !releases.length) throw new Error('the list of Node.js releases is empty');
  const repairs = releases.filter(item => item?.security === true && /^v\d+\.\d+\.\d+$/.test(item.version)).map(item => item.version.slice(1))
    .filter(candidate => sameLine('node', candidate, version) && compareVersions(candidate, version) > 0);
  return { repair: newest(repairs), elsewhere: 0 };
}

// The version that closes the range `version` lies in; null when the range is open, undefined when it lies in none.
function closedBy(range, version) {
  let inside = false;
  for (const event of range.events ?? []) {
    if (event.introduced !== undefined) inside = compareVersions(event.introduced, version) <= 0;
    else if (event.fixed !== undefined && inside) {
      if (compareVersions(event.fixed, version) > 0) return event.fixed;
      inside = false;
    } else if (event.last_affected !== undefined && inside) {
      if (compareVersions(event.last_affected, version) >= 0) return null;
      inside = false;
    }
  }
  return inside ? null : undefined;
}

export function osvRepairs(program, holes, version) {
  const wanted = OSV_PACKAGES[program];
  const repairs = [];
  let elsewhere = 0;
  for (const hole of holes) {
    if (hole.withdrawn) continue;
    const ends = (hole.affected ?? []).filter(item => item.package?.ecosystem === wanted.ecosystem && item.package?.name === wanted.name)
      .flatMap(item => item.ranges ?? []).filter(range => range.type === 'SEMVER').map(range => closedBy(range, version));
    const here = ends.filter(end => end && FULL.test(end) && sameLine(program, end, version));
    if (here.length) repairs.push(...here); else elsewhere += 1;
  }
  return { repair: newest(repairs), elsewhere };
}

async function osv(program, version, deps) {
  const holes = [];
  let page_token;
  for (let page = 0; page < 20; page += 1) {
    const answer = await json(OSV_URL, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ version, package: OSV_PACKAGES[program], ...(page_token ? { page_token } : {}) }) }, deps);
    holes.push(...(answer.vulns ?? []));
    page_token = answer.next_page_token;
    if (!page_token) return osvRepairs(program, holes, version);
  }
  throw new Error('osv.dev sent more pages than expected');
}

export function postgrestRepairs(advisories, version) {
  if (!Array.isArray(advisories)) throw new Error('the list of PostgREST advisories is not a list');
  const repairs = [];
  let elsewhere = 0;
  for (const advisory of advisories.filter(item => !item?.withdrawn_at)) {
    const fixed = (advisory.vulnerabilities ?? []).flatMap(item => String(item?.patched_versions ?? '').match(/\d+(?:\.\d+)+/g) ?? []);
    const newer = fixed.filter(candidate => compareVersions(candidate, version) > 0);
    const here = newer.filter(candidate => sameLine('postgrest', candidate, version));
    if (here.length) repairs.push(...here); else if (newer.length || !fixed.length) elsewhere += 1;
  }
  return { repair: newest(repairs), elsewhere };
}

async function chromeRepairs(version, deps, now) {
  const stable = (await json(STABLE_URL, {}, deps))?.channels?.Stable?.version;
  if (!/^\d+(?:\.\d+){3}$/.test(String(stable))) throw new Error('Chrome for Testing names no Stable version');
  if (compareVersions(version, stable) >= 0) return { repair: null, elsewhere: 0 };
  const result = chromeAge({ pinned: version, stable, releases: await json(RELEASES_URL, {}, deps), now });
  if (result.ok === null) throw new Error(`Stable is ${stable}, but the release list has no date for a newer release`);
  return { repair: result.ok ? null : stable, elsewhere: 0, note: result.ok ? `, ${result.daysBehind} day(s) behind Stable (limit ${MAX_DAYS})` : ` (${result.daysBehind} days behind, limit ${MAX_DAYS})` };
}

// A source per program, asked once a run. Where a hole is known to be in the list, the list has to report it for the program's known
// version (Node.js 26.13.1): a list that has moved or changed its form must not read as "nothing found".
function sources(deps, now, env) {
  const once = new Map();
  const remember = (key, get) => { if (!once.has(key)) once.set(key, get()); return once.get(key); };
  const ask = {
    node: async version => nodeRepairs(await remember('node', () => json(NODE_URL, {}, deps)), version),
    python: version => remember(`python ${version}`, () => osv('python', version, deps)),
    deno: version => remember(`deno ${version}`, () => osv('deno', version, deps)),
    postgrest: async version => postgrestRepairs(await remember('postgrest', () => json(POSTGREST_URL, { headers: { Accept: 'application/vnd.github+json', ...(env.GITHUB_TOKEN ? { Authorization: `Bearer ${env.GITHUB_TOKEN}` } : {}) } }, deps)), version),
    chrome: version => chromeRepairs(version, deps, now),
  };
  return async (program, version) => {
    const { known, label } = PROGRAMS[program];
    if (known && (await ask[program](known)).repair === null) throw new Error(`the list of repairs no longer reports ${label} ${known}, which has a known hole: the list has changed, or this script reads it wrongly`);
    return ask[program](version);
  };
}

// ---- the exceptions ---------------------------------------------------------------------------------------------------------
const isDay = value => typeof value === 'string' && /^\d{4}-\d{2}-\d{2}$/.test(value) && !Number.isNaN(Date.parse(value)) && new Date(value).toISOString().startsWith(value);

/** The valid exceptions; throws on a file that is not right. */
export function readExceptions(text) {
  const ledger = JSON.parse(text);
  if (ledger?.schemaVersion !== 1 || !Array.isArray(ledger.exceptions)) throw new Error('schemaVersion 1 and a list "exceptions" are needed');
  const ids = new Set();
  for (const entry of ledger.exceptions) {
    const at = `exception ${JSON.stringify(entry?.id ?? null)}`;
    for (const field of ['id', 'program', 'image', 'version', 'repairedIn', 'owner', 'reason']) if (typeof entry?.[field] !== 'string' || !entry[field].trim()) throw new Error(`${at}: "${field}" is missing`);
    if (ids.has(entry.id)) throw new Error(`${at} is there twice`);
    ids.add(entry.id);
    if (!Object.hasOwn(PROGRAMS, entry.program)) throw new Error(`${at}: "program" must be one of ${Object.keys(PROGRAMS).join(', ')}`);
    if (!/^\d+(?:\.\d+)+$/.test(entry.repairedIn) && !(entry.program === 'chrome' && entry.repairedIn === 'any')) throw new Error(`${at}: "repairedIn" must be a version (for chrome also "any")`);
    if (!isDay(entry.reviewed) || !isDay(entry.expires)) throw new Error(`${at}: "reviewed" and "expires" must be days (YYYY-MM-DD)`);
    const days = (Date.parse(entry.expires) - Date.parse(entry.reviewed)) / DAY;
    if (days < 0 || days > MAX_EXCEPTION_DAYS) throw new Error(`${at}: "expires" must be at most ${MAX_EXCEPTION_DAYS} days after "reviewed"`);
  }
  return ledger.exceptions;
}

// `deps` is for the tests: the network, the clock, the repository root, the environment and the two output streams.
export async function main(argv = process.argv.slice(2), deps = {}) {
  const {
    fetchImpl = fetch, delays = [2000, 5000], now = Date.now(), env = process.env, out = console.log, err = console.error,
    root = fileURLToPath(new URL('../', import.meta.url)),
  } = deps;
  if (argv.length) { err('usage: check-program-versions.mjs (no arguments)'); return EXIT.notChecked; }
  let exceptions;
  try { exceptions = readExceptions(readFileSync(join(root, 'docker/program-exceptions.json'), 'utf8')); } catch (error) {
    err(`docker/program-exceptions.json is not right: ${error.message}`);
    return EXIT.notChecked;
  }
  const network = { fetchImpl, delays };
  const repairsOf = sources(network, now, env);
  const today = new Date(now).toISOString().slice(0, 10);
  const used = new Set();
  const count = { ok: 0, failed: 0, accepted: 0, notChecked: 0 };
  for (const item of shipped(root)) {
    if (item.why) { count.notChecked += 1; out(`NOT CHECKED ${item.image}: ${item.why}.`); continue; }
    const { label } = PROGRAMS[item.program];
    let version = '';
    try {
      version = await VERSION_OF[item.program](item.text, network);
      const { repair, elsewhere, note = '' } = await repairsOf(item.program, version);
      const what = `${label} ${version} in ${item.image}`;
      if (elsewhere) out(`WARN ${what}: ${elsewhere} published hole(s) have no repair in the ${lineOf(item.program, version)} line (only in a newer line, or none yet).`);
      if (repair === null) { count.ok += 1; out(`OK ${what}: no newer security repair in its line${note}.`); continue; }
      const entry = exceptions.find(candidate => candidate.program === item.program && candidate.image === item.image && candidate.version === version
        && (candidate.repairedIn === 'any' || compareVersions(repair, candidate.repairedIn) <= 0));
      if (entry) used.add(entry.id);
      if (entry && today <= entry.expires) { count.accepted += 1; out(`ACCEPTED ${what}: ${repair} is a security repair${note}; accepted until ${entry.expires} (${entry.id}): ${entry.reason}`); continue; }
      count.failed += 1;
      out(`FAIL ${what}: ${repair} is a newer security repair of its line${note}. Move the pin, or have the owner accept it in docker/program-exceptions.json${entry ? ` (the exception ${entry.id} ended on ${entry.expires})` : ''} (docs/CONTAINER_SECURITY.md, "Main programs").`);
    } catch (error) {
      count.notChecked += 1;
      out(`NOT CHECKED ${label}${version ? ` ${version}` : ''} in ${item.image}: ${error instanceof Error ? error.message : 'the check failed'}.`);
    }
  }
  for (const entry of exceptions) if (!used.has(entry.id)) out(`WARN docker/program-exceptions.json: the exception ${entry.id} covers nothing now; remove it.`);
  out(`${count.ok} good, ${count.failed} with a newer security repair, ${count.accepted} accepted, ${count.notChecked} not checked.`);
  if (count.failed) return EXIT.failed;
  return count.notChecked ? EXIT.notChecked : EXIT.ok;
}

if (isMain(import.meta.url)) {
  // Node.js gives each address of a host 250 ms to connect; Docker Hub's sign-in host needs longer from some networks.
  setDefaultAutoSelectFamilyAttemptTimeout(5000);
  main().then(code => { process.exitCode = code; }, error => { console.error(error.message); process.exitCode = EXIT.notChecked; });
}
