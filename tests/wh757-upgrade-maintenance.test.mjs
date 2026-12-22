// WH-757:
//  - scripts/build-images.sh --save-pending keeps the newest entry per service, keeps config/image-save-pending
//    and exits 1 when save_images or sign_images fails, and removes it with exit 0 only when all succeed.
//  - scripts/maintenance.sh on exits 3 (Docker did not answer) without writing config/maintenance.
//  - scripts/pre-images.sh prune removes only superseded warehouse pre-* tags and unreferenced older release
//    digests, never `docker image prune`, never running/kept rollback images, and never foreign images.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync,
} from 'node:fs';
import { spawnSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { makeState, repo } from './backup-test-helpers.mjs';

const PROJECT = 'warehouse-backup-test';
const REGISTRY = 'ghcr.io/gurucold/supabase-warehouse-template';

function makeBin(dir, name, content) {
  const path = join(dir, name);
  writeFileSync(path, `#!/usr/bin/env bash\n${content}\n`, { mode: 0o700 });
  chmodSync(path, 0o700);
  return path;
}

function makeScratch(prefix) {
  const scratch = mkdtempSync(join(tmpdir(), prefix));
  const state = makeState(scratch);
  const bin = join(scratch, 'bin');
  mkdirSync(bin, { mode: 0o700 });
  const log = join(scratch, 'docker.log');
  writeFileSync(log, '');
  const envFile = join(state, 'config/compose.env');
  if (!existsSync(envFile)) {
    writeFileSync(envFile, `WAREHOUSE_PROJECT_NAME=${PROJECT}\n`, { mode: 0o600 });
  }
  return {
    scratch,
    state,
    bin,
    log,
    env: (extra = {}) => ({
      ...process.env,
      PATH: `${bin}:${process.env.PATH}`,
      WAREHOUSE_STATE_DIR: state,
      WAREHOUSE_IMAGE_SAVE_RESERVE: '0',
      DOCKER_LOG: log,
      ...extra,
    }),
    cleanup: () => rmSync(scratch, { recursive: true, force: true }),
  };
}

function writeBuildImagesDocker(bin) {
  makeBin(bin, 'docker', `
printf '%s\\n' "$*" >> "$DOCKER_LOG"
case "$1" in
  compose)
    shift
    # skip compose global flags
    while [[ "$1" == -* ]]; do
      if [[ "$1" == -f || "$1" == -p || "$1" == --env-file || "$1" == --project-name || "$1" == --profile ]]; then shift 2; else shift; fi
    done
    case "$1" in
      config)
        echo '{"name":"${PROJECT}","services":{"functions":{"build":{"context":"/tmp/fn"}}}}'
        exit 0 ;;
      ps) exit 0 ;;
    esac ;;
  image)
    if [[ "$2" == inspect ]]; then
      if [[ "$3" == --format && "$4" == '{{.Size}}' ]]; then echo 1000; exit 0; fi
      echo "sha256:0000000000000000000000000000000000000000000000000000000000000001"
      exit 0
    fi ;;
  save)
    if [[ "\${FAKE_FAIL_SAVE:-}" == yes ]]; then echo "disk full" >&2; exit 1; fi
    out=''
    prev=''
    for arg in "$@"; do
      if [[ "$prev" == --output ]]; then out="$arg"; fi
      prev="$arg"
    done
    echo "saved:$*" > "$out"
    exit 0 ;;
  ps) exit 0 ;;
esac
exit 0
`);
}

test('WH-757: build-images.sh --save-pending deduplicates to newest entry, fails safely, and clears only on full success', () => {
  const fx = makeScratch('wh757-build-images-');
  try {
    writeBuildImagesDocker(fx.bin);
    const pendingPath = join(fx.state, 'config/image-save-pending');
    const recordPath = join(fx.state, 'config/image-recipes.sha256');
    writeFileSync(recordPath, 'newfp functions\n', { mode: 0o600 });
    writeFileSync(pendingPath, [
      `functions=oldfp=${PROJECT}-functions:old`,
      `functions=newfp=${PROJECT}-functions:new`,
    ].join('\n') + '\n', { mode: 0o600 });

    // 1. Failure during docker save: exit 1, pending file kept intact
    const failedSave = spawnSync('bash', [join(repo, 'scripts/build-images.sh'), '--save-pending'], {
      env: fx.env({ FAKE_FAIL_SAVE: 'yes' }),
      encoding: 'utf8',
    });
    assert.equal(failedSave.status, 1, `expected exit 1 on save failure, got ${failedSave.status}: ${failedSave.stderr}`);
    assert.ok(existsSync(pendingPath), 'config/image-save-pending must remain after failed save');
    assert.match(failedSave.stderr, /not all copies of the images in use are written/);

    // 2. Failure during sign_images (bad backup key mode): exit 1, pending file kept intact
    const keyPath = join(fx.state, 'config/backup.key');
    writeFileSync(keyPath, 'not-a-valid-key\n', { mode: 0o644 });
    const failedSign = spawnSync('bash', [join(repo, 'scripts/build-images.sh'), '--save-pending'], {
      env: fx.env(),
      encoding: 'utf8',
    });
    assert.equal(failedSign.status, 1, `expected exit 1 on sign failure, got ${failedSign.status}: ${failedSign.stderr}`);
    assert.ok(existsSync(pendingPath), 'config/image-save-pending must remain after failed signing');
    assert.match(failedSign.stderr, /could not sign the saved images/);

    // 3. Success: newest entry saved, signed, pending file removed, exit 0
    rmSync(keyPath);
    const logLinesBefore = readFileSync(fx.log, 'utf8');
    const ok = spawnSync('bash', [join(repo, 'scripts/build-images.sh'), '--save-pending'], {
      env: fx.env(),
      encoding: 'utf8',
    });
    assert.equal(ok.status, 0, `expected exit 0 on success, got ${ok.status}: ${ok.stderr}`);
    assert.equal(existsSync(pendingPath), false, 'config/image-save-pending must be removed after save+sign succeed');
    const saved = readFileSync(join(fx.state, 'images/functions.tar'), 'utf8');
    assert.match(saved, /:new/, 'expected newest duplicate entry to be saved');
    assert.doesNotMatch(saved, /:old/, 'must not save superseded duplicate entry');
    const logAfter = readFileSync(fx.log, 'utf8').slice(logLinesBefore.length);
    const saveCalls = logAfter.split('\n').filter(l => l.startsWith('save '));
    assert.equal(saveCalls.length, 1, `expected exactly one docker save call for deduplicated service, got ${saveCalls.length}`);
    assert.ok(existsSync(join(fx.state, 'images/SHA256SUMS')));
    assert.ok(existsSync(join(fx.state, 'images/SHA256SUMS.hmac')));
  } finally {
    fx.cleanup();
  }
});

test('WH-757: maintenance.sh on exits 3 and does not write marker when docker does not answer', () => {
  const fx = makeScratch('wh757-maint-');
  try {
    makeBin(fx.bin, 'docker', `
echo "Cannot connect to the Docker daemon" >&2
exit 1
`);
    const markerPath = join(fx.state, 'config/maintenance');
    const res = spawnSync('bash', [join(repo, 'scripts/maintenance.sh'), 'on'], {
      env: fx.env(),
      encoding: 'utf8',
    });
    assert.equal(res.status, 3, `expected exit 3 when docker cannot answer, got ${res.status}: ${res.stderr}`);
    assert.equal(existsSync(markerPath), false, 'must not create maintenance marker when docker did not answer');
    assert.match(res.stderr, /Docker did not answer/);
    assert.match(res.stderr, /did NOT close the API/);
  } finally {
    fx.cleanup();
  }
});

test('WH-757: pre-images.sh prune removes only superseded warehouse images by exact name/digest', () => {
  const fx = makeScratch('wh757-pre-images-');
  try {
    // Prepare a tiny git repo with two commits so pre-images.sh can tell HEAD vs kept label
    const fakeRoot = join(fx.scratch, 'root');
    mkdirSync(join(fakeRoot, 'scripts'), { recursive: true });
    const scriptsToCopy = ['pre-images.sh', 'operator-lock.sh'];
    for (const s of scriptsToCopy) {
      writeFileSync(join(fakeRoot, 'scripts', s), readFileSync(join(repo, 'scripts', s)), { mode: 0o700 });
    }
    const git = (...args) => spawnSync('git', ['-C', fakeRoot, ...args], {
      env: { ...process.env, GIT_AUTHOR_NAME: 'Test', GIT_AUTHOR_EMAIL: 't@example.invalid', GIT_COMMITTER_NAME: 'Test', GIT_COMMITTER_EMAIL: 't@example.invalid' },
      encoding: 'utf8',
    });
    git('init', '-q');
    writeFileSync(join(fakeRoot, 'v.txt'), 'kept\n');
    git('add', '.');
    git('commit', '-q', '-m', 'kept', '--date=2026-11-01T00:00:00Z');
    const keptSha = git('rev-parse', 'HEAD').stdout.trim();
    git('-c', 'tag.gpgsign=false', 'tag', 'v1.0.0');
    writeFileSync(join(fakeRoot, 'v.txt'), 'head\n');
    git('add', '.');
    git('commit', '-q', '-m', 'head', '--date=2026-12-01T00:00:00Z');
    const headSha = git('rev-parse', 'HEAD').stdout.trim();

    const oldSha = '1'.repeat(40);
    const oldDigest = 'sha256:' + 'a'.repeat(64);
    const runningDigest = 'sha256:' + 'b'.repeat(64);
    const foreignDigest = 'sha256:' + 'c'.repeat(64);
    const keptDigest = 'sha256:' + 'd'.repeat(64);
    const headDigest = 'sha256:' + 'e'.repeat(64);

    // Saved recipe records
    writeFileSync(join(fx.state, 'config/image-recipes.pre-v0.9.0.sha256'), 'old\n');
    writeFileSync(join(fx.state, 'config/image-recipes.pre-v1.0.0.sha256'), 'kept\n');

    makeBin(fx.bin, 'docker', `
printf '%s\\n' "$*" >> "$DOCKER_LOG"
case "$1 $2" in
  "ps -aq") echo "container-running" ;;
  "inspect --format") echo "sha256:running-id" ;;
  "image ls")
    if [[ "$*" == *"--digests"* ]]; then
      echo "sha256:old-id ${REGISTRY}/functions ${oldDigest}"
      echo "sha256:running-id ${REGISTRY}/functions ${runningDigest}"
      echo "sha256:kept-id ${REGISTRY}/functions ${keptDigest}"
      echo "sha256:head-id ${REGISTRY}/functions ${headDigest}"
      echo "sha256:foreign-id docker.io/library/postgres ${foreignDigest}"
    else
      echo "${PROJECT}-functions pre-v0.9.0"
      echo "${PROJECT}-functions pre-v1.0.0"
      echo "other-app-functions pre-v0.9.0"
    fi ;;
  "image inspect")
    ref="\${!#}"
    case "$ref" in
      *"${oldDigest}") echo "0 2026-10-01T00:00:00Z ${oldSha}" ;;
      *"${keptDigest}") echo "0 2026-10-15T00:00:00Z ${keptSha}" ;;
      *"${headDigest}") echo "0 2026-11-15T00:00:00Z ${headSha}" ;;
      *) echo "0 2026-10-01T00:00:00Z ${oldSha}" ;;
    esac ;;
  "image rm") exit 0 ;;
  "image prune") echo "ERROR: docker image prune must never be called" >&2; exit 99 ;;
esac
exit 0
`);

    const res = spawnSync('bash', [join(fakeRoot, 'scripts/pre-images.sh'), 'prune', 'v1.0.0'], {
      env: fx.env(),
      encoding: 'utf8',
    });
    assert.equal(res.status, 0, `expected exit 0, got ${res.status}: ${res.stderr}`);
    const logLines = readFileSync(fx.log, 'utf8').trim().split('\n');
    const rmLines = logLines.filter(l => l.startsWith('image rm '));
    assert.equal(logLines.some(l => l.includes('image prune')), false, 'must never call docker image prune');
    assert.deepEqual(rmLines, [
      `image rm ${PROJECT}-functions:pre-v0.9.0`,
      `image rm ${REGISTRY}/functions@${oldDigest}`,
    ]);
    assert.equal(existsSync(join(fx.state, 'config/image-recipes.pre-v0.9.0.sha256')), false);
    assert.equal(existsSync(join(fx.state, 'config/image-recipes.pre-v1.0.0.sha256')), true);
  } finally {
    fx.cleanup();
  }
});
