// Behavioral tests for WH-759 (restore-users read-only safety, rotate-auth pairing codes, shown-text hidden signs),
// WH-761 (backup single stop & zstd, verify-restore tmpfs headroom, usb rotation reads, streaming data-fingerprint),
// and WH-768 (Cache-Control: no-store on public and LAN gateways).
import test from 'node:test';
import assert from 'node:assert/strict';
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { repo, backupKey, hmacHex } from './backup-test-helpers.mjs';
import { fixture as usbFixture, UUID as USB_UUID } from './usb-test-helpers.mjs';

function makeScratch(prefix) {
  return mkdtempSync(join(tmpdir(), prefix));
}

// ---------------------------------------------------------------------------
// WH-759: scripts/restore-users.sh, scripts/rotate-auth.sql, scripts/shown-text.sh
// ---------------------------------------------------------------------------

function makeRestoreUsersHarness({ clusterState, dbSizeKb, freeKb, usersOutput }) {
  const scratch = makeScratch('wh759-restore-users-');
  const root = join(scratch, 'root');
  const scriptsDir = join(root, 'scripts');
  mkdirSync(scriptsDir, { recursive: true });
  for (const name of ['restore-users.sh', 'restore-users.sql', 'shown-text.sh']) {
    writeFileSync(join(scriptsDir, name), readFileSync(join(repo, 'scripts', name)));
  }
  writeFileSync(join(scriptsDir, 'db-image.sh'), '#!/usr/bin/env bash\necho postgres:18@sha256:fake\n', { mode: 0o755 });

  const oldDb = join(scratch, 'old-db');
  mkdirSync(oldDb, { recursive: true });
  const bin = join(scratch, 'bin');
  mkdirSync(bin, { recursive: true });
  const log = join(scratch, 'docker.log');
  writeFileSync(log, '');

  const dockerShim = `#!/usr/bin/env bash
echo "$*" >> "${log}"
cmd="$1"; shift
case "$cmd" in
  run)
    if [[ "$*" == *"pg_controldata /replaced"* ]]; then
      echo "Database cluster state:               ${clusterState}"
      echo "${dbSizeKb}\t/replaced"
      exit 0
    fi
    if [[ "$*" == *"cp -a /replaced /copy/data"* ]]; then
      copy_mount=""
      prev=""
      for arg in "$@"; do
        if [[ "$prev" == "-v" && "$arg" == *":/copy" ]]; then copy_mount="\${arg%:/copy}"; fi
        prev="$arg"
      done
      if [[ -n "$copy_mount" ]]; then mkdir -p "$copy_mount/data"; echo copied > "$copy_mount/data/marker"; fi
      exit 0
    fi
    if [[ "$*" == *"/bin/rm"*"-rf /copy/data"* ]]; then
      copy_mount=""
      prev=""
      for arg in "$@"; do
        if [[ "$prev" == "-v" && "$arg" == *":/copy" ]]; then copy_mount="\${arg%:/copy}"; fi
        prev="$arg"
      done
      if [[ -n "$copy_mount" ]]; then rm -rf "$copy_mount/data"; fi
      exit 0
    fi
    if [[ "$*" == *" -d "* ]]; then
      echo "fake-container-id"
      exit 0
    fi
    exit 0
    ;;
  exec)
    if [[ "$*" == *"pg_isready"* ]]; then exit 0; fi
    if [[ "$*" == *"psql"* ]]; then
      cat >/dev/null
      printf '%s' "$FAKE_USERS_OUT"
      exit 0
    fi
    exit 0
    ;;
  stop|rm)
    exit 0
    ;;
  inspect)
    echo "true"
    exit 0
    ;;
esac
exit 0
`;
  const dfShim = `#!/usr/bin/env bash
echo "Avail"
echo "${freeKb}"
`;
  writeFileSync(join(bin, 'docker'), dockerShim, { mode: 0o755 });
  writeFileSync(join(bin, 'df'), dfShim, { mode: 0o755 });

  const env = {
    ...process.env,
    PATH: `${bin}:${process.env.PATH}`,
    ROOT: root,
    FAKE_USERS_OUT: usersOutput ?? 'u1\tRamesh\t9876543210\tactive\tstaff\t\tnone\n',
  };

  const runReadReplaced = () => {
    const out = join(scratch, 'before.txt');
    const res = spawnSync(
      'bash',
      [
        '-c',
        `set -u; . "$ROOT/scripts/shown-text.sh"; . "$ROOT/scripts/restore-users.sh"; rc=0; restore_users_read_replaced "$1" "$2" || rc=$?; echo "RC=$rc"; echo "WHY=$RESTORE_USERS_WHY"; echo "COPY_LEFT=$(find "$3" -maxdepth 1 -name '.replaced-db-copy.*' | wc -l)"`,
        '--',
        oldDb,
        out,
        scratch,
      ],
      { encoding: 'utf8', env },
    );
    return { res, out, log: readFileSync(log, 'utf8') };
  };

  return { scratch, root, oldDb, env, runReadReplaced, cleanup: () => rmSync(scratch, { recursive: true, force: true }) };
}

test('WH-759: restore_users_read_replaced refuses unclean cluster without copying or starting Postgres', () => {
  const h = makeRestoreUsersHarness({
    clusterState: 'in production',
    dbSizeKb: 102400,
    freeKb: 10485760,
  });
  try {
    const { res, log } = h.runReadReplaced();
    assert.equal(res.status, 0, res.stderr);
    assert.match(res.stdout, /^RC=1$/m);
    assert.match(res.stdout, /^WHY=the replaced database had not been shut down in order, so it was not read$/m);
    assert.match(res.stdout, /^COPY_LEFT=0$/m);
    assert.match(log, new RegExp(`-v ${h.oldDb}:/replaced:ro`));
    assert.doesNotMatch(log, /cp -a \/replaced/);
    assert.doesNotMatch(log, /postgres -c listen_addresses=/);
    assert.doesNotMatch(log, new RegExp(`-v ${h.oldDb}:/var/lib/postgresql/data`));

    // Also verify restore_users_compare prints the manual fallback message.
    const cmp = spawnSync(
      'bash',
      [
        '-c',
        `set -u; db_psql() { echo 'u1\tRamesh\t9876543210\tactive\tstaff\t\tnone'; }; . "$ROOT/scripts/shown-text.sh"; . "$ROOT/scripts/restore-users.sh"; restore_users_compare "$1" "$2"`,
        '--',
        h.oldDb,
        h.scratch,
      ],
      { encoding: 'utf8', env: h.env },
    );
    assert.equal(cmp.status, 0, cmp.stderr);
    assert.match(cmp.stdout, /could not be made: the replaced database had not been shut down in order/);
    assert.match(cmp.stdout, /go through the whole list of users/);
  } finally {
    h.cleanup();
  }
});

test('WH-759: restore_users_read_replaced enforces size + 1 GiB free-space guard before copying', () => {
  const dbSizeKb = 200000;
  // Exactly 1 KiB short of size + 1048576 KiB (1 GiB).
  const tight = makeRestoreUsersHarness({
    clusterState: 'shut down',
    dbSizeKb,
    freeKb: dbSizeKb + 1048576 - 1,
  });
  try {
    const { res, log } = tight.runReadReplaced();
    assert.equal(res.status, 0, res.stderr);
    assert.match(res.stdout, /^RC=1$/m);
    assert.match(res.stdout, /needs a copy of it, \d+ MiB and 1 GiB to spare, and only \d+ MiB are free/);
    assert.match(res.stdout, /^COPY_LEFT=0$/m);
    assert.doesNotMatch(log, /cp -a \/replaced/);
    assert.doesNotMatch(log, /postgres -c listen_addresses=/);
  } finally {
    tight.cleanup();
  }
});

test('WH-759: restore_users_read_replaced mounts old db strictly :ro, starts Postgres only on temp copy, and cleans up', () => {
  const dbSizeKb = 200000;
  // Exact boundary: size + 1048576 KiB (1 GiB) succeeds.
  const ok = makeRestoreUsersHarness({
    clusterState: 'shut down',
    dbSizeKb,
    freeKb: dbSizeKb + 1048576,
    usersOutput: 'u1\tRamesh\t9876543210\tactive\tstaff\t\tnone\n',
  });
  try {
    const { res, out, log } = ok.runReadReplaced();
    assert.equal(res.status, 0, res.stderr);
    assert.match(res.stdout, /^RC=0$/m);
    assert.match(res.stdout, /^COPY_LEFT=0$/m);
    assert.equal(readFileSync(out, 'utf8'), 'u1\tRamesh\t9876543210\tactive\tstaff\t\tnone\n');

    const lines = log.trim().split('\n');
    const inspectLine = lines.find(l => l.includes('pg_controldata /replaced'));
    const copyLine = lines.find(l => l.includes('cp -a /replaced /copy/data'));
    const startLine = lines.find(l => l.includes('postgres -c listen_addresses='));
    const rmCopyLine = lines.find(l => l.includes('/bin/rm') && l.includes('/copy/data'));

    assert.ok(inspectLine, 'inspect run must happen');
    assert.ok(copyLine, 'copy run must happen');
    assert.ok(startLine, 'postgres start must happen on temp copy');
    assert.ok(rmCopyLine, 'cleanup must remove temp copy data');

    // Every mount of the replaced DB must be strictly :ro.
    const oldDbMounts = [...log.matchAll(new RegExp(`-v ${ok.oldDb}:([^\\s]+)`, 'g'))].map(m => m[1]);
    assert.deepEqual(oldDbMounts, ['/replaced:ro', '/replaced:ro']);

    // Postgres must mount a .replaced-db-copy.*/data path, never oldDb.
    assert.match(startLine, /\.replaced-db-copy\.[A-Za-z0-9]+\/data:\/var\/lib\/postgresql\/data/);
    assert.doesNotMatch(startLine, new RegExp(ok.oldDb));
  } finally {
    ok.cleanup();
  }
});

test('WH-759: rotate-auth.sql ends open pairing codes guarded by to_regclass inside BEGIN/COMMIT', () => {
  const sql = readFileSync(join(repo, 'scripts/rotate-auth.sql'), 'utf8');
  const beginIdx = sql.indexOf('BEGIN;');
  const commitIdx = sql.indexOf('COMMIT;');
  const guardIdx = sql.indexOf("to_regclass('warehouse_security.pairing_codes') IS NOT NULL");
  const updateIdx = sql.indexOf('UPDATE warehouse_security.pairing_codes SET revoked_at=now(), secret=NULL WHERE used_at IS NULL AND revoked_at IS NULL;');

  assert.ok(beginIdx >= 0, 'BEGIN; present');
  assert.ok(commitIdx > beginIdx, 'COMMIT; follows BEGIN;');
  assert.ok(guardIdx > beginIdx && guardIdx < commitIdx, 'to_regclass guard is inside transaction');
  assert.ok(updateIdx > guardIdx && updateIdx < commitIdx, 'pairing_codes update is inside guard and transaction');
});

test('WH-759: shown-text.sh strips ANSI/control/bidi signs while keeping Gujarati text and ZWNJ/ZWJ intact', () => {
  // Refuses direct execution.
  const direct = spawnSync('bash', [join(repo, 'scripts/shown-text.sh')], { encoding: 'utf8' });
  assert.equal(direct.status, 1);
  assert.match(direct.stderr, /sourced helper, not a command/);

  // Extract the exact HIDDEN_SIGNS regex by sourcing the script.
  const sourced = spawnSync(
    'bash',
    ['-c', `. "${join(repo, 'scripts/shown-text.sh')}" && printf '%s' "$HIDDEN_SIGNS"`],
    { encoding: 'utf8' },
  );
  assert.equal(sourced.status, 0, sourced.stderr);
  const hiddenPattern = sourced.stdout;
  assert.ok(hiddenPattern.length > 0, 'HIDDEN_SIGNS must not be empty');

  // Compile the PostgreSQL regex literal into a JS RegExp (same character class semantics).
  const jsSource = hiddenPattern.replace(/\\u([0-9A-Fa-f]{4})/g, (_, hex) => String.fromCharCode(parseInt(hex, 16)));
  const clean = text => text.replace(new RegExp(jsSource, 'g'), ' ').trim();

  // ANSI escape, C0/C1 controls, bidi override, zero-width space, BOM all removed.
  assert.equal(clean('\x1b[31mRed\x1b[0m'), '[31mRed [0m');
  assert.equal(clean('Name\x01\x1f\x7f\x9fEnd'), 'Name End');
  assert.equal(clean('abc\u202Edef\u200Eghi\u200Fjkl\u200Bmno\uFEFF'), 'abc def ghi jkl mno');

  // Valid Gujarati text and joiners U+200C (ZWNJ) and U+200D (ZWJ) stay intact.
  const gujarati = 'રમેશ\u200Cપટેલ અને પ્ર\u200Dકાશ';
  assert.equal(clean(gujarati), gujarati);
  assert.equal(clean(`\x1b[32m${gujarati}\u202E`), `[32m${gujarati}`);
  assert.equal(hiddenPattern.includes('200C'), false, 'ZWNJ U+200C must not be stripped');
  assert.equal(hiddenPattern.includes('200D'), false, 'ZWJ U+200D must not be stripped');
});

// ---------------------------------------------------------------------------
// WH-761: backup.sh, verify-restore.sh, backup-usb.sh, data-fingerprint.sh
// ---------------------------------------------------------------------------

test('WH-761: backup.sh stops services in one compose stop call and dumps with zstd:3', () => {
  const backupSh = readFileSync(join(repo, 'scripts/backup.sh'), 'utf8');
  // Single compose stop for all restart services (not a per-service stop loop).
  const stopLines = backupSh.split('\n').filter(l => /compose\s+stop\b/.test(l) && !l.trim().startsWith('#'));
  assert.deepEqual(stopLines, ['if ((${#restart[@]})); then compose stop "${restart[@]}"; fi']);
  // zstd:3 custom format dump.
  assert.match(backupSh, /--format=custom --compress=zstd:3/);

  // restore.sh and verify-restore.sh invoke pg_restore without forcing gzip/zstd format flags.
  for (const name of ['scripts/restore.sh', 'scripts/verify-restore.sh']) {
    const content = readFileSync(join(repo, name), 'utf8');
    assert.match(content, /\bpg_restore\b/, `${name} must use pg_restore`);
    assert.doesNotMatch(content, /--compress=/, `${name} must let pg_restore auto-detect legacy gzip or zstd`);
    assert.doesNotMatch(content, /\bgunzip\b|\bzstdcat\b/, `${name} must not hardcode external decompression`);
  }
});

test('WH-761: verify-restore.sh auto storage mode enforces 2048 MiB free-memory headroom boundary', () => {
  const vr = readFileSync(join(repo, 'scripts/verify-restore.sh'), 'utf8');
  // Extract the real auto-selection block from verify-restore.sh and run it at the exact boundary.
  const match = vr.match(/tmpfs_memory_mb=\$\(\(data_mb \+ 256\)\)[\s\S]*?elif \[\[ "\$storage" == tmpfs \]\][\s\S]*?\nfi/);
  assert.ok(match, 'expected auto storage selection block in scripts/verify-restore.sh');
  const snippet = match[0];

  const evalStorage = (dataMb, availableMb) => {
    const res = spawnSync(
      'bash',
      [
        '-c',
        `set -euo pipefail; data_mb=${dataMb}; storage=auto; available_mb=${availableMb}; ${snippet.replace(/^available_mb=.*$/m, '')}; echo "$storage"`,
      ],
      { encoding: 'utf8' },
    );
    assert.equal(res.status, 0, res.stderr);
    return res.stdout.trim();
  };

  // data_mb=768 => tmpfs_memory_mb=1024 => threshold = 1024 + 2048 = 3072 MiB.
  assert.equal(evalStorage(768, 3071), 'disk', '1 MiB below 2048 MiB headroom must choose disk');
  assert.equal(evalStorage(768, 3072), 'tmpfs', 'exact 2048 MiB headroom must choose tmpfs');
  assert.equal(evalStorage(768, 4096), 'tmpfs', 'above threshold must choose tmpfs');
});

test('WH-761: backup-usb.sh reads at most one older archive per run, detects corruption on its turn, and protects newest valid archive', () => {
  const f = usbFixture('wh761-usb-rotation-');
  try {
    f.enroll();
    const names = f.backups(3, {}, 1); // 01, 02, 03
    // Seed 3 encrypted archives on the fake USB drive.
    mkdirSync(f.dest, { recursive: true });
    writeFileSync(join(f.dest, '.instance-id'), '0f0f0f0f-0f0f-4f0f-8f0f-0f0f0f0f0f0f\n');

    const readsPath = join(f.state, 'config/usb-backup.reads');
    const makeArchive = (name, epoch) => {
      const src = join(f.state, 'backups', name);
      const out = join(f.dest, `${name}.tar.enc`);
      const res = spawnSync(
        'bash',
        [
          '-c',
          `. "${f.root}/scripts/backup-key.sh" && . "${f.root}/scripts/backup-archive.sh" && backup_key_load "${f.state}/config/backup.key" && h="$(backup_archive_write "${src}" "${out}" encrypt)" && printf '%s  %s\\n' "$h" "${name}.tar.enc" > "${out}.sha256" && backup_sign_archive "${out}" "$BACKUP_KEY"`,
        ],
        { encoding: 'utf8' },
      );
      assert.equal(res.status, 0, res.stderr);
      const hash = readFileSync(`${out}.sha256`, 'utf8').split(' ')[0];
      const size = statSync(out).size;
      return `${USB_UUID} ${name}.tar.enc ${hash} ${size} ${epoch} ok`;
    };

    // Baseline: 01 is oldest (100), 02 is middle (200), 03 is newest (300).
    const lines = [
      makeArchive(names[0], 100),
      makeArchive(names[1], 200),
      makeArchive(names[2], 300),
    ];
    writeFileSync(readsPath, `${lines.join('\n')}\n`);

    const env = { ...f.verifyEnv(), WAREHOUSE_USB_BACKUP_VERIFY_RESTORE: 'no' };

    // Run 1: oldest older archive (01) is read in full; 02 is NOT read in full.
    const r1 = f.run(['run', '--device', 'sdb1'], env);
    assert.equal(r1.status, 0, r1.stderr);
    assert.match(r1.stdout, new RegExp(`Read in full from the drive and found good: the older archive ${names[0]}\\.tar\\.enc`));
    assert.doesNotMatch(r1.stdout, new RegExp(`older archive ${names[1]}\\.tar\\.enc`));
    assert.ok(f.last().includes('result=ok'));

    const readsAfter1 = readFileSync(readsPath, 'utf8').trim().split('\n');
    const epochOf = (text, name) => {
      const row = text.split('\n').find(l => l.includes(` ${name}.tar.enc `));
      assert.ok(row, `missing reads entry for ${name}`);
      return Number(row.split(' ')[4]);
    };
    const r1Text = readsAfter1.join('\n');
    assert.ok(epochOf(r1Text, names[0]) > 1000, '01 epoch must be updated after full read');
    assert.equal(epochOf(r1Text, names[1]), 200, '02 epoch must stay untouched on run 1');

    // Run 2: corrupt 02 in place keeping exact byte size! It is now the oldest (epoch 200).
    const corruptPath = join(f.dest, `${names[1]}.tar.enc`);
    const origBytes = readFileSync(corruptPath);
    const flipped = Buffer.from(origBytes);
    flipped[Math.floor(flipped.length / 2)] ^= 0xff;
    assert.equal(flipped.length, origBytes.length);
    writeFileSync(corruptPath, flipped);

    const r2 = f.run(['run', '--device', 'sdb1'], env);
    assert.equal(r2.status, 0, r2.stderr);
    assert.match(r2.stderr, new RegExp(`WARNING: the older archive ${names[1]}\\.tar\\.enc was read in full from the drive and does not match its checksum: it is damaged`));
    const r2Text = readFileSync(readsPath, 'utf8');
    const row2 = r2Text.split('\n').find(l => l.includes(` ${names[1]}.tar.enc `));
    assert.ok(row2.endsWith(' bad'), `expected bad outcome for corrupted ${names[1]}, got: ${row2}`);
    // Newest valid archive (03) is never pruned.
    assert.ok(existsSync(join(f.dest, `${names[2]}.tar.enc`)), 'newest valid archive must be protected');
  } finally {
    f.cleanup();
  }
});

test('WH-761: data-fingerprint.sh streams rows via COPY (...) TO STDOUT without string_agg', () => {
  const script = readFileSync(join(repo, 'scripts/data-fingerprint.sh'), 'utf8');
  assert.doesNotMatch(script, /\bstring_agg\b/);
  assert.match(script, /COPY \(\$1\) TO STDOUT/);

  // Run it with a fake compose.sh to verify streaming row count + sha256 output.
  const scratch = makeScratch('wh761-fingerprint-');
  try {
    const root = join(scratch, 'root');
    mkdirSync(join(root, 'scripts'), { recursive: true });
    writeFileSync(join(root, 'scripts/data-fingerprint.sh'), script, { mode: 0o755 });
    const log = join(scratch, 'queries.log');
    writeFileSync(log, '');
    writeFileSync(
      join(root, 'scripts/compose.sh'),
      `#!/usr/bin/env bash
echo "$*" >> "${log}"
if [[ "$*" == *"COPY ("* ]]; then
  printf 'row-a\\nrow-b\\n'
  exit 0
fi
if [[ "$*" == *"find . -type f"* ]]; then
  printf 'abc123  ./file1\\n'
  exit 0
fi
exit 0
`,
      { mode: 0o755 },
    );
    const res = spawnSync('bash', [join(root, 'scripts/data-fingerprint.sh')], {
      encoding: 'utf8',
      env: { ...process.env, WAREHOUSE_STATE_DIR: scratch },
    });
    assert.equal(res.status, 0, res.stderr);
    const expectedHash = createHash('sha256').update('row-a\nrow-b\n').digest('hex');
    assert.match(res.stdout, new RegExp(`^table public\\.customers rows=2 sha256=${expectedHash}$`, 'm'));
    const logged = readFileSync(log, 'utf8');
    assert.match(logged, /COPY \(SELECT r::text FROM public\.customers r ORDER BY r::text COLLATE "C"\) TO STDOUT/);
  } finally {
    rmSync(scratch, { recursive: true, force: true });
  }
});

// ---------------------------------------------------------------------------
// WH-768: Cache-Control: no-store on public and LAN gateways
// ---------------------------------------------------------------------------

function extractBlock(text, header) {
  const start = text.indexOf(header);
  assert.ok(start >= 0, `missing block: ${header}`);
  const open = text.indexOf('{', start);
  let depth = 0;
  for (let i = open; i < text.length; i += 1) {
    if (text[i] === '{') depth += 1;
    else if (text[i] === '}') {
      depth -= 1;
      if (depth === 0) return text.slice(open, i + 1);
    }
  }
  assert.fail(`unclosed block: ${header}`);
}

test('WH-768: api-locations.conf forces Cache-Control no-store on /rest/v1/, /functions/v1/, and all @json_* blocks, but not /storage/v1/ or /app', () => {
  const conf = readFileSync(join(repo, 'docker/nginx/api-locations.conf'), 'utf8');

  for (const route of ['location /rest/v1/', 'location /functions/v1/']) {
    const block = extractBlock(conf, route);
    assert.match(block, /^\s*proxy_hide_header Cache-Control;/m, `${route} must hide upstream Cache-Control`);
    assert.match(block, /^\s*add_header Cache-Control no-store always;/m, `${route} must send Cache-Control no-store always`);
  }

  // Every @json_* error block must send Cache-Control no-store always.
  const jsonBlocks = [...conf.matchAll(/location (@json_\d+)/g)].map(m => m[1]);
  assert.ok(jsonBlocks.length >= 7, `expected >= 7 @json_* blocks, got ${jsonBlocks.length}`);
  for (const name of jsonBlocks) {
    const block = extractBlock(conf, `location ${name}`);
    assert.match(block, /^\s*add_header Cache-Control no-store always;/m, `${name} must send Cache-Control no-store always`);
  }

  // /storage/v1/ and /app routes must NOT force no-store.
  for (const route of ['location /storage/v1/', 'location = /app', 'location = /app/warehouse.apk']) {
    const block = extractBlock(conf, route);
    assert.doesNotMatch(block, /Cache-Control no-store/, `${route} must not force no-store`);
  }
});

test('WH-768: gateway-lan.conf.template applies no-store via $lan_cache_control and on every @lan_* error block', () => {
  const conf = readFileSync(join(repo, 'docker/nginx/lan/gateway-lan.conf.template'), 'utf8');

  const mapBlock = extractBlock(conf, 'map $request_uri $lan_cache_control');
  assert.match(mapBlock, /^\s*default\s+\$upstream_http_cache_control;/m);
  assert.match(mapBlock, /^\s*"~\^\/\(\?:rest\|functions\)\/v1\/"\s+no-store;/m);

  const proxyLoc = extractBlock(conf, 'location /');
  assert.match(proxyLoc, /^\s*proxy_hide_header Cache-Control;/m);
  assert.match(proxyLoc, /^\s*add_header Cache-Control \$lan_cache_control always;/m);

  const lanErrorBlocks = [...conf.matchAll(/location (@lan_\d+)/g)].map(m => m[1]);
  assert.ok(lanErrorBlocks.length >= 6, `expected >= 6 @lan_* blocks, got ${lanErrorBlocks.length}`);
  for (const name of lanErrorBlocks) {
    const block = extractBlock(conf, `location ${name}`);
    assert.match(block, /^\s*add_header Cache-Control no-store always;/m, `${name} must send Cache-Control no-store always`);
  }

  // Confirm signer.ts plain() refusals also carry cache-control: no-store.
  const signer = readFileSync(join(repo, 'docker/lan-signer/signer.ts'), 'utf8');
  assert.match(signer, /'cache-control': 'no-store'/);
});
