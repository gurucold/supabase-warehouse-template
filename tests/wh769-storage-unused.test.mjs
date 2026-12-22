// WH-769: scripts/storage-unused-count.sh and package.json storage:unused entry.
// Uses a fake docker shim on PATH (no real Docker) and a temporary state directory.
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, rmSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { repo, makeState } from './backup-test-helpers.mjs';

const SCRIPT = join(repo, 'scripts/storage-unused-count.sh');

function makeFixture() {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-wh769-'));
  const state = makeState(scratch);
  const bin = join(scratch, 'bin');
  mkdirSync(bin);
  const sqlLog = join(scratch, 'sql.log');
  const argsLog = join(scratch, 'args.log');
  writeFileSync(sqlLog, '');
  writeFileSync(argsLog, '');
  writeFileSync(
    join(bin, 'docker'),
    `#!/usr/bin/env bash
printf '%s\\n' "$*" >> "$FAKE_DOCKER_ARGS"
if [[ "$1" == "compose" ]]; then
  cat > "$FAKE_DOCKER_SQL"
  if [[ -n "\${FAKE_DOCKER_OUT_FILE:-}" ]]; then cat "$FAKE_DOCKER_OUT_FILE"; fi
  exit "\${FAKE_DOCKER_EXIT:-0}"
fi
exit 0
`,
    { mode: 0o755 },
  );
  const runScript = (args = [], { out = null, exit = 0 } = {}) => {
    let outFile = '';
    if (out !== null) {
      outFile = join(scratch, 'out.txt');
      writeFileSync(outFile, out);
    }
    const r = spawnSync('bash', [SCRIPT, ...args], {
      encoding: 'utf8',
      env: {
        ...process.env,
        PATH: `${bin}:${process.env.PATH}`,
        WAREHOUSE_STATE_DIR: state,
        FAKE_DOCKER_SQL: sqlLog,
        FAKE_DOCKER_ARGS: argsLog,
        FAKE_DOCKER_OUT_FILE: outFile,
        FAKE_DOCKER_EXIT: String(exit),
      },
    });
    return {
      ...r,
      sql: readFileSync(sqlLog, 'utf8'),
      dockerArgs: readFileSync(argsLog, 'utf8'),
    };
  };
  const cleanup = () => rmSync(scratch, { recursive: true, force: true });
  return { scratch, state, runScript, cleanup };
}

test('package.json exposes storage:unused pointing to scripts/storage-unused-count.sh', () => {
  const pkg = JSON.parse(readFileSync(join(repo, 'package.json'), 'utf8'));
  assert.equal(pkg.scripts['storage:unused'], 'bash scripts/storage-unused-count.sh');
  assert.equal(spawnSync('bash', ['-n', SCRIPT]).status, 0);
});

test('refuses extra CLI arguments with exit 2 and usage message', () => {
  const f = makeFixture();
  try {
    const r = f.runScript(['--delete']);
    assert.equal(r.status, 2);
    assert.match(r.stderr, /^Usage: npm run storage:unused/m);
    assert.equal(r.dockerArgs, '', 'docker must not be called when args are refused');
  } finally { f.cleanup(); }
});

test('exits 2 with "This is not a count of none." when DB fails or returns malformed/leaked output', () => {
  const f = makeFixture();
  try {
    // Non-zero psql exit
    let r = f.runScript([], { out: '', exit: 1 });
    assert.equal(r.status, 2);
    assert.match(r.stderr, /This is not a count of none\./);

    // Malformed outputs violating ^[0-9]+(\|[0-9]+){20}$
    const badOutputs = [
      '',
      '0|0|0',                                                     // too few fields
      Array(22).fill('0').join('|'),                               // too many fields
      'photos/secret-customer.jpg|' + Array(20).fill('0').join('|'), // leaked filename
      Array(20).fill('0').join('|') + '|abc',                      // non-numeric
      Array(20).fill('0').join('|') + '|-1',                       // negative integer
      Array(21).fill('0').join('|') + '\nextra line',              // trailing extra line
    ];
    for (const out of badOutputs) {
      r = f.runScript([], { out });
      assert.equal(r.status, 2, `should reject malformed output: ${JSON.stringify(out)}`);
      assert.match(r.stderr, /This is not a count of none\./);
      assert.equal(r.stdout.includes('secret-customer.jpg'), false, 'no leaked filename in stdout');
      assert.equal(r.stderr.includes('secret-customer.jpg'), false, 'no leaked filename in stderr');
    }
  } finally { f.cleanup(); }
});

test('formats valid 21-field pipe-separated output accurately and warns on no_size only when > 0', () => {
  const f = makeFixture();
  try {
    // 21 fields: all_n all_b n b grn_n grn_b disp_n disp_b del_n del_b there_n there_b other_n other_b old_n old_b no_size fresh_n fresh_b link_n link_b
    const MiB = 1048576;
    const fieldsZeroNoSize = [
      100, 100 * MiB,       // all
      10, 5 * MiB,          // unused total
      6, 3 * MiB,           // grn
      4, 2 * MiB,           // dispatch
      3, 1.5 * MiB,         // deleted paper
      5, 2.5 * MiB,         // paper there
      2, 1 * MiB,           // other
      4, 2 * MiB,           // > 30 days
      0,                    // no_size
      7, 3.5 * MiB,         // fresh (< 24h)
      8, 4 * MiB,           // linked only
    ].map(String).join('|');

    let r = f.runScript([], { out: `${fieldsZeroNoSize}\n` });
    assert.equal(r.status, 0, r.stderr);
    assert.match(r.stdout, /Photo files that nothing uses \(a count, read-only\), run at \d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z/);
    assert.match(r.stdout, /files\s+MiB/);
    assert.match(r.stdout, /All photo files of GRNs, dispatches and held items\s+100\s+100\.0/);
    assert.match(r.stdout, /Used by no GRN, no dispatch and no held item\s+10\s+5\.0/);
    assert.match(r.stdout, /stored as a GRN photo\s+6\s+3\.0/);
    assert.match(r.stdout, /stored as a dispatch photo\s+4\s+2\.0/);
    assert.match(r.stdout, /their GRN or dispatch was deleted\s+3\s+1\.5/);
    assert.match(r.stdout, /their GRN or dispatch is there, the photo was taken off it\s+5\s+2\.5/);
    assert.match(r.stdout, /the paper cannot be told\s+2\s+1\.0/);
    assert.match(r.stdout, /sent more than 30 days ago\s+4\s+2\.0/);
    assert.match(r.stdout, /sent in the last 24 hours, may still be on its way\s+7\s+3\.5/);
    assert.match(r.stdout, /named only by a stored link\s+8\s+4\.0/);
    assert.doesNotMatch(r.stdout, /have no size in the catalog/);
    assert.match(r.stdout, /Nothing was deleted or changed\./);

    // Non-zero no_size triggers the warning line
    const fieldsWithNoSize = [
      100, 100 * MiB, 10, 5 * MiB, 6, 3 * MiB, 4, 2 * MiB,
      3, 1.5 * MiB, 5, 2.5 * MiB, 2, 1 * MiB, 4, 2 * MiB,
      2,                    // no_size = 2
      7, 3.5 * MiB, 8, 4 * MiB,
    ].map(String).join('|');
    r = f.runScript([], { out: `${fieldsWithNoSize}\n` });
    assert.equal(r.status, 0, r.stderr);
    assert.match(r.stdout, /2 of the unused files have no size in the catalog; the real size is larger\./);
  } finally { f.cleanup(); }
});

test('SQL contract: read-only repeatable read transaction, VERBOSITY=sqlstate, covers all photo tables, no mutations', () => {
  const f = makeFixture();
  try {
    const out = Array(21).fill('0').join('|') + '\n';
    const r = f.runScript([], { out });
    assert.equal(r.status, 0, r.stderr);
    assert.match(r.dockerArgs, /-v VERBOSITY=sqlstate/);
    assert.match(r.sql, /^SET statement_timeout = '10min';\nBEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;/);
    assert.match(r.sql.trimEnd(), /ROLLBACK;$/);
    assert.match(r.sql, /public\.grn_images/);
    assert.match(r.sql, /public\.dispatch_images/);
    assert.match(r.sql, /public\.held_item_photos/);
    assert.match(r.sql, /interval '24 hours'/);
    assert.match(r.sql, /WHERE NOT linked AND NOT fresh/);
    assert.doesNotMatch(r.sql, /\b(DELETE|UPDATE|INSERT|TRUNCATE)\b/i);
  } finally { f.cleanup(); }
});
