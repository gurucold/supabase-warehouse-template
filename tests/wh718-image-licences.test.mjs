// WH-718: published image licences, recipe checks, release note source offer,
// SPDX expressions, and fail-closed `image-licences.mjs check` against probe output.
import test from 'node:test';
import assert from 'node:assert/strict';
import {
  mkdtempSync, mkdirSync, copyFileSync, writeFileSync, readFileSync, rmSync,
} from 'node:fs';
import { createHash } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const repo = fileURLToPath(new URL('..', import.meta.url));
const cli = join(repo, 'scripts/image-licences.mjs');

function probe(entries) {
  return entries.map(([name, body]) => `@@ ${Buffer.byteLength(body)} ${name}\n${body}\n`).join('');
}

function makeTempRepo({ services = ['sensor-bridge'] } = {}) {
  const root = mkdtempSync(join(tmpdir(), 'warehouse-wh718-'));
  mkdirSync(join(root, 'scripts'));
  mkdirSync(join(root, 'docker'));
  mkdirSync(join(root, 'bin'));
  copyFileSync(join(repo, 'scripts/image-licences.mjs'), join(root, 'scripts/image-licences.mjs'));
  copyFileSync(join(repo, 'scripts/is-main.mjs'), join(root, 'scripts/is-main.mjs'));

  const archiveName = 'python_kasa-0.12.0.tar.gz';
  const archiveBody = 'synthetic python-kasa source tarball for WH-718 test\n';
  const archiveSum = createHash('sha256').update(archiveBody).digest('hex');

  const composeLines = ['services:'];
  const images = {};
  for (const service of services) {
    const recipe = `docker/${service}`;
    mkdirSync(join(root, recipe, 'licences'), { recursive: true });
    writeFileSync(join(root, recipe, 'Dockerfile'), 'FROM scratch\nCOPY licences/ /usr/share/licenses/warehouse/\n');
    writeFileSync(
      join(root, recipe, 'licences/NOTICE.txt'),
      service === 'sensor-bridge' ? `Third-party notices; source: ${archiveName}\n` : `Notices for ${service}\n`,
    );
    composeLines.push(`  ${service}:`, `    build: ./${service}`);
    images[service] = {
      recipe,
      base: 'Alpine Linux v3.24',
      packages: 2,
      parts: [],
      textsOf: {},
      licences: {
        system: { MIT: ['musl'] },
        python: { 'GPL-3.0-or-later': ['python-kasa'] },
      },
      unread: [],
      noText: [],
    };
  }

  const bridgeDir = join(root, 'docker/sensor-bridge');
  mkdirSync(join(bridgeDir, 'licences/source'), { recursive: true });
  writeFileSync(join(bridgeDir, 'requirements.txt'), `python-kasa==0.12.0 --hash=sha256:${archiveSum}\n`);
  writeFileSync(join(bridgeDir, 'licences/source', archiveName), archiveBody);
  writeFileSync(join(bridgeDir, 'licences/source/SHA256SUMS'), `${archiveSum}  ${archiveName}\n`);
  if (!services.includes('sensor-bridge')) {
    writeFileSync(join(bridgeDir, 'licences/NOTICE.txt'), `Source: ${archiveName}\n`);
  }

  writeFileSync(join(root, 'docker/docker-compose.yml'), `${composeLines.join('\n')}\n`);
  writeFileSync(join(root, 'docker/image-licences.json'), JSON.stringify({ about: 'test', reviewed: '2026-12-22', images }, null, 1));

  const runCli = (args, { probeText, env = {} } = {}) => {
    if (probeText !== undefined) {
      const probePath = join(root, 'probe.out');
      writeFileSync(probePath, probeText);
      writeFileSync(join(root, 'bin/docker'), `#!/bin/sh\ncat '${probePath}'\n`, { mode: 0o700 });
    }
    return spawnSync(process.execPath, [join(root, 'scripts/image-licences.mjs'), ...args], {
      encoding: 'utf8',
      env: { ...process.env, PATH: `${join(root, 'bin')}:${process.env.PATH}`, ...env },
    });
  };

  return {
    root,
    archiveName,
    archiveSum,
    images,
    runCli,
    writeLedger: (data) => writeFileSync(join(root, 'docker/image-licences.json'), JSON.stringify(data, null, 1)),
    cleanup: () => rmSync(root, { recursive: true, force: true }),
  };
}

function baseProbeEntries({
  apk = 'P:musl\nV:1.2.5\nL:MIT\n\n',
  extraEntries = [],
  texts = [
    '/usr/share/licenses/musl/COPYRIGHT',
    '/usr/local/lib/python3.15/site-packages/python_kasa-0.12.0.dist-info/LICENSE',
    '/usr/share/licenses/warehouse/NOTICE.txt',
  ],
  top = ['/etc', '/lib', '/usr'],
} = {}) {
  return [
    ['/etc/os-release', 'PRETTY_NAME="Alpine Linux v3.24"\n'],
    ['/lib/apk/db/installed', apk],
    [
      '/usr/local/lib/python3.15/site-packages/python_kasa-0.12.0.dist-info/METADATA',
      'Metadata-Version: 2.1\nName: python-kasa\nVersion: 0.12.0\nLicense-Expression: GPL-3.0-or-later\n',
    ],
    ...extraEntries,
    [':texts', `${texts.join('\n')}\n`],
    [':top', `${top.join('\n')}\n`],
  ];
}

test('recipes passes on the real repo and fails closed when a built service, python-kasa SHA-256, or NOTICE.txt is missing', () => {
  const real = spawnSync(process.execPath, [cli, 'recipes'], { encoding: 'utf8' });
  assert.equal(real.status, 0, real.stderr);
  assert.match(real.stdout, /The recipes and docker\/image-licences\.json fit each other\./);

  // Missing built service in docker/image-licences.json
  const missingSvc = makeTempRepo({ services: ['sensor-bridge', 'gateway'] });
  try {
    const ledger = JSON.parse(readFileSync(join(missingSvc.root, 'docker/image-licences.json'), 'utf8'));
    delete ledger.images.gateway;
    missingSvc.writeLedger(ledger);
    const r = missingSvc.runCli(['recipes']);
    assert.equal(r.status, 1, 'missing built service must fail closed');
    assert.match(r.stderr, /docker\/gateway is built and published but has no entry in docker\/image-licences\.json/);
  } finally { missingSvc.cleanup(); }

  // Wrong python-kasa SHA-256
  const badSha = makeTempRepo();
  try {
    writeFileSync(join(badSha.root, 'docker/sensor-bridge/licences/source/SHA256SUMS'), `${'0'.repeat(64)}  ${badSha.archiveName}\n`);
    const r = badSha.runCli(['recipes']);
    assert.equal(r.status, 1, 'mismatched python-kasa SHA-256 must fail closed');
    assert.match(r.stderr, /is missing or is not the file of SHA256SUMS/);
  } finally { badSha.cleanup(); }

  // Missing python-kasa archive
  const missingArchive = makeTempRepo();
  try {
    rmSync(join(missingArchive.root, 'docker/sensor-bridge/licences/source', missingArchive.archiveName));
    const r = missingArchive.runCli(['recipes']);
    assert.equal(r.status, 1, 'missing python-kasa archive must fail closed');
    assert.match(r.stderr, /is missing or is not the file of SHA256SUMS/);
  } finally { missingArchive.cleanup(); }

  // Missing NOTICE.txt
  const missingNotice = makeTempRepo();
  try {
    rmSync(join(missingNotice.root, 'docker/sensor-bridge/licences/NOTICE.txt'));
    const r = missingNotice.runCli(['recipes']);
    assert.equal(r.status, 1, 'missing NOTICE.txt must fail closed');
    assert.match(r.stderr, /NOTICE\.txt is missing/);
  } finally { missingNotice.cleanup(); }
});

test('note v0.9.0 prints the source offer naming python-kasa, tag v0.9.0, GPL-3.0-or-later, and THIRD_PARTY_NOTICES.md', () => {
  const r = spawnSync(process.execPath, [cli, 'note', 'v0.9.0'], { encoding: 'utf8' });
  assert.equal(r.status, 0, r.stderr);
  assert.match(r.stdout, /python-kasa/);
  assert.match(r.stdout, /v0\.9\.0/);
  assert.match(r.stdout, /GPL-3\.0-or-later/);
  assert.match(r.stdout, /THIRD_PARTY_NOTICES\.md/);
  assert.match(r.stdout, /\/tree\/v0\.9\.0\/docker\/sensor-bridge/);
  assert.match(r.stdout, /\/blob\/v0\.9\.0\/THIRD_PARTY_NOTICES\.md#published-images/);
});

test('expression outputs valid non-empty SPDX expressions for sensor-bridge, storage, and gateway', () => {
  for (const service of ['sensor-bridge', 'storage', 'gateway']) {
    const r = spawnSync(process.execPath, [cli, 'expression', service], { encoding: 'utf8' });
    assert.equal(r.status, 0, `${service}: ${r.stderr}`);
    const expr = r.stdout.trim();
    assert.ok(expr.length > 0, `${service} SPDX expression must be non-empty`);
    assert.ok(expr.includes(' AND '), `${service} expression combines licences with AND`);
    if (service === 'sensor-bridge') {
      assert.match(expr, /\bGPL-3\.0-or-later\b/);
    }
  }
  const unknown = spawnSync(process.execPath, [cli, 'expression', 'no-such-image'], { encoding: 'utf8' });
  assert.equal(unknown.status, 1);
  assert.match(unknown.stderr, /has no image no-such-image/);
});

test('check passes on a conforming image inventory and fails closed on unreviewed licence, unnamed source-requiring package, missing licence text, or missing NOTICE.txt', () => {
  const f = makeTempRepo();
  try {
    // Conforming image inventory passes
    const ok = f.runCli(['check', 'sensor-bridge=test/sensor-bridge:1'], {
      probeText: probe(baseProbeEntries()),
    });
    assert.equal(ok.status, 0, ok.stderr);
    assert.match(ok.stdout, /OK\s+sensor-bridge: 2 packages, nothing that is not on the list/);

    // (a) Package with a new unreviewed licence (AGPL-3.0-only)
    const badLic = f.runCli(['check', 'sensor-bridge=test/sensor-bridge:1'], {
      probeText: probe(baseProbeEntries({
        apk: 'P:musl\nV:1.2.5\nL:MIT\n\nP:evil-pkg\nV:0.1.0\nL:AGPL-3.0-only\n\n',
        texts: [
          '/usr/share/licenses/musl/COPYRIGHT',
          '/usr/share/licenses/evil-pkg/LICENSE',
          '/usr/local/lib/python3.15/site-packages/python_kasa-0.12.0.dist-info/LICENSE',
          '/usr/share/licenses/warehouse/NOTICE.txt',
        ],
      })),
    });
    assert.equal(badLic.status, 1, 'unreviewed AGPL-3.0-only licence must fail check');
    assert.match(badLic.stderr, /FAIL sensor-bridge: new: AGPL-3\.0-only .*evil-pkg/);

    // (b) Non-OS package with a source-requiring licence added without being named in the ledger
    const extraGpl = f.runCli(['check', 'sensor-bridge=test/sensor-bridge:1'], {
      probeText: probe(baseProbeEntries({
        extraEntries: [[
          '/usr/local/lib/python3.15/site-packages/extra_gpl-1.0.0.dist-info/METADATA',
          'Metadata-Version: 2.1\nName: extra-gpl\nVersion: 1.0.0\nLicense-Expression: GPL-3.0-or-later\n',
        ]],
        texts: [
          '/usr/share/licenses/musl/COPYRIGHT',
          '/usr/local/lib/python3.15/site-packages/python_kasa-0.12.0.dist-info/LICENSE',
          '/usr/local/lib/python3.15/site-packages/extra_gpl-1.0.0.dist-info/LICENSE',
          '/usr/share/licenses/warehouse/NOTICE.txt',
        ],
      })),
    });
    assert.equal(extraGpl.status, 1, 'unnamed non-OS GPL package must fail check');
    assert.match(extraGpl.stderr, /FAIL sensor-bridge: new: GPL-3\.0-or-later \(Python packages; asks for the source, and the text\): extra-gpl/);

    // (c1) Package has no licence text in the image
    const noText = f.runCli(['check', 'sensor-bridge=test/sensor-bridge:1'], {
      probeText: probe(baseProbeEntries({
        texts: [
          '/usr/share/licenses/musl/COPYRIGHT',
          '/usr/share/licenses/warehouse/NOTICE.txt',
        ],
      })),
    });
    assert.equal(noText.status, 1, 'package with no licence text must fail check');
    assert.match(noText.stderr, /FAIL sensor-bridge: new: python:python-kasa brings no licence text/);

    // (c2) NOTICE.txt missing from the image
    const noNotice = f.runCli(['check', 'sensor-bridge=test/sensor-bridge:1'], {
      probeText: probe(baseProbeEntries({
        texts: [
          '/usr/share/licenses/musl/COPYRIGHT',
          '/usr/local/lib/python3.15/site-packages/python_kasa-0.12.0.dist-info/LICENSE',
        ],
      })),
    });
    assert.equal(noNotice.status, 1, 'missing NOTICE.txt in image must fail check');
    assert.match(noNotice.stderr, /FAIL sensor-bridge: the image should hold \/usr\/share\/licenses\/warehouse\/NOTICE\.txt and does not/);
  } finally { f.cleanup(); }
});

test('WH-718 r1: renew writes neither docker/image-licences.json nor THIRD_PARTY_NOTICES.md when an image is unreadable or a check fails, and writes both atomically on success', () => {
  const noticesStub = [
    '# Third-Party Notices',
    '',
    'Intro paragraph.',
    '',
    '## Published images',
    '',
    '<!-- image-licences: written by scripts/image-licences.mjs renew -->',
    'Old generated block.',
    '<!-- image-licences: end -->',
    '',
  ].join('\n');

  // (a) Unreadable image (docker returns non-zero): exit 2 and both files stay untouched.
  const unreadable = makeTempRepo();
  try {
    const ledgerPath = join(unreadable.root, 'docker/image-licences.json');
    const noticesPath = join(unreadable.root, 'THIRD_PARTY_NOTICES.md');
    writeFileSync(noticesPath, noticesStub);
    const ledgerBefore = readFileSync(ledgerPath, 'utf8');
    writeFileSync(join(unreadable.root, 'bin/docker'), '#!/bin/sh\necho "Error: no such image" >&2\nexit 1\n', { mode: 0o700 });
    const r = unreadable.runCli(['renew', 'sensor-bridge=test/missing:1']);
    assert.equal(r.status, 2, 'unreadable image must exit 2');
    assert.match(r.stderr, /NOT READ sensor-bridge/);
    assert.match(r.stderr, /Wrote neither docker\/image-licences\.json nor THIRD_PARTY_NOTICES\.md: 1 image\(s\) not read, 0 failure\(s\)/);
    assert.equal(readFileSync(ledgerPath, 'utf8'), ledgerBefore, 'ledger must stay untouched when unreadable');
    assert.equal(readFileSync(noticesPath, 'utf8'), noticesStub, 'THIRD_PARTY_NOTICES.md must stay untouched when unreadable');
  } finally { unreadable.cleanup(); }

  // (b) Check failure (missing NOTICE.txt inside image): exit 1 and both files stay untouched.
  const failed = makeTempRepo();
  try {
    const ledgerPath = join(failed.root, 'docker/image-licences.json');
    const noticesPath = join(failed.root, 'THIRD_PARTY_NOTICES.md');
    writeFileSync(noticesPath, noticesStub);
    const ledgerBefore = readFileSync(ledgerPath, 'utf8');
    const r = failed.runCli(['renew', 'sensor-bridge=test/sensor-bridge:1'], {
      probeText: probe(baseProbeEntries({
        texts: [
          '/usr/share/licenses/musl/COPYRIGHT',
          '/usr/local/lib/python3.15/site-packages/python_kasa-0.12.0.dist-info/LICENSE',
        ],
      })),
    });
    assert.equal(r.status, 1, 'failure during renew must exit 1');
    assert.match(r.stderr, /FAIL sensor-bridge: the image should hold \/usr\/share\/licenses\/warehouse\/NOTICE\.txt and does not/);
    assert.match(r.stderr, /Wrote neither docker\/image-licences\.json nor THIRD_PARTY_NOTICES\.md: 0 image\(s\) not read, 1 failure\(s\)/);
    assert.equal(readFileSync(ledgerPath, 'utf8'), ledgerBefore, 'ledger must stay untouched on failure');
    assert.equal(readFileSync(noticesPath, 'utf8'), noticesStub, 'THIRD_PARTY_NOTICES.md must stay untouched on failure');
  } finally { failed.cleanup(); }

  // (c) Clean renew: exit 0 and both files updated with today's date and refreshed inventory.
  const clean = makeTempRepo();
  try {
    const ledgerPath = join(clean.root, 'docker/image-licences.json');
    const noticesPath = join(clean.root, 'THIRD_PARTY_NOTICES.md');
    writeFileSync(noticesPath, noticesStub);
    const r = clean.runCli(['renew', 'sensor-bridge=test/sensor-bridge:1'], {
      probeText: probe(baseProbeEntries()),
    });
    assert.equal(r.status, 0, r.stderr);
    assert.match(r.stdout, /Wrote docker\/image-licences\.json and THIRD_PARTY_NOTICES\.md/);
    const today = new Date().toISOString().slice(0, 10);
    const updatedLedger = JSON.parse(readFileSync(ledgerPath, 'utf8'));
    assert.equal(updatedLedger.reviewed, today);
    const updatedNotices = readFileSync(noticesPath, 'utf8');
    assert.match(updatedNotices, new RegExp(`Read from the images on ${today}`));
    assert.match(updatedNotices, /Intro paragraph\./, 'preamble before Published images is preserved');
  } finally { clean.cleanup(); }
});
