// WH-578, static cases S1 to S3 of the contract "Statement and Customer dues take unmatched payments off what is due"
// (migration topic "dues subtract unmatched payments"). Written BEFORE the build: S1 fails until a migration creates
// warehouse_security.due_after_unmatched, and S2's two cases with an amount fail until functions/_shared/statement-pdf.ts prints Design's lines.
// The migration is found by what it creates, never by its number. The figures themselves are tests/dues_subtract_unmatched_578.sql.
// Fictional names only.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { repo } from './backup-test-helpers.mjs';

// ---------- S1: the migration of the topic ----------
const dir = join(repo, 'migrations');
const CREATES_RULE = /CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+warehouse_security\.due_after_unmatched\s*\(/i;
const topicMigrations = () => readdirSync(dir).filter(f => /^\d+_.*\.sql$/.test(f)).map(f => ({ file: f, text: readFileSync(join(dir, f), 'utf8') }))
  .filter(m => CREATES_RULE.test(m.text));
// The one migration of the topic; every S1 test fails here, by name, while it is not written.
const topicMigration = () => {
  const found = topicMigrations();
  assert.equal(found.length, 1,
    `exactly one migration creates warehouse_security.due_after_unmatched (topic "dues subtract unmatched payments"); found: ${JSON.stringify(found.map(m => m.file))}`);
  return found[0].text;
};

test('S1: the migration creates due_after_unmatched(p_unpaid, p_unmatched) as an immutable SQL function that no app role may call', () => {
  const text = topicMigration();
  const statement = text.slice(text.search(CREATES_RULE)).split(/\$\$\s*;/)[0];
  assert.match(statement, /due_after_unmatched\s*\(\s*p_unpaid\s+numeric\s*,\s*p_unmatched\s+numeric\s*\)\s*RETURNS\s+TABLE\s*\(\s*due\s+numeric\s*,\s*taken_off\s+numeric\s*,\s*advance\s+numeric\s*\)/i);
  assert.match(statement, /LANGUAGE\s+sql\b/i);
  assert.match(statement, /\bIMMUTABLE\b/i);
  assert.match(statement, /SET\s+search_path\s+TO\s+'pg_catalog'\s/i);
  assert.match(text, /REVOKE\s+ALL\s+ON\s+FUNCTION\s+warehouse_security\.due_after_unmatched\s*\(\s*numeric\s*,\s*numeric\s*\)\s+FROM\s+PUBLIC\b/i);
  assert.doesNotMatch(text, /GRANT\s[^;]*due_after_unmatched/i, 'the rule is not an RPC: nothing is granted on it');
});

test('S1: the migration does not redefine get_customer_dues, get_customer_dues_for or get_customer_statement', () => {
  const text = topicMigration();
  assert.doesNotMatch(text, /CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(?:public\.)?get_customer_(?:dues|dues_for|statement)\s*\(/i);
});

test('S1: the migration replaces the two figure functions with their signatures and patches the statement with the three new keys', () => {
  const text = topicMigration();
  assert.match(text, /CREATE\s+OR\s+REPLACE\s+FUNCTION\s+warehouse_security\.customer_dues_figures\s*\(\s*p_customer_id\s+uuid\s*,\s*p_today\s+date\s*,\s*p_rows\s+boolean\s*\)\s*RETURNS\s+jsonb/i);
  assert.match(text, /CREATE\s+OR\s+REPLACE\s+FUNCTION\s+warehouse_security\.customer_dues_rows\s*\(\s*p_customer_id\s+uuid\s*,\s*p_today\s+date\s*,\s*p_payments\s+boolean\s*,\s*p_fin_year\s+integer\s*\)\s*RETURNS\s+TABLE\s*\(\s*customer_id\s+uuid\s*,\s*listed\s+boolean\s*,\s*lots\s+bigint\s*,\s*figures\s+jsonb\s*\)/i);
  assert.match(text, /patch_function\s*\(\s*'public\.get_customer_statement\(uuid\)'::regprocedure/i, 'get_customer_statement is patched by marker, not redefined');
  for (const key of ['invoices_unpaid_amount', 'unlinked_taken_off_amount', 'advance_paid_amount']) assert.ok(text.includes(`'${key}'`), `the migration answers the key ${key}`);
});

test('S1: the migration leaves the accountant pack and the Tally file alone', () => {
  assert.doesNotMatch(topicMigration(), /accountant|tally/i);
});

// ---------- S2: the Statement PDF's lines ----------
// statement-pdf.ts reads Deno.env while it loads (through the PDF renderer client); the global is put back at once.
async function loadStatementHtml() {
  const oldDeno = globalThis.Deno;
  globalThis.Deno = { env: { get: () => undefined } };
  try { return (await import('../functions/_shared/statement-pdf.ts')).statementHtml; } finally { globalThis.Deno = oldDeno; }
}
// An answer of get_customer_statement after the migration: unpaid 5000.00 on invoices, with the amounts of the case on top.
const statement = extra => ({
  as_of: '2026-12-09T08:35:00Z', customer: { id: '00000000-0000-4000-8000-00000000057a', name: 'Dues Demo Traders', active: true },
  record_payments: true, figures: { invoices_amount: 0, not_invoiced_left: 0, not_invoiced_in_store: 0 }, lots_without_rate: 0,
  left: [], in_store: [], invoices: [], ...extra });
const TAKEN_OFF = amount => `<p class="meta">Already taken off: ${amount} paid, not matched to an invoice.</p>`;
const ADVANCE = amount => `<p class="meta">Paid in advance: ${amount}</p>`;
const OLD_LINE = 'Paid, not matched to an invoice:';

test('S2: unpaid 5000 with 6000 unmatched prints "Already taken off" 5,000.00, then "Paid in advance" 1,000.00, and not the old line', async () => {
  const statementHtml = await loadStatementHtml();
  const html = statementHtml(statement({ invoices_unpaid_amount: 5000, unlinked_paid_amount: 6000, unlinked_taken_off_amount: 5000, advance_paid_amount: 1000 }), 'Dues Demo Cold Storage');
  assert.ok(html.includes('<dt>Due on invoices</dt><dd>Rs 0.00</dd>'), 'the due figure is the lowered one the server sent');
  const takenOff = html.indexOf(TAKEN_OFF('Rs 5,000.00'));
  const advance = html.indexOf(ADVANCE('Rs 1,000.00'));
  assert.notEqual(takenOff, -1, 'the line "Already taken off: Rs 5,000.00 paid, not matched to an invoice." is printed');
  assert.notEqual(advance, -1, 'the line "Paid in advance: Rs 1,000.00" is printed');
  assert.ok(html.indexOf('</dl>') < takenOff && takenOff < advance && advance < html.indexOf('<p class="note">'), 'under the figures: taken off first, then the advance');
  assert.ok(!html.includes(OLD_LINE), 'the old line with all unmatched money (6,000.00) is gone');
  assert.ok(!html.includes('6,000.00'), 'all unmatched money is printed nowhere');
});

test('S2: unpaid 5000 with 1000 unmatched prints "Already taken off" 1,000.00 and no advance line', async () => {
  const statementHtml = await loadStatementHtml();
  const html = statementHtml(statement({ figures: { invoices_amount: 4000, not_invoiced_left: 0, not_invoiced_in_store: 0 },
    invoices_unpaid_amount: 5000, unlinked_paid_amount: 1000, unlinked_taken_off_amount: 1000, advance_paid_amount: 0 }), 'Dues Demo Cold Storage');
  assert.ok(html.includes('<dt>Due on invoices</dt><dd>Rs 4,000.00</dd>'));
  assert.ok(html.includes(TAKEN_OFF('Rs 1,000.00')), 'the line "Already taken off: Rs 1,000.00 paid, not matched to an invoice." is printed');
  assert.ok(!html.includes('Paid in advance'), 'nothing is left over: no advance line');
  assert.ok(!html.includes(OLD_LINE));
});

test('S2: with nothing taken off and no advance, and with Record payments off (the amounts null), neither line is printed', async () => {
  const statementHtml = await loadStatementHtml();
  const none = statementHtml(statement({ figures: { invoices_amount: 3000, not_invoiced_left: 0, not_invoiced_in_store: 0 },
    invoices_unpaid_amount: 3000, unlinked_paid_amount: 0, unlinked_taken_off_amount: 0, advance_paid_amount: 0 }), 'Dues Demo Cold Storage');
  const off = statementHtml(statement({ record_payments: false, figures: { invoices_amount: 5000, not_invoiced_left: 0, not_invoiced_in_store: 0 },
    invoices_unpaid_amount: null, unlinked_paid_amount: null, unlinked_taken_off_amount: null, advance_paid_amount: null }), 'Dues Demo Cold Storage');
  for (const html of [none, off]) {
    assert.ok(!html.includes('Already taken off'));
    assert.ok(!html.includes('Paid in advance'));
    assert.ok(!html.includes(OLD_LINE));
  }
  assert.ok(none.includes('<dt>Due on invoices</dt><dd>Rs 3,000.00</dd>'));
  assert.ok(off.includes('<dt>Invoiced</dt><dd>Rs 5,000.00</dd>'));
});

// ---------- S3: no accountant-pack or Tally file in the card's commits ----------
// The card's commits are those whose message starts a line with "WH-578:". In a shallow clone only the commits present are read.
const PACK_FILE = /accountant|tally/i;
const git = (...args) => {
  const run = spawnSync('git', ['-C', repo, ...args], { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 });
  assert.equal(run.status, 0, `git ${args.join(' ')} failed: ${run.stderr}`);
  return run.stdout.split('\n').map(line => line.trim()).filter(Boolean);
};

test('S3: the pattern names the accountant pack and Tally files of this repository', () => {
  const named = git('ls-files').filter(path => PACK_FILE.test(path));
  for (const path of ['functions/_shared/accountant-pack.ts', 'functions/_shared/accountant-pack-files.ts', 'functions/_shared/tally-xml.ts',
    'functions/generate-accountant-pack/index.ts', 'migrations/00000000000204_accountant_pack_read.sql',
    'migrations/00000000000259_accountant_pack_wider_period_cancellation.sql']) assert.ok(named.includes(path), `${path} is one of the files the card must not touch`);
});

test('S3: no commit of WH-578 changes an accountant-pack or Tally file', () => {
  const changed = [...new Set(git('log', '--extended-regexp', '--grep=^WH-578:', '--name-only', '--format='))];
  assert.deepEqual(changed.filter(path => PACK_FILE.test(path)), []);
});
