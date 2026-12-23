import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, mkdtempSync, mkdirSync, copyFileSync, readFileSync, readdirSync, statSync, writeFileSync, rmSync, symlinkSync, chmodSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createHmac } from 'node:crypto';
import { createServer } from 'node:net';
import { spawnSync } from 'node:child_process';
import { configure, dbMemoryValues, parseConfigureArgs, centralKeysFault, centralKeysWarning } from '../scripts/configure.mjs';
import { validateOperatorEnv } from '../scripts/doctor.mjs';
import { gatewayPortText, readEnv } from '../scripts/doctor-common.mjs';

test('operator state is private, outside checkout, stable on rerun, and has a public-only manifest', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-config-test-'));
  const root = join(scratch, 'checkout');
  const stateDir = join(scratch, 'state');
  const providerEnv = join(scratch, 'provider.env');
  try {
    mkdirSync(root);
    copyFileSync(new URL('../.env.example', import.meta.url), join(root, '.env.example'));
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=real-provider-key\nMSG91_TEMPLATE_ID=flow-id\nMSG91_PE_ID=pe-id\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o600 });
    const options = { stateDir, apiUrl: 'https://api.example.com', appUrl: 'https://app.example.com', company: 'Acme Stores', providerEnv };
    assert.equal(configure(root, options).created, true);
    const envPath = join(stateDir, 'config/compose.env');
    const manifestPath = join(stateDir, 'public/instance.json');
    const before = readFileSync(envPath);
    const manifest = JSON.parse(readFileSync(manifestPath, 'utf8'));
    assert.equal(configure(root, options).created, false);
    assert.deepEqual(readFileSync(envPath), before);
    assert.equal(statSync(stateDir).mode & 0o777, 0o700);
    assert.equal(statSync(envPath).mode & 0o777, 0o600);
    assert.equal(manifest.companyName, 'Acme Stores');
    assert.equal(manifest.canonicalOrigin, options.apiUrl);
    assert.deepEqual(manifest.capabilities, { sensors: false, printing: false, payments: false });
    assert.equal(readFileSync(manifestPath, 'utf8').includes('real-provider-key'), false);
    const env = readEnv(envPath);
    assert.equal(validateOperatorEnv(env, stateDir).origin, options.apiUrl);
    // Only secrets a service reads are generated; the template carries no key nothing consumes.
    for (const unused of ['LOGFLARE_API_KEY', 'LOGFLARE_PUBLIC_ACCESS_TOKEN', 'DOCKER_SOCKET_LOCATION', 'ENABLE_PROM_METRICS', 'GOTRUE_EXTERNAL_GOOGLE_ENABLED', 'DASHBOARD_USERNAME', 'DASHBOARD_PASSWORD']) assert.equal(unused in env, false, unused);
    for (const secret of ['POSTGRES_PASSWORD', 'CUPS_ADMIN_PASSWORD']) assert.match(env[secret], /^[0-9a-f]{64}$/, secret);
    // The backup key is created with the state, private, and is not a compose variable.
    const keyPath = join(stateDir, 'config/backup.key');
    assert.match(readFileSync(keyPath, 'utf8'), /^[0-9a-f]{64}\n$/);
    assert.equal(statSync(keyPath).mode & 0o777, 0o600);
    assert.equal(readFileSync(envPath, 'utf8').includes(readFileSync(keyPath, 'utf8').trim()), false);
    const keyBefore = readFileSync(keyPath, 'utf8');
    assert.equal(configure(root, options).backupKeyCreated, false, 'a rerun keeps the key');
    assert.equal(readFileSync(keyPath, 'utf8'), keyBefore);
    // An installation from before signed backups gets its key on the next setup run.
    rmSync(keyPath);
    assert.equal(configure(root, options).backupKeyCreated, true);
    assert.match(readFileSync(keyPath, 'utf8'), /^[0-9a-f]{64}\n$/);
    assert.deepEqual(readFileSync(envPath), before, 'creating the key leaves compose.env untouched');
    chmodSync(keyPath, 0o644);
    assert.throws(() => configure(root, options), /backup\.key must be an owned regular file with mode 0600/);
    chmodSync(keyPath, 0o600);
    // An empty key file is what an interrupted first creation left behind: it never signed anything and is replaced.
    writeFileSync(keyPath, '', { mode: 0o600 });
    assert.equal(configure(root, options).backupKeyCreated, true, 'an empty key file is replaced');
    assert.match(readFileSync(keyPath, 'utf8'), /^[0-9a-f]{64}\n$/);
    assert.equal(statSync(keyPath).mode & 0o777, 0o600);
    assert.deepEqual(readdirSync(join(stateDir, 'config')).filter(name => name.startsWith('.backup.key')), [], 'no temporary key file is left');
    // Any other content is not a key and is never overwritten: backups may have been signed with what it should hold.
    writeFileSync(keyPath, 'not a key\n', { mode: 0o600 });
    assert.throws(() => configure(root, options), /backup\.key does not hold a backup key/);
    assert.equal(readFileSync(keyPath, 'utf8'), 'not a key\n');
    writeFileSync(keyPath, keyBefore, { mode: 0o600 });
    assert.equal(configure(root, options).backupKeyCreated, false);
    assert.throws(() => validateOperatorEnv({ ...env, ANON_KEY: env.SERVICE_ROLE_KEY }, stateDir), /Invalid ANON_KEY/);
    assert.throws(() => validateOperatorEnv({ ...env, JWT_SECRET: '0'.repeat(96) }, stateDir), /Invalid ANON_KEY/);
    assert.throws(() => validateOperatorEnv({ ...env, WAREHOUSE_PROJECT_NAME: 'warehouse-other' }, stateDir), /project differs/);
    assert.throws(() => validateOperatorEnv({ ...env, CORS_ALLOWED_ORIGIN: 'https://wrong.example.com' }, stateDir), /browser origins differ/);
    for (const [key, role] of [['ANON_KEY', 'anon'], ['SERVICE_ROLE_KEY', 'service_role']]) {
      const [header, payload, signature] = env[key].split('.');
      assert.equal(signature, createHmac('sha256', env.JWT_SECRET).update(`${header}.${payload}`).digest('base64url'));
      assert.equal(JSON.parse(Buffer.from(payload, 'base64url')).role, role);
    }
    assert.throws(() => configure(root, { ...options, company: 'Different' }), /differs/);
    assert.throws(() => configure(root, { ...options, apiUrl: 'https://other.example.com' }), /differs/);
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('rerun with a changed provider file replaces only the provider lines atomically', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-config-provider-'));
  const root = join(scratch, 'checkout');
  const stateDir = join(scratch, 'state');
  const providerEnv = join(scratch, 'provider.env');
  const rotatedEnv = join(scratch, 'provider-new.env');
  try {
    mkdirSync(root);
    copyFileSync(new URL('../.env.example', import.meta.url), join(root, '.env.example'));
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=first-provider-key\nMSG91_TEMPLATE_ID=flow-id\nMSG91_PE_ID=pe-id\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o600 });
    const options = { stateDir, apiUrl: 'https://api.example.com', appUrl: 'https://app.example.com', company: 'Acme Stores', providerEnv };
    assert.equal(configure(root, options).created, true);
    const envPath = join(stateDir, 'config/compose.env');
    const original = readFileSync(envPath, 'utf8');
    const originalEnv = readEnv(envPath);

    // Same provider values: no write at all, bytes identical.
    const same = configure(root, options);
    assert.equal(same.created, false);
    assert.equal(same.providerUpdated, false);
    assert.equal(readFileSync(envPath, 'utf8'), original);

    // Rerun without a provider file never touches the configuration either.
    const silent = configure(root, { stateDir, apiUrl: options.apiUrl, company: options.company });
    assert.equal(silent.providerUpdated, false);
    assert.equal(readFileSync(envPath, 'utf8'), original);

    // New provider values: only the five provider lines change, mode stays 0600,
    // no staging file is left behind, and signing keys are preserved.
    writeFileSync(rotatedEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=second-provider-key\nMSG91_TEMPLATE_ID=flow-two\nMSG91_PE_ID=pe-two\nMSG91_SENDER_ID=SECOND\n', { mode: 0o600 });
    const updated = configure(root, { ...options, providerEnv: rotatedEnv });
    assert.equal(updated.created, false);
    assert.equal(updated.providerUpdated, true);
    assert.equal(statSync(envPath).mode & 0o777, 0o600);
    // The server key of the encrypted warehouse network (WH-701, f6d6783) is made with the state, in its own directory, with no staging file left.
    assert.deepEqual(readdirSync(join(stateDir, 'config')).sort(), ['backup.key', 'compose.env', 'lan-encryption']);
    assert.deepEqual(readdirSync(join(stateDir, 'config/lan-encryption')), ['private.key']);
    const after = readFileSync(envPath, 'utf8');
    const afterEnv = readEnv(envPath);
    assert.equal(afterEnv.MSG91_AUTH_KEY, 'second-provider-key');
    assert.equal(afterEnv.MSG91_TEMPLATE_ID, 'flow-two');
    assert.equal(afterEnv.MSG91_PE_ID, 'pe-two');
    assert.equal(afterEnv.MSG91_SENDER_ID, 'SECOND');
    assert.equal(afterEnv.SMS_PROVIDER, 'msg91');
    for (const key of ['JWT_SECRET', 'ANON_KEY', 'SERVICE_ROLE_KEY', 'POSTGRES_PASSWORD', 'WAREHOUSE_PROJECT_NAME', 'SITE_URL']) assert.equal(afterEnv[key], originalEnv[key], key);
    const changedLines = original.split('\n').filter((line, index) => line !== after.split('\n')[index]);
    assert.deepEqual(changedLines.map(line => line.split('=')[0]).sort(), ['MSG91_AUTH_KEY', 'MSG91_PE_ID', 'MSG91_SENDER_ID', 'MSG91_TEMPLATE_ID']);
    assert.equal(after.includes('first-provider-key'), false);
    assert.equal(validateOperatorEnv(afterEnv, stateDir).origin, options.apiUrl);

    // Rerunning with the new file is again byte-stable.
    assert.equal(configure(root, { ...options, providerEnv: rotatedEnv }).providerUpdated, false);
    assert.equal(readFileSync(envPath, 'utf8'), after);

    // The CLI reports the provider replacement distinctly.
    const cli = spawnSync(process.execPath, [new URL('../scripts/configure.mjs', import.meta.url).pathname, '--state-dir', stateDir, '--provider-env', providerEnv], { encoding: 'utf8', env: { ...process.env, NODE_TEST_CONTEXT: '' } });
    assert.equal(cli.status, 0, cli.stderr);
    assert.match(cli.stdout, /Updated MSG91 provider settings in existing operator state\./);
    assert.equal(readEnv(envPath).MSG91_AUTH_KEY, 'first-provider-key');
    const stable = spawnSync(process.execPath, [new URL('../scripts/configure.mjs', import.meta.url).pathname, '--state-dir', stateDir, '--provider-env', providerEnv], { encoding: 'utf8', env: { ...process.env, NODE_TEST_CONTEXT: '' } });
    assert.match(stable.stdout, /Preserved existing operator state unchanged\./);
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('central sign-in settings: off by default, set on a fresh setup or a rerun, and nothing else changes', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-config-central-'));
  const root = join(scratch, 'checkout');
  const providerEnv = join(scratch, 'provider.env');
  const issuer = 'https://login.association.example.test';
  const jwks = 'https://login.association.example.test/.well-known/jwks.json';
  try {
    mkdirSync(root);
    copyFileSync(new URL('../.env.example', import.meta.url), join(root, '.env.example'));
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=provider-key\nMSG91_TEMPLATE_ID=flow-id\nMSG91_PE_ID=pe-id\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o600 });
    const base = { apiUrl: 'https://api.example.com', company: 'Acme Stores', providerEnv };

    // Fresh setup without the options: both lines exist and are empty.
    const stateDir = join(scratch, 'state');
    const envPath = join(stateDir, 'config/compose.env');
    assert.equal(configure(root, { ...base, stateDir }).created, true);
    const original = readFileSync(envPath, 'utf8');
    assert.match(original, /^CENTRAL_ISSUER=$/m);
    assert.match(original, /^CENTRAL_JWKS_URL=$/m);
    assert.match(original, /^CENTRAL_JWKS_FILE=$/m);
    assert.equal(readEnv(envPath).CENTRAL_ISSUER, '');

    // Rerun with both: exactly those two lines change, the file stays private.
    const set = configure(root, { stateDir, centralIssuer: issuer, centralJwksUrl: jwks });
    assert.equal(set.created, false);
    assert.equal(set.centralUpdated, true);
    assert.equal(set.providerUpdated, false);
    const after = readFileSync(envPath, 'utf8');
    const changed = original.split('\n').filter((line, index) => line !== after.split('\n')[index]);
    // Setting an issuer also stores the administrator-trust default (WH-148, migration 168): CENTRAL_ADMIN_TRUST=yes.
    assert.deepEqual(changed, ['CENTRAL_ISSUER=', 'CENTRAL_JWKS_URL=', 'CENTRAL_ADMIN_TRUST=']);
    assert.match(after, /^CENTRAL_ADMIN_TRUST=yes$/m);
    assert.equal(original.split('\n').length, after.split('\n').length);
    assert.equal(readEnv(envPath).CENTRAL_ISSUER, issuer);
    assert.equal(readEnv(envPath).CENTRAL_JWKS_URL, jwks);
    assert.equal(statSync(envPath).mode & 0o777, 0o600);
    // The server key of the encrypted warehouse network (WH-701, f6d6783) is made with the state, in its own directory, with no staging file left.
    assert.deepEqual(readdirSync(join(stateDir, 'config')).sort(), ['backup.key', 'compose.env', 'lan-encryption']);
    assert.deepEqual(readdirSync(join(stateDir, 'config/lan-encryption')), ['private.key']);
    assert.equal(validateOperatorEnv(readEnv(envPath), stateDir).origin, base.apiUrl);

    // The same values again, or no central option at all: byte-stable.
    assert.equal(configure(root, { stateDir, centralIssuer: issuer, centralJwksUrl: jwks }).centralUpdated, false);
    assert.equal(configure(root, { stateDir }).centralUpdated, false);
    assert.equal(readFileSync(envPath, 'utf8'), after);

    // Replacing, then off: back to the original bytes.
    assert.equal(configure(root, { stateDir, centralIssuer: `${issuer}/v2`, centralJwksUrl: `${jwks}?v=2` }).centralUpdated, true);
    assert.equal(readEnv(envPath).CENTRAL_ISSUER, `${issuer}/v2`);
    assert.equal(readEnv(envPath).CENTRAL_JWKS_URL, `${jwks}?v=2`);
    assert.equal(configure(root, { stateDir, centralIssuer: 'off' }).centralUpdated, true);
    assert.equal(readFileSync(envPath, 'utf8'), original);
    assert.equal(configure(root, { stateDir, centralIssuer: 'off' }).centralUpdated, false);

    // Both or neither, https only, and nothing compose.env could not hold on one line.
    const refused = [
      [{ centralIssuer: issuer }, /exactly one of --central-jwks-url and --central-jwks-file/], [{ centralJwksUrl: jwks }, /exactly one of --central-jwks-url and --central-jwks-file/],
      [{ centralIssuer: 'off', centralJwksUrl: jwks }, /leave out --central-jwks-url/],
      [{ centralIssuer: issuer, centralJwksUrl: jwks, centralJwksFile: '/nonexistent/keys.json' }, /exactly one of/],
      [{ centralIssuer: issuer, centralJwksUrl: '' }, /exactly one of/],
      [{ centralIssuer: '', centralJwksUrl: jwks }, /exactly one of --central-jwks-url and --central-jwks-file/],
      [{ centralIssuer: 'http://login.association.example.test', centralJwksUrl: jwks }, /https:\/\/ address/],
      [{ centralIssuer: issuer, centralJwksUrl: 'http://login.association.example.test/jwks.json' }, /https:\/\/ address/],
      [{ centralIssuer: 'login.association.example.test', centralJwksUrl: jwks }, /https:\/\/ address/],
      [{ centralIssuer: 'HTTPS://login.association.example.test', centralJwksUrl: jwks }, /https:\/\/ address/],
      [{ centralIssuer: 'https://user:secret@login.association.example.test', centralJwksUrl: jwks }, /without credentials/],
      [{ centralIssuer: `${issuer}?tenant=1`, centralJwksUrl: jwks }, /must not carry a query/],
      [{ centralIssuer: issuer, centralJwksUrl: `${jwks}#keys` }, /without credentials, fragment/],
      [{ centralIssuer: `${issuer}/a b`, centralJwksUrl: jwks }, /spaces/],
      [{ centralIssuer: `${issuer}/$HOME`, centralJwksUrl: jwks }, /\$ or #/],
      [{ centralIssuer: issuer, centralJwksUrl: `${jwks}\nJWT_SECRET=replaced` }, /spaces/],
      [{ centralIssuer: issuer, centralJwksUrl: `${jwks}'` }, /quotes/],
      [{ centralIssuer: issuer, centralJwksUrl: `${jwks}\\` }, /backslash/],
      [{ centralIssuer: `${issuer}/${'a'.repeat(260)}`, centralJwksUrl: jwks }, /https:\/\/ address/],
    ];
    for (const [options, message] of refused) {
      assert.throws(() => configure(root, { stateDir, ...options }), message, JSON.stringify(options));
      assert.throws(() => configure(root, { ...base, stateDir: join(scratch, 'never'), ...options }), message, `fresh ${JSON.stringify(options)}`);
    }
    assert.equal(readFileSync(envPath, 'utf8'), original, 'a refused value changes nothing');
    assert.equal(statSync(join(scratch, 'never'), { throwIfNoEntry: false }), undefined, 'a refused value creates no state');

    // A rerun still refuses to change the identity next to a central option.
    assert.throws(() => configure(root, { stateDir, company: 'Different', centralIssuer: issuer, centralJwksUrl: jwks }), /differs/);
    assert.equal(readFileSync(envPath, 'utf8'), original);

    // A state written before the lines existed: they are appended (the administrator-trust answer yes with an issuer, WH-148); "off" leaves such a state alone.
    const older = original.replace(/^CENTRAL_(?:ISSUER|JWKS_URL|JWKS_FILE|LOCAL_CODE|ADMIN_TRUST)=\n/gm, '');
    assert.doesNotMatch(older, /^CENTRAL_/m);
    writeFileSync(envPath, older, { mode: 0o600 });
    assert.equal(configure(root, { stateDir, centralIssuer: 'off' }).centralUpdated, false);
    assert.equal(readFileSync(envPath, 'utf8'), older);
    assert.equal(configure(root, { stateDir, centralIssuer: issuer, centralJwksUrl: jwks }).centralUpdated, true);
    assert.equal(readFileSync(envPath, 'utf8'), `${older}CENTRAL_ISSUER=${issuer}\nCENTRAL_JWKS_URL=${jwks}\nCENTRAL_JWKS_FILE=\nCENTRAL_ADMIN_TRUST=yes\n`);
    assert.equal(configure(root, { stateDir, centralIssuer: 'off' }).centralUpdated, true);
    assert.equal(readFileSync(envPath, 'utf8'), `${older}CENTRAL_ISSUER=\nCENTRAL_JWKS_URL=\nCENTRAL_JWKS_FILE=\nCENTRAL_ADMIN_TRUST=\n`);

    // Fresh setup with the options, and with "off".
    const withCentral = join(scratch, 'state-central');
    assert.equal(configure(root, { ...base, stateDir: withCentral, centralIssuer: issuer, centralJwksUrl: jwks }).created, true);
    assert.equal(readEnv(join(withCentral, 'config/compose.env')).CENTRAL_ISSUER, issuer);
    assert.equal(readEnv(join(withCentral, 'config/compose.env')).CENTRAL_JWKS_URL, jwks);
    const withOff = join(scratch, 'state-off');
    assert.equal(configure(root, { ...base, stateDir: withOff, centralIssuer: 'off' }).created, true);
    assert.equal(readEnv(join(withOff, 'config/compose.env')).CENTRAL_ISSUER, '');

    // The command line: both options are accepted and the change is reported.
    assert.deepEqual(parseConfigureArgs(['--state-dir', stateDir, '--central-issuer', issuer, '--central-jwks-url', jwks]),
      { stateDir, centralIssuer: issuer, centralJwksUrl: jwks });
    const script = new URL('../scripts/configure.mjs', import.meta.url).pathname;
    const run = args => spawnSync(process.execPath, [script, '--state-dir', withOff, ...args], { encoding: 'utf8', env: { ...process.env, NODE_TEST_CONTEXT: '' } });
    const cli = run(['--central-issuer', issuer, '--central-jwks-url', jwks]);
    assert.equal(cli.status, 0, cli.stderr);
    assert.match(cli.stdout, /Updated central sign-in settings in existing operator state\./);
    assert.match(run(['--central-issuer', issuer, '--central-jwks-url', jwks]).stdout, /Preserved existing operator state unchanged\./);
    const bad = run(['--central-issuer', issuer]);
    assert.equal(bad.status, 1);
    assert.match(bad.stderr, /Configure: Central sign-in needs --central-issuer with exactly one of/);
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('central sign-in keys from a file: validated, copied into the state, replaced on a rerun, removed when off', async () => {
  const { exportJWK, generateKeyPair } = await import('jose');
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-config-central-file-'));
  const root = join(scratch, 'checkout');
  const providerEnv = join(scratch, 'provider.env');
  const issuer = 'https://login.association.example.test';
  const jwks = 'https://login.association.example.test/.well-known/jwks.json';
  const publicJwk = async kid => ({ ...(await exportJWK((await generateKeyPair('ES256', { extractable: true })).publicKey)), kid, alg: 'ES256', use: 'sig' });
  try {
    mkdirSync(root);
    copyFileSync(new URL('../.env.example', import.meta.url), join(root, '.env.example'));
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=provider-key\nMSG91_TEMPLATE_ID=flow-id\nMSG91_PE_ID=pe-id\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o600 });
    const base = { apiUrl: 'https://api.example.com', company: 'Acme Stores', providerEnv };
    const first = join(scratch, 'keys-first.json');
    const second = join(scratch, 'keys-second.json');
    writeFileSync(first, JSON.stringify({ keys: [await publicJwk('key-1')] }) + '\n');
    writeFileSync(second, JSON.stringify({ keys: [await publicJwk('key-1'), await publicJwk('key-2')] }, null, 2));

    // Rerun on a state without central sign-in.
    const stateDir = join(scratch, 'state');
    const envPath = join(stateDir, 'config/compose.env');
    const copy = join(stateDir, 'public/central-jwks.json');
    configure(root, { ...base, stateDir });
    const original = readFileSync(envPath, 'utf8');
    const set = configure(root, { stateDir, centralIssuer: issuer, centralJwksFile: first });
    assert.equal(set.centralUpdated, true);
    assert.deepEqual(readFileSync(copy), readFileSync(first), 'the copy holds the file byte for byte');
    assert.equal(statSync(copy).mode & 0o777, 0o644);
    const env = readEnv(envPath);
    assert.deepEqual([env.CENTRAL_ISSUER, env.CENTRAL_JWKS_URL, env.CENTRAL_JWKS_FILE], [issuer, '', 'central-jwks.json']);
    assert.deepEqual(readdirSync(join(stateDir, 'public')).sort(), ['central-jwks.json', 'instance.json'], 'no temporary file is left');
    assert.equal(validateOperatorEnv(env, stateDir).origin, base.apiUrl);
    const withFile = readFileSync(envPath, 'utf8');
    assert.deepEqual(original.split('\n').filter((line, index) => line !== withFile.split('\n')[index]), ['CENTRAL_ISSUER=', 'CENTRAL_JWKS_FILE=', 'CENTRAL_ADMIN_TRUST=']); // the issuer also stores CENTRAL_ADMIN_TRUST=yes (WH-148)

    // The same file again changes nothing; without a central option the copy stays.
    assert.equal(configure(root, { stateDir, centralIssuer: issuer, centralJwksFile: first }).centralUpdated, false);
    assert.equal(configure(root, { stateDir }).centralUpdated, false);
    assert.deepEqual(readFileSync(copy), readFileSync(first));

    // The association rotated: a rerun with the new file replaces the copy and leaves compose.env alone.
    assert.equal(configure(root, { stateDir, centralIssuer: issuer, centralJwksFile: second }).centralUpdated, true);
    assert.deepEqual(readFileSync(copy), readFileSync(second));
    assert.equal(readFileSync(envPath, 'utf8'), withFile);
    // A copy whose mode was loosened or tightened is put right.
    chmodSync(copy, 0o600);
    assert.equal(configure(root, { stateDir, centralIssuer: issuer, centralJwksFile: second }).centralUpdated, true);
    assert.equal(statSync(copy).mode & 0o777, 0o644);

    // Files that are refused: nothing is copied and nothing changes.
    const privateJwk = { ...(await exportJWK((await generateKeyPair('ES256', { extractable: true })).privateKey)), kid: 'leaked' };
    const duplicate = await publicJwk('same');
    const { publicKey: rsa } = await generateKeyPair('RS256', { extractable: true });
    const bad = {
      'private.json': [JSON.stringify({ keys: [await publicJwk('ok'), privateJwk] }), /private key material/],
      'not-json.json': ['<html>', /not a JSON key set/],
      'no-keys.json': [JSON.stringify({ jwks: [] }), /not usable: key set malformed/],
      'rsa-only.json': [JSON.stringify({ keys: [{ ...(await exportJWK(rsa)), kid: 'rsa' }] }), /not usable: key set holds no P-256 signature key/],
      'no-kid.json': [JSON.stringify({ keys: [{ ...(await publicJwk('x')), kid: undefined }] }), /holds no P-256 signature key/],
      'duplicate.json': [JSON.stringify({ keys: [duplicate, { ...(await publicJwk('other')), kid: 'same' }] }), /names a key id twice/],
      'big.json': [JSON.stringify({ keys: [await publicJwk('ok')], padding: 'x'.repeat(64 * 1024) }), /larger than 64 KB/],
    };
    for (const [name, [text, message]] of Object.entries(bad)) {
      const path = join(scratch, name);
      writeFileSync(path, text);
      assert.throws(() => configure(root, { stateDir, centralIssuer: issuer, centralJwksFile: path }), message, name);
      assert.throws(() => configure(root, { ...base, stateDir: join(scratch, 'never'), centralIssuer: issuer, centralJwksFile: path }), message, `fresh ${name}`);
    }
    assert.throws(() => configure(root, { stateDir, centralIssuer: issuer, centralJwksFile: 'keys-first.json' }), /absolute path/);
    assert.throws(() => configure(root, { stateDir, centralIssuer: issuer, centralJwksFile: join(scratch, 'missing.json') }), /readable regular file/);
    assert.throws(() => configure(root, { stateDir, centralIssuer: issuer, centralJwksFile: scratch }), /readable regular file/);
    assert.throws(() => configure(root, { stateDir, centralJwksFile: first }), /exactly one of/);
    assert.throws(() => configure(root, { stateDir, centralIssuer: 'off', centralJwksFile: first }), /leave out/);
    assert.deepEqual(readFileSync(copy), readFileSync(second));
    assert.equal(readFileSync(envPath, 'utf8'), withFile);
    assert.equal(statSync(join(scratch, 'never'), { throwIfNoEntry: false }), undefined);

    // Changing to an address removes the copy; changing back puts it there again; off removes all three.
    assert.equal(configure(root, { stateDir, centralIssuer: issuer, centralJwksUrl: jwks }).centralUpdated, true);
    assert.equal(statSync(copy, { throwIfNoEntry: false }), undefined);
    assert.deepEqual([readEnv(envPath).CENTRAL_JWKS_URL, readEnv(envPath).CENTRAL_JWKS_FILE], [jwks, '']);
    configure(root, { stateDir, centralIssuer: issuer, centralJwksFile: first });
    assert.deepEqual([readEnv(envPath).CENTRAL_JWKS_URL, readEnv(envPath).CENTRAL_JWKS_FILE], ['', 'central-jwks.json']);
    assert.equal(configure(root, { stateDir, centralIssuer: 'off' }).centralUpdated, true);
    assert.equal(statSync(copy, { throwIfNoEntry: false }), undefined);
    assert.equal(readFileSync(envPath, 'utf8'), original);

    // A key file lost with the host (backups hold compose.env, not this file): the rerun puts it back.
    configure(root, { stateDir, centralIssuer: issuer, centralJwksFile: first });
    rmSync(copy);
    assert.equal(configure(root, { stateDir, centralIssuer: issuer, centralJwksFile: first }).centralUpdated, true);
    assert.deepEqual(readFileSync(copy), readFileSync(first));

    // Fresh setup with a key file, and the command line.
    const fresh = join(scratch, 'state-fresh');
    assert.equal(configure(root, { ...base, stateDir: fresh, centralIssuer: issuer, centralJwksFile: first }).created, true);
    assert.deepEqual(readFileSync(join(fresh, 'public/central-jwks.json')), readFileSync(first));
    assert.equal(statSync(join(fresh, 'public/central-jwks.json')).mode & 0o777, 0o644);
    assert.equal(readEnv(join(fresh, 'config/compose.env')).CENTRAL_JWKS_FILE, 'central-jwks.json');
    assert.deepEqual(parseConfigureArgs(['--state-dir', fresh, '--central-issuer', issuer, '--central-jwks-file', second]),
      { stateDir: fresh, centralIssuer: issuer, centralJwksFile: second });
    const cli = spawnSync(process.execPath, [new URL('../scripts/configure.mjs', import.meta.url).pathname, '--state-dir', fresh,
      '--central-issuer', issuer, '--central-jwks-file', second], { encoding: 'utf8', env: { ...process.env, NODE_TEST_CONTEXT: '' } });
    assert.equal(cli.status, 0, cli.stderr);
    assert.match(cli.stdout, /Updated central sign-in settings in existing operator state\./);
    assert.deepEqual(readFileSync(join(fresh, 'public/central-jwks.json')), readFileSync(second));
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('setup and the edge function apply the same key set rules', () => {
  // scripts/ must run without functions/ (tests/cli-symlink.test.mjs) and the functions container
  // mounts functions/ only, so the rules are one text kept in both places.
  assert.equal(readFileSync(new URL('../scripts/central-key-set.mjs', import.meta.url), 'utf8'),
    readFileSync(new URL('../functions/central-exchange/key-set.mjs', import.meta.url), 'utf8'));
});

test('setup.sh passes the central options on and applies the issuer to the database after the auth settings', () => {
  const setup = readFileSync(new URL('../setup.sh', import.meta.url), 'utf8');
  assert.match(setup, /--admin-name\|--central-issuer\|--central-jwks-url\|--central-jwks-file\|--central-local-code\|--central-admin-trust\|--alert-webhook-file\|--sensor-webhook-file\|--heartbeat-url-file\|--support-link-file\|--letterhead-file\|--gateway-port\|--db-memory\|--ingress\|--proxy-address\|--proxy-header\|--from-bundle\)/);  // deliberate pin update: --db-memory joins the value options
  const auth = setup.indexOf('scripts/configure-auth.sql');
  const central = setup.indexOf('scripts/configure-central.sql');
  assert.ok(auth > 0 && central > auth && central < setup.indexOf('scripts/configure-sms.sql'));
  const sql = readFileSync(new URL('../scripts/configure-central.sql', import.meta.url), 'utf8');
  // The issuer is read from the state's compose.env (never sourced) and handed to psql as a quoted variable;
  // the database container has no environment entry for it, so an upgrade does not recreate it.
  assert.match(setup, /CENTRAL_ISSUER_VALUE="\$\(sed -n 's\/\^CENTRAL_ISSUER=\/\/p' "\$STATE\/config\/compose\.env" \| head -n 1\)"/);
  assert.match(setup, /CENTRAL_LOCAL_CODE_VALUE="\$\(sed -n 's\/\^CENTRAL_LOCAL_CODE=\/\/p' "\$STATE\/config\/compose\.env" \| head -n 1\)"/);
  assert.match(setup, /-v central_issuer="\$CENTRAL_ISSUER_VALUE" -v central_local_code="\$CENTRAL_LOCAL_CODE_VALUE" -v central_admin_trust="\$CENTRAL_ADMIN_TRUST_VALUE" < "\$ROOT\/scripts\/configure-central\.sql"/);
  assert.match(setup, /CENTRAL_ADMIN_TRUST_VALUE="\$\(sed -n 's\/\^CENTRAL_ADMIN_TRUST=\/\/p' "\$STATE\/config\/compose\.env" \| head -n 1\)"/);
  assert.doesNotMatch(setup, /(?:^|\s)(?:source|\.)\s+"?\$STATE/m);
  assert.doesNotMatch(sql, /\\getenv/);
  assert.match(sql, /VALUES \('central_issuer',:'central_issuer'\)/);
  assert.match(sql, /VALUES \('central_local_code','on'\)/);
  assert.doesNotMatch(sql, /CENTRAL_JWKS/, 'the database holds the issuer only');
  const compose = readFileSync(new URL('../docker/docker-compose.yml', import.meta.url), 'utf8');
  assert.doesNotMatch(compose.slice(compose.indexOf('\n  db:\n')), /CENTRAL_/, 'the db service has no central setting');
});

test('fresh setup rejects checkout state and unprotected provider credentials', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-config-reject-'));
  const root = join(scratch, 'checkout');
  try {
    mkdirSync(root);
    copyFileSync(new URL('../.env.example', import.meta.url), join(root, '.env.example'));
    const providerEnv = join(scratch, 'provider.env');
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=key\nMSG91_TEMPLATE_ID=id\nMSG91_PE_ID=pe\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o644 });
    // Creation modes are masked by the operator's umask; explicitly create the
    // insecure fixture so this rejection check also runs under umask 077.
    chmodSync(providerEnv, 0o644);
    const options = { stateDir: join(scratch, 'state'), apiUrl: 'https://api.example.com', appUrl: 'https://app.example.com', company: 'Acme', providerEnv };
    assert.throws(() => configure(root, { ...options, stateDir: join(root, 'state') }), /outside the checkout/);
    assert.throws(() => configure(root, options), /mode 0600/);
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY="quoted"\nMSG91_TEMPLATE_ID=id\nMSG91_PE_ID=pe\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o600 });
    chmodSync(providerEnv, 0o600);
    assert.throws(() => configure(root, options), /without quotes/);
    const alias = join(scratch, 'alias');
    symlinkSync(scratch, alias, 'dir');
    assert.throws(() => configure(root, { ...options, stateDir: join(alias, 'state') }), /symlink/);
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('compose strips inherited values before loading private config', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-compose-env-'));
  const root = new URL('..', import.meta.url).pathname;
  const stateDir = join(scratch, 'state');
  const providerEnv = join(scratch, 'provider.env');
  const bin = join(scratch, 'bin');
  try {
    mkdirSync(bin);
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=key\nMSG91_TEMPLATE_ID=id\nMSG91_PE_ID=pe\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o600 });
    configure(root, { stateDir, apiUrl: 'https://api.example.com', company: 'Acme', providerEnv });
    writeFileSync(join(bin, 'docker'), '#!/bin/sh\nif [ "$1" = ps ]; then exit 0; fi\nprintf "%s\\n" "${POSTGRES_PASSWORD-unset}"\n', { mode: 0o700 });
    const result = spawnSync('bash', [join(root, 'scripts/compose.sh'), 'config', '--quiet'], {
      encoding: 'utf8', env: { ...process.env, PATH: `${bin}:${process.env.PATH}`, WAREHOUSE_STATE_DIR: stateDir, POSTGRES_PASSWORD: 'ambient-secret' },
    });
    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.stdout.trim(), 'unset');
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('per-role database passwords: a fresh state has them, a rerun keeps them, a state of the previous release gains them', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-config-db-roles-'));
  const root = join(scratch, 'checkout');
  const providerEnv = join(scratch, 'provider.env');
  const names = ['DB_PASSWORD_AUTHENTICATOR', 'DB_PASSWORD_STORAGE'];
  const cli = (...args) => spawnSync(process.execPath, [new URL('../scripts/configure.mjs', import.meta.url).pathname, ...args], { encoding: 'utf8', env: { ...process.env, NODE_TEST_CONTEXT: '' } });
  try {
    mkdirSync(root);
    copyFileSync(new URL('../.env.example', import.meta.url), join(root, '.env.example'));
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=provider-key\nMSG91_TEMPLATE_ID=flow-id\nMSG91_PE_ID=pe-id\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o600 });
    const stateDir = join(scratch, 'state');
    const envPath = join(stateDir, 'config/compose.env');
    const options = { stateDir, apiUrl: 'https://api.example.com', company: 'Acme Stores', providerEnv };

    // Fresh: every login has its own 64-hex value, none equals the superuser password.
    const fresh = configure(root, options);
    assert.deepEqual(fresh.dbValuesAdded, []);
    const env = readEnv(envPath);
    for (const name of names) assert.match(env[name], /^[0-9a-f]{64}$/, name);
    assert.equal(new Set([env.POSTGRES_PASSWORD, ...names.map(name => env[name])]).size, names.length + 1);
    assert.doesNotMatch(readFileSync(envPath, 'utf8'), /generated-by-setup/);
    assert.equal(validateOperatorEnv(env, stateDir).origin, options.apiUrl);
    // The pooler is off by default: no pooler password or secret is generated, and the switch says so.
    assert.equal(env.POOLER_ENABLED, 'false');
    for (const name of ['DB_PASSWORD_POOLER', 'SECRET_KEY_BASE', 'VAULT_ENC_KEY']) assert.equal(name in env, false, `${name} is generated only by scripts/pooler.sh on`);

    // Rerun: byte for byte the same file.
    const current = readFileSync(envPath, 'utf8');
    assert.deepEqual(configure(root, options).dbValuesAdded, []);
    assert.deepEqual(configure(root, { stateDir }).dbValuesAdded, []);
    assert.equal(readFileSync(envPath, 'utf8'), current);

    // A state written by the previous release has none of these lines. The next run appends
    // them, changes no other line, keeps the file private and leaves no temporary file.
    const previous = current.replace(/^DB_PASSWORD_[A-Z]+=.*\n/gm, '');
    assert.doesNotMatch(previous, /^DB_PASSWORD_/m);
    writeFileSync(envPath, previous, { mode: 0o600 });
    assert.throws(() => validateOperatorEnv(readEnv(envPath), stateDir), /Invalid DB_PASSWORD_AUTHENTICATOR: run setup\.sh/);
    const upgraded = configure(root, { stateDir });
    assert.deepEqual(upgraded.dbValuesAdded, names);
    const after = readFileSync(envPath, 'utf8');
    assert.ok(after.startsWith(previous), 'every earlier line is kept in place');
    assert.deepEqual(after.slice(previous.length).trimEnd().split('\n').map(line => line.split('=')[0]), names);
    const upgradedEnv = readEnv(envPath);
    for (const name of names) assert.notEqual(upgradedEnv[name], env[name], `${name} is a new value, not the fresh state's`);
    assert.equal(upgradedEnv.POSTGRES_PASSWORD, env.POSTGRES_PASSWORD);
    assert.equal(statSync(envPath).mode & 0o777, 0o600);
    // The server key of the encrypted warehouse network (WH-701, f6d6783) is made with the state, in its own directory, with no staging file left.
    assert.deepEqual(readdirSync(join(stateDir, 'config')).sort(), ['backup.key', 'compose.env', 'lan-encryption']);
    assert.deepEqual(readdirSync(join(stateDir, 'config/lan-encryption')), ['private.key']);
    assert.equal(validateOperatorEnv(upgradedEnv, stateDir).origin, options.apiUrl);
    // ...and then it is stable, also through the CLI, which says what it added only once.
    assert.match(cli('--state-dir', stateDir).stdout, /^Preserved existing operator state unchanged\.\n$/);
    assert.equal(readFileSync(envPath, 'utf8'), after);

    // A value that exists is never replaced, even a shorter one an operator chose; an empty
    // line counts as missing and is filled where it is.
    const chosen = 'operator-chosen-value-0123456789abcdef';
    writeFileSync(envPath, after.replace(/^DB_PASSWORD_STORAGE=.*$/m, `DB_PASSWORD_STORAGE=${chosen}`).replace(/^DB_PASSWORD_AUTHENTICATOR=.*$/m, 'DB_PASSWORD_AUTHENTICATOR='), { mode: 0o600 });
    const filled = cli('--state-dir', stateDir);
    assert.equal(filled.status, 0, filled.stderr);
    assert.match(filled.stdout, /only missing generated values were added\.\nAdded DB_PASSWORD_AUTHENTICATOR to the existing operator state/);
    assert.equal(readEnv(envPath).DB_PASSWORD_STORAGE, chosen);
    assert.match(readEnv(envPath).DB_PASSWORD_AUTHENTICATOR, /^[0-9a-f]{64}$/);
    assert.equal(readFileSync(envPath, 'utf8').split('\n').length, after.split('\n').length);

    // A state written before the Auth service and the monitoring login were removed still has their password
    // lines. Nothing reads them, and every facility reload reruns setup, so setup removes them.
    const clean = readFileSync(envPath, 'utf8');
    const legacy = clean + `DB_PASSWORD_AUTH=${'9'.repeat(64)}\nDB_PASSWORD_MONITORING=${'8'.repeat(64)}\n`;
    writeFileSync(envPath, legacy, { mode: 0o600 });
    const kept = cli('--state-dir', stateDir);
    assert.equal(kept.status, 0, kept.stderr);
    assert.match(kept.stdout, /^Preserved existing operator state; removed the unused DB_PASSWORD_AUTH, DB_PASSWORD_MONITORING\.\n$/);
    assert.equal(readFileSync(envPath, 'utf8'), clean);
    const again = cli('--state-dir', stateDir);
    assert.match(again.stdout, /^Preserved existing operator state unchanged\.\n$/);
    assert.equal(validateOperatorEnv(readEnv(envPath), stateDir).origin, options.apiUrl);
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('interruption while staging leaves state unpublished and rerun succeeds', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-config-interrupt-'));
  const root = join(scratch, 'checkout');
  const stateDir = join(scratch, 'state');
  const providerEnv = join(scratch, 'provider.env');
  try {
    mkdirSync(root);
    copyFileSync(new URL('../.env.example', import.meta.url), join(root, '.env.example'));
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=key\nMSG91_TEMPLATE_ID=id\nMSG91_PE_ID=pe\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o600 });
    const options = { stateDir, apiUrl: 'https://api.example.com', appUrl: 'https://app.example.com', company: 'Acme', providerEnv };
    assert.throws(() => configure(root, { ...options, faultAfterManifest: true }), /Injected failure/);
    assert.equal(statSync(stateDir, { throwIfNoEntry: false }), undefined);
    assert.equal(configure(root, options).created, true);
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('set-capability flips one manifest flag in place, keeps every other byte and the mode, and refuses bad input', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-capability-'));
  const root = join(scratch, 'checkout');
  const stateDir = join(scratch, 'state');
  const providerEnv = join(scratch, 'provider.env');
  const script = new URL('../scripts/set-capability.mjs', import.meta.url).pathname;
  const run = (args, state = stateDir) => spawnSync(process.execPath, [script, ...args], { encoding: 'utf8', env: { ...process.env, WAREHOUSE_STATE_DIR: state } });
  try {
    mkdirSync(root);
    copyFileSync(new URL('../.env.example', import.meta.url), join(root, '.env.example'));
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=key\nMSG91_TEMPLATE_ID=id\nMSG91_PE_ID=pe\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o600 });
    configure(root, { stateDir, apiUrl: 'https://api.example.com', company: 'Acme Stores', providerEnv });
    const manifestPath = join(stateDir, 'public/instance.json');
    const envPath = join(stateDir, 'config/compose.env');
    const original = readFileSync(manifestPath, 'utf8');
    const env = readFileSync(envPath);
    const mode = statSync(manifestPath).mode & 0o777;
    assert.match(original, /"sensors": false/);

    const on = run(['sensors', 'on']);
    assert.equal(on.status, 0, on.stderr);
    assert.match(on.stdout, /Set capabilities\.sensors on/);
    assert.match(on.stdout, /restore-host/);
    assert.match(on.stdout, /npm run db:backup/);
    assert.match(on.stdout, /compose\.sh restart functions/);
    const flipped = readFileSync(manifestPath, 'utf8');
    // The same file with the one word changed: every other byte, the order and the indentation stay.
    assert.equal(flipped, original.replace('"sensors": false', '"sensors": true'));
    assert.deepEqual(JSON.parse(flipped).capabilities, { sensors: true, printing: false, payments: false });
    assert.equal(statSync(manifestPath).mode & 0o777, mode, 'the mode is kept');
    assert.deepEqual(readFileSync(envPath), env, 'compose.env is not touched');
    assert.deepEqual(readdirSync(join(stateDir, 'public')), ['instance.json'], 'no staging file is left');

    const again = run(['sensors', 'on']);
    assert.equal(again.status, 0, again.stderr);
    assert.match(again.stdout, /already on/);
    assert.doesNotMatch(again.stdout, /db:backup/);
    assert.equal(readFileSync(manifestPath, 'utf8'), flipped);

    const off = run(['sensors', 'off']);
    assert.equal(off.status, 0, off.stderr);
    assert.equal(readFileSync(manifestPath, 'utf8'), original, 'off restores the original bytes');
    const printing = run(['printing', 'on']);
    assert.equal(printing.status, 0, printing.stderr);
    assert.match(printing.stdout, /The print routes now answer once the function runtime has restarted/);
    assert.doesNotMatch(printing.stdout, /503/, 'the old "still answer 503" text is gone: the router serves the routes as soon as the capability is on');
    assert.equal(readFileSync(manifestPath, 'utf8'), original.replace('"printing": false', '"printing": true'));
    assert.equal(run(['printing', 'off']).status, 0);
    // payments (migration 172, WH-143) is the "Record payments" setting in the app: both directions are refused here, with the way to
    // set it, and the manifest is not touched, whatever layout it has.
    for (const value of ['on', 'off']) {
      const payments = run(['payments', value]);
      assert.equal(payments.status, 1, `payments ${value} was accepted`);
      assert.match(payments.stderr, /payments is no longer set here: an administrator turns it on or off in the app, Charging screen, "Record payments"/);
      assert.match(payments.stderr, /Nothing was changed/);
      assert.equal(readFileSync(manifestPath, 'utf8'), original, 'a refusal changes nothing');
    }
    const legacy = original.replace(/,\n\s*"payments": false/, '');
    assert.doesNotMatch(legacy, /payments/);
    writeFileSync(manifestPath, legacy);
    assert.equal(run(['payments', 'on']).status, 1);
    assert.equal(readFileSync(manifestPath, 'utf8'), legacy, 'a manifest that predates the key is left as it was');
    writeFileSync(manifestPath, original);

    for (const args of [['alarms', 'on'], ['sensors', 'yes'], ['sensors', 'true'], ['Sensors', 'on'], ['sensors'], ['sensors', 'on', 'extra'], []]) {
      const refused = run(args);
      assert.equal(refused.status, 1, `${args.join(' ')} was accepted`);
      assert.match(refused.stderr, /Usage: /);
    }
    assert.match(run(['sensors', 'on'], '').stderr, /WAREHOUSE_STATE_DIR/);
    assert.match(run(['sensors', 'on'], 'relative/state').stderr, /WAREHOUSE_STATE_DIR/);
    assert.match(run(['sensors', 'on'], join(scratch, 'missing')).stderr, /operator state must be a directory/);
    // A manifest without the flag, or with a non-boolean flag, is left alone.
    writeFileSync(manifestPath, original.replace('"sensors": false', '"sensors": "no"'));
    assert.match(run(['sensors', 'on']).stderr, /no boolean capabilities\.sensors/);
    writeFileSync(manifestPath, original.replace('"sensors": false,\n', ''));
    assert.match(run(['sensors', 'on']).stderr, /no boolean capabilities\.sensors/);
    writeFileSync(manifestPath, '{ not json');
    assert.match(run(['sensors', 'on']).stderr, /not valid JSON/);
    assert.equal(readFileSync(manifestPath, 'utf8'), '{ not json');
    writeFileSync(manifestPath, original);
    chmodSync(stateDir, 0o755);
    assert.match(run(['sensors', 'on']).stderr, /mode 0700/);
    chmodSync(stateDir, 0o700);
    assert.equal(readFileSync(manifestPath, 'utf8'), original, 'nothing was changed by a refusal');
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('central local code (--central-local-code): off by default, kept on a rerun without the flag, refused without central sign-in', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-config-localcode-'));
  const root = join(scratch, 'checkout');
  const providerEnv = join(scratch, 'provider.env');
  const issuer = 'https://login.association.example.test';
  const jwks = 'https://login.association.example.test/.well-known/jwks.json';
  try {
    mkdirSync(root);
    copyFileSync(new URL('../.env.example', import.meta.url), join(root, '.env.example'));
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=provider-key\nMSG91_TEMPLATE_ID=flow-id\nMSG91_PE_ID=pe-id\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o600 });
    const base = { apiUrl: 'https://api.example.com', company: 'Acme Stores', providerEnv };
    const value = dir => readEnv(join(dir, 'config/compose.env')).CENTRAL_LOCAL_CODE;

    // Default: the line exists and is empty (off), with and without central sign-in.
    const plain = join(scratch, 'plain');
    assert.equal(configure(root, { ...base, stateDir: plain }).created, true);
    assert.equal(value(plain), '');
    const defaults = join(scratch, 'defaults');
    configure(root, { ...base, stateDir: defaults, centralIssuer: issuer, centralJwksUrl: jwks });
    assert.equal(value(defaults), '');
    assert.equal(configure(root, { stateDir: defaults, centralLocalCode: 'off' }).centralUpdated, false, 'off on an off state changes nothing');

    // Fresh setup with it on.
    const fresh = join(scratch, 'fresh');
    assert.equal(configure(root, { ...base, stateDir: fresh, centralIssuer: issuer, centralJwksUrl: jwks, centralLocalCode: 'on' }).created, true);
    assert.equal(value(fresh), 'on');

    // Rerun: on and off by the flag alone, byte-stable when unchanged.
    assert.equal(configure(root, { stateDir: defaults, centralLocalCode: 'on' }).centralUpdated, true);
    assert.equal(value(defaults), 'on');
    assert.equal(configure(root, { stateDir: defaults, centralLocalCode: 'on' }).centralUpdated, false);
    // A rerun without the flag keeps the stored value, also when the keys or the issuer change.
    assert.equal(configure(root, { stateDir: defaults }).centralUpdated, false);
    assert.equal(value(defaults), 'on');
    assert.equal(configure(root, { stateDir: defaults, centralIssuer: issuer, centralJwksUrl: `${jwks}?v=2` }).centralUpdated, true);
    assert.equal(value(defaults), 'on');
    assert.equal(readEnv(join(defaults, 'config/compose.env')).CENTRAL_JWKS_URL, `${jwks}?v=2`);
    assert.equal(configure(root, { stateDir: defaults, centralLocalCode: 'off' }).centralUpdated, true);
    assert.equal(value(defaults), '');

    // Turning central sign-in off clears the extra code with it.
    configure(root, { stateDir: defaults, centralLocalCode: 'on' });
    assert.equal(configure(root, { stateDir: defaults, centralIssuer: 'off' }).centralUpdated, true);
    assert.equal(value(defaults), '');
    assert.equal(readEnv(join(defaults, 'config/compose.env')).CENTRAL_ISSUER, '');

    // Refused: without central sign-in (fresh, rerun, issuer off in the same call), and a value that is not on or off.
    const before = readFileSync(join(plain, 'config/compose.env'), 'utf8');
    assert.throws(() => configure(root, { stateDir: plain, centralLocalCode: 'on' }), /needs central sign-in/);
    assert.throws(() => configure(root, { stateDir: plain, centralIssuer: 'off', centralLocalCode: 'on' }), /needs central sign-in/);
    assert.throws(() => configure(root, { ...base, stateDir: join(scratch, 'refused'), centralLocalCode: 'on' }), /needs central sign-in/);
    assert.throws(() => configure(root, { stateDir: plain, centralLocalCode: 'yes' }), /must be on or off/);
    assert.throws(() => configure(root, { ...base, stateDir: join(scratch, 'refused2'), centralLocalCode: 'yes' }), /must be on or off/);
    assert.equal(existsSync(join(scratch, 'refused')), false);
    assert.equal(readFileSync(join(plain, 'config/compose.env'), 'utf8'), before, 'a refused flag changes nothing');

    // A state written before the line existed: the line is added only when the flag asks for it.
    const older = join(scratch, 'older');
    configure(root, { ...base, stateDir: older, centralIssuer: issuer, centralJwksUrl: jwks });
    const olderPath = join(older, 'config/compose.env');
    const stripped = readFileSync(olderPath, 'utf8').replace(/^CENTRAL_LOCAL_CODE=\n/m, '');
    writeFileSync(olderPath, stripped, { mode: 0o600 });
    assert.equal(configure(root, { stateDir: older }).centralUpdated, false);
    assert.equal(configure(root, { stateDir: older, centralLocalCode: 'off' }).centralUpdated, false);
    assert.equal(readFileSync(olderPath, 'utf8'), stripped);
    assert.equal(configure(root, { stateDir: older, centralLocalCode: 'on' }).centralUpdated, true);
    assert.equal(readFileSync(olderPath, 'utf8'), `${stripped}CENTRAL_LOCAL_CODE=on\n`);

    // The command line.
    assert.deepEqual(parseConfigureArgs(['--state-dir', fresh, '--central-local-code', 'on']), { stateDir: fresh, centralLocalCode: 'on' });
    const script = new URL('../scripts/configure.mjs', import.meta.url).pathname;
    const run = args => spawnSync(process.execPath, [script, '--state-dir', plain, ...args], { encoding: 'utf8', env: { ...process.env, NODE_TEST_CONTEXT: '' } });
    const refused = run(['--central-local-code', 'on']);
    assert.equal(refused.status, 1);
    assert.match(refused.stderr, /Configure: --central-local-code on needs central sign-in/);
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('gateway port (--gateway-port): written on a fresh state, kept on a rerun, replaced alone while stopped, bad values refused', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-config-port-'));
  const root = join(scratch, 'checkout');
  const providerEnv = join(scratch, 'provider.env');
  try {
    mkdirSync(root);
    copyFileSync(new URL('../.env.example', import.meta.url), join(root, '.env.example'));
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=provider-key\nMSG91_TEMPLATE_ID=flow-id\nMSG91_PE_ID=pe-id\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o600 });
    const base = { apiUrl: 'https://api.example.com', company: 'Acme Stores', providerEnv };
    const hooks = { portFree: () => true, containersRunning: () => false };
    const envText = dir => readFileSync(join(dir, 'config/compose.env'), 'utf8');
    const port = dir => readEnv(join(dir, 'config/compose.env')).GATEWAY_HTTP_PORT;

    // Without the option the template's port stays.
    const plain = join(scratch, 'plain');
    configure(root, { ...base, stateDir: plain, ...hooks });
    assert.equal(port(plain), '18000');

    const state = join(scratch, 'state');
    assert.equal(configure(root, { ...base, stateDir: state, gatewayPort: '18001', ...hooks }).created, true);
    assert.equal(port(state), '18001');
    assert.equal(validateOperatorEnv(readEnv(join(state, 'config/compose.env')), state).origin, base.apiUrl);

    // A rerun without the option preserves it, byte for byte.
    const before = envText(state);
    assert.equal(configure(root, { stateDir: state, ...hooks }).gatewayPortChanged, false);
    assert.equal(envText(state), before);
    assert.equal(configure(root, { stateDir: state, gatewayPort: '18001', ...hooks }).gatewayPortChanged, false, 'the same port changes nothing');
    assert.equal(envText(state), before);

    // A rerun with another port replaces that one line and nothing else.
    assert.equal(configure(root, { stateDir: state, gatewayPort: '18002', ...hooks }).gatewayPortChanged, true);
    assert.equal(envText(state), before.replace('GATEWAY_HTTP_PORT=18001', 'GATEWAY_HTTP_PORT=18002'));
    assert.equal(statSync(join(state, 'config/compose.env')).mode & 0o777, 0o600);

    // Refused while the project's containers run, and when the port is taken; nothing changes.
    const frozen = envText(state);
    assert.throws(() => configure(root, { stateDir: state, gatewayPort: '18003', portFree: () => true, containersRunning: () => true }), /containers are running/);
    assert.throws(() => configure(root, { stateDir: state, gatewayPort: '18003', portFree: () => false, containersRunning: () => false }), /already in use/);
    assert.throws(() => configure(root, { ...base, stateDir: join(scratch, 'taken'), gatewayPort: '18003', portFree: () => false }), /already in use/);
    assert.equal(existsSync(join(scratch, 'taken')), false, 'a refused port creates no state');
    assert.equal(envText(state), frozen);
    // A refused central flag in the same call leaves the port as it was (an outage otherwise: the tunnel still
    // points at the old port and no reminder is printed).
    const beforeRefused = envText(state);
    assert.throws(() => configure(root, { stateDir: state, gatewayPort: '18003', centralLocalCode: 'on', ...hooks }), /needs central sign-in/);
    assert.equal(envText(state), beforeRefused);
    assert.equal(port(state), '18002');
    // The project name handed to the running check is this state's.
    let asked;
    configure(root, { stateDir: state, gatewayPort: '18004', portFree: () => true, containersRunning: project => { asked = project; return false; } });
    assert.equal(asked, readEnv(join(state, 'config/compose.env')).WAREHOUSE_PROJECT_NAME);

    // Out-of-range and non-numeric values are refused before anything is written.
    for (const bad of ['80', '1023', '65536', '70000', 'abc', '18001abc', '1e4', '-18001', '0x4650', '']) {
      assert.throws(() => configure(root, { ...base, stateDir: join(scratch, 'bad'), gatewayPort: bad, ...hooks }), /--gateway-port must be a whole number from 1024 to 65535/, bad);
    }
    assert.equal(existsSync(join(scratch, 'bad')), false);
    assert.deepEqual(parseConfigureArgs(['--state-dir', state, '--gateway-port', '18001']), { stateDir: state, gatewayPort: '18001' });

    // The command line reports the change and reminds the operator of the tunnel ingress; a real bind test runs.
    const cli = (...args) => spawnSync(process.execPath, [new URL('../scripts/configure.mjs', import.meta.url).pathname, ...args],
      { encoding: 'utf8', env: { ...process.env, NODE_TEST_CONTEXT: '' } });
    const refused = cli('--state-dir', join(scratch, 'cli'), '--gateway-port', '80');
    assert.notEqual(refused.status, 0);
    assert.match(refused.stderr, /--gateway-port must be a whole number/);
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('database memory (--db-memory): written on a fresh state, replaced alone while stopped, refused when running or out of range', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-config-dbmem-'));
  const root = join(scratch, 'checkout');
  const providerEnv = join(scratch, 'provider.env');
  try {
    mkdirSync(root);
    copyFileSync(new URL('../.env.example', import.meta.url), join(root, '.env.example'));
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=provider-key\nMSG91_TEMPLATE_ID=flow-id\nMSG91_PE_ID=pe-id\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o600 });
    const base = { apiUrl: 'https://api.example.com', company: 'Acme Stores', providerEnv };
    const hooks = { portFree: () => true, containersRunning: () => false };
    const envPath = dir => join(dir, 'config/compose.env');
    const vars = dir => readEnv(envPath(dir));
    // The template carries the defaults of docker-compose.yml.
    const plain = join(scratch, 'plain');
    configure(root, { ...base, stateDir: plain, ...hooks });
    assert.deepEqual([vars(plain).DB_MEMORY_LIMIT, vars(plain).DB_SHARED_BUFFERS, vars(plain).DB_EFFECTIVE_CACHE_SIZE], ['1G', '128MB', '512MB']);
    const state = join(scratch, 'state');
    assert.equal(configure(root, { ...base, stateDir: state, dbMemory: '8', ...hooks }).created, true);
    assert.deepEqual([vars(state).DB_MEMORY_LIMIT, vars(state).DB_SHARED_BUFFERS, vars(state).DB_EFFECTIVE_CACHE_SIZE], ['8G', '2048MB', '4096MB']);
    const before = readFileSync(envPath(state), 'utf8');
    assert.equal(configure(root, { stateDir: state, dbMemory: '8', containersRunning: () => { throw new Error('same values must not ask'); } }).dbMemoryChanged, false);
    assert.equal(configure(root, { stateDir: state, ...hooks }).dbMemoryChanged, false);
    assert.equal(readFileSync(envPath(state), 'utf8'), before);
    // Refused while running; nothing changes.
    assert.throws(() => configure(root, { stateDir: state, dbMemory: '16', portFree: () => true, containersRunning: () => true }), /containers are running; stop them \(stop\.sh\) before changing --db-memory/);
    assert.equal(readFileSync(envPath(state), 'utf8'), before);
    // Replaced alone while stopped.
    assert.equal(configure(root, { stateDir: state, dbMemory: '16', ...hooks }).dbMemoryChanged, true);
    assert.equal(readFileSync(envPath(state), 'utf8'), before.replace('DB_MEMORY_LIMIT=8G', 'DB_MEMORY_LIMIT=16G').replace('DB_SHARED_BUFFERS=2048MB', 'DB_SHARED_BUFFERS=4096MB').replace('DB_EFFECTIVE_CACHE_SIZE=4096MB', 'DB_EFFECTIVE_CACHE_SIZE=8192MB'));
    // A state from before the keys existed gets them appended.
    const old = join(scratch, 'old');
    configure(root, { ...base, stateDir: old, ...hooks });
    writeFileSync(envPath(old), readFileSync(envPath(old), 'utf8').replace(/^DB_.*\n/gm, ''), { mode: 0o600 });
    assert.equal(vars(old).DB_MEMORY_LIMIT, undefined);
    assert.equal(configure(root, { stateDir: old, dbMemory: '4', ...hooks }).dbMemoryChanged, true);
    assert.deepEqual([vars(old).DB_MEMORY_LIMIT, vars(old).DB_SHARED_BUFFERS, vars(old).DB_EFFECTIVE_CACHE_SIZE], ['4G', '1024MB', '2048MB']);
    // Boundaries.
    assert.deepEqual(dbMemoryValues('1'), { DB_MEMORY_LIMIT: '1G', DB_SHARED_BUFFERS: '128MB', DB_EFFECTIVE_CACHE_SIZE: '512MB' });
    assert.equal(dbMemoryValues('256').DB_MEMORY_LIMIT, '256G');
    assert.equal(dbMemoryValues(undefined), null);
    for (const bad of ['0', '257', '-1', '1.5', 'abc', '8G', '', '0x10', '0008x']) assert.throws(() => dbMemoryValues(bad), /--db-memory must be a whole number of GiB from 1 to 256/, bad);
    assert.throws(() => configure(root, { ...base, stateDir: join(scratch, 'bad'), dbMemory: '257', ...hooks }), /--db-memory must be/);
    assert.equal(existsSync(join(scratch, 'bad')), false);
    assert.deepEqual(parseConfigureArgs(['--state-dir', state, '--db-memory', '8']), { stateDir: state, dbMemory: '8' });
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('a state that still has the gateway port under its old Kong name keeps working, and a changed port is written under the new name', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-config-port-old-name-'));
  const root = join(scratch, 'checkout');
  const providerEnv = join(scratch, 'provider.env');
  try {
    mkdirSync(root);
    copyFileSync(new URL('../.env.example', import.meta.url), join(root, '.env.example'));
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=provider-key\nMSG91_TEMPLATE_ID=flow-id\nMSG91_PE_ID=pe-id\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o600 });
    const hooks = { portFree: () => true, containersRunning: () => false };
    const state = join(scratch, 'state');
    configure(root, { apiUrl: 'https://api.example.com', company: 'Acme Stores', providerEnv, stateDir: state, gatewayPort: '18001', ...hooks });
    const envPath = join(state, 'config/compose.env');
    // A compose.env written before the gateway was nginx: the line has the old name.
    writeFileSync(envPath, readFileSync(envPath, 'utf8').replace('GATEWAY_HTTP_PORT=18001', 'KONG_HTTP_PORT=18001'), { mode: 0o600 });
    const old = readFileSync(envPath, 'utf8');
    // The readers take either name, the new one first (docker/docker-compose.yml does the same).
    assert.equal(gatewayPortText(readEnv(envPath)), '18001');
    assert.equal(gatewayPortText({ GATEWAY_HTTP_PORT: '18005', KONG_HTTP_PORT: '18001' }), '18005');
    // An empty line is unset for Compose (`${GATEWAY_HTTP_PORT:-${KONG_HTTP_PORT:-18000}}`), so the readers fall back the same way.
    assert.equal(gatewayPortText({ GATEWAY_HTTP_PORT: '', KONG_HTTP_PORT: '18001' }), '18001');
    writeFileSync(join(scratch, 'empty.env'), 'GATEWAY_HTTP_PORT=\nKONG_HTTP_PORT=18001\n', { mode: 0o600 });
    assert.equal(gatewayPortText(readEnv(join(scratch, 'empty.env'))), '18001');
    // Setup without the option renames the old line in place (every run does: the fallback to the old name can then be dropped, see the
    // next test); the port is the same, so nothing changes for Compose and the port counts as unchanged. With the same port, nothing more.
    const renamedOnce = old.replace('KONG_HTTP_PORT=18001', 'GATEWAY_HTTP_PORT=18001');
    assert.equal(configure(root, { stateDir: state, ...hooks }).gatewayPortChanged, false);
    assert.equal(readFileSync(envPath, 'utf8'), renamedOnce, 'the old name is renamed by a rerun without --gateway-port');
    assert.equal(configure(root, { stateDir: state, gatewayPort: '18001', ...hooks }).gatewayPortChanged, false, 'the same port under the new name changes nothing');
    assert.equal(readFileSync(envPath, 'utf8'), renamedOnce);
    writeFileSync(envPath, old, { mode: 0o600 });
    assert.equal(configure(root, { stateDir: state, gatewayPort: '18001', ...hooks }).gatewayPortChanged, false, 'the same port under the old name changes nothing');
    assert.equal(readFileSync(envPath, 'utf8'), renamedOnce, 'it is renamed on this run too');
    // An empty new-name line over the old one: the old port is the current one, so the same port changes nothing.
    writeFileSync(envPath, `GATEWAY_HTTP_PORT=\n${old}`, { mode: 0o600 });
    const emptied = readFileSync(envPath, 'utf8');
    assert.equal(configure(root, { stateDir: state, gatewayPort: '18001', ...hooks }).gatewayPortChanged, false, 'an empty GATEWAY_HTTP_PORT line does not hide KONG_HTTP_PORT');
    assert.equal(readFileSync(envPath, 'utf8'), emptied);
    writeFileSync(envPath, old, { mode: 0o600 });
    // Another port renames the line in place; the old name is gone, so the two cannot disagree.
    assert.equal(configure(root, { stateDir: state, gatewayPort: '18002', ...hooks }).gatewayPortChanged, true);
    assert.equal(readFileSync(envPath, 'utf8'), old.replace('KONG_HTTP_PORT=18001', 'GATEWAY_HTTP_PORT=18002'));
    assert.equal(readEnv(envPath).KONG_HTTP_PORT, undefined);
    // A file with both names (a hand edit) keeps the new one and loses the old line.
    writeFileSync(envPath, `${readFileSync(envPath, 'utf8')}KONG_HTTP_PORT=18009\n`, { mode: 0o600 });
    assert.equal(configure(root, { stateDir: state, gatewayPort: '18003', ...hooks }).gatewayPortChanged, true);
    assert.equal(readEnv(envPath).GATEWAY_HTTP_PORT, '18003');
    assert.equal(readEnv(envPath).KONG_HTTP_PORT, undefined);
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('every rerun of setup renames a compose.env line that has only the old Kong port name; a renamed line and a file with both lines are left alone', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-config-port-rename-'));
  const root = join(scratch, 'checkout');
  const providerEnv = join(scratch, 'provider.env');
  try {
    mkdirSync(root);
    copyFileSync(new URL('../.env.example', import.meta.url), join(root, '.env.example'));
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=provider-key\nMSG91_TEMPLATE_ID=flow-id\nMSG91_PE_ID=pe-id\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o600 });
    const hooks = { portFree: () => true, containersRunning: () => false };
    const state = join(scratch, 'state');
    configure(root, { apiUrl: 'https://api.example.com', company: 'Acme Stores', providerEnv, stateDir: state, gatewayPort: '18001', ...hooks });
    const envPath = join(state, 'config/compose.env');
    const current = readFileSync(envPath, 'utf8');
    assert.match(current, /^GATEWAY_HTTP_PORT=18001$/m);
    // A state with the new name already: nothing is rewritten (idempotent), and no rename is reported.
    const settled = configure(root, { stateDir: state, ...hooks });
    assert.equal(settled.gatewayPortRenamed, false);
    assert.equal(readFileSync(envPath, 'utf8'), current);
    // Only the old name: the next setup, with no option at all, writes the new name in the same place, with the same value.
    const kongOnly = current.replace('GATEWAY_HTTP_PORT=18001', 'KONG_HTTP_PORT=18001');
    writeFileSync(envPath, kongOnly, { mode: 0o600 });
    const first = configure(root, { stateDir: state, ...hooks });
    assert.equal(first.gatewayPortRenamed, true);
    assert.equal(first.gatewayPortChanged, false, 'the port itself did not change');
    assert.equal(readFileSync(envPath, 'utf8'), current, 'the file is as it was before the old name was put in');
    assert.equal(readEnv(envPath).KONG_HTTP_PORT, undefined);
    assert.equal(gatewayPortText(readEnv(envPath)), '18001');
    // The same setup again changes nothing.
    assert.equal(configure(root, { stateDir: state, ...hooks }).gatewayPortRenamed, false);
    assert.equal(readFileSync(envPath, 'utf8'), current);
    // Both lines (a hand edit): the new one is kept as it is, the old one is not read into it and the file is not rewritten.
    const both = `${current}KONG_HTTP_PORT=18009\n`;
    writeFileSync(envPath, both, { mode: 0o600 });
    assert.equal(configure(root, { stateDir: state, ...hooks }).gatewayPortRenamed, false);
    assert.equal(readFileSync(envPath, 'utf8'), both);
    assert.equal(readEnv(envPath).GATEWAY_HTTP_PORT, '18001');
    // The rename and a new port in one run: the line ends up with the new port, once, and no old line.
    writeFileSync(envPath, kongOnly, { mode: 0o600 });
    const moved = configure(root, { stateDir: state, gatewayPort: '18002', ...hooks });
    assert.equal(moved.gatewayPortChanged, true);
    assert.equal(readFileSync(envPath, 'utf8'), current.replace('GATEWAY_HTTP_PORT=18001', 'GATEWAY_HTTP_PORT=18002'));
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('a rerun whose webhook placement refuses leaves the gateway port unchanged, and the rerun after the fix reports the change', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-config-port-last-'));
  const root = join(scratch, 'checkout');
  const providerEnv = join(scratch, 'provider.env');
  try {
    mkdirSync(root);
    copyFileSync(new URL('../.env.example', import.meta.url), join(root, '.env.example'));
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=provider-key\nMSG91_TEMPLATE_ID=flow-id\nMSG91_PE_ID=pe-id\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o600 });
    const hooks = { portFree: () => true, containersRunning: () => false };
    const state = join(scratch, 'state');
    configure(root, { apiUrl: 'https://api.example.com', company: 'Acme Stores', providerEnv, stateDir: state, ...hooks });
    const envPath = join(state, 'config/compose.env');
    const hook = join(state, 'config/slack-webhook-url');
    const webhookFile = join(scratch, 'webhook.txt');
    writeFileSync(webhookFile, 'https://hooks.slack.com/services/' + 'T0000000/B0000000/fictionalfictionalfictional\n', { mode: 0o600 });
    mkdirSync(hook);
    const before = readFileSync(envPath, 'utf8');
    assert.equal(readEnv(envPath).GATEWAY_HTTP_PORT, '18000');
    assert.throws(() => configure(root, { stateDir: state, gatewayPort: '18003', alertWebhookFile: webhookFile, ...hooks }), /must be a regular file/);
    assert.equal(readFileSync(envPath, 'utf8'), before, 'the port line is the last write, so the refusal changed nothing');
    rmSync(hook, { recursive: true });
    const result = configure(root, { stateDir: state, gatewayPort: '18003', alertWebhookFile: webhookFile, ...hooks });
    // The CLI prints the tunnel reminder from exactly this flag.
    assert.equal(result.gatewayPortChanged, true);
    assert.equal(readEnv(envPath).GATEWAY_HTTP_PORT, '18003');
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('the real port test refuses a loopback port that is in use and accepts a free one', async () => {
  const { createServer } = await import('node:net');
  const server = createServer();
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const busy = server.address().port;
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-config-bind-'));
  const root = join(scratch, 'checkout');
  const providerEnv = join(scratch, 'provider.env');
  try {
    mkdirSync(root);
    copyFileSync(new URL('../.env.example', import.meta.url), join(root, '.env.example'));
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=provider-key\nMSG91_TEMPLATE_ID=flow-id\nMSG91_PE_ID=pe-id\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o600 });
    const base = { apiUrl: 'https://a.example.test', company: 'Acme Stores', providerEnv };
    if (busy < 1024) return; // not an unprivileged port; cannot be a valid --gateway-port anyway
    assert.throws(() => configure(root, { ...base, stateDir: join(scratch, 'busy'), gatewayPort: String(busy) }), /already in use/);
    assert.equal(existsSync(join(scratch, 'busy')), false);
    server.close();
    await new Promise(resolve => server.once('close', resolve));
    assert.equal(configure(root, { ...base, stateDir: join(scratch, 'free'), gatewayPort: String(busy) }).created, true);
    assert.equal(readEnv(join(scratch, 'free/config/compose.env')).GATEWAY_HTTP_PORT, String(busy));
  } finally { server.close(); rmSync(scratch, { recursive: true, force: true }); }
});

test('a rerun rewrites PGRST_DB_SCHEMAS to public when it still holds an old default (public,storage or public,storage,graphql_public)', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-config-schemas-'));
  const root = join(scratch, 'checkout');
  const providerEnv = join(scratch, 'provider.env');
  try {
    mkdirSync(root);
    copyFileSync(new URL('../.env.example', import.meta.url), join(root, '.env.example'));
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=provider-key\nMSG91_TEMPLATE_ID=flow-id\nMSG91_PE_ID=pe-id\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o600 });
    const stateDir = join(scratch, 'state');
    const envPath = join(stateDir, 'config/compose.env');
    const base = { stateDir, apiUrl: 'https://api.example.com', company: 'Acme Stores', providerEnv };
    // A new setup starts from the template, which names the public schema only.
    assert.equal(configure(root, base).created, true);
    assert.equal(readEnv(envPath).PGRST_DB_SCHEMAS, 'public');
    assert.equal(configure(root, { stateDir }).restSchemasUpdated, false);

    // A state made before this release holds an old default (before migration 103 with graphql_public too): only
    // that line changes, once.
    const fresh = readFileSync(envPath, 'utf8');
    for (const oldDefault of ['public,storage,graphql_public', 'public,storage']) {
      const old = fresh.replace('PGRST_DB_SCHEMAS=public\n', `PGRST_DB_SCHEMAS=${oldDefault}\n`);
      assert.notEqual(old, fresh);
      writeFileSync(envPath, old, { mode: 0o600 });
      const first = configure(root, { stateDir });
      assert.equal(first.restSchemasUpdated, true, oldDefault);
      assert.equal(readFileSync(envPath, 'utf8'), fresh, oldDefault);
      assert.equal(statSync(envPath).mode & 0o777, 0o600);
      assert.equal(configure(root, { stateDir }).restSchemasUpdated, false, oldDefault);
      assert.equal(readFileSync(envPath, 'utf8'), fresh, oldDefault);
    }

    // A list the operator changed is theirs: it is not touched, even where it names graphql_public.
    for (const custom of ['public,storage,graphql_public,extra', 'public,graphql_public,storage', 'public,storage,extra', 'public,extra']) {
      const changed = fresh.replace('PGRST_DB_SCHEMAS=public\n', `PGRST_DB_SCHEMAS=${custom}\n`);
      writeFileSync(envPath, changed, { mode: 0o600 });
      const kept = configure(root, { stateDir });
      assert.equal(kept.restSchemasUpdated, false, custom);
      assert.equal(kept.graphqlSchemaKept, custom.includes('graphql_public'), `the operator is warned only while the list names graphql_public: ${custom}`);
      assert.equal(readFileSync(envPath, 'utf8'), changed, custom);
    }
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('setup tries --central-jwks-url once and only warns when it does not give a key list', async () => {
  const url = 'https://login.association.example.test/.well-known/jwks.json';
  const answer = (body, init = {}) => async (address, options) => {
    assert.equal(address, url);
    assert.equal(options.redirect, 'error');
    assert.ok(options.signal, 'the fetch has a timeout');
    return new Response(body, init);
  };

  // A JSON answer with a keys list: no warning.
  assert.equal(await centralKeysFault(url, answer(JSON.stringify({ keys: [] }))), null);
  assert.equal(await centralKeysWarning(url, answer(JSON.stringify({ keys: [{ kid: 'a' }] }))), null);

  // Unreachable: the warning names the cause the way the doctor does.
  const unreachable = async () => { throw Object.assign(new TypeError('fetch failed'), { cause: Object.assign(new Error('getaddrinfo ENOTFOUND login.association.example.test'), { code: 'ENOTFOUND' }) }); };
  assert.equal(await centralKeysWarning(url, unreachable),
    `Warning: could not fetch the central keys from ${url} (fetch failed (ENOTFOUND getaddrinfo ENOTFOUND login.association.example.test)). `
    + 'Central sign-in answers "temporarily unavailable" until this host can reach it; SMS sign-in is unaffected. See docs/TROUBLESHOOTING.md, "Tunnel and public address".');

  // Other faults: an error status, a page that is not JSON, JSON without a keys list.
  assert.match(await centralKeysWarning(url, answer('gone', { status: 404 })), /\(HTTP 404\)\. Central sign-in answers "temporarily unavailable"/);
  assert.match(await centralKeysWarning(url, answer('<html>login</html>')), /\(the answer is not JSON\)/);
  assert.match(await centralKeysWarning(url, answer(JSON.stringify({ issuer: 'x' }))), /\(the answer has no "keys" list\)/);
  assert.match(await centralKeysWarning(url, answer(JSON.stringify([1, 2]))), /\(the answer has no "keys" list\)/);
  assert.match(await centralKeysWarning(url, answer('null')), /\(the answer has no "keys" list\)/);

  // The command: an address nothing listens on warns on stderr, and setup still succeeds and stores the address.
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-config-central-warn-'));
  const root = join(scratch, 'checkout');
  const providerEnv = join(scratch, 'provider.env');
  try {
    mkdirSync(root);
    copyFileSync(new URL('../.env.example', import.meta.url), join(root, '.env.example'));
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=provider-key\nMSG91_TEMPLATE_ID=flow-id\nMSG91_PE_ID=pe-id\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o600 });
    const stateDir = join(scratch, 'state');
    assert.equal(configure(root, { stateDir, apiUrl: 'https://api.example.com', company: 'Acme Stores', providerEnv }).created, true);
    const script = new URL('../scripts/configure.mjs', import.meta.url).pathname;
    // A port nothing listens on: bind one, then release it (fetch refuses some low ports outright).
    const holder = createServer();
    await new Promise(done => holder.listen(0, '127.0.0.1', done));
    const freePort = holder.address().port;
    await new Promise(done => holder.close(done));
    const refused = `https://127.0.0.1:${freePort}/.well-known/jwks.json`;
    // spawnSync would block the event loop; nothing else needs it here.
    const run = args => spawnSync(process.execPath, [script, '--state-dir', stateDir, ...args], { encoding: 'utf8', env: { ...process.env, NODE_TEST_CONTEXT: '' } });
    const warned = run(['--central-issuer', 'https://login.association.example.test', '--central-jwks-url', refused]);
    assert.equal(warned.status, 0, warned.stderr);
    assert.match(warned.stdout, /Updated central sign-in settings in existing operator state\./);
    assert.match(warned.stderr, new RegExp(`^Warning: could not fetch the central keys from ${refused.replace(/[.]/g, '\\.')} \\(fetch failed \\(ECONNREFUSED`));
    assert.match(warned.stderr, /SMS sign-in is unaffected\. See docs\/TROUBLESHOOTING\.md, "Tunnel and public address"\./);
    assert.equal(readEnv(join(stateDir, 'config/compose.env')).CENTRAL_JWKS_URL, refused);
    // Turning central sign-in off tries nothing and warns about nothing.
    const off = run(['--central-issuer', 'off']);
    assert.equal(off.status, 0, off.stderr);
    assert.equal(off.stderr, '');
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('--sensor-webhook-file stores, keeps and removes config/sensor-webhook-url (mode 0600) apart from the facility webhook', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-config-sensor-hook-'));
  const root = join(scratch, 'checkout');
  const providerEnv = join(scratch, 'provider.env');
  try {
    mkdirSync(root);
    copyFileSync(new URL('../.env.example', import.meta.url), join(root, '.env.example'));
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=provider-key\nMSG91_TEMPLATE_ID=flow-id\nMSG91_PE_ID=pe-id\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o600 });
    const hooks = { portFree: () => true, containersRunning: () => false };
    const facilityUrl = 'https://hooks.slack.com/services/' + 'T0000000/B0000000/facilityfacilityfacility';
    const sensorUrl = 'https://hooks.slack.com/services/' + 'T0000000/B0000001/sensorsensorsensorsensor';
    const facilityFile = join(scratch, 'facility.txt');
    const sensorFile = join(scratch, 'sensor.txt');
    writeFileSync(facilityFile, `${facilityUrl}\n`, { mode: 0o600 });
    writeFileSync(sensorFile, `${sensorUrl}\n`, { mode: 0o600 });
    const state = join(scratch, 'state');
    const sensorPath = join(state, 'config/sensor-webhook-url');
    const created = configure(root, { apiUrl: 'https://api.example.com', company: 'Acme Stores', providerEnv, stateDir: state, alertWebhookFile: facilityFile, sensorWebhookFile: sensorFile, ...hooks });
    assert.equal(created.sensorWebhook, true);
    assert.equal(readFileSync(sensorPath, 'utf8'), `${sensorUrl}\n`);
    assert.equal(statSync(sensorPath).mode & 0o777, 0o600);
    assert.equal(readFileSync(join(state, 'config/slack-webhook-url'), 'utf8'), `${facilityUrl}\n`, 'the facility webhook is a different file');
    // Absent keeps what is stored.
    const kept = configure(root, { stateDir: state, ...hooks });
    assert.equal(kept.sensorWebhook, undefined);
    assert.equal(readFileSync(sensorPath, 'utf8'), `${sensorUrl}\n`);
    // Replacing keeps mode 0600.
    const otherUrl = 'https://hooks.slack.com/services/' + 'T0000000/B0000002/othersensorothersensor';
    writeFileSync(sensorFile, `${otherUrl}\n`, { mode: 0o600 });
    configure(root, { stateDir: state, sensorWebhookFile: sensorFile, ...hooks });
    assert.equal(readFileSync(sensorPath, 'utf8'), `${otherUrl}\n`);
    assert.equal(statSync(sensorPath).mode & 0o777, 0o600);
    // Refusals change nothing and never quote the address.
    writeFileSync(sensorFile, 'not a url\n', { mode: 0o600 });
    assert.throws(() => configure(root, { stateDir: state, sensorWebhookFile: sensorFile, ...hooks }), error => /--sensor-webhook-file must hold one Slack incoming-webhook URL/.test(error.message) && !error.message.includes('not a url'));
    assert.throws(() => configure(root, { stateDir: state, sensorWebhookFile: 'relative.txt', ...hooks }), /--sensor-webhook-file must be an absolute path/);
    chmodSync(sensorFile, 0o644);
    assert.throws(() => configure(root, { stateDir: state, sensorWebhookFile: sensorFile, ...hooks }), /--sensor-webhook-file must be owned by this user and mode 0600/);
    assert.equal(readFileSync(sensorPath, 'utf8'), `${otherUrl}\n`);
    // Off removes only the sensor webhook.
    assert.equal(configure(root, { stateDir: state, sensorWebhookFile: 'off', ...hooks }).sensorWebhook, null);
    assert.equal(existsSync(sensorPath), false);
    assert.equal(existsSync(join(state, 'config/slack-webhook-url')), true);
    assert.equal(configure(root, { stateDir: state, sensorWebhookFile: 'off', ...hooks }).sensorWebhook, undefined, 'nothing to remove');
    assert.equal(parseConfigureArgs(['--state-dir', state, '--sensor-webhook-file', 'off']).sensorWebhookFile, 'off');
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('a sensor webhook needs a facility webhook: refused alone, allowed with it, and the facility one cannot go off beneath it', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-config-sensor-needs-facility-'));
  const root = join(scratch, 'checkout');
  const providerEnv = join(scratch, 'provider.env');
  try {
    mkdirSync(root);
    copyFileSync(new URL('../.env.example', import.meta.url), join(root, '.env.example'));
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=provider-key\nMSG91_TEMPLATE_ID=flow-id\nMSG91_PE_ID=pe-id\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o600 });
    const hooks = { portFree: () => true, containersRunning: () => false };
    const facilityFile = join(scratch, 'facility.txt');
    const sensorFile = join(scratch, 'sensor.txt');
    writeFileSync(facilityFile, 'https://hooks.slack.com/services/' + 'T0000000/B0000000/facilityfacilityfacility\n', { mode: 0o600 });
    writeFileSync(sensorFile, 'https://hooks.slack.com/services/' + 'T0000000/B0000001/sensorsensorsensorsensor\n', { mode: 0o600 });
    const state = join(scratch, 'state');
    const base = { apiUrl: 'https://api.example.com', company: 'Acme Stores', providerEnv, stateDir: state, ...hooks };
    // New installation, sensor webhook alone: nothing is created.
    assert.throws(() => configure(root, { ...base, sensorWebhookFile: sensorFile }), /--sensor-webhook-file needs a facility Slack webhook.*Give --alert-webhook-file first/);
    assert.equal(existsSync(state), false, 'a refusal changes nothing');
    // Installed with no facility webhook: still refused.
    configure(root, { ...base, alertWebhookFile: 'off' });
    assert.throws(() => configure(root, { stateDir: state, sensorWebhookFile: sensorFile, ...hooks }), /needs a facility Slack webhook/);
    assert.equal(existsSync(join(state, 'config/sensor-webhook-url')), false);
    // Given in the same run, both are stored.
    assert.equal(configure(root, { stateDir: state, alertWebhookFile: facilityFile, sensorWebhookFile: sensorFile, ...hooks }).sensorWebhook, true);
    // Facility off while the sensor one stays: refused, nothing removed.
    assert.throws(() => configure(root, { stateDir: state, alertWebhookFile: 'off', ...hooks }), /--alert-webhook-file off would leave a stored sensor webhook.*--sensor-webhook-file off too/);
    assert.equal(existsSync(join(state, 'config/slack-webhook-url')), true);
    assert.equal(existsSync(join(state, 'config/sensor-webhook-url')), true);
    // Both off together is fine.
    const both = configure(root, { stateDir: state, alertWebhookFile: 'off', sensorWebhookFile: 'off', ...hooks });
    assert.equal(both.webhook, null);
    assert.equal(both.sensorWebhook, null);
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('a sensor webhook that cannot be placed is refused before the facility webhook changes', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-config-sensor-halfway-'));
  const root = join(scratch, 'checkout');
  const providerEnv = join(scratch, 'provider.env');
  try {
    mkdirSync(root);
    copyFileSync(new URL('../.env.example', import.meta.url), join(root, '.env.example'));
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=provider-key\nMSG91_TEMPLATE_ID=flow-id\nMSG91_PE_ID=pe-id\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o600 });
    const hooks = { portFree: () => true, containersRunning: () => false };
    const first = 'https://hooks.slack.com/services/' + 'T0000000/B0000000/firstfirstfirstfirst';
    const second = 'https://hooks.slack.com/services/' + 'T0000000/B0000003/secondsecondsecond';
    const facilityFile = join(scratch, 'facility.txt');
    const sensorFile = join(scratch, 'sensor.txt');
    writeFileSync(facilityFile, `${first}\n`, { mode: 0o600 });
    writeFileSync(sensorFile, `${second}\n`, { mode: 0o600 });
    const state = join(scratch, 'state');
    configure(root, { apiUrl: 'https://api.example.com', company: 'Acme Stores', providerEnv, stateDir: state, alertWebhookFile: facilityFile, ...hooks });
    // The sensor webhook's place is a directory: placing it would fail, and must do so before the facility webhook is replaced.
    mkdirSync(join(state, 'config/sensor-webhook-url'));
    writeFileSync(facilityFile, `${second}\n`, { mode: 0o600 });
    assert.throws(() => configure(root, { stateDir: state, alertWebhookFile: facilityFile, sensorWebhookFile: sensorFile, ...hooks }), /must be a regular file/);
    assert.equal(readFileSync(join(state, 'config/slack-webhook-url'), 'utf8'), `${first}\n`, 'the facility webhook was not changed');
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('central sign-in needs the facility\'s own SMS provider (WH-148): --central-issuer without --provider-env is refused and writes nothing; with it the provider is stored', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-config-central-provider-'));
  const root = join(scratch, 'checkout');
  const providerEnv = join(scratch, 'provider.env');
  const issuer = 'https://login.association.example.test';
  const jwks = 'https://login.association.example.test/.well-known/jwks.json';
  try {
    mkdirSync(root);
    copyFileSync(new URL('../.env.example', import.meta.url), join(root, '.env.example'));
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=provider-key\nMSG91_TEMPLATE_ID=flow-id\nMSG91_PE_ID=pe-id\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o600 });
    const base = { apiUrl: 'https://api.example.com', company: 'Acme Stores' };
    const stateDir = join(scratch, 'state');
    const envPath = join(stateDir, 'config/compose.env');
    const keeps = /A facility on central sign-in keeps its own SMS provider, so customers can still sign in when the central service can't send codes\. Also give --provider-env/;

    // A first install without a provider file is refused, with or without central sign-in; nothing is written.
    assert.throws(() => configure(root, { ...base, stateDir: join(scratch, 'none') }), /Fresh setup requires --api-url, --company and --provider-env/);
    assert.equal(existsSync(join(scratch, 'none')), false);
    assert.throws(() => configure(root, { ...base, stateDir: join(scratch, 'refused'), centralIssuer: issuer, centralJwksUrl: jwks }), keeps);
    assert.equal(existsSync(join(scratch, 'refused')), false);
    assert.throws(() => configure(root, { ...base, stateDir: join(scratch, 'refused2'), centralIssuer: issuer, centralJwksUrl: jwks, centralLocalCode: 'on' }), keeps);
    assert.equal(existsSync(join(scratch, 'refused2')), false);

    // With the provider file: created, the provider stored, central sign-in on, and the doctor accepts it.
    assert.equal(configure(root, { ...base, stateDir, providerEnv, centralIssuer: issuer, centralJwksUrl: jwks }).created, true);
    const text = readFileSync(envPath, 'utf8');
    assert.match(text, /^MSG91_AUTH_KEY=provider-key$/m);
    const env = readEnv(envPath);
    assert.equal(env.CENTRAL_ISSUER, issuer);
    assert.equal(validateOperatorEnv(env, stateDir).origin, base.apiUrl);
    assert.equal(configure(root, { stateDir }).created, false);
    assert.equal(readFileSync(envPath, 'utf8'), text, 'a rerun changes nothing');
    // The extra code is allowed now that a provider is stored.
    assert.equal(configure(root, { stateDir, centralLocalCode: 'on' }).centralUpdated, true);
    assert.equal(readEnv(envPath).CENTRAL_LOCAL_CODE, 'on');
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('--heartbeat-url-file stores, keeps and removes config/heartbeat-url (mode 0600), with the same file rules, on a fresh and an existing state', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-config-heartbeat-'));
  const root = join(scratch, 'checkout');
  const providerEnv = join(scratch, 'provider.env');
  try {
    mkdirSync(root);
    copyFileSync(new URL('../.env.example', import.meta.url), join(root, '.env.example'));
    writeFileSync(providerEnv, 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=provider-key\nMSG91_TEMPLATE_ID=flow-id\nMSG91_PE_ID=pe-id\nMSG91_SENDER_ID=WHOUSE\n', { mode: 0o600 });
    const hooks = { portFree: () => true, containersRunning: () => false };
    const ping = 'https://hc-ping.example.test/3b0e8f64-1111-2222-3333-444455556666';
    const file = join(scratch, 'heartbeat.txt');
    writeFileSync(file, `${ping}\n`, { mode: 0o600 });
    const state = join(scratch, 'state');
    const path = join(state, 'config/heartbeat-url');
    const created = configure(root, { apiUrl: 'https://api.example.com', company: 'Acme Stores', providerEnv, stateDir: state, heartbeatUrlFile: file, ...hooks });
    assert.equal(created.heartbeatUrl, true);
    assert.equal(readFileSync(path, 'utf8'), `${ping}\n`);
    assert.equal(statSync(path).mode & 0o777, 0o600);
    assert.equal(configure(root, { stateDir: state, ...hooks }).heartbeatUrl, undefined, 'absent keeps it');
    assert.equal(readFileSync(path, 'utf8'), `${ping}\n`);
    const other = 'https://hc-ping.example.test/other';
    writeFileSync(file, `${other}\n`, { mode: 0o600 });
    assert.equal(configure(root, { stateDir: state, heartbeatUrlFile: file, ...hooks }).heartbeatUrl, true);
    assert.equal(readFileSync(path, 'utf8'), `${other}\n`);
    // Refusals change nothing and never quote the address.
    writeFileSync(file, 'http://insecure.example.test/x\n', { mode: 0o600 });
    assert.throws(() => configure(root, { stateDir: state, heartbeatUrlFile: file, ...hooks }), error => /--heartbeat-url-file must hold one https URL/.test(error.message) && !error.message.includes('insecure'));
    assert.throws(() => configure(root, { stateDir: state, heartbeatUrlFile: 'relative.txt', ...hooks }), /--heartbeat-url-file must be an absolute path/);
    writeFileSync(file, `${ping}\n`, { mode: 0o644 }); chmodSync(file, 0o644);
    assert.throws(() => configure(root, { stateDir: state, heartbeatUrlFile: file, ...hooks }), /--heartbeat-url-file must be owned by this user and mode 0600/);
    assert.equal(readFileSync(path, 'utf8'), `${other}\n`);
    assert.equal(configure(root, { stateDir: state, heartbeatUrlFile: 'off', ...hooks }).heartbeatUrl, null);
    assert.equal(existsSync(path), false);
    assert.equal(configure(root, { stateDir: state, heartbeatUrlFile: 'off', ...hooks }).heartbeatUrl, undefined, 'nothing to remove');
    assert.equal(parseConfigureArgs(['--state-dir', state, '--heartbeat-url-file', 'off']).heartbeatUrlFile, 'off');
    assert.match(readFileSync(new URL('../scripts/configure.mjs', import.meta.url), 'utf8'), /\[--heartbeat-url-file ABSOLUTE\|off\]/, 'in the usage text');
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});

test('a fresh --ingress local-only configure writes INGRESS=local-only with empty SMS lines, and a rerun passes (WH-172)', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-config-local-only-'));
  const root = join(scratch, 'checkout');
  const stateDir = join(scratch, 'state');
  try {
    mkdirSync(root);
    copyFileSync(new URL('../.env.example', import.meta.url), join(root, '.env.example'));
    const options = { stateDir, company: 'Acme Stores', ingress: 'local-only' };
    assert.equal(configure(root, options).created, true);
    const envPath = join(stateDir, 'config/compose.env');
    const text = readFileSync(envPath, 'utf8');
    assert.match(text, /^INGRESS=local-only$/m);
    for (const key of ['SMS_PROVIDER', 'MSG91_AUTH_KEY', 'MSG91_TEMPLATE_ID', 'MSG91_PE_ID', 'MSG91_SENDER_ID']) assert.match(text, new RegExp(`^${key}=$`, 'm'), key);
    const before = readFileSync(envPath);
    assert.equal(configure(root, options).created, false, 'the rerun passes and changes nothing');
    assert.deepEqual(readFileSync(envPath), before);
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});
