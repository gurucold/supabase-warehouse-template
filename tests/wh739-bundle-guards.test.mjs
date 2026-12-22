// WH-739:
//  - upgrade-prepull.sh and build-images.sh refuse verify-image-signature.sh exit code 10 (no docker/images-signed)
//    when WAREHOUSE_OFFLINE_BUNDLE is set, even if WAREHOUSE_UNSIGNED=yes.
//  - upgrade-rehearse.sh skips rehearsal with exit 0 when WAREHOUSE_OFFLINE_BUNDLE is set, DRY=yes,
//    and the release's DB image is not yet loaded locally.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import {
  chmodSync, copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync,
} from 'node:fs';
import { spawnSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { repo } from './backup-test-helpers.mjs';

const SHA = 'a'.repeat(40);
const DIGEST = 'sha256:' + 'b'.repeat(64);
const REF = `ghcr.io/gurucold/supabase-warehouse-template/functions@${DIGEST}`;

function makeBin(dir, name, content) {
  const path = join(dir, name);
  writeFileSync(path, `#!/usr/bin/env bash\n${content}\n`, { mode: 0o700 });
  chmodSync(path, 0o700);
  return path;
}

function makeScratch(prefix) {
  const scratch = mkdtempSync(join(tmpdir(), prefix));
  const state = join(scratch, 'state');
  const tree = join(scratch, 'tree');
  const bin = join(scratch, 'bin');
  const bundle = join(scratch, 'bundle');
  const installed = join(scratch, 'installed');
  mkdirSync(join(state, 'config'), { recursive: true });
  mkdirSync(join(state, 'backups/warehouse-20261222T020000Z'), { recursive: true });
  mkdirSync(join(tree, 'scripts'), { recursive: true });
  mkdirSync(join(tree, 'docker'), { recursive: true });
  mkdirSync(bin, { mode: 0o700 });
  mkdirSync(bundle, { recursive: true });
  mkdirSync(join(installed, '.github'), { recursive: true });
  return {
    scratch, state, tree, bin, bundle, installed,
    env: (extra = {}) => ({
      ...process.env,
      PATH: `${bin}:${process.env.PATH}`,
      ...extra,
    }),
    cleanup: () => rmSync(scratch, { recursive: true, force: true }),
  };
}

test('WH-739: upgrade-prepull.sh refuses exit 10 from verify-image-signature.sh when WAREHOUSE_OFFLINE_BUNDLE is set even with WAREHOUSE_UNSIGNED=yes', () => {
  const fx = makeScratch('wh739-prepull-');
  try {
    for (const s of ['upgrade-prepull.sh', 'image-recipes.mjs']) {
      copyFileSync(join(repo, 'scripts', s), join(fx.tree, 'scripts', s));
    }
    chmodSync(join(fx.tree, 'scripts/upgrade-prepull.sh'), 0o700);
    // Stub verify-image-signature.sh returning exit 10 (tree has no docker/images-signed)
    makeBin(join(fx.tree, 'scripts'), 'verify-image-signature.sh', 'echo "no images-signed" >&2; exit 10');
    // Stub offline-bundle.sh reporting the bundle is not signed by any trusted key
    makeBin(join(fx.tree, 'scripts'), 'offline-bundle.sh', 'echo "no trusted signature" >&2; exit 1');
    // Stub uname and docker
    makeBin(fx.bin, 'uname', 'echo x86_64');
    makeBin(fx.bin, 'docker', `
if [[ "$1" == image && "$2" == inspect ]]; then echo "sha256:local-id"; exit 0; fi
exit 0
`);
    writeFileSync(join(fx.state, 'config/compose.env'), 'WAREHOUSE_PROJECT_NAME=warehouse-wh739-test\n');
    writeFileSync(join(fx.installed, '.github/allowed_signers'), 'test@example.invalid ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI\n');
    const fp = 'f'.repeat(64);
    const recipes = createHash('sha256').update(`${fp}  functions\n`).digest('hex');
    writeFileSync(join(fx.bundle, 'release-images.json'), JSON.stringify({
      version: 1,
      release: 'v1.2.3',
      commit: SHA,
      recipes,
      images: { functions: { ref: REF, digest: DIGEST, fingerprint: fp } },
    }));
    writeFileSync(join(fx.tree, 'docker/docker-compose.yml'), 'services:\n  functions:\n    build: ./functions\n');

    const res = spawnSync('bash', [join(fx.tree, 'scripts/upgrade-prepull.sh')], {
      env: fx.env({
        STATE: fx.state,
        TO_SHA: SHA,
        TO_LABEL: 'v1.2.3',
        DRY: 'no',
        WAREHOUSE_OFFLINE_BUNDLE: fx.bundle,
        WAREHOUSE_UNSIGNED: 'yes',
        WAREHOUSE_INSTALLED_CHECKOUT: fx.installed,
      }),
      encoding: 'utf8',
    });
    assert.equal(res.status, 1, `expected refusal exit 1, got ${res.status}: stdout=${res.stdout} stderr=${res.stderr}`);
    assert.match(res.stderr, /no key that the installed checkout lists has signed this offline bundle/);
    assert.match(res.stderr, /Nothing was changed/);
  } finally {
    fx.cleanup();
  }
});

test('WH-739: build-images.sh refuses exit 10 from verify-image-signature.sh when WAREHOUSE_OFFLINE_BUNDLE is set even with WAREHOUSE_UNSIGNED=yes', () => {
  const fx = makeScratch('wh739-build-');
  try {
    // Extract the exact case statement for sig_rc from scripts/build-images.sh and exercise it directly.
    const src = readFileSync(join(repo, 'scripts/build-images.sh'), 'utf8');
    const match = src.match(/  case "\$sig_rc" in[\s\S]*?  esac/);
    assert.ok(match, 'expected case "$sig_rc" block in scripts/build-images.sh');

    const harness = `
set -euo pipefail
service="functions"
release_tag_used="v1.2.3"
ref="${REF}"
instead="building it here instead"
instead_unsigned="building it here instead"
check_sig() {
  sig_rc=10
${match[0]}
  return 0
}
check_sig
`;
    const refused = spawnSync('bash', ['-c', harness], {
      env: fx.env({ WAREHOUSE_OFFLINE_BUNDLE: fx.bundle, WAREHOUSE_UNSIGNED: 'yes' }),
      encoding: 'utf8',
    });
    assert.equal(refused.status, 1, `expected exit 1 with bundle + rc=10, got ${refused.status}: ${refused.stderr}`);
    assert.match(refused.stderr, /nobody vouches for it: the signature of the offline bundle does not cover it/);

    // Without WAREHOUSE_OFFLINE_BUNDLE, rc=10 is still accepted (unsigned release tree)
    const allowed = spawnSync('bash', ['-c', harness], {
      env: fx.env({ WAREHOUSE_OFFLINE_BUNDLE: '' }),
      encoding: 'utf8',
    });
    assert.equal(allowed.status, 0, `expected exit 0 without bundle + rc=10, got ${allowed.status}: ${allowed.stderr}`);
  } finally {
    fx.cleanup();
  }
});

test('WH-739: upgrade-rehearse.sh skips rehearsal with exit 0 on dry run with bundle when DB image is not loaded yet', () => {
  const fx = makeScratch('wh739-rehearse-');
  try {
    copyFileSync(join(repo, 'scripts/upgrade-rehearse.sh'), join(fx.tree, 'scripts/upgrade-rehearse.sh'));
    chmodSync(join(fx.tree, 'scripts/upgrade-rehearse.sh'), 0o700);
    // Record a verified backup so we get past the "no verified backup" early exit
    const backupName = 'warehouse-20261222T020000Z';
    const backupDir = join(fx.state, 'backups', backupName);
    writeFileSync(join(backupDir, 'metadata.txt'), 'ok\n');
    writeFileSync(join(backupDir, 'database.dump'), 'dump\n');
    writeFileSync(join(fx.state, 'config/backups-verified.list'), `${backupName} 1700000000\n`);

    makeBin(join(fx.tree, 'scripts'), 'db-image.sh', 'echo "ghcr.io/gurucold/supabase-warehouse-template/db@sha256:0000000000000000000000000000000000000000000000000000000000000001"');
    makeBin(fx.bin, 'docker', `
if [[ "$1" == image && "$2" == inspect ]]; then exit 1; fi
echo "UNEXPECTED DOCKER CALL: $*" >&2
exit 99
`);

    const res = spawnSync('bash', [join(fx.tree, 'scripts/upgrade-rehearse.sh')], {
      env: fx.env({
        STATE: fx.state,
        TO_LABEL: 'v1.2.3',
        DRY: 'yes',
        WAREHOUSE_OFFLINE_BUNDLE: fx.bundle,
      }),
      encoding: 'utf8',
    });
    assert.equal(res.status, 0, `expected exit 0 on dry run with missing bundle DB image, got ${res.status}: stdout=${res.stdout} stderr=${res.stderr}`);
    assert.match(res.stdout, /not made in this dry run: the database image of v1\.2\.3 is in the offline bundle and not on this host yet/);
  } finally {
    fx.cleanup();
  }
});
