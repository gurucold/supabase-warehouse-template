#!/usr/bin/env node
// What the published images hold, under which licence, and what that licence asks for (WH-718). The images are public on ghcr.io
// (scripts/publish-images.sh), so whoever publishes them hands out the software in them. docker/image-licences.json is the reviewed list;
// THIRD_PARTY_NOTICES.md, "Published images", shows it.
//
//   node scripts/image-licences.mjs check [SERVICE=IMAGE ...]
//       reads each image and compares it with the list. FAIL (exit 1): a licence the list does not have for that kind of package in that image;
//       a package that is not the operating system's and whose licence asks for its source, unless the list names it; a package whose licence
//       cannot be read or that brings no licence text; a file or program that no package manager and no entry of `parts` accounts for; a text
//       or a source the image should hold and does not; an image without an entry. Exit 2: an image could not be read.
//       scripts/scan-images.sh runs it on every image it scanned, so a release stops before anything is published.
//   node scripts/image-licences.mjs renew [SERVICE=IMAGE ...]
//       reads the images and writes the list and the tables in THIRD_PARTY_NOTICES.md anew, with today's date, and prints what is new and what
//       is gone. READ WHAT IS NEW BEFORE YOU COMMIT IT: writing it down is the review. When an image could not be read (exit 2) or anything
//       failed (exit 1), it says what and writes neither file.
//   node scripts/image-licences.mjs recipes
//       the part that needs no image and no Docker: every recipe of docker/docker-compose.yml has an entry, and the licence texts and the
//       source kept in a recipe are those of the version it pins. Both modes above do this first.
//   node scripts/image-licences.mjs note vX.Y.Z
//       the "Licences and source" section of a release note, with the links of that tag (docs/RELEASE_CHECKLIST.md, "Release note")
//   node scripts/image-licences.mjs expression SERVICE
//       the licences of an image as one SPDX expression, for its label (scripts/publish-images.sh)
//
// Without SERVICE=IMAGE the images are those of the Compose project of WAREHOUSE_STATE_DIR (`<project>-<service>`), as in scan-images.sh.
// An image is read in a container of its own: no network, a read-only root, removed at once. Nothing of the image is started but `sh`.
//
// Where a licence comes from: Debian and Ubuntu packages: /usr/share/doc/<package>/copyright (the "License:" lines of the machine-readable
// form, else the licences it points to in /usr/share/common-licenses and the wording). Alpine: the package database. npm: package.json.
// Python: the METADATA of each installed package. What is linked into the edge runtime and Supavisor: PACKAGES.tsv of the recipe
// (scripts/gather-licence-texts.mjs). What no package manager installed is in `parts`, written by hand, and `textsOf` says which file of
// licences/ holds the text of a package that brings none. Where a package offers a choice of licences, all of them are listed.
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { isMain } from './is-main.mjs';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const LEDGER = 'docker/image-licences.json';
const NOTICES = 'THIRD_PARTY_NOTICES.md';
const MARK = { begin: '<!-- image-licences: written by scripts/image-licences.mjs renew -->', end: '<!-- image-licences: end -->' };
/** Where every image keeps what its packages do not bring themselves. */
export const TEXTS = '/usr/share/licenses/warehouse';

// ---- reading an image --------------------------------------------------------------------------------------------------------
// Prints "@@ <bytes> <path>", the file and a line feed for each file that names a licence, and "@@ <bytes> :<name>" for each list. Plain sh:
// it runs on Debian, Ubuntu and busybox alike.
const READER = `
say() { printf '@@ %s :%s\\n' "$(wc -c < /tmp/list)" "$1"; cat /tmp/list; printf '\\n'; }
file() { [ ! -f "$1" ] || { printf '@@ %s %s\\n' "$(wc -c < "$1")" "$1"; cat "$1"; printf '\\n'; }; }
file /etc/os-release
file /lib/apk/db/installed; file /usr/lib/apk/db/installed
if command -v dpkg-query > /dev/null 2>&1; then
  dpkg-query -W -f '\${db:Status-Abbrev}\\t\${Package}\\t\${Version}\\t\${source:Package}\\t\${source:Version}\\n' > /tmp/list; say dpkg
  dpkg-query -W -f '\${Package}\\n' | sort -u | while read -r p; do file "/usr/share/doc/$p/copyright"; done
fi
find / -xdev \\( -path /proc -o -path /sys -o -path /tmp \\) -prune -o -type f \\( -path '*/node_modules/*/package.json' -o -path '*/deno/npm/*/package.json' -o -path '*.dist-info/METADATA' \\) -print > /tmp/files
while read -r f; do file "$f"; done < /tmp/files
find / -xdev \\( -path /proc -o -path /sys -o -path /tmp -o -path /usr/share/doc \\) -prune -o -type f \\( -iname 'licen[cs]e*' -o -iname 'copying*' -o -iname 'copyright*' -o -iname 'notice*' -o -iname 'unlicen[cs]e*' -o -path '/usr/share/common-licenses/*' -o -path '${TEXTS}/*' \\) -print > /tmp/list; say texts
for d in / /app /app/lib /opt /srv /usr/local /usr/local/bin /usr/local/sbin /usr/local/lib /usr/local/share; do [ ! -d "$d" ] || ls -A "$d" | while read -r f; do [ -d "$d/$f" ] && [ -z "$(ls -A "$d/$f")" ] || printf '%s/%s\\n' "\${d%/}" "$f"; done; done > /tmp/list; say top
`;

function docker(args) {
  const result = spawnSync('docker', args, { maxBuffer: 1 << 29 });
  if (result.error) throw new Error(`docker could not be started: ${result.error.message}`);
  if (result.status !== 0) throw new Error(result.stderr.toString().trim().split('\n').at(-1) || `docker ended with ${result.status}`);
  return result.stdout;
}

/** The files and lists READER prints: Map of path (or ":name") to text. */
export function parseReading(buffer) {
  const files = new Map();
  let at = 0;
  while (at < buffer.length) {
    const end = buffer.indexOf(10, at);
    const head = /^@@ +(\d+) (.+)$/.exec(buffer.toString('utf8', at, end === -1 ? buffer.length : end));
    if (!head) throw new Error('the answer of the image could not be read');
    const from = end + 1, to = from + Number(head[1]);
    files.set(head[2], buffer.toString('utf8', from, to));
    at = to + 1;
  }
  if (!files.has(':top')) throw new Error('the image did not answer to its end');
  return files;
}
export const readImage = image => parseReading(docker(['run', '--rm', '--network', 'none', '--read-only', '--tmpfs', '/tmp', '--user', '0:0', '--entrypoint', 'sh', image, '-c', READER]));

// ---- licence names ----------------------------------------------------------------------------------------------------------
const SPDX = new Map(Object.entries({
  expat: 'MIT', mit: 'MIT', 'mit/x11': 'MIT', x11: 'X11', 'mit-1': 'MIT', 'mit-style': 'MIT', 'expat-like': 'MIT', isc: 'ISC', zlib: 'Zlib', 'zlib/libpng': 'Zlib',
  'apache 2.0': 'Apache-2.0', 'apache 2': 'Apache-2.0', 'apache-2': 'Apache-2.0', 'apache-2.0': 'Apache-2.0', 'apache license 2.0': 'Apache-2.0', 'apache license, version 2.0': 'Apache-2.0', apache2: 'Apache-2.0',
  'bsd-2': 'BSD-2-Clause', 'bsd-2-clause': 'BSD-2-Clause', 'bsd-3': 'BSD-3-Clause', 'bsd-3-clause': 'BSD-3-Clause', '3-bsd': 'BSD-3-Clause', 'bsd-4-clause': 'BSD-4-Clause', bsd: 'BSD',
  'public-domain': 'Public-Domain', 'public domain': 'Public-Domain', pd: 'Public-Domain', 'cc0-1.0': 'CC0-1.0', cc0: 'CC0-1.0', psf: 'PSF-2.0', 'psf-2.0': 'PSF-2.0', postgresql: 'PostgreSQL',
  artistic: 'Artistic-1.0-Perl', 'artistic-1': 'Artistic-1.0-Perl', 'artistic-2': 'Artistic-2.0', 'ofl-1.1': 'OFL-1.1', 'mpl-2': 'MPL-2.0', 'mpl-2.0+': 'MPL-2.0', 'bsd 2-clause': 'BSD-2-Clause', '2-clause bsd-like license': 'BSD-2-Clause', 'bsl-1': 'BSL-1.0', 'bsl-1.0': 'BSL-1.0',
}));
/** One licence name of a package manager in the SPDX spelling where there is one ("GPL-2+" is GPL-2.0-or-later); else the name as it is. */
export function spdx(raw) {
  let name = raw.trim().replace(/[.,;:]+$/, '').replace(/\s+/g, ' ');
  const known = SPDX.get(name.toLowerCase());
  if (known) return known;
  const gnu = /^(A?GPL|LGPL|GFDL|GFDL-NIV)[- ]?v?(\d(?:\.\d)?)(?:\.0)?(\+|-or-later|-only| or later)?((?: |-)with[ -].*exceptions?.*)?$/i.exec(name);
  if (gnu) {
    const version = gnu[2].includes('.') ? gnu[2] : `${gnu[2]}.0`;
    return `${gnu[1].toUpperCase()}-${version}-${gnu[3] && gnu[3] !== '-only' ? 'or-later' : 'only'}${gnu[4] ? ' WITH exception' : ''}`;
  }
  return name;
}
/** The licences of an expression, one by one. A choice ("A OR B") stays a choice only in the package's own words: here both are named. */
export const names = text => [...new Set(text.replace(/[()]/g, ' ').split(/\s+(?:and|or|AND|OR)\s+|\s*,\s*(?:and\s+|or\s+)?|\s*\/\s*(?=Apache|MIT|BSD)/).map(spdx).filter(Boolean))];

const WORDING = [
  [/Permission\s+is\s+hereby\s+granted,\s+free\s+of\s+charge,\s+to\s+any\s+person\s+obtaining/i, 'MIT'],
  [/Permission\s+to\s+use,\s+copy,\s+modify,?\s+and(?:\/or)?\s+distribute\s+this\s+software\s+for\s+any\s+purpose/i, 'ISC'],
  [/Permission\s+to\s+use,\s+copy,\s+modify,?\s+(?:and\s+)?distribute,?(?:\s+and\s+sell)?\s+this\s+software\s+and\s+its\s+documentation\s+for\s+any\s+purpose/i, 'HPND'],
  [/Permission\s+is\s+hereby\s+granted\s+to\s+use\s+or\s+copy\s+this\s+program\s+for\s+any\s+purpose/i, 'Boehm-GC'],
  [/Redistribution and use in source and binary forms/i, 'BSD'],
  [/public domain/i, 'Public-Domain'],
  [/SIL Open Font License/i, 'OFL-1.1'],
  [/This software is provided 'as-is', without any express or implied/i, 'Zlib'],
];
/** The licences a Debian copyright file names. */
export function debianLicences(text) {
  if (/^Format(?:-Specification)?:/mi.test(text.slice(0, 2000))) {
    const found = [...text.matchAll(/^Licen[cs]e:[ \t]*(\S.*)$/gmi)].flatMap(match => names(match[1]));
    if (found.length) return [...new Set(found)];
  }
  const found = [...text.matchAll(/\/usr\/share\/common-licenses\/([A-Za-z]+(?:-\d+(?:\.\d+)*)?)/g)].map(match => {
    const later = /^L?GPL|^AGPL/.test(match[1]) && /or \(?at\s+your\s+option\)?,?\s+any\s+later|any later version|or later/i.test(text);
    return /^(L?GPL|GFDL|AGPL)$/.test(match[1]) ? `${match[1]} (version not named)` : spdx(later ? `${match[1]}+` : match[1]);
  });
  for (const [wording, name] of WORDING) if (wording.test(text)) found.push(name);
  return [...new Set(found)];
}

/**
 * What a licence asks of whoever hands out the program: `source` (the complete source, or a way to it), `notice` (its text and a notice the author added),
 * `text` (its text and the copyright line), `nothing`.
 */
export function asks(licence) {
  if (licence === 'DONT-CHANGE-THE-GPL') return 'text'; // the licence of the text of the GPL itself
  if (/GPL|GFDL|^(?:MPL|EPL|CDDL|CPL|OSL|EUPL|Sleepycat|Ms-PL|CC-BY-SA)/i.test(licence)) return 'source';
  if (/^Apache|^BSD-4|^OpenSSL|^SSLeay|advert/i.test(licence)) return 'notice';
  if (/^(?:Public-Domain|CC0|0BSD|MIT-0|Unlicense|WTFPL|public-domain.*|unlimited)/i.test(licence)) return 'nothing';
  return 'text';
}

// ---- what is in an image ----------------------------------------------------------------------------------------------------
/** { packages: [{ kind, name, version, licences, text }], texts, top, os }; `gathered` is the text of the recipe's PACKAGES.tsv. */
export function contents(files, gathered = '') {
  const packages = gathered.split('\n').filter(line => line && !line.startsWith('#')).map(line => {
    const [kind, name, version, licence] = line.split('\t');
    return { kind, name, version, licences: names(licence), text: true };
  });
  const texts = files.get(':texts').split('\n').filter(Boolean);
  const under = folder => texts.some(path => path.startsWith(`${folder}/`) && !path.slice(folder.length + 1).includes('/node_modules/'));
  const os = /^PRETTY_NAME="?([^"\n]*)/m.exec(files.get('/etc/os-release') ?? '')?.[1] ?? 'unknown';
  for (const line of (files.get(':dpkg') ?? '').split('\n').filter(Boolean)) {
    const [status, name, version] = line.split('\t');
    if (!status.startsWith('ii')) continue;
    const copyright = files.get(`/usr/share/doc/${name}/copyright`);
    packages.push({ kind: 'deb', name, version, licences: copyright ? debianLicences(copyright) : [], text: copyright !== undefined });
  }
  for (const record of (files.get('/lib/apk/db/installed') ?? files.get('/usr/lib/apk/db/installed') ?? '').split('\n\n')) {
    const field = key => new RegExp(`^${key}:(.*)$`, 'm').exec(record)?.[1];
    if (field('P')) packages.push({ kind: 'apk', name: field('P'), version: field('V'), licences: names(field('L') ?? ''), text: under(`/usr/share/licenses/${field('P')}`) });
  }
  for (const [path, text] of files) {
    if (path.endsWith('/METADATA')) {
      const field = key => new RegExp(`^${key}:[ \\t]*(\\S.*)$`, 'm').exec(text)?.[1];
      const licence = field('License-Expression') ?? field('License') ?? field('Classifier: License :: OSI Approved :') ?? '';
      packages.push({ kind: 'python', name: field('Name'), version: field('Version'), licences: names(licence), text: under(dirname(path)) });
    } else if (path.endsWith('/package.json')) {
      if (!/\/node_modules\/(?:@[^/]+\/)?[^/]+\/package\.json$/.test(path) && !/\/npm\/[^/]+\/(?:@[^/]+\/)?[^/]+\/\d[^/]*\/package\.json$/.test(path)) continue;
      let about;
      try { about = JSON.parse(text); } catch { continue; }
      if (!about.name || !about.version) continue;
      const raw = about.license ?? about.licenses ?? '';
      const licence = Array.isArray(raw) ? raw.map(item => item?.type ?? item).join(' OR ') : raw?.type ?? raw;
      packages.push({ kind: 'npm', name: about.name, version: about.version, licences: names(String(licence)), text: under(dirname(path)) });
    }
  }
  return { packages, texts, os, top: files.get(':top').split('\n').filter(Boolean) };
}

const matches = (pattern, path) => (pattern.endsWith('*') ? path.startsWith(pattern.slice(0, -1)) : path === pattern);
// Folders every Linux image has; what lies in them belongs to packages.
const USUAL = new Set(['bin', 'boot', 'dev', 'etc', 'home', 'lib', 'lib32', 'lib64', 'libx32', 'media', 'mnt', 'opt', 'proc', 'root', 'run', 'sbin', 'srv', 'sys', 'tmp', 'usr', 'var', '.dockerenv'].map(name => `/${name}`)
  .concat(['bin', 'sbin', 'lib', 'share', 'etc', 'games', 'include', 'libexec', 'man', 'src'].map(name => `/usr/local/${name}`), ['/usr/local/share/man', '/usr/local/share/ca-certificates', '/app/lib']));

const SYSTEM = { deb: 'system', apk: 'system' };
const label = item => (SYSTEM[item.kind] ? item.name : `${item.kind}:${item.name}`);
const sorted = object => Object.fromEntries(Object.entries(object).sort(([a], [b]) => (a < b ? -1 : 1)));

/**
 * What an image holds against its hand-written entry: { licences: { kind: { name: [packages] } }, unread: [packages], noText: [packages],
 * problems: [] }. The kind is `system` for the packages of the operating system, else the package manager's.
 */
export function examine(entry, found) {
  const licences = {}, unread = [], noText = [], problems = [];
  const textOf = new Map(Object.entries(entry.textsOf ?? {}).flatMap(([file, labels]) => labels.map(name => [name, file])));
  const missing = new Set();
  const needs = file => { if (file?.startsWith('/') && !found.texts.includes(file) && !found.top.includes(file)) missing.add(file); };
  for (const item of found.packages) {
    const kind = SYSTEM[item.kind] ?? item.kind;
    if (!item.licences.length) unread.push(label(item));
    for (const licence of item.licences) ((licences[kind] ??= {})[licence] ??= new Set()).add(item.name);
    if (item.text) continue;
    if (textOf.has(label(item))) needs(textOf.get(label(item))); else noText.push(label(item));
  }
  needs(`${TEXTS}/NOTICE.txt`);
  if (entry.gathered) needs(`${TEXTS}/PACKAGES.txt`);
  for (const part of entry.parts ?? []) {
    if (!part.licence) problems.push(`the entry "${part.name}" names no licence`);
    if (!part.paths.some(pattern => found.top.some(path => matches(pattern, path)))) problems.push(`"${part.name}" is on the list but not in the image (${part.paths[0]})`);
    for (const file of [part.text, part.source].flat()) needs(file);
  }
  for (const file of missing) problems.push(`the image should hold ${file} and does not`);
  for (const path of found.top) {
    if (!USUAL.has(path) && !(entry.parts ?? []).some(part => part.paths.some(pattern => matches(pattern, path)))) problems.push(`nothing says what ${path} is: add it to "parts" with its licence`);
  }
  for (const kind of Object.keys(licences)) licences[kind] = Object.fromEntries(Object.entries(sorted(licences[kind])).map(([name, list]) => [name, [...list].sort()]));
  return { licences: sorted(licences), unread: [...new Set(unread)].sort(), noText: [...new Set(noText)].sort(), problems };
}

/** What `seen` has and the reviewed entry does not: [{ kind, licence, packages }]. */
export function news(entry, seen) {
  const found = [];
  for (const [kind, licences] of Object.entries(seen.licences)) {
    for (const [licence, packages] of Object.entries(licences)) {
      const known = entry.licences[kind]?.[licence];
      const fresh = !known ? packages : kind !== 'system' && asks(licence) === 'source' ? packages.filter(name => !known.includes(name)) : [];
      if (fresh.length) found.push({ kind, licence, packages: fresh });
    }
  }
  return found;
}

// ---- the recipes ------------------------------------------------------------------------------------------------------------
const read = path => readFileSync(join(ROOT, path), 'utf8');
const ledgerOf = () => JSON.parse(read(LEDGER));

/** Problems that can be told from the checkout alone. */
export function recipeProblems(root = ROOT, ledger = JSON.parse(readFileSync(join(root, LEDGER), 'utf8'))) {
  const problems = [];
  const text = path => (existsSync(join(root, path)) ? readFileSync(join(root, path), 'utf8') : '');
  const contexts = [...new Set([...text('docker/docker-compose.yml').matchAll(/^ {4}build:(?:\s*\n {6}context:)?\s*\.\/(\S+)/gm)].map(match => `docker/${match[1]}`))];
  const listed = Object.values(ledger.images).map(image => image.recipe);
  for (const context of contexts) if (!listed.includes(context)) problems.push(`${context} is built and published but has no entry in ${LEDGER}`);
  for (const [service, image] of Object.entries(ledger.images)) {
    if (!contexts.includes(image.recipe)) problems.push(`${service}: ${image.recipe} is no recipe of docker/docker-compose.yml`);
    const recipe = text(`${image.recipe}/Dockerfile`);
    if (!recipe.includes(`COPY licences/ ${TEXTS}/`)) problems.push(`${service}: ${image.recipe}/Dockerfile does not copy licences/ to ${TEXTS}/`);
    if (!text(`${image.recipe}/licences/NOTICE.txt`)) problems.push(`${service}: ${image.recipe}/licences/NOTICE.txt is missing`);
    // A text that was gathered for one version of a base image names that version in its first lines.
    for (const { file, pin } of image.gathered ?? []) {
      const version = new RegExp(`^FROM ${pin.replace(/[/.]/g, '\\$&')}:([\\w.-]+)@`, 'm').exec(recipe)?.[1];
      if (!version) problems.push(`${service}: ${image.recipe}/Dockerfile has no "FROM ${pin}:<version>@" line`);
      else if (!text(`${image.recipe}/licences/${file}`).slice(0, 600).includes(`${pin}:${version}`)) problems.push(`${service}: ${image.recipe}/licences/${file} is not the one of ${pin}:${version}; run node scripts/gather-licence-texts.mjs ${service}`);
    }
  }
  // The source of python-kasa travels with the bridge: the very version that is installed, unchanged.
  const bridge = 'docker/sensor-bridge';
  const version = /^python-kasa==(\S+)/m.exec(text(`${bridge}/requirements.txt`))?.[1];
  const [sum, archive] = text(`${bridge}/licences/source/SHA256SUMS`).trim().split(/\s+/);
  if (archive !== `python_kasa-${version}.tar.gz`) problems.push(`the source kept in ${bridge}/licences/source is ${archive || 'missing'}, the installed version is ${version}`);
  else if (!existsSync(join(root, bridge, 'licences/source', archive)) || createHash('sha256').update(readFileSync(join(root, bridge, 'licences/source', archive))).digest('hex') !== sum) problems.push(`${bridge}/licences/source/${archive} is missing or is not the file of SHA256SUMS`);
  else if (!text(`${bridge}/requirements.txt`).includes(`sha256:${sum}`)) problems.push(`${bridge}/licences/source/${archive} is not a file PyPI published: its checksum is not in ${bridge}/requirements.txt`);
  if (version && !text(`${bridge}/licences/NOTICE.txt`).includes(`python_kasa-${version}.tar.gz`)) problems.push(`${bridge}/licences/NOTICE.txt does not name python_kasa-${version}.tar.gz`);
  return problems;
}

// ---- the tables in the notices ----------------------------------------------------------------------------------------------
const KINDS = { system: 'Packages of the operating system', npm: 'npm packages', python: 'Python packages', crate: 'Rust packages in the program', hex: 'Erlang and Elixir packages in the program', library: 'The program and other libraries in it' };
const ASKS = { source: 'the source, and the text', notice: 'the text and the notices', text: 'the text', nothing: 'nothing' };
const GNU = '(?:[AL]?GPL|GFDL)-\\d\\.\\d-(?:only|or-later)';
const SPDX_ID = new RegExp(`^(?:${GNU}|(?:MPL|EPL|AFL|OFL|PSF|OLDAP|Python|Artistic|BSL|CC0|CC-BY|CC-BY-SA|Unicode|CDLA-Permissive|Unicode-DFS|BlueOak)-\\d[\\w.-]*|Apache-2\\.0(?: WITH LLVM-exception)?|BSD-[1234]-Clause|0BSD|MIT|MIT-0|MIT-CMU|ISC|Zlib|X11|HPND|PostgreSQL|Unlicense|curl|OpenSSL|NTP|TCL|FTL|FSFAP|FSFUL|FSFULLR|Beerware|Sleepycat|Ms-PL|Latex2e|Boehm-GC|Vim)$`);
export function tables(ledger) {
  const lines = [`Read from the images on ${ledger.reviewed}. The packages under each licence are in [\`${LEDGER}\`](${LEDGER}).`, ''];
  for (const [service, image] of Object.entries(ledger.images)) {
    lines.push(`### \`${service}\``, '', `Recipe \`${image.recipe}\`, on ${image.base}, ${image.packages} packages.`, '', '| In the image | Its licences ask for | Licences (number of packages) |', '| --- | --- | --- |');
    for (const [kind, licences] of Object.entries(image.licences)) {
      for (const [ask, words] of Object.entries(ASKS)) {
        const all = Object.entries(licences).filter(([name]) => asks(name) === ask);
        const named = all.filter(([name]) => ask === 'source' || SPDX_ID.test(name)).map(([name, list]) => `${name} (${list.length})`);
        const others = all.length - named.length;
        if (all.length) lines.push(`| ${KINDS[kind] ?? kind} | ${words} | ${[...named, ...(others ? [`${others} under ${named.length ? 'other names' : 'names'} that are no SPDX licence`] : [])].join(', ')} |`);
      }
    }
    for (const part of image.parts ?? []) lines.push(`| ${part.name} | ${ASKS[names(part.licence).map(asks).sort((a, b) => Object.keys(ASKS).indexOf(a) - Object.keys(ASKS).indexOf(b))[0]]} | ${part.licence} |`);
    lines.push('');
    const code = path => (path.startsWith('/') ? `\`${path}\`` : path);
    if (image.parts?.length) lines.push(...image.parts.map(part => `- ${part.name}: text ${part.text ? [part.text].flat().map(code).join(', ') : 'not asked for'}; source ${[part.source].flat().map(code).join(', ')}.`), '');
    if (image.unread.length) lines.push(`Licence not told by the package: ${image.unread.join(', ')}.`, '');
    if (image.noText.length) lines.push(`No licence text in the image: ${image.noText.join(', ')}.`, '');
  }
  return lines.join('\n').trimEnd();
}
function noticesWith(ledger) {
  const text = read(NOTICES), from = text.indexOf(MARK.begin), to = text.indexOf(MARK.end);
  if (from === -1 || to < from) throw new Error(`${NOTICES} has lost its image-licences marks`);
  return `${text.slice(0, from + MARK.begin.length)}\n${tables(ledger)}\n${text.slice(to)}`;
}
/** Writes the list and the notices, both or neither: each is complete beside its old file before the first old one is replaced. */
function writeBoth(ledger) {
  // A list of names stands on one line, so that a change shows as the line of its licence.
  const list = `${JSON.stringify(ledger, null, 1).replace(/\[\n\s+("[^\]]*")\n\s*\]/g, (_, items) => `[${items.replace(/",\n\s+"/g, '", "')}]`)}\n`;
  const old = read(LEDGER), files = [[LEDGER, list], [NOTICES, noticesWith(ledger)]].map(([path, text]) => ({ path: join(ROOT, path), next: join(ROOT, `${path}.new`), text }));
  try {
    for (const { next, text } of files) writeFileSync(next, text);
    renameSync(files[0].next, files[0].path);
    try { renameSync(files[1].next, files[1].path); } catch (error) { writeFileSync(files[0].path, old); throw error; }
  } finally {
    for (const { next } of files) rmSync(next, { force: true });
  }
}

/** The licences of an image as one SPDX expression; a name SPDX does not know becomes LicenseRef-<name>. */
export function expression(image) {
  const licences = [...Object.values(image.licences).flatMap(kind => Object.keys(kind)), ...(image.parts ?? []).flatMap(part => names(part.licence))];
  const word = name => (SPDX_ID.test(name) ? name : `LicenseRef-${name.replace(/[^A-Za-z0-9.-]+/g, '-').replace(/^-+|-+$/g, '')}`);
  return [...new Set(licences.map(word))].sort().join(' AND ');
}

/** The section of a release note that says where the licences and the source of its images are. */
export function releaseNote(tag, ledger) {
  const at = `https://github.com/gurucold/supabase-warehouse-template/tree/${tag}`, archive = read('docker/sensor-bridge/licences/source/SHA256SUMS').trim().split(/\s+/)[1];
  return `## Licences and source of the images

This release publishes these images on ghcr.io: ${Object.keys(ledger.images).map(service => `\`${service}\``).join(', ')}. They hold other
people's software under its own licences: what is in each and what its licence asks for is in
[THIRD_PARTY_NOTICES.md](${at.replace('/tree/', '/blob/')}/THIRD_PARTY_NOTICES.md#published-images), and each image holds the texts, and where
the source of everything in it is, in \`${TEXTS}\`.

The \`sensor-bridge\` image is under the GPL-3.0-or-later. Its complete source is here: [the bridge](${at}/docker/sensor-bridge) and
[python-kasa, ${archive}](${at}/docker/sensor-bridge/licences/source). Both are in the "Source code" archives below too.`;
}

// ---- the command ------------------------------------------------------------------------------------------------------------
function projectImages() {
  const config = spawnSync('bash', [join(ROOT, 'scripts/compose.sh'), '--profile', '*', 'config', '--format', 'json'], { encoding: 'utf8', maxBuffer: 1 << 26 });
  if (config.status !== 0) throw new Error(`the Compose configuration could not be read (is WAREHOUSE_STATE_DIR set?): ${config.stderr.trim().split('\n').at(-1)}`);
  const { name, services } = JSON.parse(config.stdout);
  return Object.entries(services).filter(([, service]) => service.build).map(([service, definition]) => [service, definition.image ?? `${name}-${service}`]);
}

function main([mode, ...rest]) {
  if (!['check', 'renew', 'recipes', 'note', 'expression'].includes(mode) || (mode === 'note' && !/^v\d+\.\d+\.\d+[\w.+-]*$/.test(rest[0] ?? '')) || rest.some(item => ['check', 'renew'].includes(mode) && !/^[a-z0-9-]+=\S+$/.test(item))) {
    console.error('Usage: node scripts/image-licences.mjs check|renew [SERVICE=IMAGE ...] | recipes | note vX.Y.Z | expression SERVICE');
    return 2;
  }
  const ledger = ledgerOf();
  if (mode === 'note') { console.log(releaseNote(rest[0], ledger)); return 0; }
  if (mode === 'expression') {
    if (!Object.hasOwn(ledger.images, rest[0] ?? '')) { console.error(`${LEDGER} has no image ${rest[0]}`); return 1; }
    console.log(expression(ledger.images[rest[0]]));
    return 0;
  }
  const failures = recipeProblems();
  if (mode === 'recipes') {
    for (const problem of failures) console.error(`FAIL ${problem}`);
    if (!failures.length) console.log(`The recipes and ${LEDGER} fit each other.`);
    return failures.length ? 1 : 0;
  }
  let unreadable = 0;
  const today = new Date().toISOString().slice(0, 10);
  for (const [service, image] of rest.length ? rest.map(item => [item.slice(0, item.indexOf('=')), item.slice(item.indexOf('=') + 1)]) : projectImages()) {
    const entry = ledger.images[service];
    if (!entry) { failures.push(`${service}: no entry in ${LEDGER}: add it with its recipe, base and parts, then run "renew"`); continue; }
    let found;
    try { found = contents(readImage(image), entry.gathered ? read(`${entry.recipe}/licences/PACKAGES.tsv`) : ''); } catch (error) { console.error(`NOT READ ${service} (${image}): ${error.message}`); unreadable += 1; continue; }
    const seen = examine(entry, found), fresh = news(entry, seen);
    const unread = seen.unread.filter(name => !entry.unread.includes(name)), noText = seen.noText.filter(name => !entry.noText.includes(name));
    const differences = [...fresh.map(({ kind, licence, packages }) => `${licence} (${KINDS[kind] ?? kind}; asks for ${ASKS[asks(licence)]}): ${packages.join(', ')}`),
      ...unread.map(name => `the licence of ${name} could not be read`), ...noText.map(name => `${name} brings no licence text, and licences/ of the recipe has none for it`)];
    if (mode === 'renew') {
      for (const text of differences) console.log(`NEW  ${service}: ${text}`);
      for (const [kind, licences] of Object.entries(entry.licences)) for (const name of Object.keys(licences)) if (!seen.licences[kind]?.[name]) console.log(`GONE ${service}: ${name} (${KINDS[kind] ?? kind})`);
      Object.assign(entry, { base: found.os, packages: found.packages.length, licences: seen.licences, unread: seen.unread, noText: seen.noText });
    } else {
      failures.push(...differences.map(text => `${service}: new: ${text}`));
      if (!differences.length && !seen.problems.length) console.log(`OK   ${service}: ${found.packages.length} packages, nothing that is not on the list`);
    }
    failures.push(...seen.problems.map(problem => `${service}: ${problem}`));
  }
  for (const problem of failures) console.error(`FAIL ${problem}`);
  if (mode === 'renew') {
    if (failures.length || unreadable) console.error(`Wrote neither ${LEDGER} nor ${NOTICES}: ${unreadable} image(s) not read, ${failures.length} failure(s), named above. Put that right, then run "renew" again.`);
    else {
      ledger.reviewed = today;
      writeBoth(ledger);
      console.log(`Wrote ${LEDGER} and ${NOTICES}. Read what is new above, then commit both.`);
    }
  }
  if (failures.length && mode === 'check') console.error(`Read what is new, add what it asks for (docs/CONTAINER_SECURITY.md, "Licences of the published images"), then: node scripts/image-licences.mjs renew`);
  return failures.length ? 1 : unreadable ? 2 : 0;
}

if (isMain(import.meta.url)) {
  try { process.exitCode = main(process.argv.slice(2)); } catch (error) { console.error(`image-licences: ${error.message}`); process.exitCode = 2; }
}
