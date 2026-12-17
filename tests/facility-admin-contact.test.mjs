// WH-595 rework 1: slim read-only facility admin contact.
// Static contract checks for migration 277, clean removal of separate facility_contact / set_facility_contact,
// privacy of get-public-config, and runtime unit tests for get-config and get-public-config.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { SignJWT } from 'jose';

const root = fileURLToPath(new URL('..', import.meta.url));
const read = rel => readFileSync(join(root, rel), 'utf8');

test('migration 00000000000277_facility_admin_contact.sql exists and defines the slim read-only admin contact contract', () => {
  const migPath = join(root, 'migrations/00000000000277_facility_admin_contact.sql');
  const legacyPath = join(root, 'migrations/00000000000277_facility_support_contact.sql');
  assert.equal(existsSync(legacyPath), false, 'prior 00000000000277_facility_support_contact.sql must not exist');
  assert.equal(existsSync(migPath), true, 'migrations/00000000000277_facility_admin_contact.sql must exist');

  const sql = read('migrations/00000000000277_facility_admin_contact.sql');

  // 1. Internal helper: warehouse_security.facility_admin_contact(), revoked from PUBLIC/anon/authenticated/service_role.
  assert.match(sql, /CREATE(?:\s+OR\s+REPLACE)?\s+FUNCTION\s+warehouse_security\.facility_admin_contact\s*\(\s*\)/i);
  const revokeInternal = sql.match(/REVOKE\s+ALL\s+ON\s+FUNCTION\s+warehouse_security\.facility_admin_contact\s*\(\s*\)\s+FROM\s+([^;]+);/i);
  assert.ok(revokeInternal, 'warehouse_security.facility_admin_contact() must REVOKE ALL');
  for (const role of ['PUBLIC', 'anon', 'authenticated', 'service_role']) {
    assert.match(revokeInternal[1], new RegExp(`\\b${role}\\b`, 'i'), `must revoke facility_admin_contact() from ${role}`);
  }

  // Selection rules: prefers name before display_name, filters eligible admin/supervisor accounts, orders admin then oldest.
  const nameIdx = sql.search(/NULLIF\s*\(\s*(?:pg_catalog\.)?btrim\s*\(\s*name\s*\)\s*,\s*''\s*\)/i);
  const dispIdx = sql.search(/NULLIF\s*\(\s*(?:pg_catalog\.)?btrim\s*\(\s*display_name\s*\)\s*,\s*''\s*\)/i);
  assert.ok(nameIdx !== -1 && dispIdx !== -1 && nameIdx < dispIdx, 'must prefer btrim(name) before btrim(display_name)');
  assert.match(sql, /role\s+IN\s*\(\s*'admin'\s*,\s*'supervisor'\s*\)/i);
  assert.match(sql, /\bis_service_account\b/i);
  assert.match(sql, /deleted_at\s+IS\s+NULL/i);
  assert.match(sql, /\bactive\b/i);
  assert.match(sql, /enrollment_status\s*=\s*'approved'/i);
  assert.match(sql, /mobile\s*~\s*'\^91\[0-9\]\{10\}\$'/i);
  assert.match(sql, /ORDER\s+BY\s*\(\s*role\s*=\s*'admin'\s*\)\s*DESC/i);

  // 2. Service-role wrapper: public.get_facility_admin_contact() revoked from PUBLIC/anon/authenticated, granted to service_role only.
  assert.match(sql, /CREATE(?:\s+OR\s+REPLACE)?\s+FUNCTION\s+public\.get_facility_admin_contact\s*\(\s*\)/i);
  const revokeWrapper = sql.match(/REVOKE\s+ALL\s+ON\s+FUNCTION\s+public\.get_facility_admin_contact\s*\(\s*\)\s+FROM\s+([^;]+);/i);
  assert.ok(revokeWrapper, 'public.get_facility_admin_contact() must REVOKE ALL');
  for (const role of ['PUBLIC', 'anon', 'authenticated']) {
    assert.match(revokeWrapper[1], new RegExp(`\\b${role}\\b`, 'i'), `must revoke get_facility_admin_contact() from ${role}`);
  }
  assert.match(sql, /GRANT\s+(?:ALL|EXECUTE)\s+ON\s+FUNCTION\s+public\.get_facility_admin_contact\s*\(\s*\)\s+TO\s+service_role\s*;/i);
  assert.doesNotMatch(sql, /GRANT\s+(?:ALL|EXECUTE)\s+ON\s+FUNCTION\s+public\.get_facility_admin_contact\s*\(\s*\)\s+TO\s+[^;]*\b(?:PUBLIC|anon|authenticated)\b/i);

  // 3. public.operator_enrollment_status(p_token text) preserves auth_mode <> 'operator' and returns contact only when not approved.
  assert.match(sql, /CREATE\s+OR\s+REPLACE\s+FUNCTION\s+public\.operator_enrollment_status\s*\(/i);
  assert.match(sql, /auth_mode[^;]*<>\s*'operator'/i, 'must preserve migration 154 auth_mode <> operator guard');
  assert.match(sql, /'pending'.*'rejected'.*'disabled'/is);

  // 4. Cleanliness: no pg_temp helper functions, facility_legal, or separate facility_contact mutations.
  assert.doesNotMatch(sql, /CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+pg_temp\./i);
  assert.doesNotMatch(sql, /\bfacility_legal\b/i);
  assert.doesNotMatch(sql, /\bfacility_contact\b/i);
  assert.doesNotMatch(sql, /\bset_facility_contact\b/i);
});

test('clean removal & privacy: get-public-config and 00_authorize_rpc.sql have no facility_contact or admin contact', () => {
  const pubCfg = read('functions/get-public-config/index.ts');
  assert.doesNotMatch(pubCfg, /\bcontact\b|facility_admin_contact|contactSettings/i,
    'get-public-config must never expose contact / facility_admin_contact / contactSettings');

  const authRpc = read('migrations/definitions/00_authorize_rpc.sql');
  assert.doesNotMatch(authRpc, /\bset_facility_contact\b/i,
    '00_authorize_rpc.sql must have no set_facility_contact');

  const migrationFiles = readdirSync(join(root, 'migrations')).filter(f => f.endsWith('.sql'));
  assert.equal(migrationFiles.some(f => f.includes('facility_support_contact')), false,
    'no facility_support_contact migration file may exist');
});

test('get-config source calls get_facility_admin_contact only after validateUserAccess(req) and keeps Cache-Control: no-store', () => {
  const src = read('functions/get-config/index.ts');
  const authIdx = src.indexOf('validateUserAccess(req)');
  const rpcIdx = src.indexOf('get_facility_admin_contact');
  assert.ok(authIdx !== -1, 'get-config must call validateUserAccess(req)');
  assert.ok(rpcIdx !== -1, 'get-config must call get_facility_admin_contact');
  assert.ok(authIdx < rpcIdx, 'get_facility_admin_contact must be called only after validateUserAccess(req)');
  assert.match(src, /['"]Cache-Control['"]\s*:\s*['"]no-store['"]/);
});

// ---- Runtime tests for get-config and get-public-config ------------------------------------------------
const secret = 'facility-admin-contact-unit-test-secret-0123456789';
const SUB = '11111111-2222-3333-4444-555555555555';
const MANIFEST = {
  schemaVersion: 1,
  instanceId: '99999999-aaaa-bbbb-cccc-dddddddddddd',
  displayName: 'Fictional Cold Storage',
  companyName: 'Fictional Cold Storage Pvt Ltd',
  canonicalOrigin: 'https://api.example.test',
  capabilities: { sensors: false, printing: false },
  supportedApiVersions: ['1'],
  minimumClientVersion: '0.1.0',
};
const ENV = {
  JWT_SECRET: secret,
  SUPABASE_URL: 'http://gateway:8000',
  SUPABASE_REST_URL: 'http://rest:3000',
  SUPABASE_SERVICE_ROLE_KEY: 'unit-service',
  SUPABASE_ANON_KEY: 'unit-anon',
  SUPABASE_PUBLIC_URL: 'https://api.example.test',
  APP_ENV: 'production',
  AUTH_MODE: 'operator',
  INSTANCE_MANIFEST_JSON: JSON.stringify(MANIFEST),
  APP_COMPAT_JSON: JSON.stringify({ minimumClientVersion: '0.1.0' }),
  RELEASE_JSON: JSON.stringify({ backendRelease: 'v0.8.0', backendCommit: 'a'.repeat(40), schemaHead: '00000000000277_facility_admin_contact.sql', writtenAt: '2026-12-15T00:00:00.000Z' }),
};

const handlers = {};
const realDeno = globalThis.Deno;
const realFetch = globalThis.fetch;
let contactRpcCalls = 0;
let contactRpcResponder = () => new Response(JSON.stringify({ name: '  Abhinav Guru  ', phone: '  +919876543210  ' }), {
  status: 200,
  headers: { 'Content-Type': 'application/json' },
});

const json = (body, status = 200) => new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });

before(async () => {
  let current;
  globalThis.Deno = {
    serve: handler => { handlers[current] = handler; },
    env: { get: name => ENV[name] },
  };
  globalThis.fetch = async url => {
    const path = new URL(url).pathname;
    if (path.endsWith('/user_profiles')) return json([{ id: 'p1', auth_user_id: SUB, name: 'Test Customer', display_name: 'Test Customer', mobile: '919876500099', role: 'customer', active: true }]);
    if (path.endsWith('/api_configurations')) return json({ app_version: '1.2.3', build_date: '2026-12-15', maintenance_mode: false });
    if (path.endsWith('/feature_flags') || path.endsWith('/system_settings')) return json([]);
    if (path.endsWith('/sms_config')) return json({ production_mode: true, provider: 'msg91' });
    if (path.endsWith('/rpc/get_public_config')) return json({ app_version: '1.2.3', maintenance_mode: false, feature_flags: {}, record_payments: false, legal: {} });
    if (path.endsWith('/rpc/get_facility_admin_contact')) {
      contactRpcCalls += 1;
      return contactRpcResponder();
    }
    return json({ message: `unexpected ${path}` }, 404);
  };
  current = 'get-config';
  await import('../functions/get-config/index.ts');
  current = 'get-public-config';
  await import('../functions/get-public-config/index.ts');
});

after(() => {
  globalThis.Deno = realDeno;
  globalThis.fetch = realFetch;
});

async function callGetConfig(withAuth = true) {
  const headers = {};
  if (withAuth) {
    const token = await new SignJWT({ role: 'authenticated', sub: SUB })
      .setProtectedHeader({ alg: 'HS256' })
      .setIssuer('supabase')
      .setExpirationTime('5m')
      .sign(new TextEncoder().encode(secret));
    headers.Authorization = `Bearer ${token}`;
  }
  const response = await handlers['get-config'](new Request('https://api.example.test/functions/v1/get-config', { headers }));
  return { status: response.status, headers: response.headers, body: await response.json() };
}

test('get-config runtime: enforces auth before calling RPC, normalizes contact, treats RPC error as non-fatal, and get-public-config omits contact', async t => {
  await t.test('unauthenticated request returns 401 and never calls get_facility_admin_contact', async () => {
    contactRpcCalls = 0;
    const res = await callGetConfig(false);
    assert.equal(res.status, 401);
    assert.equal(res.body.success, false);
    assert.equal(res.headers.get('cache-control'), 'no-store');
    assert.equal(contactRpcCalls, 0, 'get_facility_admin_contact must not be called when unauthenticated');
  });

  await t.test('authenticated request returns trimmed data.contact and Cache-Control: no-store', async () => {
    contactRpcCalls = 0;
    contactRpcResponder = () => json({ name: '  Abhinav Guru  ', phone: '  +919876543210  ' });
    const res = await callGetConfig(true);
    assert.equal(res.status, 200);
    assert.equal(res.headers.get('cache-control'), 'no-store');
    assert.equal(res.body.success, true);
    assert.equal(contactRpcCalls, 1);
    assert.deepEqual(res.body.data.contact, { name: 'Abhinav Guru', phone: '+919876543210' });
  });

  await t.test('non-string or missing contact fields normalize to empty strings', async () => {
    for (const payload of [null, {}, { name: 123, phone: null }, { name: '   ', phone: undefined }]) {
      contactRpcResponder = () => json(payload);
      const res = await callGetConfig(true);
      assert.equal(res.status, 200);
      assert.deepEqual(res.body.data.contact, { name: '', phone: '' }, `payload=${JSON.stringify(payload)}`);
    }
  });

  await t.test('RPC error (404 / 500) is non-fatal and defaults contact to empty strings', async () => {
    for (const status of [404, 500]) {
      contactRpcResponder = () => json({ message: 'rpc missing or failed' }, status);
      const res = await callGetConfig(true);
      assert.equal(res.status, 200, `status=${status} must not fail get-config`);
      assert.equal(res.headers.get('cache-control'), 'no-store');
      assert.equal(res.body.success, true);
      assert.deepEqual(res.body.data.contact, { name: '', phone: '' });
      assert.ok(res.body.data.urls?.api, 'existing config fields stay intact');
      assert.ok(res.body.data.support, 'existing support object stays intact');
    }
  });

  await t.test('get-public-config runtime never returns contact or admin phone/name', async () => {
    contactRpcResponder = () => json({ name: 'Abhinav Guru', phone: '+919876543210' });
    const response = await handlers['get-public-config'](new Request('https://api.example.test/functions/v1/get-public-config'));
    assert.equal(response.status, 200);
    const body = await response.json();
    const raw = JSON.stringify(body);
    assert.equal(body.success, true);
    assert.equal('contact' in body.data, false);
    assert.equal(raw.includes('Abhinav Guru'), false);
    assert.equal(raw.includes('9876543210'), false);
  });
});
