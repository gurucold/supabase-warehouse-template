#!/usr/bin/env node
// Gathers the licences and licence texts of what is linked into a program that names none itself (WH-718): the Rust packages and V8 inside the
// edge runtime, the Erlang and Elixir packages (and the Rust ones of its parser) inside Supavisor. The publishers' images carry neither.
//
//   node scripts/gather-licence-texts.mjs functions|supavisor
//       reads the version from the FROM line of the recipe and writes docker/<recipe>/licences/PACKAGES.tsv (kind, name, version, licence) and
//       PACKAGES.txt (each text once, with the packages it belongs to). Run it after every change of that version; `image-licences.mjs recipes`
//       fails until it was done. Needs the internet, no Docker and no credentials; a few hundred small downloads, a minute or two.
//
// The lists are the publisher's own lock files at that tag, and each text is the file in the package itself, from crates.io, hex.pm or the
// repository the lock file names at that commit. A lock file also names packages that are used only for tests or on another system, so the list
// may hold more than the program, never less. A package that brings no text is listed at the end of PACKAGES.txt.
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { gunzipSync } from 'node:zlib';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const TEXT_FILE = /^(?:licen[cs]e|copying|copyright|notice|unlicen[cs]e)[^/]*$/i;
const NO_TEXT = /\.(?:rs|toml|json|html|py|sh|ex|erl)$/i;

async function get(url) {
  let last;
  for (let attempt = 0; attempt < 4; attempt += 1) {
    // chromium.googlesource.com answers 429 to many requests in a short time.
    if (attempt) await new Promise(resolve => setTimeout(resolve, attempt * (/429/.test(last.message) ? 15_000 : 3000)));
    try {
      const response = await fetch(url, { signal: AbortSignal.timeout(120_000), headers: { 'User-Agent': 'supabase-warehouse-template licence texts' } });
      if (response.status === 404) return null;
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      return Buffer.from(await response.arrayBuffer());
    } catch (error) { last = error; }
  }
  throw new Error(`${url}: ${last.message}`);
}
async function need(url) {
  const body = await get(url);
  if (!body) throw new Error(`${url}: not found`);
  return body;
}

/** The files of a tar archive (ustar, with GNU and pax long names): Map of name to Buffer. */
function untar(buffer) {
  const files = new Map();
  let long = null;
  for (let at = 0; at + 512 <= buffer.length && buffer[at] !== 0;) {
    const text = (from, length) => buffer.toString('utf8', at + from, at + from + length).replace(/\0.*$/s, '');
    const size = parseInt(text(124, 12).trim() || '0', 8), type = text(156, 1), body = buffer.subarray(at + 512, at + 512 + size);
    if (type === 'L') long = body.toString('utf8').replace(/\0.*$/s, '');
    else if (type === 'x') long = /\d+ path=(.*)\n/.exec(body.toString('utf8'))?.[1] ?? long;
    else {
      const name = long ?? [text(345, 155), text(0, 100)].filter(Boolean).join('/');
      if (type === '0' || type === '') files.set(name, body);
      long = null;
    }
    at += 512 + Math.ceil(size / 512) * 512;
  }
  return files;
}
// The licence texts in the first `depth` folders of a package.
const textsIn = (files, depth = 1) => [...files].filter(([name]) => name.split('/').length <= depth + 1 && TEXT_FILE.test(name.split('/').at(-1)) && !NO_TEXT.test(name)).map(([, body]) => body.toString('utf8'));

/** Runs `work` on every item, eight at a time, in order. */
async function each(items, work) {
  const results = new Array(items.length);
  let next = 0;
  await Promise.all(Array.from({ length: 8 }, async () => { while (next < items.length) { const at = next++; results[at] = await work(items[at]); } }));
  return results;
}

// Packages whose manifest points to a file instead of naming a licence; what that file says.
const NAMED = { 'ring 0.16.20': 'ISC AND MIT AND OpenSSL AND SSLeay', 'webpki 0.21.4': 'ISC AND BSD-3-Clause' };
const repository = url => /github\.com\/([^/]+\/[^/.?#]+)/.exec(url)[1];
const checkout = async (url, commit) => untar(gunzipSync(await need(`https://codeload.github.com/${repository(url)}/tar.gz/${commit}`)));
const cargoLicence = files => {
  const manifest = [...files].find(([name]) => /^[^/]+\/Cargo\.toml$/.test(name))?.[1].toString('utf8') ?? '';
  return /^license\s*=\s*"([^"]+)"/m.exec(manifest)?.[1] ?? '';
};

async function crates(lockUrl, own) {
  const lock = (await need(lockUrl)).toString('utf8');
  const packages = lock.split('[[package]]').slice(1).map(text => ({ name: /^name = "(.*)"/m.exec(text)[1], version: /^version = "(.*)"/m.exec(text)[1], source: /^source = "(.*)"/m.exec(text)?.[1] }));
  return each(packages.filter(item => item.source), async ({ name, version, source }) => {
    if (source.startsWith('registry+')) {
      const files = untar(gunzipSync(await need(`https://static.crates.io/crates/${name}/${name}-${version}.crate`)));
      return { kind: 'crate', name, version, licence: cargoLicence(files) || (NAMED[`${name} ${version}`] ?? ''), texts: textsIn(files, 3) };
    }
    const files = await checkout(source, source.split('#')[1]);
    // A repository of many packages: the licence of the one that is used, the texts of the repository.
    const manifest = [...files].find(([path, body]) => path.endsWith('/Cargo.toml') && new RegExp(`^name\\s*=\\s*"${name}"`, 'm').test(body.toString('utf8')))?.[1].toString('utf8') ?? '';
    return { kind: 'crate', name, version: `${version} (${repository(source)} ${source.split('#')[1].slice(0, 12)})`, licence: /^license\s*=\s*"([^"]+)"/m.exec(manifest)?.[1] ?? own, texts: textsIn(files), source };
  });
}

// V8 is built from the folders its Rust package takes in from other repositories (.gitmodules). Those that are only tools of the build are left out.
const BUILD_ONLY = /^(?:build|buildtools|tools\/|third_party\/(?:jinja2|markupsafe))/;
const LICENCE_OF = { v8: 'BSD-3-Clause', 'third_party/icu': 'Unicode-3.0', 'third_party/abseil-cpp': 'Apache-2.0', 'third_party/fp16/src': 'MIT', 'third_party/fast_float/src': 'Apache-2.0 OR MIT OR BSL-1.0',
  'third_party/libc++/src': 'Apache-2.0 WITH LLVM-exception', 'third_party/libc++abi/src': 'Apache-2.0 WITH LLVM-exception', 'third_party/libunwind/src': 'Apache-2.0 WITH LLVM-exception' };
async function submodules(source) {
  const [name, commit] = [repository(source), source.split('#')[1]];
  const modules = [...(await need(`https://raw.githubusercontent.com/${name}/${commit}/.gitmodules`)).toString('utf8').matchAll(/path = (\S+)\s+url = (\S+)/g)];
  const tree = JSON.parse((await need(`https://api.github.com/repos/${name}/git/trees/${commit}?recursive=1`)).toString('utf8')).tree;
  return each(modules.filter(([, path]) => !BUILD_ONLY.test(path)), async ([, path, url]) => {
    const sha = tree.find(item => item.path === path && item.type === 'commit')?.sha;
    if (!sha) throw new Error(`${path} of ${name} names no commit`);
    if (!LICENCE_OF[path]) throw new Error(`${path} (${url}) is new in V8: read its licence and add it to LICENCE_OF`);
    const github = !url.includes('googlesource.com'), base = url.replace(/\.git$/, '');
    const listed = github ? JSON.parse((await need(`https://api.github.com/repos/${repository(url)}/git/trees/${sha}`)).toString('utf8')).tree.map(item => item.path)
      : JSON.parse((await need(`${base}/+/${sha}/?format=JSON`)).toString('utf8').replace(/^\)\]\}'\n/, '')).entries.map(item => item.name);
    const texts = [];
    for (const file of listed.filter(name => TEXT_FILE.test(name) && !NO_TEXT.test(name))) {
      const body = github ? await need(`https://raw.githubusercontent.com/${repository(url)}/${sha}/${file}`) : Buffer.from((await need(`${base}/+/${sha}/${file}?format=TEXT`)).toString('utf8'), 'base64');
      texts.push(body.toString('utf8'));
    }
    if (!texts.length) throw new Error(`${path} (${url}) of V8 brings no licence text`);
    return { kind: 'library', name: path.replace(/^third_party\/|\/src$/g, ''), version: sha.slice(0, 12), licence: LICENCE_OF[path], texts };
  });
}

async function hex(lockUrl) {
  const lock = (await need(lockUrl)).toString('utf8');
  const packages = [...lock.matchAll(/^ {2}"([^"]+)": \{:(hex|git), (?::([a-z0-9_]+), "([^"]+)"|"([^"]+)", "([0-9a-f]{40})")/gm)];
  if (packages.length !== [...lock.matchAll(/^ {2}"/gm)].length) throw new Error('mix.lock has a line of an unknown form');
  return each(packages, async ([, app, kind, name, version, url, commit]) => {
    if (kind === 'git') {
      const files = await checkout(url, commit), texts = textsIn(files);
      const manifest = [...files].find(([path]) => /^[^/]+\/mix\.exs$/.test(path))?.[1].toString('utf8') ?? '';
      const named = [...(/licenses:\s*\[([^\]]*)\]/.exec(manifest)?.[1] ?? '').matchAll(/"([^"]+)"/g)].map(match => match[1]).join(' AND ');
      return { kind: 'hex', name: app, version: `${repository(url)} ${commit.slice(0, 12)}`, licence: named || (/Apache License/.test(texts.join()) ? 'Apache-2.0' : /Permission is hereby granted, free of charge/.test(texts.join()) ? 'MIT' : /Permission to use, copy, modify/.test(texts.join()) ? 'ISC' : ''), texts };
    }
    const outer = untar(await need(`https://repo.hex.pm/tarballs/${name}-${version}.tar`));
    const licences = /\{<<"licenses">>,\s*\[([^\]]*)\]\}/.exec(outer.get('metadata.config').toString('utf8'))?.[1] ?? '';
    const files = new Map([...untar(gunzipSync(outer.get('contents.tar.gz')))].map(([path, body]) => [`${name}/${path}`, body]));
    return { kind: 'hex', name: app, version, licence: [...licences.matchAll(/<<"([^"]+)"/g)].map(match => match[1]).join(' AND '), texts: textsIn(files) };
  });
}
const single = async (kind, name, version, licence, url) => ({ kind, name, version, licence, texts: [(await need(url)).toString('utf8')] });

const RECIPES = {
  functions: { recipe: 'docker/edge-runtime', pin: 'supabase/edge-runtime', async gather(tag) {
    const raw = `https://raw.githubusercontent.com/supabase/edge-runtime/${tag}`;
    const deno = /^DENO_VERSION=(\S+)/m.exec((await need(`${raw}/.env`)).toString('utf8'))[1];
    const found = await crates(`${raw}/Cargo.lock`, 'MIT');
    const v8 = found.find(item => item.name === 'v8');
    return [await single('library', 'supabase/edge-runtime', tag, 'MIT', `${raw}/LICENSE`), await single('library', 'deno', deno, 'MIT', `https://raw.githubusercontent.com/denoland/deno/v${deno}/LICENSE.md`),
      ...await submodules(v8.source), ...found];
  } },
  supavisor: { recipe: 'docker/supavisor', pin: 'supabase/supavisor', async gather(tag) {
    const raw = `https://raw.githubusercontent.com/supabase/supavisor/v${tag}`;
    const versions = Object.fromEntries([...(await need(`${raw}/.tool-versions`)).toString('utf8').matchAll(/^(\S+) (\S+)/gm)].map(match => [match[1], match[2]]));
    const elixir = versions.elixir.replace(/-otp-\d+$/, '');
    return [await single('library', 'supabase/supavisor', tag, 'Apache-2.0', `${raw}/LICENSE`),
      await single('library', 'erlang/otp', versions.erlang, 'Apache-2.0', `https://raw.githubusercontent.com/erlang/otp/OTP-${versions.erlang}/LICENSE.txt`),
      await single('library', 'elixir', elixir, 'Apache-2.0', `https://raw.githubusercontent.com/elixir-lang/elixir/v${elixir}/LICENSE`),
      ...await hex(`${raw}/mix.lock`), ...await crates(`${raw}/native/Cargo.lock`, '')];
  } },
};

const job = RECIPES[process.argv[2]];
if (!job) { console.error(`Usage: node scripts/gather-licence-texts.mjs ${Object.keys(RECIPES).join('|')}`); process.exit(2); }
const tag = new RegExp(`^FROM ${job.pin}:([\\w.-]+)@`, 'm').exec(readFileSync(join(ROOT, job.recipe, 'Dockerfile'), 'utf8'))?.[1];
if (!tag) { console.error(`${job.recipe}/Dockerfile has no "FROM ${job.pin}:<version>@" line.`); process.exit(1); }
const found = await job.gather(tag).catch(error => { console.error(`Not gathered, nothing was written: ${error.message}`); process.exit(1); });
const label = item => `${item.name} ${item.version}`;
const head = `# Made by scripts/gather-licence-texts.mjs for ${job.pin}:${tag}. Do not edit; run it again when the version moves.\n`;
const groups = new Map();
for (const item of found) for (const text of item.texts) {
  const clean = text.replace(/\r/g, '').replace(/[ \t]+$/gm, '').trim();
  const key = clean.replace(/\s+/g, ' ');
  if (key) (groups.get(key) ?? groups.set(key, { text: clean, of: [] }).get(key)).of.push(label(item));
}
const bare = found.filter(item => !item.texts.some(text => text.trim()));
mkdirSync(join(ROOT, job.recipe, 'licences'), { recursive: true });
writeFileSync(join(ROOT, job.recipe, 'licences/PACKAGES.tsv'), `${head}# kind\tname\tversion\tlicence\n${found.map(item => [item.kind, item.name, item.version, item.licence].join('\t')).join('\n')}\n`);
writeFileSync(join(ROOT, job.recipe, 'licences/PACKAGES.txt'), `${head}# What is linked into the program and the licence texts its makers ask to be passed on. PACKAGES.tsv has the licence of each.\n\n${
  [...groups.values()].map(({ text, of }) => `${'='.repeat(100)}\n${[...new Set(of)].join(', ')}\n${'-'.repeat(100)}\n${text}\n`).join('\n')}${
  bare.length ? `\n${'='.repeat(100)}\nThese packages name a licence (PACKAGES.tsv) but bring no text of it:\n${bare.map(label).join(', ')}\n` : ''}`);
console.log(`${job.recipe}/licences: ${found.length} packages, ${groups.size} different texts, ${bare.length} packages without a text, ${found.filter(item => !item.licence).map(label).join(', ') || 'every package'} ${found.some(item => !item.licence) ? 'without a named licence' : 'names its licence'}.`);
